import CryptoKit
import Darwin
import Foundation
import FluidAudio
import Observation
import os
#if canImport(UIKit)
import UIKit
#endif

fileprivate extension SpeechLanguage {
    var fluidLanguage: PocketTtsLanguage {
        switch self {
        case .english: return .english
        case .french: return .french24L
        case .german: return .german
        case .italian: return .italian
        case .portuguese: return .portuguese
        case .spanish: return .spanish
        }
    }
}

/// Pure model-pack / compute-unit decisions, extracted so language
/// pack completeness, cache keys and compatibility-mode precedence
/// are unit testable without FluidAudio or a downloaded pack.
enum ModelPackLogic {
    enum ComputeChoice: Equatable {
        /// Background generation: CPU only, whatever Settings say.
        case cpuOnly
        /// Compatibility mode: skip the Neural Engine.
        case avoidNeuralEngine
        case standard
    }

    /// Precedence: background CPU mode wins over compatibility mode,
    /// which wins over the standard (ANE-eligible) placement. A
    /// background refill must never submit GPU/ANE work even when
    /// the user enabled compatibility mode for foreground stalls.
    static func computeChoice(
        backgroundCPUMode: Bool, compatibilityMode: Bool
    ) -> ComputeChoice {
        if backgroundCPUMode { return .cpuOnly }
        if compatibilityMode { return .avoidNeuralEngine }
        return .standard
    }

    /// Defaults key holding a pack's on-disk root. English keeps the
    /// legacy unsuffixed key so existing installs find their pack.
    static func cacheRootKey(
        precisionRawValue: String, language: SpeechLanguage
    ) -> String {
        language == .english
            ? "cachedModelRoot_\(precisionRawValue)"
            : "cachedModelRoot_\(precisionRawValue)_\(language.rawValue)"
    }

    /// Marker model that must exist for a pack to count as present.
    static func markerFilename(precisionRawValue: String) -> String {
        precisionRawValue == "int8"
            ? "flowlm_stepv2.mlmodelc" : "flowlm_step.mlmodelc"
    }

    static let minPackFileCount = 3
    static let minPackBytes: Int64 = 200_000_000

    /// A single marker file is not a usable pack: completeness also
    /// requires a plausible file count and total size, so a partial
    /// download is repaired instead of failing initialize forever.
    static func isPackComplete(
        markerExists: Bool, fileCount: Int, totalBytes: Int64
    ) -> Bool {
        markerExists && fileCount >= minPackFileCount
            && totalBytes >= minPackBytes
    }

    /// Free-space preflight for a pack download (pack + headroom).
    static func requiredFreeBytes(approximateMB: Int) -> Int64 {
        Int64(max(0, approximateMB) + 200) * 1_000_000
    }

    static func hasSufficientStorage(
        freeBytes: Int64?, approximateMB: Int
    ) -> Bool {
        // Unknown free space must not block the download attempt;
        // the downloader surfaces a real out-of-space error.
        guard let freeBytes else { return true }
        return freeBytes >= requiredFreeBytes(approximateMB: approximateMB)
    }
}

/// Cheap identity of a file's current on-disk state, used to validate
/// memoised content fingerprints without re-reading the file.
///
/// Size+mtime alone are NOT enough: an external replacement can keep
/// both (same-size rewrite with the mtime restored), and serving a
/// stale fingerprint would replay audio generated from the old voice
/// sample / pronunciation file. The signature therefore also carries
/// the device+inode (atomic replacement creates a new inode) and the
/// inode change time (ctime) at nanosecond resolution. ctime is
/// updated by the kernel on every content or metadata write —
/// including the write that restores mtime — and cannot be set from
/// user space, so a same-size/same-mtime replacement still changes
/// the signature and forces a full re-hash. One `stat` replaces
/// reading and SHA-256-ing up to 8 MB (voice files) or 4 MB
/// (pronunciation/tunings) on the main actor per sentence.
struct FileStatSignature: Equatable, Sendable {
    var device: Int64
    var inode: UInt64
    var size: Int64
    var modifiedSeconds: Int64
    var modifiedNanoseconds: Int64
    var changedSeconds: Int64
    var changedNanoseconds: Int64

    static func of(_ url: URL) -> FileStatSignature? {
        var info = stat()
        let fd = Darwin.open(url.path, O_RDONLY); guard fd >= 0 else { return nil }; defer { Darwin.close(fd) }; guard Darwin.fstat(fd, &info) == 0 else { return nil }
        return FileStatSignature(
            device: Int64(info.st_dev),
            inode: info.st_ino,
            size: Int64(info.st_size),
            modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            changedSeconds: Int64(info.st_ctimespec.tv_sec),
            changedNanoseconds: Int64(info.st_ctimespec.tv_nsec))
    }
}

/// Decoded state of `pronunciations.json` for the scoped settings
/// tag. The undecodable case carries the whole-file hash the tag
/// falls back to, computed from the same single read that failed to
/// decode (the previous code read the file twice: once to decode,
/// once to hash).
enum PronunciationFileState {
    case absentOrEmpty
    case decoded([PronunciationEntry])
    case undecodable(hash: String)
}

/// Decoded state of `voice_tunings.json`; see `PronunciationFileState`.
enum TuningFileState {
    case absentOrEmpty
    case decoded([String: VoiceStudioTuning])
    case undecodable(hash: String)
}

/// Process-lifetime memo for file-content fingerprints and decoded
/// settings files, validated by `FileStatSignature` on every use.
///
/// Parity argument: a memoised value is served only when the file's
/// device/inode/size/mtime/ctime are all identical to when the value
/// was computed, and a computed value is stored only if the
/// signature is unchanged after computing it (a file replaced
/// mid-read is never memoised). Any app-owned or external write —
/// including same-size/same-mtime replacement — changes ctime (or
/// the inode) and forces recomputation, so every returned string is
/// byte-identical to the un-memoised computation. Callers that know
/// they just wrote a file may also invalidate explicitly via
/// `TTSEngine.invalidateFileFingerprintMemo(for:)`; that is
/// belt-and-braces, not load-bearing.
final class FileFingerprintMemo: @unchecked Sendable {
    static let shared = FileFingerprintMemo()

    private enum Entry {
        case string(String)
        case optionalString(String?)
        case pronunciations(PronunciationFileState)
        case tunings(TuningFileState)
    }

    private let lock = NSLock()
    private var entries: [String: (signature: FileStatSignature, entry: Entry)] = [:]
    private var wholeWordRegexes: [String: NSRegularExpression?] = [:]

    private func cachedEntry(key: String, signature: FileStatSignature) -> Entry? {
        lock.lock()
        defer { lock.unlock() }
        guard let stored = entries[key], stored.signature == signature else {
            return nil
        }
        return stored.entry
    }

    private func store(key: String, signature: FileStatSignature, entry: Entry) {
        lock.lock()
        // Bounded: a handful of voice/settings files is the working
        // set; clearing wholesale on overflow keeps this simple and
        // can only cost a recomputation, never a different result.
        if entries.count >= 256 { entries.removeAll() }
        entries[key] = (signature: signature, entry: entry)
        lock.unlock()
    }

    /// Memoised string fingerprint of the file at `url`. `purpose`
    /// distinguishes the different string formats callers derive
    /// from the same file. Missing/unstat-able files are never
    /// memoised; `compute` runs exactly as before for them.
    func stringValue(
        for url: URL, purpose: String, compute: () -> String
    ) -> String {
        guard let signature = FileStatSignature.of(url) else { return compute() }
        let key = purpose + "|" + url.standardizedFileURL.path
        if let entry = cachedEntry(key: key, signature: signature),
           case .string(let value) = entry {
            return value
        }
        let computed = compute()
        if FileStatSignature.of(url) == signature {
            store(key: key, signature: signature, entry: .string(computed))
        }
        return computed
    }

    /// Optional variant for the spoken-settings tag, where an
    /// absent/empty file contributes no part at all.
    func optionalStringValue(
        for url: URL, purpose: String, compute: () -> String?
    ) -> String? {
        guard let signature = FileStatSignature.of(url) else { return compute() }
        let key = purpose + "|" + url.standardizedFileURL.path
        if let entry = cachedEntry(key: key, signature: signature),
           case .optionalString(let value) = entry {
            return value
        }
        let computed = compute()
        if FileStatSignature.of(url) == signature {
            store(key: key, signature: signature, entry: .optionalString(computed))
        }
        return computed
    }

    func pronunciationState(at url: URL) -> PronunciationFileState {
        let key = "pronunciationsState|" + url.standardizedFileURL.path
        if let signature = FileStatSignature.of(url),
           let entry = cachedEntry(key: key, signature: signature),
           case .pronunciations(let state) = entry {
            return state
        }
        let signatureBefore = FileStatSignature.of(url)
        let state: PronunciationFileState
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            if let decoded = try? JSONDecoder().decode(
                [PronunciationEntry].self, from: data) {
                state = .decoded(decoded)
            } else {
                let hash = SHA256.hash(data: data).prefix(8)
                    .map { String(format: "%02x", $0) }.joined()
                state = .undecodable(hash: hash)
            }
        } else {
            state = .absentOrEmpty
        }
        if let signatureBefore, FileStatSignature.of(url) == signatureBefore {
            store(key: key, signature: signatureBefore, entry: .pronunciations(state))
        }
        return state
    }

    func tuningState(at url: URL) -> TuningFileState {
        let key = "tuningsState|" + url.standardizedFileURL.path
        if let signature = FileStatSignature.of(url),
           let entry = cachedEntry(key: key, signature: signature),
           case .tunings(let state) = entry {
            return state
        }
        let signatureBefore = FileStatSignature.of(url)
        let state: TuningFileState
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            if let decoded = try? JSONDecoder().decode(
                [String: VoiceStudioTuning].self, from: data) {
                state = .decoded(decoded)
            } else {
                let hash = SHA256.hash(data: data).prefix(8)
                    .map { String(format: "%02x", $0) }.joined()
                state = .undecodable(hash: hash)
            }
        } else {
            state = .absentOrEmpty
        }
        if let signatureBefore, FileStatSignature.of(url) == signatureBefore {
            store(key: key, signature: signatureBefore, entry: .tunings(state))
        }
        return state
    }

    /// Compiled whole-word regex for a pronunciation entry word,
    /// memoised by the trimmed word. Compilation failure is cached
    /// too (as nil) so the caller's substring fallback is taken
    /// exactly as before, without recompiling per sentence.
    /// `NSRegularExpression` matching is thread-safe.
    func wholeWordRegex(for word: String) -> NSRegularExpression? {
        lock.lock()
        if let cached = wholeWordRegexes[word] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let pattern = "(?<![\\p{L}\\p{N}])"
            + NSRegularExpression.escapedPattern(for: word)
            + "(?![\\p{L}\\p{N}])"
        let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive])
        lock.lock()
        if wholeWordRegexes.count >= 512 { wholeWordRegexes.removeAll() }
        wholeWordRegexes[word] = .some(regex)
        lock.unlock()
        return regex
    }

    func invalidate(for url: URL) {
        let suffix = "|" + url.standardizedFileURL.path
        lock.lock()
        entries = entries.filter { !$0.key.hasSuffix(suffix) }
        lock.unlock()
    }

    func invalidateAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

/// Directories already created (and, where required, excluded from
/// backup) in this process. Cache-URL construction and every store
/// used to run `createDirectory` + `excludeFromBackup` per sentence;
/// now a single existence `stat` confirms the directory is still
/// there and the create/exclude pair runs once per directory per
/// process. If the directory was deleted (Clear Cache, external
/// removal) the existence check fails and it is recreated and
/// re-excluded exactly as before.
final class EnsuredDirectories: @unchecked Sendable {
    static let shared = EnsuredDirectories()

    private let lock = NSLock()
    /// Path -> whether backup exclusion has been applied.
    private var ensured: [String: Bool] = [:]

    func ensure(
        _ directory: URL, excludeFromBackup: Bool,
        fileManager: FileManager = .default
    ) throws {
        let path = directory.standardizedFileURL.path
        lock.lock()
        let exclusionApplied = ensured[path]
        lock.unlock()
        if let exclusionApplied,
           exclusionApplied || !excludeFromBackup,
           fileManager.fileExists(atPath: path) {
            return
        }
        try fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true)
        if excludeFromBackup {
            AppDirectories.excludeFromBackup(directory)
        }
        lock.lock()
        ensured[path] = (ensured[path] ?? false) || excludeFromBackup
        lock.unlock()
    }

    /// Best-effort variant preserving the previous `try? create`
    /// call sites: creation failure is swallowed, backup exclusion
    /// is still attempted, and the directory is only remembered if
    /// it exists afterwards (otherwise the next call retries, as
    /// the un-memoised code did).
    func ensureBestEffort(
        _ directory: URL, excludeFromBackup: Bool,
        fileManager: FileManager = .default
    ) {
        let path = directory.standardizedFileURL.path
        lock.lock()
        let exclusionApplied = ensured[path]
        lock.unlock()
        if let exclusionApplied,
           exclusionApplied || !excludeFromBackup,
           fileManager.fileExists(atPath: path) {
            return
        }
        try? fileManager.createDirectory(
            at: directory, withIntermediateDirectories: true)
        if excludeFromBackup {
            AppDirectories.excludeFromBackup(directory)
        }
        if fileManager.fileExists(atPath: path) {
            lock.lock()
            ensured[path] = (ensured[path] ?? false) || excludeFromBackup
            lock.unlock()
        }
    }

    func invalidate(_ directory: URL) {
        lock.lock()
        ensured.removeValue(forKey: directory.standardizedFileURL.path)
        lock.unlock()
    }
}


/// In-memory index of the durable synthesis cache (WAV path ->
/// size including timings sidecar, last-used date), so storing a
/// sentence no longer lists+stats every cached WAV to decide
/// whether pruning is needed. Previously `pruneSynthesisCache`
/// scanned the whole directory after every stored sentence:
/// O(entries) per sentence, O(entries^2) per session at the
/// 500 MB cap (~2,000 sentence WAVs).
///
/// Behaviour preserved:
/// - The cap, protected-file exclusion, newest-entry-kept rule and
///   LRU (oldest last-used first) eviction order are unchanged.
///   Entry sizes/dates are the same values the full scan computed
///   (WAV size + timings sidecar size; WAV modification date,
///   touched on cache hits).
/// - Eviction still happens synchronously inside the store call,
///   before it returns, so ready-after-durable and the store's
///   return value are unchanged. With the index, the synchronous
///   work is O(evicted files), so no detached prune (and none of
///   its staleness races) is needed.
/// - A full reconcile scan (the previous prune implementation,
///   including orphan-timings cleanup) runs on the first store of
///   the process, after Clear Cache, after any unexpected state,
///   and every 128 stores, bounding drift from changes made
///   outside this index (external deletion/addition) to at most
///   128 stores. Under-cap stores between reconciles skip the
///   scan entirely; orphan timings sidecars are then cleaned at
///   the next reconcile instead of after every sentence (a
///   same-key re-render still overwrites/removes its own sidecar
///   in the store paths, so stale timings are never inherited).
/// - Exact modification-date ties evict in path order; the scan
///   previously used directory-listing order for ties, which is
///   filesystem-dependent and not a stable contract.
final class SynthesisCacheIndex: @unchecked Sendable {
    static let shared = SynthesisCacheIndex()

    private struct Entry {
        var size: Int64
        var date: Date
    }

    private let lock = NSLock()
    /// Nil means unknown: reconcile with a full scan before use.
    private var entries: [String: Entry]?
    private var totalBytes: Int64 = 0
    private var storesSinceReconcile = 0
    private static let reconcileEveryStores = 128

    func invalidate() {
        lock.lock()
        entries = nil
        totalBytes = 0
        storesSinceReconcile = 0
        lock.unlock()
    }

    /// A cache file was removed outside a store (corrupt-entry
    /// cleanup). Drop it from the index if tracked.
    func noteRemoved(cacheURL: URL) {
        lock.lock()
        if var current = entries,
           let removed = current.removeValue(
               forKey: cacheURL.standardizedFileURL.path) {
            entries = current
            totalBytes -= removed.size
        }
        lock.unlock()
    }

    /// A cache hit touched the file's modification date (LRU).
    /// Files the index did not know (legacy-adopted, externally
    /// added) are learned here so the tracked total stays honest.
    func noteTouched(cacheURL: URL, date: Date) {
        lock.lock()
        if var current = entries {
            let path = cacheURL.standardizedFileURL.path
            if var entry = current[path] {
                entry.date = date
                current[path] = entry
                entries = current
            } else if let learned = Self.entry(for: cacheURL) {
                current[path] = Entry(size: learned.size, date: date)
                entries = current
                totalBytes += learned.size
            }
        }
        lock.unlock()
    }

    /// Records a just-stored file and prunes to `maxBytes` if the
    /// tracked total exceeds it. `cacheURL` may live outside
    /// `directory` (preview stores); pruning `directory` still
    /// happens exactly as the previous unconditional prune did.
    func noteStored(
        cacheURL: URL,
        directory: URL,
        maxBytes: Int64,
        protectedURLs: Set<URL>
    ) {
        lock.lock()
        defer { lock.unlock() }
        let inDirectory = cacheURL.deletingLastPathComponent()
            .standardizedFileURL.path == directory.standardizedFileURL.path
        guard var current = entries else {
            reconcileLocked(
                directory: directory, maxBytes: maxBytes,
                protectedURLs: protectedURLs)
            return
        }
        storesSinceReconcile += 1
        if storesSinceReconcile >= Self.reconcileEveryStores {
            reconcileLocked(
                directory: directory, maxBytes: maxBytes,
                protectedURLs: protectedURLs)
            return
        }
        if inDirectory {
            guard let entry = Self.entry(for: cacheURL) else {
                // The file we just stored cannot be stat-ed: trust
                // nothing, reconcile from disk.
                reconcileLocked(
                    directory: directory, maxBytes: maxBytes,
                    protectedURLs: protectedURLs)
                return
            }
            let path = cacheURL.standardizedFileURL.path
            if let previous = current[path] {
                totalBytes -= previous.size
            }
            current[path] = entry
            totalBytes += entry.size
            entries = current
        }
        if totalBytes > maxBytes {
            evictLocked(
                maxBytes: maxBytes, protectedURLs: protectedURLs)
        }
    }

    /// Full scan + orphan cleanup + eviction, rebuilding the
    /// index from what remains. This is the previous
    /// `pruneSynthesisCache` body, unchanged in its decisions.
    func reconcile(
        directory: URL, maxBytes: Int64, protectedURLs: Set<URL>
    ) {
        lock.lock()
        defer { lock.unlock() }
        reconcileLocked(
            directory: directory, maxBytes: maxBytes,
            protectedURLs: protectedURLs)
    }

    private func reconcileLocked(
        directory: URL, maxBytes: Int64, protectedURLs: Set<URL>
    ) {
        storesSinceReconcile = 0
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else {
            entries = nil
            totalBytes = 0
            return
        }
        var scanned: [(url: URL, size: Int64, date: Date)] = items
            .filter { $0.pathExtension.lowercased() == "wav" }
            .map { url in
                let vals = try? url.resourceValues(
                    forKeys: [.fileSizeKey, .contentModificationDateKey])
                let timingsSize = TTSEngine.fileSize(
                    at: TTSEngine.timingsCacheURL(for: url))
                return (url: url,
                        size: Int64(vals?.fileSize ?? 0) + timingsSize,
                        date: vals?.contentModificationDate ?? .distantPast)
            }
        // Orphan timings sidecars (WAV evicted/cleared by another
        // path) are dead weight and must not outlive their audio;
        // a later same-key render would otherwise inherit timings
        // that do not describe it.
        let wavPaths = Set(scanned.map { $0.url.standardizedFileURL.path })
        for item in items where item.lastPathComponent.hasSuffix(".timings.json") {
            let wavPath = item.deletingPathExtension().deletingPathExtension()
                .appendingPathExtension("wav").standardizedFileURL.path
            if !wavPaths.contains(wavPath) {
                try? FileManager.default.removeItem(at: item)
            }
        }
        var total = scanned.reduce(0) { $0 + $1.size }
        if total > maxBytes {
            scanned.sort { $0.date < $1.date }
            let protectedPaths = Set(
                protectedURLs.map { $0.standardizedFileURL.path })
            let newestPath = scanned.last?.url.standardizedFileURL.path
            var remaining: [(url: URL, size: Int64, date: Date)] = []
            remaining.reserveCapacity(scanned.count)
            for entry in scanned {
                let path = entry.url.standardizedFileURL.path
                if total > maxBytes,
                   !protectedPaths.contains(path), path != newestPath {
                    try? FileManager.default.removeItem(at: entry.url)
                    try? FileManager.default.removeItem(
                        at: TTSEngine.timingsCacheURL(for: entry.url))
                    total -= entry.size
                } else {
                    remaining.append(entry)
                }
            }
            scanned = remaining
        }
        var rebuilt: [String: Entry] = [:]
        rebuilt.reserveCapacity(scanned.count)
        for entry in scanned {
            rebuilt[entry.url.standardizedFileURL.path] = Entry(
                size: entry.size, date: entry.date)
        }
        entries = rebuilt
        totalBytes = total
    }

    /// Evicts from the in-memory index only: no directory listing,
    /// no per-entry stat. Same rules as the scan: oldest first,
    /// protected and newest never evicted, stop at the cap.
    private func evictLocked(maxBytes: Int64, protectedURLs: Set<URL>) {
        guard var current = entries, totalBytes > maxBytes else { return }
        let sorted = current.sorted { lhs, rhs in
            if lhs.value.date != rhs.value.date {
                return lhs.value.date < rhs.value.date
            }
            return lhs.key < rhs.key
        }
        let protectedPaths = Set(
            protectedURLs.map { $0.standardizedFileURL.path })
        let newestPath = sorted.last?.key
        for (path, entry) in sorted {
            guard totalBytes > maxBytes else { break }
            guard !protectedPaths.contains(path), path != newestPath else {
                continue
            }
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(
                at: TTSEngine.timingsCacheURL(for: url))
            current.removeValue(forKey: path)
            totalBytes -= entry.size
        }
        entries = current
    }

    private static func entry(for cacheURL: URL) -> Entry? {
        let attrs = try? FileManager.default.attributesOfItem(
            atPath: cacheURL.path)
        guard let size = (attrs?[.size] as? NSNumber)?.int64Value else {
            return nil
        }
        let timingsSize = TTSEngine.fileSize(
            at: TTSEngine.timingsCacheURL(for: cacheURL))
        let date = (attrs?[.modificationDate] as? Date) ?? .distantPast
        return Entry(size: size + timingsSize, date: date)
    }
}

/// Adapter around FluidAudio's Pocket TTS manager.
///
/// This is the ONLY file that talks to FluidAudio, so if the upstream API
/// changes, this is the single place to fix.
///
/// API verified against FluidAudio v0.18.8:
///   - `PocketTtsManager(language: .english, precision:)` — an actor; language is immutable.
///   - `PocketTtsResourceDownloader.ensureModels(language:precision:progressHandler:)` —
///     downloads the CoreML pack with `DownloadProgress` (`fractionCompleted` + `phase`).
///   - `try await manager.initialize()` — loads CoreML models from cache (or downloads if missing).
///   - `try await manager.synthesize(text:voice:)` -> WAV `Data` at 24 kHz (de-essed).
///   - `try await manager.synthesize(text:voiceData:)` for cloned voices.
///   - `try await manager.synthesizeStreaming(text:voice:/voiceData:)` ->
///     `AsyncThrowingStream<PocketTtsSynthesizer.AudioFrame, Error>` with
///     `chunkIndex`/`chunkCount` and continuous Mimi decoder state.
///   - `try await manager.cloneVoice(from: URL)` -> `PocketTtsVoiceData`
///     (1–10 s used; `mimi_encoderv2` truncates longer audio to 240,000 samples).
///   - `nonisolated saveClonedVoice(_:to:)` / `nonisolated loadClonedVoice(from:)`
///     persist voice data synchronously.
@Observable
@MainActor
final class TTSEngine {
    enum ModelPrecision: String, CaseIterable, Identifiable {
        case compact = "int8"
        case full = "fp16"

        var id: String { rawValue }; var approximateMB: Int { self == .compact ? 550 : 767 }

        var title: String {
            switch self {
            case .compact: return "Compact (int8 · ~550 MB)"
            case .full: return "Full (fp16 · ~767 MB)"
            }
        }

        var shortTitle: String {
            switch self {
            case .compact: return "Compact (~550 MB)"
            case .full: return "Full (~767 MB)"
            }
        }

        fileprivate var fluidPrecision: PocketTtsPrecision {
            switch self {
            case .compact: return .int8
            case .full: return .fp16
            }
        }
    }

    enum Expressiveness: String, CaseIterable, Identifiable {
        case steady
        case natural
        case expressive
        case lively

        var id: String { rawValue }
        var title: String {
            switch self {
            case .steady: return "Steady"
            case .natural: return "Natural"
            case .expressive: return "Expressive"
            case .lively: return "Lively"
            }
        }
        var temperature: Float {
            switch self {
            case .steady: return 0.2
            case .natural: return 0.3
            case .expressive: return 0.5
            case .lively: return 0.65
            }
        }
    }

    struct GenerationProgress: Equatable, Sendable {
        var fraction: Double
        var chunkDone: Int
        var chunkTotal: Int
        var generatedAudioSeconds: Double
        var estimatedTotalAudioSeconds: Double
        var elapsedSeconds: Double
        var etaSeconds: Double?
        var speedRTFx: Double?
    }

    enum ModelState: Equatable {
        case notPrepared
        case preparing
        case loading
        case ready
        case failed(String)
    }

    @ObservationIgnored var pronunciationTransform: ((String) -> String)?
    @ObservationIgnored var voicePronunciationTransform: ((String, VoiceProfile?) -> String)?
    private(set) var modelState: ModelState = .notPrepared
    /// Model download progress (0...1) while preparing; nil when unknown or not downloading.
    private(set) var downloadProgress: Double?
    private(set) var downloadPhaseText: String = "Preparing download…"
    private(set) var precision: ModelPrecision
    private(set) var language: SpeechLanguage
    private(set) var downloadedLanguages: Set<SpeechLanguage> = []
    var expressiveness: Expressiveness {
        didSet {
            UserDefaults.standard.set(expressiveness.rawValue, forKey: Self.expressivenessDefaultsKey)
            // Saved-audio fingerprint tag includes expressiveness;
            // invalidate memoised library validation results.
            GenerationSettingsEpoch.bump()
        }
    }
    private(set) var useCompatibilityComputeUnits: Bool
    private(set) var isBackgroundCPUMode = false
    /// Owners of background CPU mode (BGProcessingTask queue drain,
    /// LiveReader background refill). The mode is shared: one owner
    /// finishing must not swap the GPU manager back under the other
    /// owner's in-flight background generation.
    @ObservationIgnored private var backgroundCPUModeOwners = BackgroundCPUModeOwners()
    /// FIFO chain serialising every CPU-mode acquire/release.
    /// Main-actor isolation does not prevent re-entrancy at the
    /// swap's suspension points: without this chain, a release
    /// landing during another owner's acquire saw CPU mode still
    /// off and returned, stranding CPU mode with zero owners; an
    /// acquire landing during a release saw CPU mode still on and
    /// returned true, then the release swapped the GPU manager
    /// back under background generation; and a second acquire
    /// during the first swap returned false for a mode that was
    /// about to turn on. Each operation now runs to completion
    /// (hold bookkeeping + manager swap) before the next starts,
    /// so owners and `isBackgroundCPUMode` can never disagree.
    @ObservationIgnored private var backgroundCPUModeTail: Task<Void, Never>?
    /// Number of queued/running CPU-mode operations (tests).
    @ObservationIgnored private(set) var backgroundCPUModeOperationsInFlight = 0
    /// Injectable for tests: the inactive-refill gate must not
    /// depend on the test host's live application state.
    @ObservationIgnored var applicationStateForBackgroundCPUMode: () -> UIApplication.State = {
        UIApplication.shared.applicationState
    }

    @ObservationIgnored private var manager: PocketTtsManager?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var prepareID = 0
    /// True while a model switch has drained inference and is swapping
    /// managers; new gate work waits instead of starting inference on
    /// the old manager while a second manager is created.
    @ObservationIgnored private var isSwitchingModel = false
    /// >0 only while a switch/delete path itself is preparing the
    /// replacement manager; external prepare() calls wait out the
    /// switch instead of creating a second manager/download (or
    /// resurrecting a pack being deleted) beside it.
    @ObservationIgnored private var switchPrepareDepth = 0
    @ObservationIgnored private var idleUnloadTask: Task<Void, Never>?
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?
    @ObservationIgnored private var switchGeneration = 0
    @ObservationIgnored private var activeOperations = 0
    /// FIFO gate serialising every PocketTtsManager inference.
    /// Concurrent synthesize calls on shared CoreML models abort in
    /// E5RT (unordered_map::at); actor isolation does not prevent
    /// re-entrancy at suspension points, so queue explicitly.
    @ObservationIgnored private var inferenceTail: Task<Void, Never>?
    @ObservationIgnored private var pendingStreamCleanups: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private(set) var activeForegroundWaiters: Int = 0
    @ObservationIgnored private var activeBackgroundCancels: [UUID: () -> Void] = [:]
    /// Set when a previous inference timed out or could not be confirmed terminated.
    /// While poisoned, `prepare()` refuses to create a second manager (E5RT abort).
    @ObservationIgnored private var inferencePoisoned = false
    @ObservationIgnored var onForegroundIdle: (() -> Void)?
    /// Fired before a user-initiated language/precision/compat
    /// switch cancels background jobs, so the host can defer the
    /// offline queue instead of its restart immediately switching
    /// the engine back to the job's language (F7).
    @ObservationIgnored var onUserInitiatedSettingsSwitch: (() -> Void)?
    @ObservationIgnored private(set) var activeTempURLs: Set<URL> = []
    /// Unload the resident model after this long without synthesis.
    private static let idleUnloadSeconds: UInt64 = 180
    private static let maxCacheBytes: Int64 = 500_000_000

    private static let precisionDefaultsKey = "modelPrecision"
    private static let expressivenessDefaultsKey = "voiceExpressiveness"
    private static let compatDefaultsKey = "useCompatibilityComputeUnits"

    var isReady: Bool { modelState == .ready }
    var isCachedOnDisk: Bool { Self.isModelCached(for: precision, language: language) }

    init() {
        // Honour the saved precision. Forcing fp16 here (and deleting the
        // int8 pack on prepare) made Compact unreachable and removed the
        // only lighter fallback when fp16/ANE prediction fails on-device.
        let savedPrecision = UserDefaults.standard.string(forKey: Self.precisionDefaultsKey)
        precision = savedPrecision.flatMap(ModelPrecision.init(rawValue:)) ?? .full
        let savedLang = UserDefaults.standard.string(forKey: SpeechLanguage.defaultsKey)
        language = savedLang.flatMap(SpeechLanguage.init(rawValue:)) ?? .english
        let savedExp = UserDefaults.standard.string(forKey: Self.expressivenessDefaultsKey)
        expressiveness = savedExp.flatMap(Expressiveness.init(rawValue:)) ?? .natural
        useCompatibilityComputeUnits = UserDefaults.standard.bool(forKey: Self.compatDefaultsKey)
        refreshDownloadedLanguages()
        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.unloadIfIdle() }
        }
        #endif
    }

    deinit {
        idleUnloadTask?.cancel()
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
    }

    func registerActiveTempURL(_ url: URL) {
        activeTempURLs.insert(url.standardizedFileURL)
    }

    func unregisterActiveTempURL(_ url: URL) {
        activeTempURLs.remove(url.standardizedFileURL)
    }

    func cancelPrepare() {
        switchGeneration += 1
        // Never nil the task before termination is confirmed: a later
        // prepare() must join the cancelling prepare instead of creating
        // a second manager/download alongside it (dual-CoreML hazard).
        prepareTask?.cancel()
        downloadProgress = nil
        downloadPhaseText = ""
        if modelState != .ready {
            modelState = .notPrepared
        }
    }

    /// Waits for the inference tail with a bound, so a settings switch
    /// during a long foreground generation fails cleanly (old settings
    /// kept) instead of hanging the settings flow until it completes.
    private func awaitInferenceTail(timeoutSeconds: Double = 10) async -> Bool {
        guard let tail = inferenceTail else { return true }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                await tail.value
                return true
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0.1, timeoutSeconds) * 1_000_000_000))
                return false
            }
            let result = await group.next() ?? false
            group.cancelAll()
            return result
        }
    }

    /// Toggles ANE-free compute units (CPU/GPU for FlowLM/decoder, CPU for Mimi).
    func setCompatibilityComputeUnits(_ enabled: Bool, userInitiated: Bool = false) async {
        guard enabled != useCompatibilityComputeUnits else { return }
        if userInitiated { onUserInitiatedSettingsSwitch?() }
        switchGeneration += 1
        let generation = switchGeneration
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        cancelAllBackgroundJobs()
        guard await awaitInferenceTail() else {
            // Foreground generation still running: keep old settings.
            return
        }
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return }
        guard drained else {
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return
        }
        // Commit persisted state only after a successful drain.
        useCompatibilityComputeUnits = enabled
        UserDefaults.standard.set(enabled, forKey: Self.compatDefaultsKey)
        GenerationSettingsEpoch.bump()
        isSwitchingModel = true
        defer { isSwitchingModel = false }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        await prepareForSwitch()
    }

    /// Switches model precision (Compact int8 / Full fp16), persisting the
    /// choice. Both packs may stay on disk; switching back needs no download.
    func setPrecision(_ newPrecision: ModelPrecision, userInitiated: Bool = false) async {
        guard newPrecision != precision else {
            if modelState != .ready { await prepare() }
            return
        }
        if userInitiated { onUserInitiatedSettingsSwitch?() }
        switchGeneration += 1
        let generation = switchGeneration
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        cancelAllBackgroundJobs()
        guard await awaitInferenceTail() else { return }
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return }
        guard drained else {
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return
        }
        precision = newPrecision
        UserDefaults.standard.set(newPrecision.rawValue, forKey: Self.precisionDefaultsKey)
        GenerationSettingsEpoch.bump()
        isSwitchingModel = true
        defer { isSwitchingModel = false }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        refreshDownloadedLanguages()
        await prepareForSwitch()
    }

    /// Drops the resident manager after a model-level prediction failure and
    /// loads a fresh one. A manager that has thrown an E5RT/ANE program error
    /// must never be reused: it stays `.ready` and fails every later job
    /// identically. Returns false if a previous inference is still stuck
    /// inside CoreML, in which case no new inference may start.
    @discardableResult
    func recreateManagerAfterModelFailure() async -> Bool {
        switchGeneration += 1
        let generation = switchGeneration
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        guard await awaitInferenceTail() else { return false }
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return false }
        guard drained else {
            manager = nil
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return false
        }
        isSwitchingModel = true
        defer { isSwitchingModel = false }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        await prepareForSwitch()
        return modelState == .ready
    }

    /// Temporarily forces CPU-only compute units for `BGProcessingTask` runs
    /// without persisting the setting, avoiding background Metal GPU denials.
    /// Legacy unnamed hold; production callers use the named-owner
    /// API below so one owner can never release another's hold.
    func setBackgroundCPUMode(_ enabled: Bool) async {
        if enabled {
            await acquireBackgroundCPUMode(owner: "legacy")
        } else {
            await releaseBackgroundCPUMode(owner: "legacy")
        }
    }

    func backgroundCPUModeIsHeld(by owner: String) -> Bool {
        backgroundCPUModeOwners.holds(owner: owner)
    }

    /// Acquires this owner's hold on the CPU-only manager, swapping
    /// managers only for the first hold overall. Returns whether
    /// CPU mode is actually on afterwards (a swap that cannot drain
    /// the inference tail rolls this owner's hold back and returns
    /// false — the caller must not submit inference in background).
    @discardableResult
    func acquireBackgroundCPUMode(owner: String) async -> Bool {
        await enqueueBackgroundCPUModeOperation {
            await self.performAcquireBackgroundCPUMode(owner: owner)
        }
    }

    func releaseBackgroundCPUMode(owner: String) async {
        _ = await enqueueBackgroundCPUModeOperation {
            await self.performReleaseBackgroundCPUMode(owner: owner)
            return true
        }
    }

    /// Runs `operation` after every previously queued CPU-mode
    /// operation completes. The chain itself is never cancelled by
    /// a caller's cancellation: abandoning a queued release would
    /// pin CPU mode, and abandoning a queued acquire after its
    /// hold was recorded would strand it ownerless.
    private func enqueueBackgroundCPUModeOperation(
        _ operation: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        backgroundCPUModeOperationsInFlight += 1
        defer { backgroundCPUModeOperationsInFlight -= 1 }
        let previous = backgroundCPUModeTail
        let task = Task { @MainActor in
            await previous?.value
            return await operation()
        }
        backgroundCPUModeTail = Task { _ = await task.value }
        return await task.value
    }

    @discardableResult
    private func performAcquireBackgroundCPUMode(owner: String) async -> Bool {
        #if canImport(UIKit)
        // Inactive is not background: the live-reader refill must
        // not swap to the CPU-only manager during a transient
        // interruption. Generation stays paused (ensureInference
        // Allowed) and saved audio keeps playing; the refill may
        // start once the app is actually backgrounded. The offline
        // queue's BGProcessingTask hold is unaffected.
        if owner.contains("refill"),
           !BackgroundSynthesisPolicy.canStartBackgroundRefill(
               appState: applicationStateForBackgroundCPUMode()),
           applicationStateForBackgroundCPUMode() == .inactive {
            return false
        }
        #endif
        let isFirstHold = backgroundCPUModeOwners.acquire(owner: owner)
        guard isFirstHold, !isBackgroundCPUMode else {
            return isBackgroundCPUMode
        }
        let swapped = await swapBackgroundCPUMode(to: true)
        if !swapped {
            backgroundCPUModeOwners.release(owner: owner)
        }
        return isBackgroundCPUMode
    }

    /// Releases only this owner's hold; swaps back to the fast
    /// manager only when the last hold overall is dropped. A
    /// release without a matching acquire is a no-op.
    private func performReleaseBackgroundCPUMode(owner: String) async {
        guard backgroundCPUModeOwners.holds(owner: owner) else { return }
        let wasLastHold = backgroundCPUModeOwners.release(owner: owner)
        guard wasLastHold, isBackgroundCPUMode else { return }
        let swapped = await swapBackgroundCPUMode(to: false)
        if !swapped {
            // Keep the hold so a later foreground resume can retry
            // the swap instead of stranding CPU mode ownerless.
            backgroundCPUModeOwners.acquire(owner: owner)
        }
    }

    private func swapBackgroundCPUMode(to enabled: Bool) async -> Bool {
        switchGeneration += 1
        let generation = switchGeneration
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        cancelAllBackgroundJobs()
        guard await awaitInferenceTail() else { return false }
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return false }
        guard drained else {
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return false
        }
        isBackgroundCPUMode = enabled
        isSwitchingModel = true
        defer { isSwitchingModel = false }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        return true
    }

    private func cancelAllBackgroundJobs() {
        let cancels = Array(activeBackgroundCancels.values)
        activeBackgroundCancels.removeAll()
        for cancel in cancels {
            cancel()
        }
    }

    private static func cacheRootKey(for precision: ModelPrecision, language: SpeechLanguage) -> String {
        ModelPackLogic.cacheRootKey(
            precisionRawValue: precision.rawValue, language: language)
    }

    private static func isModelCached(for precision: ModelPrecision, language: SpeechLanguage) -> Bool {
        guard let rootPath = UserDefaults.standard.string(forKey: cacheRootKey(for: precision, language: language)) else {
            return false
        }
        let marker = ModelPackLogic.markerFilename(precisionRawValue: precision.rawValue)
        return FileManager.default.fileExists(atPath: URL(fileURLWithPath: rootPath).appendingPathComponent(marker).path)
    }

    func isLanguageCached(_ lang: SpeechLanguage) -> Bool {
        Self.isModelCached(for: precision, language: lang)
    }

    /// A single marker file is not a usable pack: a partial/corrupt
    /// download counted as cached, skipped storage preflight, and failed
    /// initialize forever with no repair path. Completeness requires the
    /// marker plus a plausible pack size/file count; incomplete packs go
    /// through ensureModels again (repair/redownload) in prepare().
    private static func isModelPackComplete(for precision: ModelPrecision, language: SpeechLanguage) -> Bool {
        let perfToken = PerfSignpost.begin(.packScan)
        defer { PerfSignpost.end(perfToken) }
        guard isModelCached(for: precision, language: language),
              let rootPath = UserDefaults.standard.string(forKey: cacheRootKey(for: precision, language: language))
        else { return false }
        let root = URL(fileURLWithPath: rootPath)
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]
        ) else { return false }
        var fileCount = 0
        var totalBytes: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                fileCount += 1
                totalBytes += Int64(values?.fileSize ?? 0)
            }
        }
        return ModelPackLogic.isPackComplete(
            markerExists: true, fileCount: fileCount, totalBytes: totalBytes)
    }

    var isModelPackCompleteOnDisk: Bool {
        Self.isModelPackComplete(for: precision, language: language)
    }

    private func refreshDownloadedLanguages() {
        var found: Set<SpeechLanguage> = []
        for lang in SpeechLanguage.allCases where Self.isModelCached(for: precision, language: lang) {
            found.insert(lang)
        }
        downloadedLanguages = found
    }

    /// Switches the active speech language pack and optionally loads/downloads it immediately.
    func setLanguage(_ newLanguage: SpeechLanguage, autoPrepare: Bool = true, userInitiated: Bool = false) async {
        guard newLanguage != language else {
            if autoPrepare && modelState != .ready { await prepare() }
            return
        }
        if userInitiated { onUserInitiatedSettingsSwitch?() }
        switchGeneration += 1
        let generation = switchGeneration
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        cancelAllBackgroundJobs()
        guard await awaitInferenceTail() else { return }
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return }
        guard drained else {
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return
        }
        language = newLanguage
        UserDefaults.standard.set(newLanguage.rawValue, forKey: SpeechLanguage.defaultsKey)
        GenerationSettingsEpoch.bump()
        isSwitchingModel = true
        defer { isSwitchingModel = false }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        refreshDownloadedLanguages()
        if autoPrepare {
            await prepareForSwitch()
        }
    }

    /// Opt-in download for an extra language pack (also makes it active).
    func downloadLanguage(_ target: SpeechLanguage, userInitiated: Bool = false) async {
        await setLanguage(target, autoPrepare: true, userInitiated: userInitiated)
    }

    /// Removes a downloaded language pack from disk to reclaim storage,
    /// or to repair a corrupt pack (next prepare() redownloads it).
    /// English may be deleted too; the resident manager is drained first.
    func deleteLanguage(_ target: SpeechLanguage) async {
        let perfToken = PerfSignpost.begin(.packDelete)
        defer { PerfSignpost.end(perfToken) }
        let key = Self.cacheRootKey(for: precision, language: target)
        let storedPath = UserDefaults.standard.string(forKey: key)
        if language == target, target != .english {
            await setLanguage(.english, autoPrepare: false)
            // Abort if the switch/drain did not actually move off the
            // pack being deleted.
            guard language != target else { return }
        }
        if language == target {
            // Deleting the active (English) pack: drain inference and
            // drop the resident manager before touching its files.
            // Hold the model-switch gate through file deletion so a
            // concurrent generation cannot re-prepare (and
            // re-download/resurrect) the pack mid-delete.
            switchGeneration += 1
            if let prepareTask {
                prepareTask.cancel()
                await prepareTask.value
            }
            cancelAllBackgroundJobs()
            guard await awaitInferenceTail(),
                  await awaitPendingStreamCleanup(maxWaitSeconds: 4.0) else {
                return
            }
            manager = nil
            modelState = .notPrepared
            isSwitchingModel = true
            defer { isSwitchingModel = false }
            removePackFiles(storedPath: storedPath, defaultsKey: key)
            refreshDownloadedLanguages()
            return
        }
        // Non-active pack: a queue drain may be switching to /
        // generating in this language right now. Cancel background
        // jobs and drain inference before deleting its files, like
        // the active-pack path, instead of racing the drain (F22).
        // Hold the switch gate through deletion too: without it a
        // concurrent prepare()/generation could start after the
        // drain and re-download/resurrect the pack mid-delete.
        // The drain then pauses on the missing pack with attempts
        // untouched, or skips to a cached-language job (F6).
        switchGeneration += 1
        isSwitchingModel = true
        defer { isSwitchingModel = false }
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        cancelAllBackgroundJobs()
        guard await awaitInferenceTail(),
              await awaitPendingStreamCleanup(maxWaitSeconds: 4.0) else {
            return
        }
        removePackFiles(storedPath: storedPath, defaultsKey: key)
        refreshDownloadedLanguages()
    }

    /// Deletes pack files and only then forgets the cache root:
    /// removing the defaults key after a failed file deletion
    /// orphaned ~550-767 MB on disk while Settings reported the
    /// pack deleted. An unsafe/missing path still forgets the key
    /// (nothing of ours to delete there).
    private func removePackFiles(storedPath: String?, defaultsKey key: String) {
        guard let storedPath, Self.isSafeModelPackPath(storedPath) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        let url = URL(fileURLWithPath: storedPath)
        do {
            try FileManager.default.removeItem(at: url)
            UserDefaults.standard.removeObject(forKey: key)
        } catch {
            if !FileManager.default.fileExists(atPath: url.path) {
                UserDefaults.standard.removeObject(forKey: key)
            } else {
                Self.logError("Could not delete model pack at \(storedPath): \(error.localizedDescription)")
            }
        }
    }

    /// Canonical containment for pack deletion: the standardized,
    /// symlink-resolved path must sit at least two levels below
    /// Application Support or Caches and contain a model-tree component.
    /// A stored path that merely *contains* "pocket-tts" (or uses `..`
    /// to escape) must never delete outside the model tree.
    nonisolated static func isSafeModelPackPath(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let components = url.pathComponents
        let modelComponents: Set<String> = ["pocket-tts", "FluidAudio", "Models"]
        guard components.contains(where: { modelComponents.contains($0) }) else {
            return false
        }
        for searchPath in [FileManager.SearchPathDirectory.applicationSupportDirectory, .cachesDirectory] {
            guard let root = FileManager.default.urls(for: searchPath, in: .userDomainMask).first else {
                continue
            }
            let rootComponents = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            if components.count >= rootComponents.count + 2,
               Array(components.prefix(rootComponents.count)) == rootComponents {
                return true
            }
        }
        return false
    }

    /// Switch/delete paths prepare their replacement manager
    /// through here so prepare()'s switch-wait does not deadlock
    /// against the switch that owns it.
    private func prepareForSwitch() async {
        switchPrepareDepth += 1
        defer { switchPrepareDepth -= 1 }
        await prepare()
    }

    /// Downloads (first launch) and loads the active Pocket TTS language model.
    /// Safe to call repeatedly; concurrent calls await the same in-flight task.
    func prepare() async {
        let perfToken = PerfSignpost.begin(.packPrepare)
        defer { PerfSignpost.end(perfToken) }
        // Wait out a model switch/delete that has drained
        // inference and is swapping managers or deleting a pack,
        // instead of creating a second manager/download beside it.
        var switchWaitSeconds = 0.0
        while isSwitchingModel, switchPrepareDepth == 0, prepareTask == nil {
            if switchWaitSeconds >= 30 { return }
            try? await Task.sleep(nanoseconds: 100_000_000)
            if Task.isCancelled { return }
            switchWaitSeconds += 0.1
        }
        // Loading a GPU-eligible manager in the background can submit
        // GPU work during initialize; only the CPU-only background
        // manager may prepare there. Foreground resume re-prepares.
        if (try? ensureInferenceAllowed()) == nil {
            if modelState != .ready { modelState = .notPrepared }
            return
        }
        // Join any in-flight (even cancelling) prepare first, then
        // re-check: returning after awaiting a cancelled prepare left
        // the model unprepared, while starting a second prepare beside
        // it created dual managers.
        for _ in 0..<3 {
            if modelState == .ready { return }
            if let prepareTask {
                await prepareTask.value
                continue
            }
            break
        }
        if modelState == .ready { return }
        if inferencePoisoned || !pendingStreamCleanups.isEmpty {
            let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
            guard drained else {
                modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
                return
            }
        }
        if let prepareTask {
            await prepareTask.value
            if modelState != .ready, self.prepareTask == nil {
                await prepare()
            }
            return
        }
        let generation = switchGeneration
        let selectedPrecision = precision
        let selectedLanguage = language
        let fluidLanguage = selectedLanguage.fluidLanguage
        let useCompat = useCompatibilityComputeUnits
        let bgCPUMode = isBackgroundCPUMode
        modelState = .preparing
        downloadProgress = nil
        downloadPhaseText = "Checking model files…"

        prepareID += 1
        let myPrepareID = prepareID
        let task = Task { @MainActor in
            defer {
                if self.prepareID == myPrepareID {
                    self.prepareTask = nil
                }
            }
            let throttle = DownloadProgressThrottle()
            do {
                let packComplete = Self.isModelPackComplete(
                    for: selectedPrecision, language: selectedLanguage)
                if bgCPUMode, !packComplete {
                    // Background self-heal must never download a ~550 MB
                    // pack inside BGProcessingTask; only already-cached
                    // packs may load in the background.
                    throw EngineError.modelUnavailable(
                        "The \(selectedPrecision.shortTitle) model pack is not downloaded yet. Open Pocket Reader on Wi-Fi to finish setup; background generation will resume afterwards."
                    )
                }
                if !packComplete, let freeBytes = Self.freeStorageBytes() {
                    if !ModelPackLogic.hasSufficientStorage(
                        freeBytes: freeBytes,
                        approximateMB: selectedPrecision.approximateMB) {
                        throw EngineError.insufficientStorage("Not enough free storage to download the \(selectedLanguage.displayName) pack (needs \(selectedPrecision.title) plus headroom; \(freeBytes / 1_000_000) MB free). Free up space and try again.")
                    }
                }
                let computeUnits: PocketTtsComputeUnits
                switch ModelPackLogic.computeChoice(
                    backgroundCPUMode: bgCPUMode,
                    compatibilityMode: useCompat) {
                case .cpuOnly: computeUnits = .uniform(.cpuOnly)
                case .avoidNeuralEngine: computeUnits = .avoidNeuralEngine
                case .standard: computeUnits = .default
                }
                // `placement` only selects the model variant (.gpu pairs with
                // .avoidNeuralEngine / CPU-only per FluidAudio docs); actual
                // compute placement is governed by `computeUnits` above, so
                // background CPU mode really is CPU-only despite `.gpu` here.
                let manager = PocketTtsManager(
                    language: fluidLanguage,
                    precision: selectedPrecision.fluidPrecision,
                    placement: .gpu,
                    computeUnits: computeUnits
                )
                // Download first so progress can be shown; initialize() then loads from cache.
                // Retry transient network failures with backoff (2s, 4s).
                // Background CPU mode with a complete pack skips
                // ensureModels entirely: it is a network-capable
                // repair/download path and must never run inside a
                // BGProcessingTask window.
                var languageRoot: URL?
                if bgCPUMode, packComplete,
                   let rootPath = UserDefaults.standard.string(
                       forKey: Self.cacheRootKey(for: selectedPrecision, language: selectedLanguage)) {
                    languageRoot = URL(fileURLWithPath: rootPath)
                }
                for attempt in 0..<(languageRoot == nil ? 3 : 0) {
                    try Task.checkCancellation()
                    guard generation == self.switchGeneration else { throw CancellationError() }
                    do {
                        languageRoot = try await PocketTtsResourceDownloader.ensureModels(
                            language: fluidLanguage,
                            precision: selectedPrecision.fluidPrecision
                        ) { [weak self] progress in
                            guard let update = throttle.nextUpdate(from: progress) else { return }
                            Task { @MainActor in
                                guard let self, generation == self.switchGeneration, self.modelState == .preparing else { return }
                                self.downloadProgress = update.fraction
                                self.downloadPhaseText = update.label
                            }
                        }
                        break
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        // NSURLError codes are negative; HTTP status is
                        // not in that field. 404/auth/bad-response must
                        // not retry 3x.
                        if attempt == 2 || Self.isNonRetryableDownloadError(error) {
                            throw error
                        }
                        try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 2_000_000_000)
                    }
                }
                // A cancel/switch/delete during the download must not
                // resurrect the pack's cache-root key (deleteLanguage
                // removes it; writing it back here made a deleted pack
                // look downloaded again).
                try Task.checkCancellation()
                guard generation == self.switchGeneration else { throw CancellationError() }
                if let languageRoot {
                    // Keep both precision packs: deleting the unused one
                    // (~217 MB) forced a re-download on every switch and
                    // destroyed the int8 fallback exactly when it was needed.
                    UserDefaults.standard.set(languageRoot.path, forKey: Self.cacheRootKey(for: selectedPrecision, language: selectedLanguage))
                    self.refreshDownloadedLanguages()
                }
                try Task.checkCancellation()
                guard generation == self.switchGeneration else { throw CancellationError() }
                self.downloadProgress = nil
                self.downloadPhaseText = "Getting voice ready…"
                self.modelState = .loading
                // The app may have backgrounded during the download:
                // never initialize a GPU-eligible manager there.
                try self.ensureInferenceAllowed()
                // Watchdog + poison tracking: a hung initialize must not
                // wedge every later prepare/switch forever.
                try await self.runInferenceWithTimeout(
                    seconds: 180,
                    timeoutMessage: "The speech model stopped responding while loading. Restart Pocket Reader, or enable Compatibility mode in Settings."
                ) {
                    try await manager.initialize()
                }
                try Task.checkCancellation()
                guard generation == self.switchGeneration else { throw CancellationError() }
                self.manager = manager
                self.downloadPhaseText = ""
                self.modelState = .ready
                self.scheduleIdleUnload()
                // No warm-up inference: a background synthesize racing
                // the first user generation aborts in CoreML/E5RT.
            } catch is CancellationError {
                guard generation == self.switchGeneration else { return }
                self.downloadProgress = nil
                self.downloadPhaseText = ""
                if self.modelState != .ready {
                    self.modelState = .notPrepared
                }
            } catch {
                guard generation == self.switchGeneration else { return }
                self.downloadProgress = nil
                self.downloadPhaseText = ""
                let friendly = Self.friendlyMessage(for: error)
                Self.logError(friendly)
                self.modelState = .failed(friendly)
            }
        }
        prepareTask = task
        await task.value
    }

    /// Frees the resident model; downloaded files stay cached for fast reload.
    func unloadIfIdle() {
        guard prepareTask == nil, activeOperations == 0, modelState == .ready else { return }
        manager = nil
        modelState = .notPrepared
        downloadPhaseText = ""
    }

    private func scheduleIdleUnload() {
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.idleUnloadSeconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.unloadIfIdle() }
        }
    }

    /// Durable synthesis cache: every generated WAV (offline chapter,
    /// live-lookahead sentence source, controlled/dialogue render, and
    /// short preview alike) is saved here under Documents/Library so it
    /// survives relaunch and replays instantly instead of regenerating.
    /// It previously lived in Caches, which iOS may purge under storage
    /// pressure — generated audio then silently vanished and the next
    /// play (or offline retry) paid full synthesis again. The directory
    /// is excluded from backup (regenerable, large); durability here
    /// means on-device persistence, not iCloud. Bounded by
    /// `maxCacheBytes` LRU eviction (see prune); audio the user
    /// explicitly downloads is promoted by callers to Library chapter
    /// files, which are never evicted by this cache.
    nonisolated static var synthesisCacheDirectory: URL {
        AppDirectories.library
            .appendingPathComponent("SynthesisCache", isDirectory: true)
    }

    /// Pre-fix cache location (purgeable). Entries are adopted into the
    /// durable directory on first hit so upgrading does not orphan
    /// already-generated audio.
    nonisolated static var legacySynthesisCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SynthesisCache", isDirectory: true)
    }

    nonisolated static func synthesisCacheBytes() -> Int64 {
        [synthesisCacheDirectory, legacySynthesisCacheDirectory].reduce(0) { sum, dir in
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.fileSizeKey]
            ) else { return sum }
            return sum + items.reduce(0) { inner, item in
                inner + Int64((try? item.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
    }

    nonisolated static func clearSynthesisCache(excluding protectedURLs: Set<URL> = []) {
        clearSynthesisCache(
            in: [synthesisCacheDirectory, legacySynthesisCacheDirectory],
            excluding: protectedURLs)
    }

    /// Clears cache directories except protected files and their
    /// timings sidecars (deleting the sidecar of a kept WAV silently
    /// dropped its paragraph timings). Protected files are the ones
    /// currently playing / being generated / referenced by a view;
    /// everything else goes, so Clear Cache still reclaims space
    /// while audio is playing instead of skipping the whole cache.
    nonisolated static func clearSynthesisCache(
        in directories: [URL],
        excluding protectedURLs: Set<URL> = []
    ) {
        var protectedPaths = Set(protectedURLs.map { $0.standardizedFileURL.path })
        for url in protectedURLs where url.pathExtension.lowercased() == "wav" {
            protectedPaths.insert(timingsCacheURL(for: url).standardizedFileURL.path)
        }
        for dir in directories {
            if protectedPaths.isEmpty {
                try? FileManager.default.removeItem(at: dir)
                continue
            }
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil
            ) else { continue }
            for item in items where !protectedPaths.contains(item.standardizedFileURL.path) {
                try? FileManager.default.removeItem(at: item)
            }
        }
        // The in-memory index and ensured-directory memo must not
        // describe directories that were just emptied/removed.
        if directories.contains(where: {
            $0.standardizedFileURL.path
                == synthesisCacheDirectory.standardizedFileURL.path
        }) {
            SynthesisCacheIndex.shared.invalidate()
        }
        for dir in directories {
            EnsuredDirectories.shared.invalidate(dir)
        }
    }

    /// Explicit invalidation for app-owned writes to a fingerprinted
    /// file (voice sample/data, pronunciations, tunings). Signature
    /// validation already detects every write, including
    /// same-size/same-mtime replacement; this is belt-and-braces for
    /// writers that know they just replaced the file.
    nonisolated static func invalidateFileFingerprintMemo(for url: URL) {
        FileFingerprintMemo.shared.invalidate(for: url)
    }

    /// LRU eviction to `maxCacheBytes`: least-recently-used first
    /// (cache hits touch modification date, so a chapter replayed
    /// daily is not evicted for being old), timings sidecars removed
    /// with their WAV, protected/active files never evicted, and the
    /// newest entry is kept even if it alone exceeds the cap (a single
    /// long chapter must not evict itself the moment it is saved).
    nonisolated static func pruneSynthesisCache(
        in directory: URL,
        maxBytes: Int64,
        excluding protectedURLs: Set<URL> = []
    ) {
        // The durable cache directory is index-tracked: a direct
        // prune call reconciles the index with a full scan (same
        // eviction decisions as below) so later stores can skip
        // scanning. Other directories (tests, previews) keep the
        // standalone scan.
        if directory.standardizedFileURL.path
            == synthesisCacheDirectory.standardizedFileURL.path {
            SynthesisCacheIndex.shared.reconcile(
                directory: directory, maxBytes: maxBytes,
                protectedURLs: protectedURLs)
            return
        }
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = items
            .filter { $0.pathExtension.lowercased() == "wav" }
            .map { url in
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let timingsSize = fileSize(at: timingsCacheURL(for: url))
                return (url: url, size: Int64(vals?.fileSize ?? 0) + timingsSize,
                        date: vals?.contentModificationDate ?? .distantPast)
            }
        // Orphan timings sidecars (WAV evicted/cleared by another
        // path) are dead weight and must not outlive their audio;
        // a later same-key render would otherwise inherit timings
        // that do not describe it.
        let wavPaths = Set(entries.map { $0.url.standardizedFileURL.path })
        for item in items where item.lastPathComponent.hasSuffix(".timings.json") {
            let wavPath = item.deletingPathExtension().deletingPathExtension()
                .appendingPathExtension("wav").standardizedFileURL.path
            if !wavPaths.contains(wavPath) {
                try? FileManager.default.removeItem(at: item)
            }
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > maxBytes else { return }
        entries.sort { $0.date < $1.date }
        let protectedPaths = Set(protectedURLs.map { $0.standardizedFileURL.path })
        let newestPath = entries.last?.url.standardizedFileURL.path
        for entry in entries {
            guard total > maxBytes else { break }
            let path = entry.url.standardizedFileURL.path
            guard !protectedPaths.contains(path), path != newestPath else { continue }
            try? FileManager.default.removeItem(at: entry.url)
            try? FileManager.default.removeItem(at: timingsCacheURL(for: entry.url))
            total -= entry.size
        }
    }

    /// Records a stored cache file in the index and prunes to the
    /// cap if needed, without scanning the whole cache directory
    /// per sentence (see `SynthesisCacheIndex`).
    nonisolated private static func noteStoredInSynthesisCache(
        cacheURL: URL, excluding protectedURLs: Set<URL> = []
    ) {
        SynthesisCacheIndex.shared.noteStored(
            cacheURL: cacheURL,
            directory: synthesisCacheDirectory,
            maxBytes: maxCacheBytes,
            protectedURLs: protectedURLs.union([cacheURL]))
    }

    /// Returns true when a valid cached WAV exists at `cacheURL`,
    /// adopting a legacy Caches entry of the same name into the
    /// durable directory first. Corrupt entries are removed so the
    /// caller regenerates instead of replaying truncation. Hits touch
    /// the file so LRU eviction is by last use, not creation.
    nonisolated static func adoptAndValidateCachedWAV(at cacheURL: URL) -> Bool {
        let fm = FileManager.default
        if !fm.fileExists(atPath: cacheURL.path) {
            let legacy = legacySynthesisCacheDirectory
                .appendingPathComponent(cacheURL.lastPathComponent)
            if fm.fileExists(atPath: legacy.path), isValidCachedWAV(at: legacy) {
                EnsuredDirectories.shared.ensureBestEffort(
                    cacheURL.deletingLastPathComponent(),
                    excludeFromBackup: false)
                if (try? fm.moveItem(at: legacy, to: cacheURL)) == nil {
                    try? fm.copyItem(at: legacy, to: cacheURL)
                }
                let legacyTimings = timingsCacheURL(for: legacy)
                if fm.fileExists(atPath: legacyTimings.path) {
                    try? fm.moveItem(at: legacyTimings, to: timingsCacheURL(for: cacheURL))
                }
            }
        }
        guard fm.fileExists(atPath: cacheURL.path) else { return false }
        guard isValidCachedWAV(at: cacheURL) else {
            try? fm.removeItem(at: cacheURL)
            try? fm.removeItem(at: timingsCacheURL(for: cacheURL))
            if cacheURL.deletingLastPathComponent().standardizedFileURL.path
                == synthesisCacheDirectory.standardizedFileURL.path {
                SynthesisCacheIndex.shared.noteRemoved(cacheURL: cacheURL)
            }
            return false
        }
        let touchedAt = Date()
        try? fm.setAttributes(
            [.modificationDate: touchedAt], ofItemAtPath: cacheURL.path)
        if cacheURL.deletingLastPathComponent().standardizedFileURL.path
            == synthesisCacheDirectory.standardizedFileURL.path {
            SynthesisCacheIndex.shared.noteTouched(
                cacheURL: cacheURL, date: touchedAt)
        }
        return true
    }

    /// Atomically saves a generated WAV into the durable cache and
    /// prunes to the storage bound. Returns false on any failure so
    /// callers can keep their checkpoint/temp copy instead of
    /// discarding the only remaining audio (the old best-effort
    /// population silently swallowed failures and then deleted the
    /// checkpoint, so a later save failure lost the whole chapter).
    @discardableResult
    nonisolated static func storeInSynthesisCache(
        fileAt sourceURL: URL,
        cacheURL: URL,
        timings: [ParagraphTiming] = [],
        excluding protectedURLs: Set<URL> = []
    ) -> Bool {
        let fm = FileManager.default
        guard isValidCachedWAV(at: sourceURL) else { return false }
        if sourceURL.standardizedFileURL.path == cacheURL.standardizedFileURL.path {
            return true
        }
        let dir = cacheURL.deletingLastPathComponent()
        do {
            try EnsuredDirectories.shared.ensure(dir, excludeFromBackup: true)
            let stagingURL = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: stagingURL) }
            try fm.copyItem(at: sourceURL, to: stagingURL)
            guard isValidCachedWAV(at: stagingURL) else { return false }
            if fm.fileExists(atPath: cacheURL.path) {
                _ = try fm.replaceItemAt(cacheURL, withItemAt: stagingURL)
            } else {
                try fm.moveItem(at: stagingURL, to: cacheURL)
            }
            if !timings.isEmpty {
                saveTimings(timings, to: timingsCacheURL(for: cacheURL))
            } else {
                // A re-render under the same key with no timings
                // (single paragraph) must not keep a stale sidecar
                // describing a different render.
                try? fm.removeItem(at: timingsCacheURL(for: cacheURL))
            }
            noteStoredInSynthesisCache(
                cacheURL: cacheURL, excluding: protectedURLs)
            return fm.fileExists(atPath: cacheURL.path)
        } catch {
            return false
        }
    }

    /// Data variant for short synthesis / previews, which previously
    /// returned in-memory WAV data that was discarded after playback
    /// and regenerated on every tap.
    @discardableResult
    nonisolated static func storeInSynthesisCache(
        wavData: Data,
        cacheURL: URL,
        excluding protectedURLs: Set<URL> = []
    ) -> Bool {
        let fm = FileManager.default
        let dir = cacheURL.deletingLastPathComponent()
        do {
            try EnsuredDirectories.shared.ensure(dir, excludeFromBackup: true)
            let stagingURL = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
            defer { try? fm.removeItem(at: stagingURL) }
            try wavData.write(to: stagingURL, options: .atomic)
            guard isValidCachedWAV(at: stagingURL) else { return false }
            if fm.fileExists(atPath: cacheURL.path) {
                _ = try fm.replaceItemAt(cacheURL, withItemAt: stagingURL)
            } else {
                try fm.moveItem(at: stagingURL, to: cacheURL)
            }
            try? fm.removeItem(at: timingsCacheURL(for: cacheURL))
            noteStoredInSynthesisCache(
                cacheURL: cacheURL, excluding: protectedURLs)
            return fm.fileExists(atPath: cacheURL.path)
        } catch {
            return false
        }
    }

    /// Cache URL for assembled renders whose identity is more than
    /// (text, one voice) — controlled/dialogue output and mixed-voice
    /// chapters. Callers supply complete key material (see
    /// `voiceFingerprintKey`); the file lives in the same durable,
    /// bounded cache as every other generated WAV.
    nonisolated static func synthesisCacheURL(forKeyMaterial material: String) -> URL {
        let digest = SHA256.hash(data: Data(material.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let dir = synthesisCacheDirectory
        EnsuredDirectories.shared.ensureBestEffort(dir, excludeFromBackup: true)
        return dir.appendingPathComponent("\(hex).wav")
    }

    /// Model/runtime identity baked into cache + checkpoint fingerprints.
    static let modelVersionTag = "pocket-tts-fluid-0.18.8-v3"

    /// Complete voice identity for cache keys: preset id, or for
    /// cloned/designed voices the profile id, clone cache version,
    /// designed recipe, and bounded content hashes of the voice-data
    /// and reference files (same-size/same-mtime sample replacement
    /// must not serve stale cached audio). A designed recipe is
    /// included even if the profile also carries a preset id.
    nonisolated static func voiceFingerprintKey(for voice: VoiceProfile) -> String {
        // Permanent designed presets: identity is the bundled
        // recipe, stable across launches and devices.
        if !voice.isCloned, let recipe = voice.designedRecipe {
            return "\(voice.presetID ?? "designed-\(recipe.id)")|\(cloneCacheVersion)|\(recipe.cacheKey)"
        }
        if voice.isCloned || voice.designedRecipe != nil {
            let parts = [voice.voiceDataFilename, voice.referenceFilename].compactMap { name -> String? in
                guard let name, !name.isEmpty else { return nil }
                let fileURL = AppDirectories.voices.appendingPathComponent(name)
                // Memoised by stat signature (inode/size/mtime/ctime):
                // re-reading+hashing up to 2x8 MB per sentence on the
                // main actor was P0-1. The computed string is
                // byte-identical; any replacement, including
                // same-size/same-mtime, changes ctime/inode and
                // forces a re-hash.
                return FileFingerprintMemo.shared.stringValue(
                    for: fileURL, purpose: "voiceFingerprintPart:\(name)"
                ) {
                    let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    let size = vals?.fileSize ?? 0
                    if size > 0, size <= 8_000_000,
                       let data = try? Data(contentsOf: fileURL) {
                        let digest = SHA256.hash(data: data)
                        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
                        return "\(name):\(size):\(hex)"
                    }
                    let mtime = Int(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
                    return "\(name):\(size):\(mtime)"
                }
            }
            return "\(voice.id.uuidString)|\(cloneCacheVersion)|\(voice.designedRecipe?.cacheKey ?? "")|\(parts.joined(separator: ","))"
        }
        return voice.presetID ?? voice.id.uuidString
    }

    /// Tag for user edits that change spoken output without changing
    /// the input text or voice: pronunciation dictionary and voice
    /// tunings. Empty when neither file exists, preserving legacy
    /// cache keys for users who never edited them.
    /// Generation-settings identity for saved-audio fingerprints
    /// (F8): pronunciation/tunings tag + expressiveness + precision
    /// + compatibility + prosody gaps + model version, read from
    /// persisted prefs so stamp and match agree without an engine
    /// instance. Changing any of these makes saved audio stale
    /// instead of silently serving the old render as downloaded.
    nonisolated static func generationSettingsTag(
        defaults: UserDefaults = .standard
    ) -> String {
        let precision = defaults.string(forKey: precisionDefaultsKey) ?? ModelPrecision.full.rawValue
        let expressiveness = defaults.string(forKey: expressivenessDefaultsKey)
            ?? Expressiveness.natural.rawValue
        let compat = defaults.bool(forKey: compatDefaultsKey)
        let prosody = ReaderProsodySettings.preferred
        return [
            modelVersionTag,
            "precision=\(precision)",
            "expressiveness=\(expressiveness)",
            "compat=\(compat)",
            "gaps=\(prosody.sentenceGapSeconds)/\(prosody.paragraphGapSeconds)/\(prosody.chapterGapSeconds)",
            "spoken\(spokenTextSettingsTag())",
        ].joined(separator: "|")
    }

    /// Prefix distinguishing per-render scoped tags (F8) from
    /// the legacy global tag, which hashed the whole
    /// pronunciation dictionary and every voice's tunings: any
    /// edit, however unrelated, invalidated every download.
    nonisolated static let scopedSettingsTagPrefix = "scoped1|"

    /// Per-render settings identity: global scalars that truly
    /// apply to every render (model/precision/expressiveness/
    /// compat/prosody gaps) plus only (a) pronunciation entries
    /// whose word occurs in `text` and (b) pace/style/relevant
    /// pronunciations of `voiceKeys`. Editing another voice's
    /// tuning or a dictionary word absent from this text leaves
    /// the tag unchanged, so only affected downloads go stale.
    /// An undecodable settings file falls back to a whole-file
    /// hash part (fail-safe: edits still invalidate).
    nonisolated static func generationSettingsTag(
        voiceKeys: [String],
        text: String,
        defaults: UserDefaults = .standard,
        pronunciationsURL: URL = AppDirectories.documents
            .appendingPathComponent("pronunciations.json"),
        tuningsURL: URL = AppDirectories.voices
            .appendingPathComponent("voice_tunings.json")
    ) -> String {
        func occurs(_ word: String) -> Bool {
            let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !w.isEmpty else { return false }
            // Whole-word, case-insensitive, matching how
            // PronunciationStore.apply replaces whole words. The
            // compiled regex is memoised by word; matching itself
            // is unchanged.
            guard let regex = FileFingerprintMemo.shared
                .wholeWordRegex(for: w) else {
                return text.localizedCaseInsensitiveContains(w)
            }
            return regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)) != nil
        }
        func relevant(_ entries: [PronunciationEntry]) -> String {
            PronunciationStore.sanitized(entries)
                .filter { occurs($0.word) }
                .map { "\($0.word.lowercased())=\($0.spoken)" }
                .sorted().joined(separator: ",")
        }
        var parts = [generationSettingsTag(defaults: defaults)
            .components(separatedBy: "|spoken").first ?? ""]
        // Decoded settings files are memoised by stat signature:
        // previously both JSON files were read+decoded (and, when
        // undecodable, read again to hash) on every validation.
        // Parts produced are byte-identical for a stable file.
        switch FileFingerprintMemo.shared
            .pronunciationState(at: pronunciationsURL) {
        case .absentOrEmpty:
            parts.append("pron[]")
        case .decoded(let entries):
            parts.append("pron[\(relevant(entries))]")
        case .undecodable(let hash):
            parts.append("pronFile=\(hash)")
        }
        switch FileFingerprintMemo.shared.tuningState(at: tuningsURL) {
        case .absentOrEmpty:
            for key in Set(voiceKeys).sorted() {
                let tuning = VoiceStudioTuning()
                parts.append(
                    "voice[\(key):pace=\(tuning.pace)"
                    + ":style=\(tuning.stylePresetRaw)"
                    + ":pron=\(relevant(tuning.pronunciations))]")
            }
        case .decoded(let tunings):
            for key in Set(voiceKeys).sorted() {
                let tuning = tunings[key] ?? VoiceStudioTuning()
                parts.append(
                    "voice[\(key):pace=\(tuning.pace)"
                    + ":style=\(tuning.stylePresetRaw)"
                    + ":pron=\(relevant(tuning.pronunciations))]")
            }
        case .undecodable(let hash):
            parts.append("tuningsFile=\(hash)")
        }
        return scopedSettingsTagPrefix + parts.joined(separator: "|")
    }

    nonisolated static func spokenTextSettingsTag() -> String {
        func tag(_ url: URL) -> String? {
            // Memoised by stat signature; identical tag strings.
            FileFingerprintMemo.shared.optionalStringValue(
                for: url, purpose: "spokenTextSettingsTag"
            ) {
                guard let data = try? Data(contentsOf: url), !data.isEmpty else { return nil }
                if data.count <= 4_000_000 {
                    let digest = SHA256.hash(data: data)
                    return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
                }
                let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                return "\(vals?.fileSize ?? 0):\(Int(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0))"
            }
        }
        var parts: [String] = []
        if let pron = tag(AppDirectories.documents.appendingPathComponent("pronunciations.json")) {
            parts.append("pron=\(pron)")
        }
        if let tunings = tag(AppDirectories.voices.appendingPathComponent("voice_tunings.json")) {
            parts.append("tunings=\(tunings)")
        }
        return parts.isEmpty ? "" : "|" + parts.joined(separator: "|")
    }

    nonisolated static func synthesisCacheURL(
        text: String,
        voice: VoiceProfile,
        precision: ModelPrecision,
        expressiveness: Expressiveness,
        normalized: Bool,
        language: SpeechLanguage = .english,
        compatibilityComputeUnits: Bool = false
    ) -> URL {
        let temperature = effectiveTemperature(for: expressiveness, language: language, isCloned: voice.usesCloneConditioning)
        let tempTag = String(format: "%.2f", temperature)
        let voiceKey = voiceFingerprintKey(for: voice)
        let langPrefix = language == .english ? "" : "\(language.rawValue)|"
        let prosody = ReaderProsodySettings.preferred
        // Pronunciation dictionary + voice tunings change the spoken
        // text/voice but were missing from the cache key (they were
        // only in the checkpoint fingerprint), so a cache hit could
        // replay audio generated before the user's edit. Included
        // only when the files exist and are non-empty, so users who
        // never edited them keep their existing cache entries.
        let pronTag = Self.spokenTextSettingsTag()
        let digest = SHA256.hash(data: Data("\(modelVersionTag)|\(langPrefix)\(precision.rawValue)|compat=\(compatibilityComputeUnits)|pause=\(prosody.paragraphGapSeconds)|\(expressiveness.rawValue)|t\(tempTag)|\(normalized ? "n1" : "n0")\(pronTag)|\(voiceKey)|\(text)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let dir = synthesisCacheDirectory
        EnsuredDirectories.shared.ensureBestEffort(dir, excludeFromBackup: true)
        return dir.appendingPathComponent("\(hex).wav")
    }

    /// Validates that a cached WAV file is larger than a header, starts with RIFF/WAVE,
    /// contains a readable `data` chunk, and is not truncated below its declared payload length.
    nonisolated static func isValidCachedWAV(at url: URL) -> Bool {
        let totalSize = fileSize(at: url)
        guard totalSize > 44,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 12), header.count == 12 else {
            return false
        }
        let bytes = [UInt8](header)
        guard bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46, // "RIFF"
              bytes[8] == 0x57, bytes[9] == 0x41, bytes[10] == 0x56, bytes[11] == 0x45 // "WAVE"
        else { return false }
        func readUInt32LE(_ chunk: [UInt8], at offset: Int) -> UInt32 {
            UInt32(chunk[offset])
                | (UInt32(chunk[offset + 1]) << 8)
                | (UInt32(chunk[offset + 2]) << 16)
                | (UInt32(chunk[offset + 3]) << 24)
        }
        let riffSize = Int64(readUInt32LE(bytes, at: 4))
        if riffSize > 0 && totalSize < riffSize + 8 {
            return false
        }
        // Walk chunk headers by seeking, not by scanning a fixed
        // header window: a disclosure LIST chunk (or any metadata)
        // larger than the window pushed `data` past it and valid
        // saved audio was rejected and deleted from the cache.
        var offset: Int64 = 12
        var iterations = 0
        while offset + 8 <= totalSize, iterations < 1024 {
            iterations += 1
            do {
                try handle.seek(toOffset: UInt64(offset))
            } catch {
                return false
            }
            guard let chunkHeader = try? handle.read(upToCount: 8),
                  chunkHeader.count == 8 else { return false }
            let chunkBytes = [UInt8](chunkHeader)
            let chunkSize = Int64(readUInt32LE(chunkBytes, at: 4))
            let isData = chunkBytes[0] == 0x64 && chunkBytes[1] == 0x61
                && chunkBytes[2] == 0x74 && chunkBytes[3] == 0x61
            if isData {
                return chunkSize > 0 && totalSize >= offset + 8 + chunkSize
            }
            let step = offset + 8 + chunkSize + (chunkSize & 1)
            guard step > offset, step <= totalSize else { return false }
            offset = step
        }
        return false
    }

    nonisolated static func timingsCacheURL(for wavCacheURL: URL) -> URL {
        wavCacheURL.deletingPathExtension().appendingPathExtension("timings.json")
    }

    nonisolated private static func loadTimings(from url: URL) -> [ParagraphTiming]? {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([ParagraphTiming].self, from: data),
              !decoded.isEmpty else { return nil }
        return decoded
    }

    nonisolated private static func saveTimings(_ timings: [ParagraphTiming], to url: URL) {
        guard !timings.isEmpty,
              let data = try? JSONEncoder().encode(timings) else { return }
        try? data.write(to: url, options: .atomic)
    }

    nonisolated static func fileSize(at url: URL) -> Int64 {
        // Never url.resourceValues here: NSURL caches resource values
        // on the URL instance, so a file rewritten/truncated in place
        // at the same URL keeps reporting its old size. That made
        // isValidCachedWAV accept a truncated WAV (declared RIFF/data
        // lengths still "fit" the cached size) in
        // testCacheValidWAVWithLargeMetadataChunkBeforeData.
        // attributesOfItem always stats the file afresh.
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func estimatedCharsPerSecond() -> Double {
        let stored = UserDefaults.standard.double(forKey: "etaCharsPerSecond")
        return (stored.isFinite && stored >= 6 && stored <= 30) ? stored : 14.0
    }

    private static func estimatedRTFx(for precision: ModelPrecision) -> Double {
        let stored = UserDefaults.standard.double(forKey: "etaRTFx_\(precision.rawValue)")
        if stored.isFinite && stored >= 0.2 && stored <= 20 {
            return stored
        }
        return precision == .compact ? 1.5 : 1.0
    }

    private static func recordCalibration(charCount: Int, audioSeconds: Double, elapsedSeconds: Double, precision: ModelPrecision) {
        guard charCount >= 40, audioSeconds >= 2.0, elapsedSeconds >= 0.5 else { return }
        let observedCPS = Double(charCount) / audioSeconds
        if observedCPS.isFinite && observedCPS >= 6 && observedCPS <= 30 {
            let prev = estimatedCharsPerSecond()
            UserDefaults.standard.set(prev * 0.7 + observedCPS * 0.3, forKey: "etaCharsPerSecond")
        }
        let observedRTFx = audioSeconds / elapsedSeconds
        if observedRTFx.isFinite && observedRTFx >= 0.2 && observedRTFx <= 20 {
            let prev = estimatedRTFx(for: precision)
            UserDefaults.standard.set(prev * 0.7 + observedRTFx * 0.3, forKey: "etaRTFx_\(precision.rawValue)")
        }
    }

    @discardableResult
    private func awaitPendingStreamCleanup(maxWaitSeconds: Double = 4.0) async -> Bool {
        while !pendingStreamCleanups.isEmpty {
            let tasks = Array(pendingStreamCleanups.values)
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    for task in tasks { await task.value }
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: UInt64(maxWaitSeconds * 1_000_000_000))
                }
                await group.next()
                group.cancelAll()
            }
            if !pendingStreamCleanups.isEmpty {
                // Still stuck inside CoreML/E5RT — caller must not start another inference.
                inferencePoisoned = true
                return false
            }
        }
        inferencePoisoned = false
        return true
    }

    func withInferenceGate<T>(
        isBackgroundJob: Bool = false,
        _ operation: @escaping () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        // Wait out a model switch that has drained inference and is
        // swapping managers, instead of starting on the old manager.
        var switchWaitSeconds = 0.0
        while isSwitchingModel, prepareTask == nil {
            if switchWaitSeconds >= 30 {
                throw EngineError.timedOut(
                    "The speech model is still switching. Wait a moment and try again."
                )
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            try Task.checkCancellation()
            switchWaitSeconds += 0.1
        }
        activeOperations += 1
        defer { activeOperations = max(0, activeOperations - 1) }
        if !isBackgroundJob {
            activeForegroundWaiters += 1
            cancelAllBackgroundJobs()
        }
        defer {
            if !isBackgroundJob {
                activeForegroundWaiters = max(0, activeForegroundWaiters - 1)
                if activeForegroundWaiters == 0 {
                    onForegroundIdle?()
                }
            }
        }
        let previous = inferenceTail
        let bgID = isBackgroundJob ? UUID() : nil
        let task = Task { @MainActor in
            await previous?.value
            let drained = await self.awaitPendingStreamCleanup()
            guard drained else {
                throw EngineError.timedOut(
                    "The previous generation is still finishing on-device. Wait a moment and try again, or restart Pocket Reader."
                )
            }
            try Task.checkCancellation()
            return try await operation()
        }
        if let bgID {
            activeBackgroundCancels[bgID] = { task.cancel() }
        }
        inferenceTail = Task { _ = try? await task.value }
        defer {
            if let bgID {
                activeBackgroundCancels.removeValue(forKey: bgID)
            }
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Never submit GPU-eligible inference while inactive/backgrounded
    /// unless the resident manager is the CPU-only background one.
    /// Checked at every inference entry because a job that started in
    /// the foreground crosses the boundary mid-flight (per-paragraph
    /// in synthesizeLong via synthesizeParagraphSamples).
    func ensureInferenceAllowed() throws {
        #if canImport(UIKit)
        let appIsActive = UIApplication.shared.applicationState == .active
        #else
        let appIsActive = true
        #endif
        guard BackgroundSynthesisPolicy.canSubmitInference(
            appIsActive: appIsActive,
            isBackgroundCPUMode: isBackgroundCPUMode
        ) else {
            throw EngineError.backgroundPaused(
                BackgroundSynthesisPolicy.pausedMessage)
        }
    }

    private func requireManager() async throws -> PocketTtsManager {
        try ensureInferenceAllowed()
        if let manager, isReady { return manager }
        await prepare()
        guard let manager, isReady else {
            if case .failed(let message) = modelState {
                throw EngineError.modelUnavailable(message)
            }
            throw EngineError.modelUnavailable("The model is still preparing. Try again in a moment.")
        }
        return manager
    }

    nonisolated static let cloneCacheVersion = "v4"

    nonisolated static func cachedVoiceDataURL(
        for voiceID: UUID,
        language: SpeechLanguage,
        voicesDir: URL = AppDirectories.voices
    ) -> URL {
        voicesDir.appendingPathComponent("\(voiceID.uuidString)-voice-\(language.rawValue)-\(cloneCacheVersion).bin")
    }

    /// Versioned voice-data cache keyed by the actual sample/recipe, not
    /// only voice ID: in-place reference replacement, restore/sync, or a
    /// recipe change under the same ID must not serve stale conditioning.
    nonisolated static func cachedVoiceDataURL(
        for voice: VoiceProfile,
        language: SpeechLanguage,
        voicesDir: URL = AppDirectories.voices
    ) -> URL {
        var parts = [voice.id.uuidString, language.rawValue, cloneCacheVersion]
        if let recipe = voice.designedRecipe {
            parts.append(recipe.cacheKey)
        }
        for name in [voice.referenceFilename, voice.voiceDataFilename].compactMap({ $0 }) {
            let fileURL = voicesDir.appendingPathComponent(name)
            // Memoised by stat signature; identical parts (see
            // voiceFingerprintKey). This ran per cloned-voice
            // resolution, re-hashing the sample every sentence.
            parts.append(FileFingerprintMemo.shared.stringValue(
                for: fileURL, purpose: "cachedVoiceDataPart:\(name)"
            ) {
                let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = vals?.fileSize ?? 0
                if size > 0, size <= 8_000_000, let data = try? Data(contentsOf: fileURL) {
                    let digest = SHA256.hash(data: data)
                    return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
                }
                let mtime = Int(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
                return "\(name):\(size):\(mtime)"
            })
        }
        let digest = SHA256.hash(data: Data(parts.joined(separator: "|").utf8))
        let hex = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        return voicesDir.appendingPathComponent(
            "\(voice.id.uuidString)-voice-\(language.rawValue)-\(cloneCacheVersion)-\(hex).bin"
        )
    }

    nonisolated static func isValidClonedVoiceData(_ voiceData: PocketTtsVoiceData) -> Bool {
        guard voiceData.promptLength >= 6, !voiceData.audioPrompt.isEmpty else { return false }
        var maxAbs: Float = 0
        for v in voiceData.audioPrompt {
            guard v.isFinite else { return false }
            let m = abs(v)
            if m > maxAbs { maxAbs = m }
        }
        return maxAbs > 1e-4 && maxAbs < 1e4
    }

    nonisolated private static func loadClonedVoiceData(for voice: VoiceProfile, using manager: PocketTtsManager) throws -> PocketTtsVoiceData {
        guard let filename = voice.voiceDataFilename else {
            throw EngineError.missingVoiceData
        }
        let url = AppDirectories.voices.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw EngineError.missingVoiceData
        }
        return try manager.loadClonedVoice(from: url)
    }

    private func resolveClonedVoiceData(for voice: VoiceProfile, using manager: PocketTtsManager) async throws -> PocketTtsVoiceData {
        let versionedURL = Self.cachedVoiceDataURL(for: voice, language: language)
        if FileManager.default.fileExists(atPath: versionedURL.path) {
            if let loaded = try? await Task.detached(priority: .userInitiated, operation: {
                try manager.loadClonedVoice(from: versionedURL)
            }).value,
               Self.isValidClonedVoiceData(loaded) {
                return loaded
            }
        }
        // Reference source: the user's clone sample, or — for a
        // permanent designed preset — the recording shipped in the
        // app bundle. Encoding it once here is internal loading,
        // like a default voice; the user never generates/saves it.
        let bundledRefURL = voice.referenceFilename == nil
            ? PresetVoices.bundledDesignedReferenceURL(for: voice) : nil
        if let refName = voice.referenceFilename ?? bundledRefURL?.lastPathComponent {
            let refURL = bundledRefURL
                ?? AppDirectories.voices.appendingPathComponent(refName)
            if FileManager.default.fileExists(atPath: refURL.path) {
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("clone-reenc-\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: tempURL) }
                _ = try await Task.detached(priority: .userInitiated) {
                    try CloneSafety.prepareReferenceWAV(
                        sourceURL: refURL,
                        destinationURL: tempURL,
                        startSeconds: 0,
                        durationSeconds: 10
                    )
                }.value
                // Same watchdog + poison tracking as the direct clone
                // path: a hung Mimi encode inside the gate must not wedge
                // all later synthesis.
                try ensureInferenceAllowed()
                let fresh = try await runInferenceWithTimeout(
                    seconds: 60,
                    timeoutMessage: "Voice encoding stopped responding after 60s. Try a shorter, clearer 5–10 second sample."
                ) {
                    try await manager.cloneVoice(from: tempURL)
                }
                guard Self.isValidClonedVoiceData(fresh) else {
                    throw EngineError.cloneFailed("Voice encoding produced invalid audio data. Try recording or uploading a clearer 5–10 second sample.")
                }
                try? await Task.detached(priority: .utility) {
                    try manager.saveClonedVoice(fresh, to: versionedURL)
                }.value
                Self.invalidateFileFingerprintMemo(for: versionedURL)
                return fresh
            }
        }
        let legacy = try await Task.detached(priority: .userInitiated) {
            try Self.loadClonedVoiceData(for: voice, using: manager)
        }.value
        guard Self.isValidClonedVoiceData(legacy) else {
            throw EngineError.cloneFailed("Saved voice data looks corrupted. Replace the sample in Voices to re-clone.")
        }
        return legacy
    }

    private func prepareSpokenText(_ raw: String, normalize: Bool, voice: VoiceProfile? = nil) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let shouldNormalize = normalize && language == .english
        let base = shouldNormalize ? SpeechTextNormalizer.normalize(trimmed) : trimmed
        let transformed: String
        if let voicePronunciationTransform {
            transformed = voicePronunciationTransform(base, voice)
        } else {
            transformed = pronunciationTransform?(base) ?? base
        }
        return transformed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func preparedTextHash(for raw: String, normalize: Bool = true, voice: VoiceProfile? = nil) -> String {
        GenerationStorage.textHash(prepareSpokenText(raw, normalize: normalize, voice: voice))
    }

    func preparedCheckpointInfo(for raw: String, normalize: Bool = true, voice: VoiceProfile? = nil) -> (textHash: String, chunkTotal: Int) {
        let trimmed = prepareSpokenText(raw, normalize: normalize, voice: voice)
        let split = SpeechTextNormalizer.paragraphs(from: trimmed)
        let count = max(1, split.isEmpty ? 1 : split.count)
        return (GenerationStorage.textHash(trimmed), count)
    }

    /// Full generation fingerprint for checkpoint identity: voice sample
    /// content/recipe, precision, language, expressiveness, prosody,
    /// pronunciation files, compatibility mode, and model version.
    /// Resume under any different value invalidates the checkpoint
    /// instead of stitching (and caching) wrong-voice/settings audio.
    func generationFingerprint(
        voice: VoiceProfile,
        expressiveness: Expressiveness
    ) -> String {
        let perfToken = PerfSignpost.begin(.cacheKeyFingerprint)
        defer { PerfSignpost.end(perfToken) }
        let cacheKey = Self.synthesisCacheURL(
            text: "",
            voice: voice,
            precision: precision,
            expressiveness: expressiveness,
            normalized: true,
            language: language,
            compatibilityComputeUnits: useCompatibilityComputeUnits
        ).lastPathComponent
        func fileTag(_ url: URL) -> String {
            // Memoised by stat signature; identical tags. This
            // re-read+hashed both settings files per fingerprint
            // on top of the spoken-settings tag inside the cache
            // key above.
            FileFingerprintMemo.shared.stringValue(
                for: url, purpose: "generationFingerprintFileTag"
            ) {
                guard let data = try? Data(contentsOf: url), data.count <= 4_000_000 else {
                    let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                    return "\(vals?.fileSize ?? 0):\(Int(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0))"
                }
                let digest = SHA256.hash(data: data)
                return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
            }
        }
        let pronunciationTag = fileTag(
            AppDirectories.documents.appendingPathComponent("pronunciations.json"))
        let tuningsTag = fileTag(
            AppDirectories.voices.appendingPathComponent("voice_tunings.json"))
        return GenerationStorage.textHash(
            "\(cacheKey)|pron=\(pronunciationTag)|tunings=\(tuningsTag)"
        )
    }

    nonisolated static func isSpeakableParagraph(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    nonisolated static func effectiveTemperature(
        for expressiveness: Expressiveness,
        language: SpeechLanguage,
        isCloned: Bool = false
    ) -> Float {
        let base: Float
        if language == .english {
            base = expressiveness.temperature
        } else {
            // Non-English packs default to 0.7 upstream (vs. 0.3 for English 2026-10).
            base = min(0.95, max(0.3, expressiveness.temperature + 0.4))
        }
        if isCloned {
            return language == .english ? min(base, 0.35) : min(base, 0.65)
        }
        return base
    }

    /// Synthesizes short speech (voice previews, live-reader
    /// sentences, pronunciation audition) and returns WAV data
    /// (24 kHz mono). Read-through/write-through the durable
    /// synthesis cache: previews are generated audio too, so they
    /// are saved under the same fingerprint (prepared text, voice
    /// incl. designed recipe/clone content, precision, language,
    /// expressiveness, compatibility units, pronunciation/tunings)
    /// and replay instantly — including with the model unloaded —
    /// instead of regenerating on every tap. The short-render key
    /// is namespaced apart from `synthesizeLong`, whose paragraph
    /// pauses/fades make its WAV a different render of the same text.
    func synthesize(
        text: String,
        voice: VoiceProfile,
        normalizeText: Bool = true,
        expressivenessOverride: Expressiveness? = nil
    ) async throws -> Data {
        let trimmed = prepareSpokenText(text, normalize: normalizeText, voice: voice)
        guard !trimmed.isEmpty else { throw EngineError.emptyText }
        let perfToken = PerfSignpost.begin(.ttsSentence, count: trimmed.utf8.count)
        defer { PerfSignpost.end(perfToken) }
        let baseCacheURL = Self.synthesisCacheURL(
            text: trimmed,
            voice: voice,
            precision: precision,
            expressiveness: expressivenessOverride ?? expressiveness,
            normalized: normalizeText,
            language: language,
            compatibilityComputeUnits: useCompatibilityComputeUnits
        )
        let cacheURL = Self.synthesisCacheURL(
            forKeyMaterial: "short-v1|\(baseCacheURL.lastPathComponent)")
        // Whole-WAV cache read off the main actor (P0-3), awaited
        // before returning: same hit/miss decision, same bytes.
        // The key above is computed from the same snapshot as the
        // previous synchronous read, and detached IO is not
        // cancelled by caller cancellation, matching the
        // synchronous section running to completion once started.
        let cached: Data? = await Task.detached(priority: .userInitiated) {
            guard Self.adoptAndValidateCachedWAV(at: cacheURL),
                  let data = try? Data(contentsOf: cacheURL),
                  !data.isEmpty else { return nil }
            return data
        }.value
        if let cached {
            PerfSignpost.event(.cacheHit, count: cached.count)
            return cached
        }
        PerfSignpost.event(.cacheMiss)
        let spokenTagBefore = Self.spokenTextSettingsTag()
        let voiceKeyBefore = Self.voiceFingerprintKey(for: voice)
        let wav = try await withInferenceGate {
            try await self.synthesizeLocked(
                preparedText: trimmed,
                voice: voice,
                expressivenessOverride: expressivenessOverride
            )
        }
        // Disclosure (cloned voices) is already embedded by
        // synthesizeLocked, so the cached copy carries provenance.
        // The gate may have waited out a language/precision/
        // expressiveness switch: synthesizeLocked renders with the
        // *current* settings, so store under the current-settings
        // key, never the pre-gate key (wrong-language audio under
        // the old fingerprint). If pronunciation/tunings or the
        // voice sample changed mid-gate, the prepared text/voice
        // no longer matches any key we can compute: skip caching.
        if Self.spokenTextSettingsTag() == spokenTagBefore,
           Self.voiceFingerprintKey(for: voice) == voiceKeyBefore {
            let actualBaseURL = Self.synthesisCacheURL(
                text: trimmed,
                voice: voice,
                precision: precision,
                expressiveness: expressivenessOverride ?? expressiveness,
                normalized: normalizeText,
                language: language,
                compatibilityComputeUnits: useCompatibilityComputeUnits
            )
            let actualCacheURL = Self.synthesisCacheURL(
                forKeyMaterial: "short-v1|\(actualBaseURL.lastPathComponent)")
            // Store+prune off the main actor but still awaited
            // before returning, so generated audio is durable
            // before this call completes, exactly as with the
            // synchronous store. The key is computed on the main
            // actor from current settings, as above.
            let protectedURLs = activeTempURLs
            let storeToken = PerfSignpost.begin(.cacheStore, count: wav.count)
            let stored = await Task.detached(priority: .userInitiated) {
                Self.storeInSynthesisCache(
                    wavData: wav, cacheURL: actualCacheURL,
                    excluding: protectedURLs)
            }.value
            PerfSignpost.end(storeToken)
            if !stored {
                Self.logError("Could not save generated audio to the durable cache; it will regenerate next time.")
            }
        } else {
            Self.logError("Voice/pronunciation settings changed during generation; generated audio was not cached under a stale fingerprint.")
        }
        return wav
    }

    private func synthesizeLocked(
        preparedText trimmed: String,
        voice: VoiceProfile,
        expressivenessOverride: Expressiveness? = nil
    ) async throws -> Data {
        guard !trimmed.isEmpty else { throw EngineError.emptyText }
        let manager = try await requireManager()
        try Task.checkCancellation()
        let effectiveExp = expressivenessOverride ?? expressiveness
        let temperature = Self.effectiveTemperature(for: effectiveExp, language: language, isCloned: voice.usesCloneConditioning)
        activeOperations += 1
        idleUnloadTask?.cancel()
        defer {
            activeOperations = max(0, activeOperations - 1)
            if activeOperations == 0 && modelState == .ready {
                scheduleIdleUnload()
            }
        }
        let timeoutSeconds = min(180.0, max(45.0, Double(trimmed.count) / 4.0 + 30.0))
        switch voice.usesCloneConditioning {
        case false:
            let presetID = voice.presetID ?? PresetVoices.defaultVoice.presetID ?? "alba"
            // Recheck at submission: requireManager may have awaited
            // a prepare that crossed into inactive/background.
            try ensureInferenceAllowed()
            return try await runInferenceWithTimeout(
                seconds: timeoutSeconds,
                timeoutMessage: "Speech synthesis stopped responding after \(Int(timeoutSeconds))s. Try again or enable Compatibility mode in Settings."
            ) {
                try await manager.synthesize(text: trimmed, voice: presetID, temperature: temperature)
            }
        case true:
            let voiceData = try await resolveClonedVoiceData(for: voice, using: manager)
            try ensureInferenceAllowed()
            let wav = try await runInferenceWithTimeout(
                seconds: timeoutSeconds,
                timeoutMessage: "Speech synthesis stopped responding after \(Int(timeoutSeconds))s. Try again or enable Compatibility mode in Settings."
            ) {
                try await manager.synthesize(text: trimmed, voiceData: voiceData, temperature: temperature)
            }
            // Disclosure at the source: every downstream save/share/
            // fallback path inherits provenance.
            return CloneSafety.addingDisclosure(to: wav, voiceName: voice.name)
        }
    }

    private func cachedResultIfValid(
        cacheURL: URL,
        checkpointID: String,
        progress: (Int, Int) -> Void,
        onDetailedProgress: ((GenerationProgress) -> Void)?,
        onParagraphTimings: (([ParagraphTiming]) -> Void)?
    ) -> (url: URL, fromCache: Bool)? {
        // Adopts legacy Caches entries into the durable directory,
        // removes corrupt entries, and touches LRU recency on hit.
        if Self.adoptAndValidateCachedWAV(at: cacheURL) {
            if let cachedTimings = Self.loadTimings(from: Self.timingsCacheURL(for: cacheURL)) {
                onParagraphTimings?(cachedTimings)
            }
            progress(1, 1)
            onDetailedProgress?(GenerationProgress(
                fraction: 1, chunkDone: 1, chunkTotal: 1,
                generatedAudioSeconds: 0, estimatedTotalAudioSeconds: 0,
                elapsedSeconds: 0, etaSeconds: 0, speedRTFx: nil
            ))
            // Do not delete the checkpoint on a cache hit: a concurrent
            // run may be mid-generation under the same identity. Stale
            // checkpoints are fingerprint-invalidated on prepare and
            // pruned by age.
            _ = checkpointID
            return (cacheURL, true)
        } else {
            try? FileManager.default.removeItem(at: cacheURL)
            try? FileManager.default.removeItem(at: Self.timingsCacheURL(for: cacheURL))
            if cacheURL.deletingLastPathComponent().standardizedFileURL.path
                == Self.synthesisCacheDirectory.standardizedFileURL.path {
                SynthesisCacheIndex.shared.noteRemoved(cacheURL: cacheURL)
            }
            return nil
        }
    }

    /// Synthesizes short or long text paragraph-by-paragraph, checkpointing
    /// each completed paragraph to disk so cancellation or process death can
    /// resume from the last finished chunk. Adds natural paragraph pauses and
    /// smooth onset/offset fades, reports calibrated ETA progress, and moves
    /// WAV conversion off MainActor.
    func synthesizeLong(
        text: String,
        voice: VoiceProfile,
        progress: @escaping (Int, Int) -> Void,
        onDetailedProgress: ((GenerationProgress) -> Void)? = nil,
        normalizeText: Bool = true,
        onStreamStart: (() -> Bool)? = nil,
        onFrame: (([Float]) -> Void)? = nil,
        onParagraphTimings: (([ParagraphTiming]) -> Void)? = nil,
        checkpointID: String? = nil,
        voiceProvider: (() -> VoiceProfile)? = nil,
        discardCheckpointOnSuccess: Bool = true,
        isBackgroundJob: Bool = false,
        expressivenessOverride: Expressiveness? = nil
    ) async throws -> (url: URL, fromCache: Bool) {
        let initialVoice = voiceProvider?() ?? voice
        let trimmed = prepareSpokenText(text, normalize: normalizeText, voice: initialVoice)
        guard !trimmed.isEmpty, Self.isSpeakableParagraph(trimmed) else { throw EngineError.emptyText }
        let requestedCacheURL = Self.synthesisCacheURL(
            text: trimmed,
            voice: initialVoice,
            precision: precision,
            expressiveness: expressivenessOverride ?? expressiveness,
            normalized: normalizeText,
            language: language,
            compatibilityComputeUnits: useCompatibilityComputeUnits
        )
        let resolvedCheckpointID = checkpointID
            ?? GenerationStorage.checkpointIdentity(clipID: nil, chapterIndex: nil, text: trimmed)
        if let hit = cachedResultIfValid(
            cacheURL: requestedCacheURL,
            checkpointID: resolvedCheckpointID,
            progress: progress,
            onDetailedProgress: onDetailedProgress,
            onParagraphTimings: onParagraphTimings
        ) {
            return hit
        }
        return try await withInferenceGate(isBackgroundJob: isBackgroundJob) {
            try await self.synthesizeLongLocked(
                text: text, voice: voice, progress: progress,
                onDetailedProgress: onDetailedProgress, normalizeText: normalizeText,
                onStreamStart: onStreamStart, onFrame: onFrame,
                onParagraphTimings: onParagraphTimings,
                checkpointID: checkpointID, voiceProvider: voiceProvider,
                discardCheckpointOnSuccess: discardCheckpointOnSuccess,
                expressivenessOverride: expressivenessOverride)
        }
    }

    private func synthesizeLongLocked(
        text: String,
        voice: VoiceProfile,
        progress: @escaping (Int, Int) -> Void,
        onDetailedProgress: ((GenerationProgress) -> Void)? = nil,
        normalizeText: Bool = true,
        onStreamStart: (() -> Bool)? = nil,
        onFrame: (([Float]) -> Void)? = nil,
        onParagraphTimings: (([ParagraphTiming]) -> Void)? = nil,
        checkpointID: String? = nil,
        voiceProvider: (() -> VoiceProfile)? = nil,
        discardCheckpointOnSuccess: Bool = true,
        expressivenessOverride: Expressiveness? = nil
    ) async throws -> (url: URL, fromCache: Bool) {
        let initialVoice = voiceProvider?() ?? voice
        let trimmed = prepareSpokenText(text, normalize: normalizeText, voice: initialVoice)
        guard !trimmed.isEmpty, Self.isSpeakableParagraph(trimmed) else { throw EngineError.emptyText }
        let requestedPrecision = precision
        let requestedLanguage = language
        let requestedExpressiveness = expressivenessOverride ?? expressiveness
        let initialCacheURL = Self.synthesisCacheURL(
            text: trimmed,
            voice: initialVoice,
            precision: requestedPrecision,
            expressiveness: requestedExpressiveness,
            normalized: normalizeText,
            language: requestedLanguage,
            compatibilityComputeUnits: useCompatibilityComputeUnits
        )
        let splitParagraphs = SpeechTextNormalizer.paragraphs(from: trimmed)
        let paragraphs = splitParagraphs.isEmpty ? [trimmed] : splitParagraphs
        let resolvedCheckpointID = checkpointID
            ?? GenerationStorage.checkpointIdentity(clipID: nil, chapterIndex: nil, text: trimmed)
        let textHash = GenerationStorage.textHash(trimmed)
        let checkpointStore = GenerationCheckpointStore()
        if let hit = cachedResultIfValid(
            cacheURL: initialCacheURL,
            checkpointID: resolvedCheckpointID,
            progress: progress,
            onDetailedProgress: onDetailedProgress,
            onParagraphTimings: onParagraphTimings
        ) {
            return hit
        }
        let manager = try await requireManager()
        try Task.checkCancellation()
        let activePrecision = precision
        let activeLanguage = language
        let activeExpressiveness = expressivenessOverride ?? expressiveness
        let cacheURL = Self.synthesisCacheURL(
            text: trimmed,
            voice: initialVoice,
            precision: activePrecision,
            expressiveness: activeExpressiveness,
            normalized: normalizeText,
            language: activeLanguage,
            compatibilityComputeUnits: useCompatibilityComputeUnits
        )
        if let hit = cachedResultIfValid(
            cacheURL: cacheURL,
            checkpointID: resolvedCheckpointID,
            progress: progress,
            onDetailedProgress: onDetailedProgress,
            onParagraphTimings: onParagraphTimings
        ) {
            return hit
        }

        if let freeBytes = Self.freeStorageBytes() {
            let requiredBytes = GenerationStorage.estimatedRequiredBytes(characterCount: trimmed.count)
            if freeBytes < requiredBytes {
                throw EngineError.insufficientStorage(
                    "Not enough free storage to generate this audio (needs about \(requiredBytes / 1_000_000) MB free including safety headroom; \(freeBytes / 1_000_000) MB available). Free up space and try again."
                )
            }
        }

        activeOperations += 1
        idleUnloadTask?.cancel()
        defer {
            activeOperations = max(0, activeOperations - 1)
            if activeOperations == 0 && modelState == .ready {
                scheduleIdleUnload()
            }
        }

        let sampleRate = PocketTtsConstants.audioSampleRate
        let baseCPS = Self.estimatedCharsPerSecond()
        let priorRTFx = Self.estimatedRTFx(for: activePrecision)
        let estimatedTotalAudio = max(1.0, Double(trimmed.count) / baseCPS + Double(max(0, paragraphs.count - 1)) * 0.32)
        let chunkTotal = max(1, paragraphs.count)

        let fingerprint = generationFingerprint(
            voice: initialVoice, expressiveness: activeExpressiveness)
        let manifest = try await Task.detached(priority: .userInitiated) {
            try checkpointStore.prepare(
                identity: resolvedCheckpointID,
                textHash: textHash,
                chunkTotal: chunkTotal,
                fingerprint: fingerprint
            )
        }.value
        var completedRecords = Dictionary(uniqueKeysWithValues: manifest.chunks.map { ($0.index, $0) })
        var resumeIndex = 0
        while completedRecords[resumeIndex] != nil { resumeIndex += 1 }

        let rawURL = FileManager.default.temporaryDirectory.appendingPathComponent("long-\(UUID().uuidString).f32")
        FileManager.default.createFile(atPath: rawURL.path, contents: nil)
        let rawHandle = try FileHandle(forWritingTo: rawURL)
        registerActiveTempURL(rawURL)
        defer {
            try? rawHandle.close()
            try? FileManager.default.removeItem(at: rawURL)
            unregisterActiveTempURL(rawURL)
        }

        let startedAt = Date()
        var newlySynthesizedAudioSeconds: Double = 0
        var newlySynthesizedChars = 0
        var activeInferenceElapsedSeconds: Double = 0
        var lastProgressEmit = Date.distantPast
        var peak: Float = 0
        var sampleCount = 0
        var paragraphSampleBounds: [(index: Int, startSample: Int, endSample: Int)] = []
        let streamEnabled = onStreamStart?() ?? (onFrame != nil)
        let paragraphPauseFrames = ReaderProsodySettings.preferred.paragraphPauseFrames // 80 ms per frame at 24 kHz
        let silenceFrame = [Float](repeating: 0, count: PocketTtsConstants.samplesPerFrame)
        let silenceSamples = Array(repeating: silenceFrame, count: paragraphPauseFrames).flatMap { $0 }

        func emitProgress(done: Int, force: Bool) {
            let now = Date()
            let elapsed = max(0.01, now.timeIntervalSince(startedAt))
            let generatedAudio = Double(sampleCount) / Double(sampleRate)
            if force || now.timeIntervalSince(lastProgressEmit) >= 0.25 {
                lastProgressEmit = now
                progress(done, chunkTotal)
                let audioFraction = generatedAudio / max(estimatedTotalAudio, generatedAudio + 0.5)
                let rtfx = elapsed >= 0.6 ? (generatedAudio / elapsed) : priorRTFx
                let effectiveRTFx = max(0.2, elapsed >= 1.5 ? (generatedAudio / elapsed) : (rtfx * 0.5 + priorRTFx * 0.5))
                let remainingAudio = max(0, estimatedTotalAudio - generatedAudio)
                let eta: Double? = elapsed >= 1.2 ? (remainingAudio / effectiveRTFx) : (resumeIndex > 0 ? remainingAudio / priorRTFx : estimatedTotalAudio / priorRTFx)
                onDetailedProgress?(GenerationProgress(
                    fraction: min(0.97, max(0.0, audioFraction)),
                    chunkDone: done,
                    chunkTotal: chunkTotal,
                    generatedAudioSeconds: generatedAudio,
                    estimatedTotalAudioSeconds: max(estimatedTotalAudio, generatedAudio),
                    elapsedSeconds: elapsed,
                    etaSeconds: eta,
                    speedRTFx: elapsed >= 1.0 ? (generatedAudio / elapsed) : nil
                ))
            }
        }

        func appendSamples(_ samples: [Float]) async throws {
            guard !samples.isEmpty else { return }
            // Peak scan + file write off the main actor; only the
            // bookkeeping and frame emission stay here.
            let localPeak = try await Task.detached(priority: .userInitiated) {
                var localPeak: Float = 0
                for sample in samples where sample.isFinite {
                    let mag = abs(sample)
                    if mag > localPeak { localPeak = mag }
                }
                try samples.withUnsafeBufferPointer { (buffer: UnsafeBufferPointer<Float>) in
                    try rawHandle.write(contentsOf: Data(buffer: buffer))
                }
                return localPeak
            }.value
            if localPeak > peak { peak = localPeak }
            sampleCount += samples.count
            if streamEnabled {
                Self.emitFrames(samples, onFrame: onFrame)
            }
        }

        progress(resumeIndex, chunkTotal)
        onDetailedProgress?(GenerationProgress(
            fraction: resumeIndex == 0 ? 0 : min(0.97, Double(resumeIndex) / Double(chunkTotal)),
            chunkDone: resumeIndex, chunkTotal: chunkTotal,
            generatedAudioSeconds: 0, estimatedTotalAudioSeconds: estimatedTotalAudio,
            elapsedSeconds: 0, etaSeconds: estimatedTotalAudio / priorRTFx, speedRTFx: nil
        ))

        // Replay durable chunks from a previous interrupted run.
        if resumeIndex > 0 {
            for index in 0..<resumeIndex {
                try Task.checkCancellation()
                guard let record = completedRecords[index] else { break }
                let samples = try await Task.detached(priority: .userInitiated) {
                    checkpointStore.loadChunkSamples(identity: resolvedCheckpointID, record: record)
                }.value
                guard let samples, !samples.isEmpty else {
                    throw EngineError.generationFailed("A saved generation chunk could not be read. Retry to rebuild from the last intact paragraph.")
                }
                if index > 0 {
                    try await appendSamples(silenceSamples)
                }
                let start = sampleCount
                try await appendSamples(samples)
                paragraphSampleBounds.append((index: index, startSample: start, endSample: sampleCount))
                emitProgress(done: index + 1, force: true)
            }
        }

        GenerationGuard.shared.acquireKeepAwake(reason: "tts-long")
        defer { GenerationGuard.shared.releaseKeepAwake(reason: "tts-long") }

        var mixedVoice = manifest.mixedVoice
        // Ordered per-paragraph voice identity, including resumed
        // chunks, so a mixed-voice render is cached under a key that
        // describes the audio actually produced (see final cache save).
        var paragraphVoiceKeys: [Int: String] = Dictionary(
            uniqueKeysWithValues: manifest.chunks.map { ($0.index, $0.voiceKey) })
        var clonedVoiceNameUsed: String? = initialVoice.usesCloneConditioning ? initialVoice.name : nil
        var clonedVoiceCache: [UUID: PocketTtsVoiceData] = [:]
        for index in resumeIndex..<paragraphs.count {
            try Task.checkCancellation()
            let thermalState = ProcessInfo.processInfo.thermalState
            if GenerationThermalPolicy.shouldPause(for: thermalState) {
                throw EngineError.thermalPaused(
                    "Your device is very warm. Progress is saved through paragraph \(index) of \(paragraphs.count) — let it cool down and tap Retry to resume."
                )
            }
            if index > resumeIndex {
                let cooldown = GenerationThermalPolicy.cooldownSeconds(
                    for: thermalState,
                    lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled
                )
                if cooldown > 0 {
                    try await Task.sleep(nanoseconds: UInt64(cooldown * 1_000_000_000))
                    try Task.checkCancellation()
                }
            }
            let paragraphVoice = voiceProvider?() ?? voice
            if paragraphVoice.usesCloneConditioning {
                clonedVoiceNameUsed = paragraphVoice.name
            }
            if GenerationStorage.voiceKey(for: paragraphVoice) != GenerationStorage.voiceKey(for: initialVoice) {
                mixedVoice = true
            }
            paragraphVoiceKeys[index] = Self.voiceFingerprintKey(for: paragraphVoice)
            let paragraphTemp = Self.effectiveTemperature(
                for: activeExpressiveness,
                language: activeLanguage,
                isCloned: paragraphVoice.usesCloneConditioning
            )
            let paragraphClonedData: PocketTtsVoiceData?
            if paragraphVoice.usesCloneConditioning {
                if let cached = clonedVoiceCache[paragraphVoice.id] {
                    paragraphClonedData = cached
                } else {
                    let resolved = try await resolveClonedVoiceData(for: paragraphVoice, using: manager)
                    clonedVoiceCache[paragraphVoice.id] = resolved
                    paragraphClonedData = resolved
                }
            } else {
                paragraphClonedData = nil
            }
            if index > 0 {
                try await appendSamples(silenceSamples)
            }
            let start = sampleCount
            let estimatedParagraphAudio = max(1.0, Double(paragraphs[index].count) / baseCPS)
            let inferenceStartedAt = Date()
            let paragraphText = paragraphs[index]
            let paragraphSamples: [Float]
            if !Self.isSpeakableParagraph(paragraphText) {
                paragraphSamples = [Float](repeating: 0, count: max(1, Int(0.35 * Double(sampleRate))))
            } else {
                do {
                    paragraphSamples = try await synthesizeParagraphSamples(
                        text: paragraphText,
                        voice: paragraphVoice,
                        manager: manager,
                        temperature: paragraphTemp,
                        estimatedAudioSeconds: estimatedParagraphAudio,
                        resolvedClonedVoiceData: paragraphClonedData
                    )
                } catch EngineError.timedOut {
                    try Task.checkCancellation()
                    if GenerationThermalPolicy.shouldPause(for: ProcessInfo.processInfo.thermalState) {
                        throw EngineError.thermalPaused(
                            "Your device is very warm. Progress is saved through paragraph \(index) of \(paragraphs.count) — let it cool down and tap Retry to resume."
                        )
                    }
                    let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 2.0)
                    guard drained else {
                        throw EngineError.timedOut(
                            "The previous generation is still finishing on-device. Progress is saved through paragraph \(index) of \(paragraphs.count) — wait a moment and tap Retry, or restart Pocket Reader."
                        )
                    }
                    try await Task.sleep(nanoseconds: 500_000_000)
                    try Task.checkCancellation()
                    let retryStartedAt = Date()
                    paragraphSamples = try await synthesizeParagraphSamples(
                        text: paragraphText,
                        voice: paragraphVoice,
                        manager: manager,
                        temperature: paragraphTemp,
                        estimatedAudioSeconds: estimatedParagraphAudio,
                        resolvedClonedVoiceData: paragraphClonedData
                    )
                    activeInferenceElapsedSeconds += max(0, Date().timeIntervalSince(retryStartedAt))
                }
            }
            activeInferenceElapsedSeconds += max(0, Date().timeIntervalSince(inferenceStartedAt))
            try Task.checkCancellation()
            guard !paragraphSamples.isEmpty else { throw EngineError.emptyAudio }
            newlySynthesizedAudioSeconds += Double(paragraphSamples.count) / Double(sampleRate)
            newlySynthesizedChars += paragraphs[index].count
            let paragraphPeak = GenerationAudioIO.peak(of: paragraphSamples)
            let voiceKey = GenerationStorage.voiceKey(for: paragraphVoice)
            let record = try await Task.detached(priority: .userInitiated) {
                try checkpointStore.saveChunk(
                    identity: resolvedCheckpointID,
                    index: index,
                    samples: paragraphSamples,
                    peak: paragraphPeak,
                    voiceKey: voiceKey,
                    textHash: textHash,
                    chunkTotal: chunkTotal,
                    fingerprint: fingerprint
                )
            }.value
            completedRecords[index] = record
            try await appendSamples(paragraphSamples)
            paragraphSampleBounds.append((index: index, startSample: start, endSample: sampleCount))
            emitProgress(done: index + 1, force: true)
        }

        guard sampleCount > 0 else {
            throw EngineError.emptyAudio
        }

        var recordedTimings: [ParagraphTiming] = []
        if paragraphs.count > 1, !paragraphSampleBounds.isEmpty {
            let totalSamples = Double(max(1, sampleCount))
            recordedTimings = paragraphSampleBounds.enumerated().map { idx, bound in
                ParagraphTiming(
                    paragraphIndex: bound.index,
                    startFraction: min(1, max(0, Double(bound.startSample) / totalSamples)),
                    endFraction: idx == paragraphSampleBounds.count - 1
                        ? 1.0
                        : min(1, max(0, Double(bound.endSample) / totalSamples))
                )
            }
            if !recordedTimings.isEmpty {
                onParagraphTimings?(recordedTimings)
            }
        }

        let totalElapsed = max(0.05, Date().timeIntervalSince(startedAt))
        let totalAudio = Double(sampleCount) / Double(sampleRate)
        let activeRTFx = (newlySynthesizedAudioSeconds > 0 && activeInferenceElapsedSeconds >= 0.05)
            ? (newlySynthesizedAudioSeconds / activeInferenceElapsedSeconds)
            : (totalAudio / totalElapsed)
        if newlySynthesizedAudioSeconds > 0 && activeInferenceElapsedSeconds >= 0.05 {
            Self.recordCalibration(
                // Only newly synthesised chars: whole-text chars against
                // resumed-run audio skewed chars/sec calibration.
                charCount: newlySynthesizedChars,
                audioSeconds: newlySynthesizedAudioSeconds,
                elapsedSeconds: activeInferenceElapsedSeconds,
                precision: activePrecision
            )
        }
        progress(chunkTotal, chunkTotal)
        onDetailedProgress?(GenerationProgress(
            fraction: 1.0, chunkDone: chunkTotal, chunkTotal: chunkTotal,
            generatedAudioSeconds: totalAudio, estimatedTotalAudioSeconds: totalAudio,
            elapsedSeconds: totalElapsed, etaSeconds: 0, speedRTFx: activeRTFx
        ))

        try rawHandle.close()
        let finalPeak = peak
        let finalSampleCount = sampleCount
        let timingsToCache = recordedTimings
        // Every generated chapter is saved durably, including
        // mixed-voice renders (voice changed mid-generation): those
        // previously skipped the cache entirely, returned only a
        // temp WAV that callers delete, and regenerated from scratch
        // next time. A mixed render is keyed by its ordered
        // per-paragraph voice sequence on top of the base fingerprint
        // — never under the initial or final voice alone, which
        // would mislabel the other paragraphs' audio. A later run
        // whose voice is stable from the start uses the base key and
        // regenerates once under that voice; the mixed copy remains
        // saved (bounded LRU) rather than discarded.
        let orderedVoiceKeys = (0..<paragraphs.count).map {
            paragraphVoiceKeys[$0] ?? GenerationStorage.voiceKey(for: initialVoice)
        }
        let finalVoiceChanged = voiceProvider.map {
            GenerationStorage.voiceKey(for: $0()) != GenerationStorage.voiceKey(for: initialVoice)
        } ?? false
        let durableCacheURL: URL
        if mixedVoice || finalVoiceChanged {
            durableCacheURL = Self.synthesisCacheURL(forKeyMaterial:
                "mixed-v1|\(cacheURL.lastPathComponent)|\(orderedVoiceKeys.joined(separator: ">"))")
        } else {
            durableCacheURL = cacheURL
        }
        let protectedCacheURLs = activeTempURLs.union([durableCacheURL])
        let disclosureVoiceName = clonedVoiceNameUsed
        let wavURL = try await Task.detached(priority: .userInitiated) {
            let outURL = try Self.wavFile(
                fromRawFloatFile: rawURL,
                sampleCount: finalSampleCount,
                peak: finalPeak,
                sampleRate: sampleRate
            )
            // Disclose before cache population so cache hits, chapter
            // WAV fallbacks, and mixed-voice results all carry
            // provenance even when a later caller checks only the
            // final/current voice.
            if let disclosureVoiceName {
                CloneSafety.addingDisclosure(toFileAt: outURL, voiceName: disclosureVoiceName)
            }
            let cachedDurably = Self.storeInSynthesisCache(
                fileAt: outURL,
                cacheURL: durableCacheURL,
                timings: timingsToCache,
                excluding: protectedCacheURLs)
            if cachedDurably {
                if discardCheckpointOnSuccess {
                    checkpointStore.remove(identity: resolvedCheckpointID)
                }
            } else {
                // Never discard the checkpoint when the durable copy
                // failed: it is the only remaining record of the
                // generated paragraphs, and a retry restitches from
                // it without re-synthesis. The temp WAV returned to
                // the caller is still valid for immediate promotion
                // (e.g. offline chapter M4A save).
                Self.logError("Could not save generated audio to the durable cache; keeping generation checkpoint for instant retry.")
            }
            return outURL
        }.value
        return (wavURL, false)
    }

    func discardCheckpoint(identity: String) {
        GenerationCheckpointStore().remove(identity: identity)
    }

    /// Synthesizes one paragraph and returns raw 24 kHz samples.
    /// Incomplete paragraphs are not checkpointed; a cancel restarts that paragraph only.
    private func synthesizeParagraphSamples(
        text: String,
        voice: VoiceProfile,
        manager: PocketTtsManager,
        temperature: Float,
        estimatedAudioSeconds: Double,
        resolvedClonedVoiceData: PocketTtsVoiceData? = nil
    ) async throws -> [Float] {
        // Per-paragraph boundary: a long chapter that started in the
        // foreground must stop submitting GPU work once backgrounded;
        // completed paragraphs are checkpointed and resume later.
        try ensureInferenceAllowed()
        let firstFrameLimit = GenerationThermalPolicy.watchdogTimeoutSeconds(estimatedAudioSeconds: estimatedAudioSeconds)
        let stallLimit = GenerationThermalPolicy.stalledStreamSeconds
        let watchdogBox = StallClock()
        let cancelBox = WatchdogCancelBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[Float], Error>) in
                MainActor.assumeIsolated {
                    let state = ParagraphWatchdogState(cancelBox: cancelBox, continuation: continuation)

                    cancelBox.set {
                        Task { @MainActor in
                            state.resolve(.failure(CancellationError()))
                        }
                    }

                    if Task.isCancelled {
                        state.resolve(.failure(CancellationError()))
                        return
                    }

                    let consumerID = UUID()
                    let consumerTask = Task { @MainActor in
                        defer {
                            self.pendingStreamCleanups.removeValue(forKey: consumerID)
                        }
                        var samples: [Float] = []
                        do {
                            let stream: AsyncThrowingStream<PocketTtsSynthesizer.AudioFrame, Error>
                            switch voice.usesCloneConditioning {
                            case false:
                                let presetID = voice.presetID ?? PresetVoices.defaultVoice.presetID ?? "alba"
                                try self.ensureInferenceAllowed()
                                stream = try await manager.synthesizeStreaming(
                                    text: text,
                                    voice: presetID,
                                    temperature: temperature,
                                    maxTokensPerChunk: PocketTtsConstants.preferredTokensPerChunk
                                )
                            case true:
                                let voiceData: PocketTtsVoiceData
                                if let resolvedClonedVoiceData {
                                    voiceData = resolvedClonedVoiceData
                                } else {
                                    let loaded = try await Task.detached(priority: .userInitiated) {
                                        try Self.loadClonedVoiceData(for: voice, using: manager)
                                    }.value
                                    guard Self.isValidClonedVoiceData(loaded) else {
                                        throw EngineError.cloneFailed("Saved voice data looks corrupted. Replace the sample in Voices to re-clone.")
                                    }
                                    voiceData = loaded
                                }
                                try Task.checkCancellation()
                                try self.ensureInferenceAllowed()
                                stream = try await manager.synthesizeStreaming(
                                    text: text,
                                    voiceData: voiceData,
                                    temperature: temperature,
                                    maxTokensPerChunk: PocketTtsConstants.preferredTokensPerChunk
                                )
                            }
                            try Task.checkCancellation()
                            if watchdogBox.wasTripped {
                                state.resolve(.failure(EngineError.timedOut(
                                    "Generation stopped responding. Progress is saved — retry or enable Compatibility mode in Settings."
                                )))
                                return
                            }
                            for try await frame in stream {
                                try Task.checkCancellation()
                                if watchdogBox.wasTripped {
                                    state.resolve(.failure(EngineError.timedOut(
                                        "Generation stopped responding. Progress is saved — retry or enable Compatibility mode in Settings."
                                    )))
                                    return
                                }
                                watchdogBox.recordFrame()
                                samples.append(contentsOf: frame.samples)
                            }
                            // Long/streaming path bypassed FluidAudio's
                            // de-ess/rumble chain (streaming API has no
                            // deEss): apply parity DSP here so live,
                            // checkpoint and saved audio match preview.
                            state.resolve(.success(
                                AudioProcessing.deEssAndRumble(samples)))
                        } catch is CancellationError {
                            state.resolve(.failure(CancellationError()))
                        } catch {
                            if watchdogBox.wasTripped {
                                state.resolve(.failure(EngineError.timedOut(
                                    "Generation stopped responding. Progress is saved — retry or enable Compatibility mode in Settings."
                                )))
                            } else {
                                state.resolve(.failure(error))
                            }
                        }
                    }
                    self.pendingStreamCleanups[consumerID] = consumerTask

                    let watchdogTask = Task { @MainActor in
                        while !Task.isCancelled {
                            try? await Task.sleep(nanoseconds: 1_000_000_000)
                            guard !Task.isCancelled else { return }
                            let (idle, sawFrame) = watchdogBox.snapshot()
                            let limit = sawFrame ? stallLimit : firstFrameLimit
                            if idle >= limit {
                                watchdogBox.markTripped()
                                state.resolve(.failure(EngineError.timedOut(
                                    "Generation stopped responding after \(Int(limit))s. Progress is saved — retry or enable Compatibility mode in Settings."
                                )))
                                return
                            }
                        }
                    }

                    state.start(consumer: consumerTask, watchdog: watchdogTask)
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }

    nonisolated private static func emitFrames(_ samples: [Float], onFrame: (([Float]) -> Void)?) {
        guard let onFrame, !samples.isEmpty else { return }
        let frameSize = max(1, PocketTtsConstants.samplesPerFrame)
        var offset = 0
        while offset < samples.count {
            let end = min(samples.count, offset + frameSize)
            onFrame(Array(samples[offset..<end]))
            offset = end
        }
    }

    nonisolated static func friendlyMessage(for error: Error) -> String {
        if let engineError = error as? EngineError { return engineError.localizedDescription }
        if let urlError = error as? URLError,
           [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost].contains(urlError.code) {
            return EngineError.networkUnavailable.localizedDescription
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError {
            return "Not enough free storage for the speech model. Free up space and try again."
        }
        if BackgroundSynthesisPolicy.isBackgroundGPUError(error) {
            return BackgroundSynthesisPolicy.pausedMessage
        }
        if ModelLevelFailure.isModelLevel(error) {
            // Diagnostic chain goes to the log, never the error card:
            // the raw E5RT dump filled the reader and told the user
            // nothing actionable.
            Self.logError(ModelLevelFailure.diagnosticDescription(for: error))
            return "The speech model hit a problem. Pocket Reader will retry with a fresh model, then Compatibility mode, then Compact int8. Your generated audio is saved."
        }
        return "Something went wrong generating speech. Please try again; if it keeps happening, enable Compatibility mode in Settings."
    }

    nonisolated static func isNonRetryableDownloadError(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 5 {
            if nsError.domain == NSCocoaErrorDomain,
               nsError.code == NSFileWriteOutOfSpaceError {
                return true
            }
            if nsError.domain == NSURLErrorDomain,
               [NSURLErrorBadURL, NSURLErrorUnsupportedURL,
                NSURLErrorUserAuthenticationRequired,
                NSURLErrorUserCancelledAuthentication,
                NSURLErrorBadServerResponse,
                NSURLErrorFileDoesNotExist].contains(nsError.code) {
                return true
            }
            for value in nsError.userInfo.values {
                if let status = value as? Int, (400...499).contains(status) {
                    return true
                }
                if let response = value as? HTTPURLResponse,
                   (400...499).contains(response.statusCode) {
                    return true
                }
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    nonisolated static func freeStorageBytes() -> Int64? {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    nonisolated private static let logger = Logger(subsystem: "com.vignesh.pocketvoice", category: "TTSEngine")

    nonisolated static func logError(_ message: String) {
        logger.error("\(message, privacy: .private)")
        var log = UserDefaults.standard.stringArray(forKey: "recentErrors") ?? []
        log.append("\(Date().formatted(date: .abbreviated, time: .shortened)): \(message)")
        UserDefaults.standard.set(Array(log.suffix(20)), forKey: "recentErrors")
    }

    nonisolated static func wavFile(
        fromRawFloatFile rawURL: URL,
        sampleCount: Int,
        peak: Float,
        sampleRate: Int,
        prefix: String = "long"
    ) throws -> URL {
        let dataBytes = sampleCount * 2
        guard sampleRate > 0,
              let riffSize = UInt32(exactly: 36 + dataBytes),
              let dataSize = UInt32(exactly: dataBytes),
              let rate32 = UInt32(exactly: sampleRate),
              let byteRate = UInt32(exactly: sampleRate * 2) else {
            throw EngineError.generationFailed("Generated audio exceeds WAV size limit.")
        }
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString).wav")
        FileManager.default.createFile(atPath: wavURL.path, contents: nil)
        var succeeded = false
        defer {
            if !succeeded {
                try? FileManager.default.removeItem(at: wavURL)
            }
        }
        let reader = try FileHandle(forReadingFrom: rawURL)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: wavURL)
        defer { try? writer.close() }
        var header = Data(capacity: 44)
        func append32(_ v: UInt32) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { header.append(contentsOf: $0) }
        }
        func append16(_ v: UInt16) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { header.append(contentsOf: $0) }
        }
        header.append(Data("RIFF".utf8))
        append32(riffSize)
        header.append(Data("WAVEfmt ".utf8))
        append32(16)
        append16(1)
        append16(1)
        append32(rate32)
        append32(byteRate)
        append16(2)
        append16(16)
        header.append(Data("data".utf8))
        append32(dataSize)
        try writer.write(contentsOf: header)
        let gain: Float = (peak.isFinite && peak > 0.99) ? 0.99 / peak : 1
        // Gentle 12 ms raised-cosine fade-in / fade-out prevents boundary clicks.
        let fadeSamples = min(sampleCount / 4, max(0, sampleRate * 12 / 1000))
        var writtenSamples = 0
        var remainder = Data()
        while let chunk = try reader.read(upToCount: 262_144), !chunk.isEmpty {
            let combined: Data
            if remainder.isEmpty {
                combined = chunk
            } else {
                var merged = remainder
                merged.append(chunk)
                remainder.removeAll(keepingCapacity: true)
                combined = merged
            }
            let floatCount = combined.count / 4
            let consumed = floatCount * 4
            if consumed < combined.count {
                remainder = combined.subdata(in: consumed..<combined.count)
            }
            guard floatCount > 0 else { continue }
            var pcm = [UInt8](repeating: 0, count: floatCount * 2)
            combined.withUnsafeBytes { rawBytes in
                for i in 0..<floatCount {
                    let bits = rawBytes.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                    var sample = Float(bitPattern: bits)
                    let globalIndex = writtenSamples + i
                    if fadeSamples > 0 {
                        if globalIndex < fadeSamples {
                            let phase = Double(globalIndex) / Double(fadeSamples)
                            sample *= Float(0.5 - 0.5 * cos(Double.pi * phase))
                        } else if globalIndex >= sampleCount - fadeSamples {
                            let remaining = sampleCount - 1 - globalIndex
                            let phase = Double(max(0, remaining)) / Double(fadeSamples)
                            sample *= Float(0.5 - 0.5 * cos(Double.pi * phase))
                        }
                    }
                    let scaled = sample.isFinite ? max(-1, min(1, sample * gain)) : 0
                    let value = UInt16(bitPattern: Int16(scaled * 32_767))
                    pcm[i * 2] = UInt8(value & 0xFF)
                    pcm[i * 2 + 1] = UInt8(value >> 8)
                }
            }
            writtenSamples += floatCount
            try writer.write(contentsOf: Data(pcm))
        }
        guard writtenSamples == sampleCount else {
            // Header must never declare more samples than were written
            // (truncated raw file).
            throw EngineError.generationFailed("Generated audio was truncated before it could be saved. Please retry.")
        }
        try writer.close()
        succeeded = true
        return wavURL
    }

    /// Clones a voice from a reference recording (first 10 s used by the encoder)
    /// and saves the resulting voice data to `voiceDataURL` for reuse across launches.
    func cloneVoice(referenceURL: URL, savingTo voiceDataURL: URL) async throws {
        try await withInferenceGate {
            try await self.cloneVoiceLocked(referenceURL: referenceURL, savingTo: voiceDataURL)
        }
    }

    private func cloneVoiceLocked(referenceURL: URL, savingTo voiceDataURL: URL) async throws {
        let manager = try await requireManager()
        try Task.checkCancellation()
        activeOperations += 1
        idleUnloadTask?.cancel()
        defer {
            activeOperations = max(0, activeOperations - 1)
            if activeOperations == 0 && modelState == .ready {
                scheduleIdleUnload()
            }
        }
        try ensureInferenceAllowed()
        let voiceData = try await runInferenceWithTimeout(
            seconds: 60.0,
            timeoutMessage: "Voice cloning stopped responding after 60s. Try a shorter, clearer 5–10 second sample."
        ) {
            try await manager.cloneVoice(from: referenceURL)
        }
        guard Self.isValidClonedVoiceData(voiceData) else {
            throw EngineError.cloneFailed("Voice encoding produced invalid audio data. Try recording or uploading a clearer 5–10 second sample.")
        }
        try await Task.detached(priority: .userInitiated) {
            try manager.saveClonedVoice(voiceData, to: voiceDataURL)
        }.value
        Self.invalidateFileFingerprintMemo(for: voiceDataURL)
    }

    enum EngineError: LocalizedError {
        case emptyText
        case emptyAudio
        case missingVoiceData
        case modelUnavailable(String)
        case insufficientStorage(String)
        case networkUnavailable
        case generationFailed(String)
        case timedOut(String)
        case thermalPaused(String)
        case cloneFailed(String)
        case importFailed(String)
        case backgroundPaused(String)

        var errorDescription: String? {
            switch self {
            case .emptyText:
                return "Enter some text first."
            case .emptyAudio:
                return "No audio was generated. Try again with different text."
            case .missingVoiceData:
                return "This cloned voice's data file is missing. Please clone the voice again."
            case .insufficientStorage(let message):
                return message
            case .networkUnavailable:
                return "No internet connection. Check Wi-Fi and try again."
            case .generationFailed(let message):
                return "Speech generation failed: \(message)"
            case .timedOut(let message):
                return message
            case .thermalPaused(let message):
                return message
            case .cloneFailed(let message):
                return "Voice cloning failed: \(message)"
            case .importFailed(let message):
                return "Import failed: \(message)"
            case .modelUnavailable(let message):
                return "The on-device model isn't ready: \(message)"
            case .backgroundPaused(let message):
                return message
            }
        }
    }
}

extension TTSEngine.EngineError {
    var recoverySuggestion: String {
        switch self {
        case .insufficientStorage:
            return "Free up storage on this device, then retry."
        case .networkUnavailable:
            return "Check Wi-Fi, then retry."
        case .emptyText:
            return "Add some text first."
        case .emptyAudio:
            return "Try a different sample."
        case .missingVoiceData:
            return "Re-import the voice, then retry."
        case .generationFailed:
            return "Retry, or enable Compatibility mode in Settings if it keeps failing."
        case .timedOut:
            return "Your completed paragraphs are saved. Retry to resume, or enable Compatibility mode in Settings."
        case .thermalPaused:
            return "Let your device cool down, then retry to resume from the last saved paragraph."
        case .cloneFailed:
            return "Check the sample (clear speech, 5–10 seconds) and retry."
        case .importFailed:
            return "Try a different file or link."
        case .modelUnavailable:
            return "Retry the model download on Wi-Fi, or enable Compatibility mode in Settings."
        case .backgroundPaused:
            return "Return to Pocket Reader to resume generation; saved audio keeps playing meanwhile."
        }
    }
}

private final class DownloadProgressThrottle: @unchecked Sendable {
    struct Update: Sendable {
        var fraction: Double
        var label: String
    }

    private let lock = NSLock()
    private var lastFraction: Double = -1
    private var lastLabel: String = ""
    private var lastTime: TimeInterval = 0

    func nextUpdate(from progress: DownloadProgress) -> Update? {
        let rawFraction = progress.fractionCompleted.isFinite ? progress.fractionCompleted : 0
        let clamped = max(0, min(1, rawFraction))
        let label: String
        switch progress.phase {
        case .listing:
            label = "Checking model files…"
        case .downloading(let completed, let total):
            if total > 0 {
                label = "Downloading model (\(min(completed, total))/\(total))…"
            } else {
                label = "Downloading the speech model…"
            }
        case .compiling(let modelName):
            label = "Preparing \(modelName)…"
        }

        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        defer { lock.unlock() }
        let phaseChanged = label != lastLabel
        let movedEnough = abs(clamped - lastFraction) >= 0.01
        let timedEnough = (now - lastTime) >= 0.1
        let isTerminal = clamped >= 1.0 && lastFraction < 1.0
        guard phaseChanged || isTerminal || (movedEnough && timedEnough) else {
            return nil
        }
        lastFraction = clamped
        lastLabel = label
        lastTime = now
        return Update(fraction: clamped, label: label)
    }
}

final class StallClock: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEventTime: TimeInterval = ProcessInfo.processInfo.systemUptime
    private var sawFrame = false
    private var tripped = false

    func recordFrame() {
        lock.lock()
        lastEventTime = ProcessInfo.processInfo.systemUptime
        sawFrame = true
        lock.unlock()
    }

    func snapshot() -> (idleSeconds: Double, sawFrame: Bool) {
        lock.lock()
        let idle = ProcessInfo.processInfo.systemUptime - lastEventTime
        let frame = sawFrame
        lock.unlock()
        return (idle, frame)
    }

    func markTripped() {
        lock.lock()
        tripped = true
        lock.unlock()
    }

    var wasTripped: Bool {
        lock.lock()
        let value = tripped
        lock.unlock()
        return value
    }
}

private final class WatchdogCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable () -> Void)?
    private var didCancel = false

    func set(_ handler: @escaping @Sendable () -> Void) {
        lock.lock()
        let shouldFire = didCancel
        self.handler = shouldFire ? nil : handler
        lock.unlock()
        if shouldFire { handler() }
    }

    func clear() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        didCancel = true
        let pending = handler
        handler = nil
        lock.unlock()
        pending?()
    }
}

@MainActor
private final class ParagraphWatchdogState {
    private var resolved = false
    private var consumerTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private let cancelBox: WatchdogCancelBox
    private let continuation: CheckedContinuation<[Float], Error>

    init(cancelBox: WatchdogCancelBox, continuation: CheckedContinuation<[Float], Error>) {
        self.cancelBox = cancelBox
        self.continuation = continuation
    }

    func start(consumer: Task<Void, Never>, watchdog: Task<Void, Never>) {
        if resolved {
            consumer.cancel()
            watchdog.cancel()
            return
        }
        consumerTask = consumer
        watchdogTask = watchdog
    }

    func resolve(_ result: Result<[Float], Error>) {
        guard !resolved else { return }
        resolved = true
        cancelBox.clear()
        consumerTask?.cancel()
        watchdogTask?.cancel()
        consumerTask = nil
        watchdogTask = nil
        continuation.resume(with: result)
    }
}

private extension TTSEngine {
    func runInferenceWithTimeout<T>(
        seconds: Double,
        timeoutMessage: String,
        _ operation: @escaping @MainActor () async throws -> T
    ) async throws -> T {
        let cancelBox = WatchdogCancelBox()
        let stateBox = TimeoutContinuationBox<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                MainActor.assumeIsolated {
                    stateBox.install(continuation: continuation, cancelBox: cancelBox)
                    cancelBox.set {
                        Task { @MainActor in
                            stateBox.resolve(.failure(CancellationError()))
                        }
                    }
                    if Task.isCancelled {
                        stateBox.resolve(.failure(CancellationError()))
                        return
                    }
                    let consumerID = UUID()
                    let consumerTask = Task { @MainActor in
                        defer {
                            self.pendingStreamCleanups.removeValue(forKey: consumerID)
                            if self.pendingStreamCleanups.isEmpty {
                                self.inferencePoisoned = false
                            }
                        }
                        do {
                            let value = try await operation()
                            stateBox.resolve(.success(value))
                        } catch {
                            stateBox.resolve(.failure(error))
                        }
                    }
                    self.pendingStreamCleanups[consumerID] = consumerTask
                    let watchdogTask = Task { @MainActor in
                        try? await Task.sleep(nanoseconds: UInt64(max(1.0, seconds) * 1_000_000_000))
                        guard !Task.isCancelled else { return }
                        self.inferencePoisoned = true
                        stateBox.resolve(.failure(EngineError.timedOut(timeoutMessage)))
                    }
                    stateBox.start(consumer: consumerTask, watchdog: watchdogTask)
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
    }
}

@MainActor
private final class TimeoutContinuationBox<T> {
    private var resolved = false
    private var consumerTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var cancelBox: WatchdogCancelBox?
    private var continuation: CheckedContinuation<T, Error>?

    func install(continuation: CheckedContinuation<T, Error>, cancelBox: WatchdogCancelBox) {
        self.continuation = continuation
        self.cancelBox = cancelBox
    }

    func start(consumer: Task<Void, Never>, watchdog: Task<Void, Never>) {
        if resolved {
            consumer.cancel()
            watchdog.cancel()
            return
        }
        consumerTask = consumer
        watchdogTask = watchdog
    }

    func resolve(_ result: Result<T, Error>) {
        guard !resolved else { return }
        resolved = true
        cancelBox?.clear()
        consumerTask?.cancel()
        watchdogTask?.cancel()
        consumerTask = nil
        watchdogTask = nil
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}

