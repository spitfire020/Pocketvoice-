import CryptoKit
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
        didSet { UserDefaults.standard.set(expressiveness.rawValue, forKey: Self.expressivenessDefaultsKey) }
    }
    private(set) var useCompatibilityComputeUnits: Bool
    private(set) var isBackgroundCPUMode = false

    @ObservationIgnored private var manager: PocketTtsManager?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var idleUnloadTask: Task<Void, Never>?
    @ObservationIgnored private var warmUpTask: Task<Void, Never>?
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
        warmUpTask?.cancel()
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
        prepareTask?.cancel()
        prepareTask = nil
        downloadProgress = nil
        downloadPhaseText = ""
        if modelState != .ready {
            modelState = .notPrepared
        }
    }

    /// Toggles ANE-free compute units (CPU/GPU for FlowLM/decoder, CPU for Mimi).
    func setCompatibilityComputeUnits(_ enabled: Bool) async {
        guard enabled != useCompatibilityComputeUnits else { return }
        switchGeneration += 1
        let generation = switchGeneration
        useCompatibilityComputeUnits = enabled
        UserDefaults.standard.set(enabled, forKey: Self.compatDefaultsKey)
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        cancelAllBackgroundJobs()
        await inferenceTail?.value
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return }
        guard drained else {
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return
        }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        await prepare()
    }

    /// Switches model precision (Compact int8 / Full fp16), persisting the
    /// choice. Both packs may stay on disk; switching back needs no download.
    func setPrecision(_ newPrecision: ModelPrecision) async {
        guard newPrecision != precision else {
            if modelState != .ready { await prepare() }
            return
        }
        switchGeneration += 1
        let generation = switchGeneration
        precision = newPrecision
        UserDefaults.standard.set(newPrecision.rawValue, forKey: Self.precisionDefaultsKey)
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        cancelAllBackgroundJobs()
        await inferenceTail?.value
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return }
        guard drained else {
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return
        }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        refreshDownloadedLanguages()
        await prepare()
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
        await inferenceTail?.value
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return false }
        guard drained else {
            manager = nil
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return false
        }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        await prepare()
        return modelState == .ready
    }

    /// Temporarily forces CPU-only compute units for `BGProcessingTask` runs
    /// without persisting the setting, avoiding background Metal GPU denials.
    func setBackgroundCPUMode(_ enabled: Bool) async {
        guard enabled != isBackgroundCPUMode else { return }
        switchGeneration += 1
        let generation = switchGeneration
        isBackgroundCPUMode = enabled
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        cancelAllBackgroundJobs()
        await inferenceTail?.value
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return }
        guard drained else {
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return
        }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
    }

    private func cancelAllBackgroundJobs() {
        let cancels = Array(activeBackgroundCancels.values)
        activeBackgroundCancels.removeAll()
        for cancel in cancels {
            cancel()
        }
    }

    private static func cacheRootKey(for precision: ModelPrecision, language: SpeechLanguage) -> String {
        language == .english
            ? "cachedModelRoot_\(precision.rawValue)"
            : "cachedModelRoot_\(precision.rawValue)_\(language.rawValue)"
    }

    private static func isModelCached(for precision: ModelPrecision, language: SpeechLanguage) -> Bool {
        guard let rootPath = UserDefaults.standard.string(forKey: cacheRootKey(for: precision, language: language)) else {
            return false
        }
        let marker = precision == .compact ? "flowlm_stepv2.mlmodelc" : "flowlm_step.mlmodelc"
        return FileManager.default.fileExists(atPath: URL(fileURLWithPath: rootPath).appendingPathComponent(marker).path)
    }

    func isLanguageCached(_ lang: SpeechLanguage) -> Bool {
        Self.isModelCached(for: precision, language: lang)
    }

    private func refreshDownloadedLanguages() {
        var found: Set<SpeechLanguage> = []
        for lang in SpeechLanguage.allCases where Self.isModelCached(for: precision, language: lang) {
            found.insert(lang)
        }
        downloadedLanguages = found
    }

    /// Switches the active speech language pack and optionally loads/downloads it immediately.
    func setLanguage(_ newLanguage: SpeechLanguage, autoPrepare: Bool = true) async {
        guard newLanguage != language else {
            if autoPrepare && modelState != .ready { await prepare() }
            return
        }
        switchGeneration += 1
        let generation = switchGeneration
        language = newLanguage
        UserDefaults.standard.set(newLanguage.rawValue, forKey: SpeechLanguage.defaultsKey)
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        cancelAllBackgroundJobs()
        await inferenceTail?.value
        let drained = await awaitPendingStreamCleanup(maxWaitSeconds: 4.0)
        guard generation == switchGeneration else { return }
        guard drained else {
            modelState = .failed("The previous generation is still finishing on-device. Wait a moment and retry, or restart Pocket Reader.")
            return
        }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        refreshDownloadedLanguages()
        if autoPrepare {
            await prepare()
        }
    }

    /// Opt-in download for an extra language pack (also makes it active).
    func downloadLanguage(_ target: SpeechLanguage) async {
        await setLanguage(target, autoPrepare: true)
    }

    /// Removes a downloaded non-English language pack from disk to reclaim storage.
    func deleteLanguage(_ target: SpeechLanguage) async {
        guard target != .english else { return }
        let key = Self.cacheRootKey(for: precision, language: target)
        let storedPath = UserDefaults.standard.string(forKey: key)
        if language == target {
            await setLanguage(.english, autoPrepare: false)
        }
        if let storedPath {
            let url = URL(fileURLWithPath: storedPath)
            // Safety check: only delete directories inside the app's Application Support / Caches model trees.
            if url.path.contains("pocket-tts") || url.path.contains("FluidAudio") || url.path.contains("/Models/") {
                try? FileManager.default.removeItem(at: url)
            }
        }
        UserDefaults.standard.removeObject(forKey: key)
        refreshDownloadedLanguages()
    }

    /// Downloads (first launch) and loads the active Pocket TTS language model.
    /// Safe to call repeatedly; concurrent calls await the same in-flight task.
    func prepare() async {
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

        let task = Task { @MainActor in
            defer {
                if generation == self.switchGeneration {
                    self.prepareTask = nil
                }
            }
            let throttle = DownloadProgressThrottle()
            do {
                if !Self.isModelCached(for: selectedPrecision, language: selectedLanguage),
                   let freeBytes = Self.freeStorageBytes() {
                    let requiredBytes = Int64(selectedLanguage.approximateMB + 200) * 1_000_000
                    if freeBytes < requiredBytes {
                        throw EngineError.insufficientStorage("Not enough free storage to download the \(selectedLanguage.displayName) pack (needs \(selectedLanguage.sizeLabel) plus headroom; \(freeBytes / 1_000_000) MB free). Free up space and try again.")
                    }
                }
                let computeUnits: PocketTtsComputeUnits = bgCPUMode
                    ? .uniform(.cpuOnly)
                    : (useCompat ? .avoidNeuralEngine : .default)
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
                var languageRoot: URL?
                for attempt in 0..<3 {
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
                        let nsError = error as NSError
                        let isOutOfSpace = nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError
                        let isClientHTTP = nsError.domain == NSURLErrorDomain && (400...499).contains(nsError.code)
                        if attempt == 2 || isOutOfSpace || isClientHTTP { throw error }
                        try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 2_000_000_000)
                    }
                }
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
                try await manager.initialize()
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

    nonisolated static var synthesisCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SynthesisCache", isDirectory: true)
    }

    nonisolated static func synthesisCacheBytes() -> Int64 {
        let dir = synthesisCacheDirectory
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        return items.reduce(0) { sum, item in
            sum + Int64((try? item.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    nonisolated static func clearSynthesisCache() {
        try? FileManager.default.removeItem(at: synthesisCacheDirectory)
    }

    nonisolated private static func pruneSynthesisCacheIfNeeded() {
        let dir = synthesisCacheDirectory
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = items.map { url in
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url, Int64(vals?.fileSize ?? 0), vals?.contentModificationDate ?? .distantPast)
        }
        var total = entries.reduce(0) { $0 + $1.size }
        guard total > maxCacheBytes else { return }
        entries.sort { $0.date < $1.date }
        for entry in entries {
            guard total > maxCacheBytes else { break }
            try? FileManager.default.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    nonisolated static func synthesisCacheURL(
        text: String,
        voice: VoiceProfile,
        precision: ModelPrecision,
        expressiveness: Expressiveness,
        normalized: Bool,
        language: SpeechLanguage = .english
    ) -> URL {
        let temperature = effectiveTemperature(for: expressiveness, language: language, isCloned: voice.isCloned)
        let tempTag = String(format: "%.2f", temperature)
        let voiceKey: String
        if voice.isCloned {
            let parts = [voice.voiceDataFilename, voice.referenceFilename].compactMap { name -> String? in
                guard let name, !name.isEmpty else { return nil }
                let fileURL = AppDirectories.voices.appendingPathComponent(name)
                let vals = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let size = vals?.fileSize ?? 0
                let mtime = Int(vals?.contentModificationDate?.timeIntervalSince1970 ?? 0)
                return "\(name):\(size):\(mtime)"
            }
            voiceKey = "\(voice.id.uuidString)|\(cloneCacheVersion)|\(voice.designedRecipe?.cacheKey ?? "")|\(parts.joined(separator: ","))"
        } else {
            voiceKey = voice.presetID ?? voice.id.uuidString
        }
        let langPrefix = language == .english ? "" : "\(language.rawValue)|"
        let digest = SHA256.hash(data: Data("\(langPrefix)\(precision.rawValue)|\(expressiveness.rawValue)|t\(tempTag)|\(normalized ? "n1" : "n0")|\(voiceKey)|\(text)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let dir = synthesisCacheDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AppDirectories.excludeFromBackup(dir)
        return dir.appendingPathComponent("\(hex).wav")
    }

    /// Validates that a cached WAV file is larger than a header, starts with RIFF/WAVE,
    /// contains a readable `data` chunk, and is not truncated below its declared payload length.
    nonisolated static func isValidCachedWAV(at url: URL) -> Bool {
        let totalSize = fileSize(at: url)
        guard totalSize > 44,
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4096), header.count >= 44 else { return false }
        let bytes = [UInt8](header)
        guard bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46, // "RIFF"
              bytes[8] == 0x57, bytes[9] == 0x41, bytes[10] == 0x56, bytes[11] == 0x45 // "WAVE"
        else { return false }
        func readUInt32LE(at offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }
        let riffSize = Int64(readUInt32LE(at: 4))
        if riffSize > 0 && totalSize < riffSize + 8 {
            return false
        }
        var offset = 12
        while offset + 8 <= bytes.count {
            let isData = bytes[offset] == 0x64 && bytes[offset + 1] == 0x61
                && bytes[offset + 2] == 0x74 && bytes[offset + 3] == 0x61
            let chunkSize = Int64(readUInt32LE(at: offset + 4))
            if isData {
                return chunkSize > 0 && totalSize >= Int64(offset + 8) + chunkSize
            }
            let step = Int64(offset) + 8 + chunkSize + (chunkSize & 1)
            if step <= Int64(offset) || step > Int64(Int.max) { return false }
            offset = Int(step)
        }
        return false
    }

    nonisolated private static func timingsCacheURL(for wavCacheURL: URL) -> URL {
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

    nonisolated private static func fileSize(at url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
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

    private func requireManager() async throws -> PocketTtsManager {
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

    nonisolated static let cloneCacheVersion = "v3"

    nonisolated static func cachedVoiceDataURL(
        for voiceID: UUID,
        language: SpeechLanguage,
        voicesDir: URL = AppDirectories.voices
    ) -> URL {
        voicesDir.appendingPathComponent("\(voiceID.uuidString)-voice-\(language.rawValue)-\(cloneCacheVersion).bin")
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
        let versionedURL = Self.cachedVoiceDataURL(for: voice.id, language: language)
        if FileManager.default.fileExists(atPath: versionedURL.path) {
            if let loaded = try? await Task.detached(priority: .userInitiated, operation: {
                try manager.loadClonedVoice(from: versionedURL)
            }).value,
               Self.isValidClonedVoiceData(loaded) {
                return loaded
            }
        }
        if let refName = voice.referenceFilename {
            let refURL = AppDirectories.voices.appendingPathComponent(refName)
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
                let fresh = try await manager.cloneVoice(from: tempURL)
                guard Self.isValidClonedVoiceData(fresh) else {
                    throw EngineError.cloneFailed("Voice encoding produced invalid audio data. Try recording or uploading a clearer 5–10 second sample.")
                }
                try? await Task.detached(priority: .utility) {
                    try manager.saveClonedVoice(fresh, to: versionedURL)
                }.value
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

    /// Synthesizes short speech (e.g. voice previews) and returns WAV data (24 kHz mono).
    func synthesize(
        text: String,
        voice: VoiceProfile,
        normalizeText: Bool = true,
        expressivenessOverride: Expressiveness? = nil
    ) async throws -> Data {
        try await withInferenceGate {
            try await self.synthesizeLocked(
                text: text,
                voice: voice,
                normalizeText: normalizeText,
                expressivenessOverride: expressivenessOverride
            )
        }
    }

    private func synthesizeLocked(
        text: String,
        voice: VoiceProfile,
        normalizeText: Bool = true,
        expressivenessOverride: Expressiveness? = nil
    ) async throws -> Data {
        let trimmed = prepareSpokenText(text, normalize: normalizeText, voice: voice)
        guard !trimmed.isEmpty else { throw EngineError.emptyText }
        let manager = try await requireManager()
        try Task.checkCancellation()
        let effectiveExp = expressivenessOverride ?? expressiveness
        let temperature = Self.effectiveTemperature(for: effectiveExp, language: language, isCloned: voice.isCloned)
        activeOperations += 1
        idleUnloadTask?.cancel()
        defer {
            activeOperations = max(0, activeOperations - 1)
            if activeOperations == 0 && modelState == .ready {
                scheduleIdleUnload()
            }
        }
        let timeoutSeconds = min(180.0, max(45.0, Double(trimmed.count) / 4.0 + 30.0))
        switch voice.kind {
        case .preset:
            let presetID = voice.presetID ?? PresetVoices.defaultVoice.presetID ?? "alba"
            return try await runInferenceWithTimeout(
                seconds: timeoutSeconds,
                timeoutMessage: "Speech synthesis stopped responding after \(Int(timeoutSeconds))s. Try again or enable Compatibility mode in Settings."
            ) {
                try await manager.synthesize(text: trimmed, voice: presetID, temperature: temperature)
            }
        case .cloned:
            let voiceData = try await resolveClonedVoiceData(for: voice, using: manager)
            return try await runInferenceWithTimeout(
                seconds: timeoutSeconds,
                timeoutMessage: "Speech synthesis stopped responding after \(Int(timeoutSeconds))s. Try again or enable Compatibility mode in Settings."
            ) {
                try await manager.synthesize(text: trimmed, voiceData: voiceData, temperature: temperature)
            }
        }
    }

    private func cachedResultIfValid(
        cacheURL: URL,
        checkpointID: String,
        progress: (Int, Int) -> Void,
        onDetailedProgress: ((GenerationProgress) -> Void)?,
        onParagraphTimings: (([ParagraphTiming]) -> Void)?
    ) -> (url: URL, fromCache: Bool)? {
        guard FileManager.default.fileExists(atPath: cacheURL.path) else { return nil }
        if Self.isValidCachedWAV(at: cacheURL) {
            if let cachedTimings = Self.loadTimings(from: Self.timingsCacheURL(for: cacheURL)) {
                onParagraphTimings?(cachedTimings)
            }
            progress(1, 1)
            onDetailedProgress?(GenerationProgress(
                fraction: 1, chunkDone: 1, chunkTotal: 1,
                generatedAudioSeconds: 0, estimatedTotalAudioSeconds: 0,
                elapsedSeconds: 0, etaSeconds: 0, speedRTFx: nil
            ))
            GenerationCheckpointStore().remove(identity: checkpointID)
            return (cacheURL, true)
        } else {
            try? FileManager.default.removeItem(at: cacheURL)
            try? FileManager.default.removeItem(at: Self.timingsCacheURL(for: cacheURL))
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
            language: language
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
            language: requestedLanguage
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
            language: activeLanguage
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

        let manifest = try await Task.detached(priority: .userInitiated) {
            try checkpointStore.prepare(
                identity: resolvedCheckpointID,
                textHash: textHash,
                chunkTotal: chunkTotal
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

        func appendSamples(_ samples: [Float]) throws {
            guard !samples.isEmpty else { return }
            for sample in samples where sample.isFinite {
                let mag = abs(sample)
                if mag > peak { peak = mag }
            }
            sampleCount += samples.count
            try samples.withUnsafeBufferPointer { (buffer: UnsafeBufferPointer<Float>) in
                try rawHandle.write(contentsOf: Data(buffer: buffer))
            }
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
                    try appendSamples(silenceSamples)
                }
                let start = sampleCount
                try appendSamples(samples)
                paragraphSampleBounds.append((index: index, startSample: start, endSample: sampleCount))
                emitProgress(done: index + 1, force: true)
            }
        }

        GenerationGuard.shared.acquireKeepAwake(reason: "tts-long")
        defer { GenerationGuard.shared.releaseKeepAwake(reason: "tts-long") }

        var mixedVoice = manifest.mixedVoice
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
            if GenerationStorage.voiceKey(for: paragraphVoice) != GenerationStorage.voiceKey(for: initialVoice) {
                mixedVoice = true
            }
            let paragraphTemp = Self.effectiveTemperature(
                for: activeExpressiveness,
                language: activeLanguage,
                isCloned: paragraphVoice.isCloned
            )
            let paragraphClonedData: PocketTtsVoiceData?
            if paragraphVoice.isCloned {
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
                try appendSamples(silenceSamples)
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
                    chunkTotal: chunkTotal
                )
            }.value
            completedRecords[index] = record
            try appendSamples(paragraphSamples)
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
                charCount: trimmed.count,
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
        let shouldCache = !mixedVoice && (voiceProvider == nil || GenerationStorage.voiceKey(for: voiceProvider?() ?? voice) == GenerationStorage.voiceKey(for: initialVoice))
        let wavURL = try await Task.detached(priority: .userInitiated) {
            let outURL = try Self.wavFile(
                fromRawFloatFile: rawURL,
                sampleCount: finalSampleCount,
                peak: finalPeak,
                sampleRate: sampleRate
            )
            if shouldCache {
                // Populate content-hash cache atomically (no RAM load), best-effort.
                let stagingURL = cacheURL.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
                do {
                    try FileManager.default.copyItem(at: outURL, to: stagingURL)
                    if Self.fileSize(at: stagingURL) > 44 {
                        if FileManager.default.fileExists(atPath: cacheURL.path) {
                            _ = try FileManager.default.replaceItemAt(cacheURL, withItemAt: stagingURL)
                        } else {
                            try FileManager.default.moveItem(at: stagingURL, to: cacheURL)
                        }
                        if !timingsToCache.isEmpty {
                            Self.saveTimings(timingsToCache, to: Self.timingsCacheURL(for: cacheURL))
                        }
                        Self.pruneSynthesisCacheIfNeeded()
                    } else {
                        try? FileManager.default.removeItem(at: stagingURL)
                    }
                } catch {
                    try? FileManager.default.removeItem(at: stagingURL)
                }
            }
            if discardCheckpointOnSuccess {
                checkpointStore.remove(identity: resolvedCheckpointID)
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
                            switch voice.kind {
                            case .preset:
                                let presetID = voice.presetID ?? PresetVoices.defaultVoice.presetID ?? "alba"
                                stream = try await manager.synthesizeStreaming(
                                    text: text,
                                    voice: presetID,
                                    temperature: temperature,
                                    maxTokensPerChunk: PocketTtsConstants.preferredTokensPerChunk
                                )
                            case .cloned:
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
                            state.resolve(.success(samples))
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

    static func friendlyMessage(for error: Error) -> String {
        if let engineError = error as? EngineError { return engineError.localizedDescription }
        if let urlError = error as? URLError,
           [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost].contains(urlError.code) {
            return EngineError.networkUnavailable.localizedDescription
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError {
            return "Not enough free storage for the speech model. Free up space and try again."
        }
        if ModelLevelFailure.isModelLevel(error) {
            return "The on-device speech model failed to compute (\(ModelLevelFailure.diagnosticDescription(for: error))). Pocket Reader will retry with a fresh model, Compatibility mode, then Compact int8."
        }
        return "\(error.localizedDescription) Please try again; if it keeps happening, enable Compatibility mode in Settings."
    }

    static func freeStorageBytes() -> Int64? {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    private static let logger = Logger(subsystem: "com.vignesh.pocketvoice", category: "TTSEngine")

    static func logError(_ message: String) {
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
                label = "Downloading the English model…"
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

