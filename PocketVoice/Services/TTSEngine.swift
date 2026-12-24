import CryptoKit
import Foundation
import FluidAudio
import Observation
#if canImport(UIKit)
import UIKit
#endif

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

    enum ModelState: Equatable {
        case notPrepared
        case preparing
        case loading
        case ready
        case failed(String)
    }

    @ObservationIgnored var pronunciationTransform: ((String) -> String)?
    private(set) var modelState: ModelState = .notPrepared
    /// Model download progress (0...1) while preparing; nil when unknown or not downloading.
    private(set) var downloadProgress: Double?
    private(set) var downloadPhaseText: String = "Preparing download…"
    private(set) var precision: ModelPrecision

    @ObservationIgnored private var manager: PocketTtsManager?
    @ObservationIgnored private var prepareTask: Task<Void, Never>?
    @ObservationIgnored private var idleUnloadTask: Task<Void, Never>?
    @ObservationIgnored private var warmUpTask: Task<Void, Never>?
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?
    @ObservationIgnored private var switchGeneration = 0
    @ObservationIgnored private var activeOperations = 0
    @ObservationIgnored private(set) var activeTempURLs: Set<URL> = []
    /// Unload the resident model after this long without synthesis.
    private static let idleUnloadSeconds: UInt64 = 180
    private static let maxCacheBytes: Int64 = 500_000_000

    private static let precisionDefaultsKey = "modelPrecision"

    var isReady: Bool { modelState == .ready }

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.precisionDefaultsKey)
        precision = saved.flatMap(ModelPrecision.init(rawValue:)) ?? .compact
        if UserDefaults.standard.bool(forKey: "ttsLoadAttemptPending") {
            precision = .compact
            UserDefaults.standard.set(ModelPrecision.compact.rawValue, forKey: Self.precisionDefaultsKey)
        }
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

    /// Switches between fp16 and int8 FlowLM weights and reloads the model.
    func setPrecision(_ newPrecision: ModelPrecision) async {
        guard newPrecision != precision else { return }
        switchGeneration += 1
        let generation = switchGeneration
        precision = newPrecision
        UserDefaults.standard.set(newPrecision.rawValue, forKey: Self.precisionDefaultsKey)
        warmUpTask?.cancel()
        warmUpTask = nil
        if let prepareTask {
            prepareTask.cancel()
            await prepareTask.value
        }
        guard generation == switchGeneration else { return }
        manager = nil
        downloadProgress = nil
        downloadPhaseText = "Preparing download…"
        modelState = .notPrepared
        await prepare()
    }

    private static func isModelCached(for precision: ModelPrecision) -> Bool {
        guard let rootPath = UserDefaults.standard.string(forKey: "cachedModelRoot_\(precision.rawValue)") else {
            return false
        }
        let marker = precision == .compact ? "flowlm_stepv2.mlmodelc" : "flowlm_step.mlmodelc"
        return FileManager.default.fileExists(atPath: URL(fileURLWithPath: rootPath).appendingPathComponent(marker).path)
    }

    /// Downloads (first launch) and loads the English Pocket TTS model.
    /// Safe to call repeatedly; concurrent calls await the same in-flight task.
    func prepare() async {
        if modelState == .ready { return }
        if let prepareTask {
            await prepareTask.value
            return
        }
        let selectedPrecision = precision
        modelState = .preparing
        downloadProgress = nil
        downloadPhaseText = "Checking model files…"

        let task = Task { @MainActor in
            defer { self.prepareTask = nil }
            let throttle = DownloadProgressThrottle()
            do {
                if !Self.isModelCached(for: selectedPrecision), let freeBytes = Self.freeStorageBytes() {
                    let requiredBytes = Int64(selectedPrecision.approximateMB + 200) * 1_000_000
                    if freeBytes < requiredBytes {
                        throw EngineError.insufficientStorage("Not enough free storage to download the \(selectedPrecision.shortTitle) model (needs about \(selectedPrecision.approximateMB) MB plus headroom; \(freeBytes / 1_000_000) MB free). Free up space\(selectedPrecision == .full ? " or switch to Compact (int8) in Settings" : "").")
                    }
                }
                let manager = PocketTtsManager(
                    language: .english,
                    precision: selectedPrecision.fluidPrecision
                )
                // Download first so progress can be shown; initialize() then loads from cache.
                // Retry transient network failures with backoff (2s, 4s).
                var languageRoot: URL?
                for attempt in 0..<3 {
                    try Task.checkCancellation()
                    do {
                        languageRoot = try await PocketTtsResourceDownloader.ensureModels(
                            language: .english,
                            precision: selectedPrecision.fluidPrecision
                        ) { [weak self] progress in
                            guard let update = throttle.nextUpdate(from: progress) else { return }
                            Task { @MainActor in
                                guard let self, self.modelState == .preparing else { return }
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
                    Self.deleteUnusedPrecisionPack(in: languageRoot, keeping: selectedPrecision)
                    UserDefaults.standard.set(languageRoot.path, forKey: "cachedModelRoot_\(selectedPrecision.rawValue)")
                }
                try Task.checkCancellation()
                self.downloadProgress = nil
                self.downloadPhaseText = "Loading CoreML models…"
                self.modelState = .loading
                UserDefaults.standard.set(true, forKey: "ttsLoadAttemptPending")
                try await manager.initialize()
                UserDefaults.standard.set(false, forKey: "ttsLoadAttemptPending")
                try Task.checkCancellation()
                self.manager = manager
                self.downloadPhaseText = ""
                self.modelState = .ready
                self.scheduleIdleUnload()
                // Warm up ANE/CoreML graphs so first user generation is fast.
                self.warmUpTask?.cancel()
                self.warmUpTask = Task { [weak self] in
                    _ = try? await manager.synthesize(text: "Hi.", voice: "alba")
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self, self.modelState == .ready, self.activeOperations == 0 else { return }
                        self.scheduleIdleUnload()
                    }
                }
            } catch is CancellationError {
                UserDefaults.standard.set(false, forKey: "ttsLoadAttemptPending")
                self.downloadProgress = nil
                self.downloadPhaseText = ""
                if self.modelState != .ready {
                    self.modelState = .notPrepared
                }
            } catch {
                UserDefaults.standard.set(false, forKey: "ttsLoadAttemptPending")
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
        warmUpTask?.cancel()
        warmUpTask = nil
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

    /// Removes the FlowLM variant for the precision not in use (~217 MB).
    private static func deleteUnusedPrecisionPack(in languageRoot: URL, keeping precision: ModelPrecision) {
        let unused = precision == .compact
            ? ["flowlm_step.mlmodelc", "flowlm_step_ane.mlmodelc"]
            : ["flowlm_stepv2.mlmodelc", "flowlm_stepv2_ane.mlmodelc"]
        for name in unused {
            try? FileManager.default.removeItem(at: languageRoot.appendingPathComponent(name))
        }
    }

    static var synthesisCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SynthesisCache", isDirectory: true)
    }

    static func synthesisCacheBytes() -> Int64 {
        let dir = synthesisCacheDirectory
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        return items.reduce(0) { sum, item in
            sum + Int64((try? item.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
    }

    static func clearSynthesisCache() {
        try? FileManager.default.removeItem(at: synthesisCacheDirectory)
    }

    private static func pruneSynthesisCacheIfNeeded() {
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

    private static func synthesisCacheURL(text: String, voice: VoiceProfile, precision: ModelPrecision) -> URL {
        let voiceKey = voice.presetID ?? voice.id.uuidString
        let digest = SHA256.hash(data: Data("\(precision.rawValue)|\(voiceKey)|\(text)".utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let dir = synthesisCacheDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(hex).wav")
    }

    private static func fileSize(at url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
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

    private func loadClonedVoiceData(for voice: VoiceProfile, using manager: PocketTtsManager) throws -> PocketTtsVoiceData {
        guard let filename = voice.voiceDataFilename else {
            throw EngineError.missingVoiceData
        }
        let url = AppDirectories.voices.appendingPathComponent(filename)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw EngineError.missingVoiceData
        }
        return try manager.loadClonedVoice(from: url)
    }

    /// Synthesizes short speech (e.g. voice previews) and returns WAV data (24 kHz mono).
    func synthesize(text: String, voice: VoiceProfile) async throws -> Data {
        let rawTrimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = (pronunciationTransform?(rawTrimmed) ?? rawTrimmed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EngineError.emptyText }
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

        switch voice.kind {
        case .preset:
            let presetID = voice.presetID ?? PresetVoices.defaultVoice.presetID ?? "alba"
            return try await manager.synthesize(text: trimmed, voice: presetID)
        case .cloned:
            let voiceData = try loadClonedVoiceData(for: voice, using: manager)
            return try await manager.synthesize(text: trimmed, voiceData: voiceData)
        }
    }

    /// Synthesizes short or long text in a single streaming pass so Mimi decoder
    /// state stays continuous, loudness is normalized once across the whole clip
    /// (avoiding per-chunk volume jumps), cloned voice data is loaded once, and
    /// task cancellation stops generation promptly.
    func synthesizeLong(
        text: String,
        voice: VoiceProfile,
        progress: @escaping (Int, Int) -> Void,
        onStreamStart: (() -> Bool)? = nil,
        onFrame: (([Float]) -> Void)? = nil
    ) async throws -> (url: URL, fromCache: Bool) {
        let rawTrimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = (pronunciationTransform?(rawTrimmed) ?? rawTrimmed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw EngineError.emptyText }
        let initialCacheURL = Self.synthesisCacheURL(text: trimmed, voice: voice, precision: precision)
        if FileManager.default.fileExists(atPath: initialCacheURL.path) {
            if Self.fileSize(at: initialCacheURL) > 44 {
                progress(1, 1)
                return (initialCacheURL, true)
            } else {
                try? FileManager.default.removeItem(at: initialCacheURL)
            }
        }
        let manager = try await requireManager()
        try Task.checkCancellation()
        let activePrecision = precision
        let cacheURL = Self.synthesisCacheURL(text: trimmed, voice: voice, precision: activePrecision)
        if FileManager.default.fileExists(atPath: cacheURL.path) {
            if Self.fileSize(at: cacheURL) > 44 {
                progress(1, 1)
                return (cacheURL, true)
            } else {
                try? FileManager.default.removeItem(at: cacheURL)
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

        let stream: AsyncThrowingStream<PocketTtsSynthesizer.AudioFrame, Error>
        switch voice.kind {
        case .preset:
            let presetID = voice.presetID ?? PresetVoices.defaultVoice.presetID ?? "alba"
            stream = try await manager.synthesizeStreaming(text: trimmed, voice: presetID)
        case .cloned:
            let voiceData = try loadClonedVoiceData(for: voice, using: manager)
            stream = try await manager.synthesizeStreaming(text: trimmed, voiceData: voiceData)
        }
        try Task.checkCancellation()

        let rawURL = FileManager.default.temporaryDirectory.appendingPathComponent("long-\(UUID().uuidString).f32")
        FileManager.default.createFile(atPath: rawURL.path, contents: nil)
        let rawHandle = try FileHandle(forWritingTo: rawURL)
        registerActiveTempURL(rawURL)
        defer {
            try? rawHandle.close()
            try? FileManager.default.removeItem(at: rawURL)
            unregisterActiveTempURL(rawURL)
        }
        var peak: Float = 0
        var sampleCount = 0
        var lastChunkIndex = -1
        var lastChunkCount = 1
        let streamEnabled = onStreamStart?() ?? (onFrame != nil)
        progress(0, 1)

        for try await frame in stream {
            try Task.checkCancellation()
            for sample in frame.samples where sample.isFinite {
                let mag = abs(sample)
                if mag > peak { peak = mag }
            }
            sampleCount += frame.samples.count
            try frame.samples.withUnsafeBufferPointer { buffer in
                try rawHandle.write(contentsOf: Data(buffer: buffer))
            }
            if streamEnabled {
                onFrame?(frame.samples)
            }
            if frame.chunkIndex != lastChunkIndex || frame.chunkCount != lastChunkCount {
                lastChunkIndex = frame.chunkIndex
                lastChunkCount = max(1, frame.chunkCount)
                progress(frame.chunkIndex, lastChunkCount)
            }
        }

        guard sampleCount > 0 else {
            throw EngineError.emptyAudio
        }
        progress(lastChunkCount, lastChunkCount)
        try rawHandle.close()
        let wavURL = try Self.wavFile(
            fromRawFloatFile: rawURL,
            sampleCount: sampleCount,
            peak: peak,
            sampleRate: PocketTtsConstants.audioSampleRate
        )
        // Populate content-hash cache atomically (no RAM load), best-effort.
        let stagingURL = cacheURL.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        do {
            try FileManager.default.copyItem(at: wavURL, to: stagingURL)
            if Self.fileSize(at: stagingURL) > 44 {
                if FileManager.default.fileExists(atPath: cacheURL.path) {
                    _ = try? FileManager.default.replaceItemAt(cacheURL, withItemAt: stagingURL)
                } else {
                    try? FileManager.default.moveItem(at: stagingURL, to: cacheURL)
                }
                Self.pruneSynthesisCacheIfNeeded()
            } else {
                try? FileManager.default.removeItem(at: stagingURL)
            }
        } catch {
            try? FileManager.default.removeItem(at: stagingURL)
        }
        return (wavURL, false)
    }

    static func friendlyMessage(for error: Error) -> String {
        if let engineError = error as? EngineError { return engineError.localizedDescription }
        if let urlError = error as? URLError,
           [.notConnectedToInternet, .networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost].contains(urlError.code) {
            return EngineError.networkUnavailable.localizedDescription
        }
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteOutOfSpaceError {
            return "Not enough free storage. Free up space or switch to Compact (int8) in Settings, then try again."
        }
        return "\(error.localizedDescription) Please try again; if it keeps happening, switch to Compact (int8) or check Wi-Fi and free storage."
    }

    static func freeStorageBytes() -> Int64? {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }

    static func logError(_ message: String) {
        var log = UserDefaults.standard.stringArray(forKey: "recentErrors") ?? []
        log.append("\(Date().formatted(date: .abbreviated, time: .shortened)): \(message)")
        UserDefaults.standard.set(Array(log.suffix(20)), forKey: "recentErrors")
    }

    static func wavFile(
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
                    let sample = Float(bitPattern: bits)
                    let scaled = sample.isFinite ? max(-1, min(1, sample * gain)) : 0
                    let value = UInt16(bitPattern: Int16(scaled * 32_767))
                    pcm[i * 2] = UInt8(value & 0xFF)
                    pcm[i * 2 + 1] = UInt8(value >> 8)
                }
            }
            try writer.write(contentsOf: Data(pcm))
        }
        try writer.close()
        succeeded = true
        return wavURL
    }

    /// Clones a voice from a reference recording (first 10 s used by the encoder)
    /// and saves the resulting voice data to `voiceDataURL` for reuse across launches.
    func cloneVoice(referenceURL: URL, savingTo voiceDataURL: URL) async throws {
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
        let voiceData = try await manager.cloneVoice(from: referenceURL)
        try manager.saveClonedVoice(voiceData, to: voiceDataURL)
    }

    enum EngineError: LocalizedError {
        case emptyText
        case emptyAudio
        case missingVoiceData
        case modelUnavailable(String)
        case insufficientStorage(String)
        case networkUnavailable
        case generationFailed(String)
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
            return "Free up storage or switch to Compact (int8), then retry."
        case .networkUnavailable:
            return "Check Wi-Fi, then retry."
        case .emptyText:
            return "Add some text first."
        case .emptyAudio:
            return "Try a different sample."
        case .missingVoiceData:
            return "Re-import the voice, then retry."
        case .generationFailed:
            return "Retry, or switch to Compact (int8) if it keeps failing."
        case .cloneFailed:
            return "Check the sample (clear speech, 5–10 seconds) and retry."
        case .importFailed:
            return "Try a different file or link."
        case .modelUnavailable:
            return "Retry the model download on Wi-Fi, or switch to Compact (int8)."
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
    private var lastTime: CFAbsoluteTime = 0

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

        let now = CFAbsoluteTimeGetCurrent()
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
