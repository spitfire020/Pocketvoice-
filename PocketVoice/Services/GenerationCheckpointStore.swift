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
    /// SHA-256 of the chunk file bytes. Size alone cannot tell a
    /// same-length replacement (crash between chunk replace and
    /// manifest commit, same-size corruption) from the recorded
    /// audio, so resume could stitch wrong-voice samples under
    /// the old record. Nil only in pre-hash manifests.
    var contentHash: String? = nil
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
    /// SHA-256 of the WAV bytes; see GenerationChunkRecord.
    var contentHash: String? = nil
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

    static func contentHash(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func contentHash(ofFloats samples: [Float]) -> String {
        samples.withUnsafeBufferPointer { buffer in
            contentHash(of: Data(buffer: buffer))
        }
    }

    static func voiceKey(for voice: VoiceProfile) -> String {
        // Cloned/designed voices key by identity *and* sample/recipe:
        // replacing a clone's sample keeps its UUID, and audio cached
        // from the old sample must not resume as the new voice.
        if voice.isCloned || voice.designedRecipe != nil {
            let sample = [voice.referenceFilename, voice.voiceDataFilename]
                .compactMap { $0 }.joined(separator: "+")
            let recipe = voice.designedRecipe?.cacheKey ?? ""
            return "clone:\(voice.id.uuidString):\(sample):\(recipe)"
        }
        return voice.presetID ?? voice.id.uuidString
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

    /// Hard bound for ALL generated-audio caches combined
    /// (live-reader sentence WAVs + generation checkpoints, book
    /// and ad-hoc alike). Previously only ad-hoc folders were
    /// capped (250 MB per root); per-book caches grew without
    /// limit — a few long books meant gigabytes of regenerable WAV.
    static let maxTotalCacheBytes: Int64 = 1_000_000_000

    /// Cache identities that must survive eviction for a resume
    /// state (the session the user will reopen on relaunch).
    static func resumeProtectedIdentities(for state: ReaderResumeState?) -> [String] {
        guard let state else { return [] }
        if let clipID = state.clipID {
            if let chapterIndex = state.chapterIndex {
                return ["\(clipID.uuidString)-ch\(chapterIndex)"]
            }
            return [clipID.uuidString]
        }
        if let fingerprint = state.textFingerprint {
            return ["text-\(fingerprint.prefix(24))",
                    "speak-\(fingerprint.prefix(24))"]
        }
        return []
    }

    private struct ManifestHeader: Decodable {
        var version: Int?
        var identity: String?
    }

    /// Whether an existing manifest may be replaced by a fresh one.
    /// Future-version or foreign-identity manifests are preserved
    /// (return false): deleting them would destroy a newer build's
    /// cache. Corrupt manifests are quarantined (capped copies)
    /// before replacement so the failure stays diagnosable.
    static func manifestReplacementAllowed(at url: URL, identity: String) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return true }
        if let data = try? Data(contentsOf: url),
           let header = try? JSONDecoder().decode(ManifestHeader.self, from: data) {
            // Missing version = pre-versioning legacy manifest for
            // this identity: replaceable (quarantine path below is
            // for undecodable headers). Only a *newer* version or a
            // foreign identity is preserved; treating nil as future
            // blocked generation for that identity forever.
            return (header.version == nil || header.version == 1)
                && header.identity == identity
        }
        // Quarantine beside the cache directory (not inside it):
        // prepare() deletes the directory right after this returns.
        guard let data = try? Data(contentsOf: url) else { return true }
        let parent = url.deletingLastPathComponent().deletingLastPathComponent()
        let prefix = "\(sanitizedIdentity(identity)).manifest.corrupt-"
        let existing = ((try? FileManager.default.contentsOfDirectory(
            at: parent, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []).filter { $0.lastPathComponent.hasPrefix(prefix) }
        if existing.contains(where: { (try? Data(contentsOf: $0)) == data }) {
            return true
        }
        let stamp = Int(Date().timeIntervalSince1970)
        let suffix = UUID().uuidString.prefix(8)
        let quarantine = parent.appendingPathComponent(
            "\(prefix)\(stamp)-\(suffix).json")
        do {
            try data.write(to: quarantine, options: .atomic)
        } catch {
            return false
        }
        let sorted = (existing + [quarantine]).sorted {
            let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? .distantPast
            return lhs < rhs
        }
        for stale in sorted.dropLast(3) {
            try? FileManager.default.removeItem(at: stale)
        }
        return true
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
        let positive = itemCharacterCounts.map { min(50_000_000, max(0, $0)) }.filter { $0 > 0 }
        guard let largest = positive.max() else { return 0 }
        let totalChars = positive.reduce(0) { total, count in
            let (sum, overflow) = total.addingReportingOverflow(count)
            return overflow ? 50_000_000 : min(50_000_000, sum)
        }
        let (bytes, overflow) = estimatedCompressedAudioBytes(characterCount: totalChars)
            .addingReportingOverflow(estimatedRequiredBytes(characterCount: largest))
        return overflow ? Int64.max : bytes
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

        // A copied/mismatched or future-version manifest is never
        // adopted (and never wiped: it may belong to a newer build;
        // prepare() refuses to replace it via manifestReplacementAllowed).
        guard manifest.identity == identity, manifest.version == 1 else { return nil }
        // Text/chunk-count/fingerprint mismatch is stale audio from a
        // different document or voice/settings: wipe it (when allowed)
        // so it can never be stitched or cached as current audio. A
        // legacy manifest with no fingerprint never matches a requested
        // fingerprint.
        if manifest.textHash != textHash || manifest.chunkTotal != chunkTotal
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
                  size == expectedBytes,
                  Self.contentHashMatches(record.contentHash, at: file)
            else { return false }
            return true
        }
        touchManifest(at: url)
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
        // A text/chunk/fingerprint mismatch above already wiped its
        // stale directory. What can remain here is a corrupt manifest
        // (quarantine it, then drop orphan chunks: they are unindexed
        // and must not count against the cache budget forever) or a
        // future/foreign manifest (preserve it and refuse).
        guard GenerationStorage.manifestReplacementAllowed(
            at: manifestURL(for: identity), identity: identity
        ) else { throw CocoaError(.fileWriteUnknown) }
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
            // wipes or misattributes chunks. prepare() quarantines it.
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
        // Keep the previous chunk until the manifest commits: if
        // the manifest write fails (or the process dies between),
        // the old record must still point at matching audio. The
        // rollback below restores this backup on write failure.
        let backup = dir.appendingPathComponent(".\(filename).\(UUID().uuidString).bak.tmp")
        let hadDestination = fileManager.fileExists(atPath: destination.path)
        if hadDestination {
            try fileManager.copyItem(at: destination, to: backup)
        }
        defer { try? fileManager.removeItem(at: backup) }
        if hadDestination {
            _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: destination)
        }
        let record = GenerationChunkRecord(
            index: index,
            sampleCount: samples.count,
            peak: peak,
            voiceKey: voiceKey,
            filename: filename,
            contentHash: GenerationStorage.contentHash(ofFloats: samples)
        )
        manifest.chunks.removeAll { $0.index == index }
        manifest.chunks.append(record)
        manifest.chunks.sort { $0.index < $1.index }
        do {
            try writeManifest(manifest)
        } catch {
            // Roll back the audio file to match the un-committed
            // manifest still on disk.
            try? fileManager.removeItem(at: destination)
            if hadDestination {
                try? fileManager.moveItem(at: backup, to: destination)
            }
            throw error
        }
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

    /// Returns true only when no cache directory for the clip
    /// remains (a missing root counts as clean); delete callers
    /// keep their tombstone and retry on false.
    @discardableResult
    func removeAll(clipID: UUID) -> Bool {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        let prefix = clipID.uuidString
        guard fileManager.fileExists(atPath: root.path) else { return true }
        guard let items = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return false }
        for item in items where item.lastPathComponent == prefix || item.lastPathComponent.hasPrefix(prefix + "-ch") {
            try? fileManager.removeItem(at: item)
        }
        let remaining = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return !remaining.contains {
            $0.lastPathComponent == prefix || $0.lastPathComponent.hasPrefix(prefix + "-ch")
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

    /// Manifest mtime is the persisted LRU index for eviction.
    private func touchManifest(at url: URL) {
        try? fileManager.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: url.path
        )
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

    /// Nil hash = pre-hash legacy record, accepted on size alone
    /// (documented exception); a present hash must match exactly.
    static func contentHashMatches(_ expected: String?, at url: URL) -> Bool {
        guard let expected else { return true }
        guard let data = try? Data(contentsOf: url) else { return false }
        return GenerationStorage.contentHash(of: data) == expected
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
        guard GenerationStorage.manifestReplacementAllowed(
            at: manifestURL(for: identity), identity: identity
        ) else { throw CocoaError(.fileWriteUnknown) }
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
        // Future-version/foreign manifest: never adopt, never wipe
        // (prepare() preserves it via manifestReplacementAllowed).
        guard manifest.identity == identity, manifest.version == 1 else { return nil }
        if manifest.textHash != textHash || manifest.sentenceCount != sentenceCount {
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
                  Self.isPlausibleSampleRate(sampleCount: record.sampleCount, duration: record.duration),
                  seenIndices.insert(record.index).inserted,
                  let file = LibraryStore.containedFileURL(filename: record.filename, under: dir),
                  fileManager.fileExists(atPath: file.path),
                  let size = fileSize(at: file),
                  size >= 44 + pcmBytes,
                  GenerationCheckpointStore.contentHashMatches(record.contentHash, at: file)
            else { return false }
            return true
        }
        touchManifest(at: url)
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
        expectedFingerprint: String? = nil,
        // Legacy PR #108 labels, kept for source compatibility; they
        // are aliases for the expected* validation below, not a
        // licence to fabricate/adopt a manifest.
        textHash: String? = nil,
        sentenceCount: Int? = nil
    ) throws -> LiveReaderSentenceRecord {
        let (pcmBytes, overflow) = sampleCount.multipliedReportingOverflow(by: 2)
        guard index >= 0, sampleCount > 0, !overflow,
              duration.isFinite, duration > 0,
              Self.isPlausibleSampleRate(sampleCount: sampleCount, duration: duration),
              wavData.count >= 44 + pcmBytes else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        // Resolve legacy aliases; contradictory expectations fail closed.
        if let expectedTextHash, let textHash, !textHash.isEmpty,
           expectedTextHash != textHash {
            throw CocoaError(.fileWriteUnknown)
        }
        if let expectedSentenceCount, let sentenceCount,
           expectedSentenceCount != sentenceCount {
            throw CocoaError(.fileWriteUnknown)
        }
        let effectiveTextHash = expectedTextHash
            ?? ((textHash?.isEmpty == false) ? textHash : nil)
        let effectiveSentenceCount = expectedSentenceCount ?? sentenceCount
        if let effectiveSentenceCount {
            guard index < effectiveSentenceCount else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
        }
        // Validate against the live manifest before writing any audio, so
        // a stale session's detached save cannot pollute a new session
        // that prepared/wiped the same identity. A missing/corrupt/
        // future/foreign manifest is never fabricated or adopted here;
        // prepare() owns quarantine (corrupt) and refusal (future).
        func validatedManifest() throws -> LiveReaderManifest {
            guard let manifest = loadManifestIgnoringValidation(identity: identity) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            guard manifest.identity == identity, manifest.version == 1 else {
                throw CocoaError(.fileWriteUnknown)
            }
            if let effectiveTextHash, manifest.textHash != effectiveTextHash {
                throw CocoaError(.fileWriteUnknown)
            }
            if let effectiveSentenceCount, manifest.sentenceCount != effectiveSentenceCount {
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
        // WAV IO outside the manifest lock (see saveChunk).
        try wavData.write(to: staging, options: .atomic)

        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        var manifest = try validatedManifest()
        // Keep the previous sentence until the manifest commits; the
        // rollback below restores this backup on manifest-write failure
        // so the on-disk record never points at un-committed audio.
        let backup = dir.appendingPathComponent(".\(filename).\(UUID().uuidString).bak.tmp")
        let hadDestination = fileManager.fileExists(atPath: destination.path)
        if hadDestination {
            try fileManager.copyItem(at: destination, to: backup)
        }
        defer { try? fileManager.removeItem(at: backup) }
        if hadDestination {
            _ = try fileManager.replaceItemAt(destination, withItemAt: staging)
        } else {
            try fileManager.moveItem(at: staging, to: destination)
        }
        let record = LiveReaderSentenceRecord(
            index: index,
            sampleCount: sampleCount,
            duration: duration,
            voiceKey: voiceKey,
            filename: filename,
            contentHash: GenerationStorage.contentHash(of: wavData)
        )
        manifest.sentences.removeAll { $0.index == index }
        manifest.sentences.append(record)
        manifest.sentences.sort { $0.index < $1.index }
        do {
            try writeManifest(manifest)
        } catch {
            try? fileManager.removeItem(at: destination)
            if hadDestination {
                try? fileManager.moveItem(at: backup, to: destination)
            }
            throw error
        }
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
        guard var manifest = loadManifestIgnoringValidation(identity: identity),
              manifest.identity == identity, manifest.version == 1 else { return }
        manifest.sentences.removeAll { $0.index == index }
        try? writeManifest(manifest)
    }

    func remove(identity: String) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        try? fileManager.removeItem(at: directory(for: identity))
    }

    /// Returns true only when no cache directory for the clip
    /// remains (a missing root counts as clean); delete callers
    /// keep their tombstone and retry on false.
    @discardableResult
    func removeAll(clipID: UUID) -> Bool {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        let prefix = clipID.uuidString
        guard fileManager.fileExists(atPath: root.path) else { return true }
        guard let items = try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return false }
        for item in items where item.lastPathComponent == prefix || item.lastPathComponent.hasPrefix(prefix + "-ch") {
            try? fileManager.removeItem(at: item)
        }
        let remaining = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return !remaining.contains {
            $0.lastPathComponent == prefix || $0.lastPathComponent.hasPrefix(prefix + "-ch")
        }
    }

    func pruneOrphans(
        validClipIDs: Set<UUID>,
        minimumAgeSeconds: TimeInterval = 0,
        excluding protectedPaths: [String] = []
    ) {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        // Protected paths (active/resume/in-flight caches) survive
        // orphan pruning too, not only budget eviction. A custom
        // root (tests/alternate store) must not prune the real
        // checkpoints root as a side effect.
        let roots = root == GenerationStorage.liveReaderRoot
            ? [root, GenerationStorage.checkpointsRoot] : [root]
        for cacheRoot in roots {
            prune(root: cacheRoot, validClipIDs: validClipIDs,
                  minimumAgeSeconds: minimumAgeSeconds,
                  excluding: protectedPaths)
        }
        pruneAdHocCaches(excluding: protectedPaths)
        enforceCacheBudget(excluding: protectedPaths)
    }

    /// One generated-audio cache directory in the persisted index.
    /// The manifest file itself is the index record; its mtime
    /// (touched on every valid load/save) is last-used time, so
    /// the index survives relaunch with no second file to diverge.
    struct CacheEntry: Equatable, Sendable {
        var identity: String
        var url: URL
        var bytes: Int64
        var lastUsedAt: Date
    }

    /// All cache directories across both roots, oldest-used first.
    /// Primitive for PR #106 (TTS cache) / About storage UI.
    func cacheIndex(roots: [URL]? = nil) -> [CacheEntry] {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        let scopedRoots = root == GenerationStorage.liveReaderRoot
            ? [root, GenerationStorage.checkpointsRoot] : [root]
        return cacheIndexLocked(roots: roots ?? scopedRoots)
    }

    private func cacheIndexLocked(roots: [URL]) -> [CacheEntry] {
        var entries: [CacheEntry] = []
        for cacheRoot in roots {
            guard let items = try? fileManager.contentsOfDirectory(
                at: cacheRoot,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey]
            ) else { continue }
            for item in items {
                let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDirectory else { continue }
                let manifest = item.appendingPathComponent("manifest.json")
                let lastUsed = (try? manifest.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate)
                    ?? (try? item.resourceValues(forKeys: [.contentModificationDateKey])
                        .contentModificationDate)
                    ?? .distantPast
                entries.append(CacheEntry(
                    identity: item.lastPathComponent,
                    url: item,
                    bytes: directorySize(at: item),
                    lastUsedAt: lastUsed
                ))
            }
        }
        return entries.sorted { $0.lastUsedAt < $1.lastUsedAt }
    }

    /// Evicts least-recently-used cache directories (book, clip,
    /// and ad-hoc alike; all regenerable) until total generated
    /// audio fits `maxTotalBytes`. Protected paths (active reader
    /// cache, resume session, in-flight queue jobs) are never
    /// evicted, even if they alone exceed the budget. Returns
    /// bytes remaining.
    @discardableResult
    func enforceCacheBudget(
        maxTotalBytes: Int64 = GenerationStorage.maxTotalCacheBytes,
        excluding protectedPaths: [String] = [],
        roots: [URL]? = nil
    ) -> Int64 {
        Self.manifestLock.lock()
        defer { Self.manifestLock.unlock() }
        let scopedRoots = root == GenerationStorage.liveReaderRoot
            ? [root, GenerationStorage.checkpointsRoot] : [root]
        let entries = cacheIndexLocked(roots: roots ?? scopedRoots)
        var total = entries.reduce(Int64(0)) { $0 + $1.bytes }
        guard maxTotalBytes >= 0, total > maxTotalBytes else { return total }
        for entry in entries where total > maxTotalBytes {
            let path = entry.url.standardizedFileURL.path
            let isProtected = protectedPaths.contains {
                $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/")
            }
            if isProtected { continue }
            try? fileManager.removeItem(at: entry.url)
            if !fileManager.fileExists(atPath: entry.url.path) {
                total -= entry.bytes
            }
        }
        return total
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
        let roots = root == GenerationStorage.liveReaderRoot
            ? [root, GenerationStorage.checkpointsRoot] : [root]
        for cacheRoot in roots {
            pruneAdHoc(root: cacheRoot, maxAgeDays: maxAgeDays,
                       maxTotalBytes: maxTotalBytes, excluding: protectedPaths)
        }
    }

    private func prune(
        root: URL, validClipIDs: Set<UUID>,
        minimumAgeSeconds: TimeInterval = 0,
        excluding protectedPaths: [String] = []
    ) {
        guard let items = try? fileManager.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey]
        ) else { return }
        let valid = Set(validClipIDs.map(\.uuidString))
        let cutoff = Date().addingTimeInterval(-max(0, minimumAgeSeconds))
        for item in items {
            let name = item.lastPathComponent
            if name.hasPrefix("text-") || name.hasPrefix("speak-") { continue }
            let path = item.standardizedFileURL.path
            if protectedPaths.contains(where: {
                $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/")
            }) { continue }
            // A background prune snapshot must not delete caches for
            // clips created after the snapshot was taken.
            if minimumAgeSeconds > 0 {
                let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                if modified > cutoff { continue }
            }
            let clipPart = name.components(separatedBy: "-ch").first ?? name
            if UUID(uuidString: clipPart) != nil, !valid.contains(clipPart) {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    /// Duration/sampleCount must imply a plausible audio sample rate;
    /// inconsistent records are foreign/corrupt, not resumable audio.
    nonisolated static func isPlausibleSampleRate(sampleCount: Int, duration: Double) -> Bool {
        guard sampleCount > 0, duration.isFinite, duration > 0 else { return false }
        let rate = Double(sampleCount) / duration
        return rate >= 4_000 && rate <= 96_000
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
                if !fileManager.fileExists(atPath: entry.url.path) {
                    total -= entry.size
                }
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

    private func touchManifest(at url: URL) {
        try? fileManager.setAttributes(
            [.modificationDate: Date()], ofItemAtPath: url.path
        )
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
        guard progress.fraction.isFinite else { return 0 }
        return Int((min(1, max(0, progress.fraction)) * 100).rounded())
    }

    var chunkLabel: String? {
        guard progress.chunkTotal > 1 else { return nil }
        let done = progress.chunkDone >= Int.max ? progress.chunkTotal : progress.chunkDone + 1
        return "Part \(min(max(1, done), progress.chunkTotal)) of \(progress.chunkTotal)"
    }
}
