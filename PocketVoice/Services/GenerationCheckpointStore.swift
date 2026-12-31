import CryptoKit
import Foundation

/// Durable paragraph/chunk checkpoint used by offline `synthesizeLong`
/// generation. Completed chunks survive cancellation, backgrounding, and
/// process death; resume skips any chunk whose file is still valid.
struct GenerationChunkRecord: Codable, Equatable, Sendable {
    var index: Int
    var sampleCount: Int
    var peak: Float
    var voiceKey: String
    var filename: String
}

struct GenerationCheckpointManifest: Codable, Equatable, Sendable {
    var version: Int = 1
    var identity: String
    var textHash: String
    var chunkTotal: Int
    var chunks: [GenerationChunkRecord]
    /// Full generation fingerprint (voice sample/recipe, precision,
    /// language, expressiveness, pronunciation, model version). Resume
    /// under different settings must never stitch — or cache — audio
    /// generated with the old voice/settings. Nil only in manifests
    /// written before fingerprinting; those never match a fingerprint.
    var fingerprint: String? = nil

    var mixedVoice: Bool {
        Set(chunks.map(\.voiceKey)).count > 1
    }

    /// Highest contiguous completed prefix starting at chunk 0.
    var completedPrefixCount: Int {
        let byIndex = Dictionary(chunks.map { ($0.index, $0) }, uniquingKeysWith: { _, latest in latest })
        var count = 0
        while byIndex[count] != nil { count += 1 }
        return count
    }
}

/// Per-sentence live-reader persistence so generated audio survives
/// switching items, minimising, and relaunching.
struct LiveReaderSentenceRecord: Codable, Equatable, Sendable {
    var index: Int
    var sampleCount: Int
    var duration: Double
    var voiceKey: String
    var filename: String
}

struct LiveReaderManifest: Codable, Equatable, Sendable {
    var version: Int = 1
    var identity: String
    var textHash: String
    var sentenceCount: Int
    var sentences: [LiveReaderSentenceRecord]
    var settingsFingerprint: String? = nil
}

enum GenerationStorage {
    static var checkpointsRoot: URL {
        AppDirectories.library.appendingPathComponent("generation-checkpoints", isDirectory: true)
    }

    static var liveReaderRoot: URL {
        AppDirectories.library.appendingPathComponent("live-reader", isDirectory: true)
    }

    static func textHash(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func voiceKey(for voice: VoiceProfile) -> String {
        voice.presetID ?? voice.id.uuidString
    }

    static func sanitizedIdentity(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        var cleaned = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        // Never allow `.`, `..`, leading dots (hidden files), or all-dot identities.
        if cleaned.isEmpty || cleaned.allSatisfy({ $0 == "." }) {
            return "anonymous"
        } else if cleaned.hasPrefix(".") {
            cleaned = "-" + cleaned.drop(while: { $0 == "." })
        }
        if cleaned.count > 120 {
            let suffix = textHash(raw).prefix(16)
            return "\(cleaned.prefix(103))-\(suffix)"
        }
        if cleaned != raw {
            // Distinct identities that sanitise to the same string
            // ("a/b" vs "a-b") must not share a checkpoint directory.
            let suffix = textHash(raw).prefix(16)
            return "\(cleaned.prefix(103))-\(suffix)"
        }
        return cleaned
    }

    static func liveReaderIdentity(clipID: UUID?, chapterIndex: Int?, text: String) -> String {
        if let clipID, let chapterIndex {
            return "\(clipID.uuidString)-ch\(chapterIndex)"
        }
        if let clipID {
            return clipID.uuidString
        }
        return "text-\(textHash(text).prefix(24))"
    }

    static func checkpointIdentity(clipID: UUID?, chapterIndex: Int?, text: String) -> String {
        if let clipID, let chapterIndex {
            return "\(clipID.uuidString)-ch\(chapterIndex)"
        }
        if let clipID {
            return clipID.uuidString
        }
        return "speak-\(textHash(text).prefix(24))"
    }

    /// Estimates peak transient disk space needed for synthesis (~20 KB/char
    /// covering raw float buffer, checkpoint chunks, WAV output, and cache
    /// staging copy) plus 150 MB safety headroom.
    static func estimatedRequiredBytes(characterCount: Int) -> Int64 {
        // ~12 KB/char covers raw Float32 + checkpoint chunks + WAV +
        // cache staging coexisting; 50 MB headroom. The old
        // 150 MB + 20 KB/char demanded ~2.15 GB for a 100k-char chapter
        // and blocked feasible downloads.
        let clampedChars = Int64(min(max(0, characterCount), 50_000_000))
        let safetyHeadroom: Int64 = 50_000_000
        let transientBytes = clampedChars * 12_000
        return safetyHeadroom + transientBytes
    }

    /// Approximate final compressed M4A/AAC size on disk (~64 kbps at ~13.5 chars/sec ≈ 650 B/char).
    static func estimatedCompressedAudioBytes(characterCount: Int) -> Int64 {
        let clampedChars = Int64(min(max(0, characterCount), 50_000_000))
        return clampedChars * 650
    }

    /// Peak free bytes required for a sequential batch of items/chapters where each item
    /// deletes its transient WAV/checkpoints after committing compressed M4A audio.
    static func estimatedBatchQueueRequiredBytes(itemCharacterCounts: [Int]) -> Int64 {
        let positive = itemCharacterCounts.map { min(max(0, $0), 50_000_000) }.filter { $0 > 0 }
        guard let largest = positive.max() else { return 0 }
        let totalChars = positive.reduce(0) { min(50_000_000, $0 + $1) }
        return estimatedCompressedAudioBytes(characterCount: totalChars)
            + estimatedRequiredBytes(characterCount: largest)
    }
}

/// Crash-safe on-disk paragraph checkpoints. All methods are safe to call
/// off the main actor.
final class GenerationCheckpointStore: @unchecked Sendable {
    private static let manifestLock = NSRecursiveLock()
    let root: URL
    private let fileManager: FileManager

    init(root: URL = GenerationStorage.checkpointsRoot, fileManager: FileManager = .default) {
        self.root = root
        self.fileManager = fileManager
    }

    func directory(for identity: String) -> URL {
        root.appendingPathComponent(GenerationStorage.sanitizedIdentity(identity), isDirectory: true)
    }

    func manifestURL(for identity: String) -> URL {
        directory(for: identity).appendingPathComponent("manifest.json")
    }

    func chunkURL(identity: String, filename: String) -> URL {
        directory(for: identity).appendingPathComponent(filename)
    }

    /// Loads a matching checkpoint, dropping records whose files are missing
    /// or truncated. A text-hash or chunk-count mismatch wipes the directory
    /// so stale audio cannot be stitched into a different document.
    func loadValidManifest(
        identity: String,
        textHash: String,
        chunkTotal: Int,
        fingerprint: String? = nil,
        removeOnMismatch: Bool = true
    ) -> GenerationCheckpointManifest? {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        ensureRoot()
        let url = manifestURL(for: identity)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              var manifest = try? JSONDecoder().decode(GenerationCheckpointManifest.self, from: data)
        else { return nil }

        if manifest.identity != identity || manifest.version != 1
            || manifest.textHash != textHash || manifest.chunkTotal != chunkTotal
            || (fingerprint != nil && manifest.fingerprint != fingerprint) {
            if removeOnMismatch {
                remove(identity: identity)
            }
            return nil
        }

        let dir = directory(for: identity)
        var seenIndices: Set<Int> = []
        manifest.chunks = manifest.chunks.filter { record in
            let (expectedBytes, overflow) = Int64(record.sampleCount)
                .multipliedReportingOverflow(by: Int64(MemoryLayout<Float>.size))
            guard record.index >= 0,
                  record.index < chunkTotal,
                  record.sampleCount > 0,
                  record.peak.isFinite,
                  !overflow,
                  seenIndices.insert(record.index).inserted,
                  let file = LibraryStore.containedFileURL(filename: record.filename, under: dir),
                  let size = fileSize(at: file),
                  size == expectedBytes
            else { return false }
            return true
        }
        return manifest
    }

    @discardableResult
    func prepare(
        identity: String,
        textHash: String,
        chunkTotal: Int,
        fingerprint: String? = nil
    ) throws -> GenerationCheckpointManifest {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        ensureRoot()
        if let existing = loadValidManifest(
            identity: identity, textHash: textHash, chunkTotal: chunkTotal,
            fingerprint: fingerprint
        ) {
            return existing
        }
        // Mismatch (including fingerprint) may have left a stale directory.
        remove(identity: identity)
        let dir = directory(for: identity)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        AppDirectories.excludeFromBackup(dir)
        let manifest = GenerationCheckpointManifest(
            identity: identity,
            textHash: textHash,
            chunkTotal: chunkTotal,
            chunks: [],
            fingerprint: fingerprint
        )
        try writeManifest(manifest)
        return manifest
    }

    func saveChunk(
        identity: String,
        index: Int,
        samples: [Float],
        peak: Float,
        voiceKey: String,
        textHash: String? = nil,
        chunkTotal: Int? = nil,
        fingerprint: String? = nil
    ) throws -> GenerationChunkRecord {
        guard index >= 0, !samples.isEmpty, peak.isFinite else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if let chunkTotal {
            guard index < chunkTotal else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
        }
        let dir = directory(for: identity)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = String(format: "%04d.f32", index)
        let destination = dir.appendingPathComponent(filename)
        let staging = dir.appendingPathComponent(".\(filename).\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: staging) }
        // Chunk file write happens outside the manifest lock so multi-MB
        // IO never serialises every checkpoint/live-reader operation.
        try writeFloats(samples, to: staging)

        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        var manifest: GenerationCheckpointManifest
        if let existing = loadManifestIgnoringValidation(identity: identity) {
            guard existing.identity == identity, existing.version == 1 else {
                throw CocoaError(.fileWriteUnknown)
            }
            manifest = existing
        } else if fileManager.fileExists(atPath: manifestURL(for: identity).path) {
            // Corrupt manifest: never fabricate a replacement that later
            // wipes or misattributes chunks.
            throw CocoaError(.fileReadCorruptFile)
        } else {
            manifest = GenerationCheckpointManifest(
                identity: identity,
                textHash: textHash ?? "",
                chunkTotal: chunkTotal ?? max(index + 1, 1),
                chunks: [],
                fingerprint: fingerprint
            )
        }
        // I4: a manifest with finished chunks but no fingerprint /
        // text hash (legacy or tampered) must never adopt the new
        // writer's identity — that would relabel unknown-voice
        // chunks as current-settings audio and stitch them on
        // resume. Adoption is only safe with no chunks to mislabel;
        // prepare() wipes such manifests before a real run.
        if let fingerprint {
            if let existingFingerprint = manifest.fingerprint {
                guard existingFingerprint == fingerprint else {
                    throw CocoaError(.fileWriteUnknown)
                }
            } else {
                guard manifest.chunks.isEmpty else {
                    throw CocoaError(.fileWriteUnknown)
                }
                manifest.fingerprint = fingerprint
            }
        }
        if let textHash, !textHash.isEmpty {
            if !manifest.textHash.isEmpty {
                guard manifest.textHash == textHash else {
                    throw CocoaError(.fileWriteUnknown)
                }
            } else {
                guard manifest.chunks.isEmpty else {
                    throw CocoaError(.fileWriteUnknown)
                }
                manifest.textHash = textHash
            }
        }
        if let chunkTotal {
            if !manifest.chunks.isEmpty && manifest.chunkTotal != chunkTotal {
                throw CocoaError(.fileWriteUnknown)
            }
            manifest.chunkTotal = chunkTotal
        }
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: destination)
        }
        let record = GenerationChunkRecord(
            index: index,
            sampleCount: samples.count,
            peak: peak,
            voiceKey: voiceKey,
            filename: filename
        )
        manifest.chunks.removeAll { $0.index == index }
        manifest.chunks.append(record)
        manifest.chunks.sort { $0.index < $1.index }
        try writeManifest(manifest)
        return record
    }

    func loadChunkSamples(identity: String, record: GenerationChunkRecord) -> [Float]? {
        guard let url = LibraryStore.containedFileURL(filename: record.filename, under: directory(for: identity)) else {
            return nil
        }
        return readFloats(from: url, sampleCount: record.sampleCount)
    }

    func remove(identity: String) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        try? fileManager.removeItem(at: directory(for: identity))
    }

    func removeAll(clipID: UUID) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        let prefix = clipID.uuidString
        guard let items = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent == prefix || item.lastPathComponent.hasPrefix(prefix + "-ch") {
            try? fileManager.removeItem(at: item)
        }
    }

    func hasResumableProgress(
        identity: String,
        textHash: String,
        chunkTotal: Int,
        fingerprint: String? = nil
    ) -> Bool {
        guard let manifest = loadValidManifest(
            identity: identity,
            textHash: textHash,
            chunkTotal: chunkTotal,
            fingerprint: fingerprint,
            removeOnMismatch: false
        ) else {
            return false
        }
        return manifest.completedPrefixCount > 0 && manifest.completedPrefixCount < chunkTotal
    }

    private func loadManifestIgnoringValidation(identity: String) -> GenerationCheckpointManifest? {
        let url = manifestURL(for: identity)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(GenerationCheckpointManifest.self, from: data)
    }

    private func writeManifest(_ manifest: GenerationCheckpointManifest) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(manifest)
        try data.write(to: manifestURL(for: manifest.identity), options: .atomic)
    }

    private func ensureRoot() {
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        AppDirectories.excludeFromBackup(root)
    }

    private func fileSize(at url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    }
}

/// Durable per-sentence WAV cache for Live Reader.
final class LiveReaderDiskStore: @unchecked Sendable {
    private static let manifestLock = NSRecursiveLock()
    let root: URL
    private let fileManager: FileManager

    init(root: URL = GenerationStorage.liveReaderRoot, fileManager: FileManager = .default) {
        self.root = root
        self.fileManager = fileManager
    }

    func directory(for identity: String) -> URL {
        root.appendingPathComponent(GenerationStorage.sanitizedIdentity(identity), isDirectory: true)
    }

    func manifestURL(for identity: String) -> URL {
        directory(for: identity).appendingPathComponent("manifest.json")
    }

    func sentenceURL(identity: String, index: Int) -> URL {
        directory(for: identity).appendingPathComponent("sentence-\(index).wav")
    }

    func prepare(
        identity: String,
        textHash: String,
        sentenceCount: Int,
        settingsFingerprint: String? = nil
    ) throws -> LiveReaderManifest {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        ensureRoot()
        if let existing = loadValidManifest(
            identity: identity,
            textHash: textHash,
            sentenceCount: sentenceCount,
            settingsFingerprint: settingsFingerprint
        ) {
            return existing
        }
        remove(identity: identity)
        let dir = directory(for: identity)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        AppDirectories.excludeFromBackup(dir)
        let manifest = LiveReaderManifest(
            identity: identity,
            textHash: textHash,
            sentenceCount: sentenceCount,
            sentences: [],
            settingsFingerprint: settingsFingerprint
        )
        try writeManifest(manifest)
        return manifest
    }

    func loadValidManifest(
        identity: String,
        textHash: String,
        sentenceCount: Int,
        settingsFingerprint: String? = nil
    ) -> LiveReaderManifest? {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        ensureRoot()
        let url = manifestURL(for: identity)
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              var manifest = try? JSONDecoder().decode(LiveReaderManifest.self, from: data)
        else { return nil }
        if manifest.identity != identity || manifest.version != 1
            || manifest.textHash != textHash || manifest.sentenceCount != sentenceCount {
            return nil
        }
        if settingsFingerprint != nil || manifest.settingsFingerprint != nil {
            guard manifest.settingsFingerprint == settingsFingerprint else { return nil }
        }
        let dir = directory(for: identity)
        var seenIndices: Set<Int> = []
        manifest.sentences = manifest.sentences.filter { record in
            let (pcmBytes, overflow) = Int64(record.sampleCount).multipliedReportingOverflow(by: 2)
            guard record.index >= 0,
                  record.index < sentenceCount,
                  record.sampleCount > 0,
                  !overflow,
                  record.duration.isFinite, record.duration > 0,
                  seenIndices.insert(record.index).inserted,
                  let file = LibraryStore.containedFileURL(filename: record.filename, under: dir),
                  fileManager.fileExists(atPath: file.path),
                  let size = fileSize(at: file),
                  size >= 44 + pcmBytes
            else { return false }
            return true
        }
        return manifest
    }

    func saveSentence(
        identity: String,
        index: Int,
        wavData: Data,
        sampleCount: Int,
        duration: Double,
        voiceKey: String,
        expectedTextHash: String? = nil,
        expectedSentenceCount: Int? = nil,
        expectedFingerprint: String? = nil
    ) throws -> LiveReaderSentenceRecord {
        let (pcmBytes, overflow) = sampleCount.multipliedReportingOverflow(by: 2)
        guard index >= 0, sampleCount > 0, !overflow,
              duration.isFinite, duration > 0,
              wavData.count >= 44 + pcmBytes else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        if let expectedSentenceCount {
            guard index < expectedSentenceCount else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
        }
        // Validate against the live manifest before writing any audio, so
        // a stale session's detached save cannot pollute a new session
        // that prepared/wiped the same identity.
        func validatedManifest() throws -> LiveReaderManifest {
            guard let manifest = loadManifestIgnoringValidation(identity: identity) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard manifest.identity == identity, manifest.version == 1 else {
                throw CocoaError(.fileWriteUnknown)
            }
            if let expectedTextHash, manifest.textHash != expectedTextHash {
                throw CocoaError(.fileWriteUnknown)
            }
            if let expectedSentenceCount, manifest.sentenceCount != expectedSentenceCount {
                throw CocoaError(.fileWriteUnknown)
            }
            if let expectedFingerprint, manifest.settingsFingerprint != expectedFingerprint {
                throw CocoaError(.fileWriteUnknown)
            }
            return manifest
        }
        Self.manifestLock.lock()
        do {
            _ = try validatedManifest()
        } catch {
            Self.manifestLock.unlock()
            throw error
        }
        Self.manifestLock.unlock()

        let dir = directory(for: identity)
        try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        let filename = "sentence-\(index).wav"
        let destination = dir.appendingPathComponent(filename)
        let staging = dir.appendingPathComponent(".\(filename).\(UUID().uuidString).tmp")
        defer { try? fileManager.removeItem(at: staging) }
        try wavData.write(to: staging, options: .atomic)

        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        var manifest = try validatedManifest()
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: destination)
        }
        let record = LiveReaderSentenceRecord(
            index: index,
            sampleCount: sampleCount,
            duration: duration,
            voiceKey: voiceKey,
            filename: filename
        )
        manifest.sentences.removeAll { $0.index == index }
        manifest.sentences.append(record)
        manifest.sentences.sort { $0.index < $1.index }
        try writeManifest(manifest)
        return record
    }

    /// Updates only the settings fingerprint, keeping finished sentences.
    /// Used after an in-session voice/settings change that deliberately
    /// keeps already-generated sentences: without this, the manifest kept
    /// the old fingerprint and relaunch wiped the cache the flow exists
    /// to preserve.
    func updateSettingsFingerprint(identity: String, fingerprint: String) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        guard var manifest = loadManifestIgnoringValidation(identity: identity),
              manifest.identity == identity, manifest.version == 1 else { return }
        manifest.settingsFingerprint = fingerprint
        try? writeManifest(manifest)
    }

    func removeSentence(identity: String, index: Int) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        let file = sentenceURL(identity: identity, index: index)
        try? fileManager.removeItem(at: file)
        guard var manifest = loadManifestIgnoringValidation(identity: identity) else { return }
        manifest.sentences.removeAll { $0.index == index }
        try? writeManifest(manifest)
    }

    func remove(identity: String) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        try? fileManager.removeItem(at: directory(for: identity))
    }

    func removeAll(clipID: UUID) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        let prefix = clipID.uuidString
        guard let items = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent == prefix || item.lastPathComponent.hasPrefix(prefix + "-ch") {
            try? fileManager.removeItem(at: item)
        }
    }

    func pruneOrphans(validClipIDs: Set<UUID>) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        prune(root: root, validClipIDs: validClipIDs)
        prune(root: GenerationStorage.checkpointsRoot, validClipIDs: validClipIDs)
        pruneAdHocCaches()
    }

    /// Removes stale ad-hoc `text-*` and `speak-*` folders older than `maxAgeDays`
    /// or exceeding `maxTotalBytes` (oldest first), skipping protected paths.
    func pruneAdHocCaches(
        maxAgeDays: Double = 14,
        maxTotalBytes: Int64 = 250_000_000,
        excluding protectedPaths: [String] = []
    ) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        pruneAdHoc(root: root, maxAgeDays: maxAgeDays, maxTotalBytes: maxTotalBytes, excluding: protectedPaths)
        pruneAdHoc(root: GenerationStorage.checkpointsRoot, maxAgeDays: maxAgeDays, maxTotalBytes: maxTotalBytes, excluding: protectedPaths)
    }

    private func prune(root: URL, validClipIDs: Set<UUID>) {
        guard let items = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        let valid = Set(validClipIDs.map(\.uuidString))
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix("text-") || name.hasPrefix("speak-") { continue }
            let clipPart = name.components(separatedBy: "-ch").first ?? name
            if UUID(uuidString: clipPart) != nil, !valid.contains(clipPart) {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    private func pruneAdHoc(
        root: URL,
        maxAgeDays: Double,
        maxTotalBytes: Int64,
        excluding protectedPaths: [String]
    ) {
        guard let items = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-max(0, maxAgeDays) * 86_400)
        var entries: [(url: URL, modified: Date, size: Int64)] = []
        for item in items {
            let name = item.lastPathComponent
            guard name.hasPrefix("text-") || name.hasPrefix("speak-") else { continue }
            let path = item.standardizedFileURL.path
            let isProtected = protectedPaths.contains { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
            if isProtected { continue }
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if maxAgeDays <= 0 || modified < cutoff {
                try? fileManager.removeItem(at: item)
                continue
            }
            entries.append((item, modified, directorySize(at: item)))
        }
        guard maxTotalBytes >= 0 else { return }
        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        if total > maxTotalBytes {
            for entry in entries.sorted(by: { $0.modified < $1.modified }) where total > maxTotalBytes {
                try? fileManager.removeItem(at: entry.url)
                total -= entry.size
            }
        }
    }

    private func directorySize(at url: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var bytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                bytes += Int64(size)
            }
        }
        return bytes
    }

    private func loadManifestIgnoringValidation(identity: String) -> LiveReaderManifest? {
        let url = manifestURL(for: identity)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LiveReaderManifest.self, from: data)
    }

    private func writeManifest(_ manifest: LiveReaderManifest) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(manifest)
        try data.write(to: manifestURL(for: manifest.identity), options: .atomic)
    }

    private func ensureRoot() {
        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        AppDirectories.excludeFromBackup(root)
    }

    private func fileSize(at url: URL) -> Int64? {
        (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
    }
}

enum GenerationAudioIO {
    static func writeFloats(_ samples: [Float], to url: URL) throws {
        try samples.withUnsafeBufferPointer { (buffer: UnsafeBufferPointer<Float>) in
            try Data(buffer: buffer).write(to: url, options: .atomic)
        }
    }

    static func readFloats(from url: URL, sampleCount: Int) -> [Float]? {
        let (expectedBytes, overflow) = sampleCount
            .multipliedReportingOverflow(by: MemoryLayout<Float>.size)
        guard sampleCount > 0, !overflow,
              let data = try? Data(contentsOf: url),
              data.count == expectedBytes
        else { return nil }
        return data.withUnsafeBytes { raw in
            Array(raw.bindMemory(to: Float.self))
        }
    }

    static func peak(of samples: [Float]) -> Float {
        var peak: Float = 0
        for sample in samples where sample.isFinite {
            let mag = abs(sample)
            if mag > peak { peak = mag }
        }
        return peak
    }
}

private extension GenerationCheckpointStore {
    func writeFloats(_ samples: [Float], to url: URL) throws {
        try GenerationAudioIO.writeFloats(samples, to: url)
    }

    func readFloats(from url: URL, sampleCount: Int) -> [Float]? {
        GenerationAudioIO.readFloats(from: url, sampleCount: sampleCount)
    }
}

/// Library offline-download progress snapshot. Lives on `LibraryStore` so
/// rows can render percentage, chunk counts, and ETA without a second copy
/// in view state.
struct LibraryDownloadProgress: Equatable, Sendable {
    var clipID: UUID
    var progress: TTSEngine.GenerationProgress
    var isResuming: Bool

    var percent: Int {
        let fraction = progress.fraction.isFinite ? min(1, max(0, progress.fraction)) : 0
        return Int((fraction * 100).rounded())
    }

    var chunkLabel: String? {
        guard progress.chunkTotal > 1 else { return nil }
        return "Part \(min(progress.chunkDone + 1, progress.chunkTotal)) of \(progress.chunkTotal)"
    }
}
