import AVFoundation
import UIKit
import XCTest
@testable import PocketVoice

/// Regression tests for the 2026-12-31 line-by-line audit, Area 2
/// (TTS / audio / queue / clone). One test per fix where testable
/// without a physical device or the CoreML model.
final class Area2TTSRegressionTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeWAV(samples: [Int16], sampleRate: Int = 24_000, channels: Int = 1) -> Data {
        var data = Data()
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        let dataBytes = samples.count * 2
        data.append(Data("RIFF".utf8))
        append32(UInt32(36 + dataBytes))
        data.append(Data("WAVEfmt ".utf8))
        append32(16)
        append16(1)
        append16(UInt16(channels))
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * channels * 2))
        append16(UInt16(channels * 2))
        append16(16)
        data.append(Data("data".utf8))
        append32(UInt32(dataBytes))
        for sample in samples {
            append16(UInt16(bitPattern: sample))
        }
        return data
    }

    // MARK: - P0 pause-markup cap

    func testPauseMarkupTotalBudgetCapsSilenceBlowup() {
        let text = String(repeating: "[pause 10s] ", count: 1_000) + "Hello."
        let segments = SpeechMarkup.parse(text, dialogue: false)
        let totalPause = segments.reduce(0.0) { sum, segment in
            if case .pause(let seconds) = segment { return sum + seconds }
            return sum
        }
        XCTAssertLessThanOrEqual(totalPause, 30)
        XCTAssertEqual(
            SpeechMarkup.maxTotalPauseSeconds(speechCharacterCount: 0), 30)
        XCTAssertEqual(
            SpeechMarkup.maxTotalPauseSeconds(speechCharacterCount: 100_000), 600)
    }

    @MainActor
    func testLiveReaderPauseSumIsCappedPerSentence() {
        let sentence = String(repeating: "[pause 10s] ", count: 10)
        XCTAssertEqual(
            LiveReaderPlayer.silenceDurationIfUnspeakable(sentenceText: sentence),
            30)
    }

    // MARK: - P1-1 checkpoint fingerprint

    func testCheckpointFingerprintMismatchInvalidatesResume() throws {
        let root = try makeTempDir("CheckpointFingerprint")
        let store = GenerationCheckpointStore(root: root)
        let hash = GenerationStorage.textHash("Chapter text.")
        _ = try store.prepare(
            identity: "clip-1", textHash: hash, chunkTotal: 2, fingerprint: "voice-a")
        _ = try store.saveChunk(
            identity: "clip-1", index: 0, samples: [0.1, 0.2], peak: 0.2,
            voiceKey: "alba", textHash: hash, chunkTotal: 2, fingerprint: "voice-a")

        // Resume under voice B must not replay voice A's prefix.
        XCTAssertNil(store.loadValidManifest(
            identity: "clip-1", textHash: hash, chunkTotal: 2, fingerprint: "voice-b"))
        let reprepared = try store.prepare(
            identity: "clip-1", textHash: hash, chunkTotal: 2, fingerprint: "voice-b")
        XCTAssertTrue(reprepared.chunks.isEmpty)
        XCTAssertEqual(reprepared.fingerprint, "voice-b")

        // A stale writer with the old fingerprint cannot save into it.
        XCTAssertThrowsError(try store.saveChunk(
            identity: "clip-1", index: 0, samples: [0.1], peak: 0.1,
            voiceKey: "alba", textHash: hash, chunkTotal: 2, fingerprint: "voice-a"))
    }

    func testSaveSentenceRejectsStaleSessionAndMissingManifest() throws {
        let root = try makeTempDir("LiveReaderSaveValidation")
        let store = LiveReaderDiskStore(root: root)
        let wav = VoiceAudioProcessor.encodeWAV(
            samples: [Float](repeating: 0.05, count: 240), sampleRate: 24_000)
        // No manifest: never fabricate one.
        XCTAssertThrowsError(try store.saveSentence(
            identity: "ghost", index: 0, wavData: wav,
            sampleCount: 240, duration: 0.01, voiceKey: "alba"))
        _ = try store.prepare(
            identity: "doc", textHash: "hash", sentenceCount: 2,
            settingsFingerprint: "fp-a")
        XCTAssertThrowsError(try store.saveSentence(
            identity: "doc", index: 0, wavData: wav,
            sampleCount: 240, duration: 0.01, voiceKey: "alba",
            expectedTextHash: "hash", expectedSentenceCount: 2,
            expectedFingerprint: "fp-b"))
        _ = try store.saveSentence(
            identity: "doc", index: 0, wavData: wav,
            sampleCount: 240, duration: 0.01, voiceKey: "alba",
            expectedTextHash: "hash", expectedSentenceCount: 2,
            expectedFingerprint: "fp-a")
        // Fingerprint update keeps finished sentences.
        store.updateSettingsFingerprint(identity: "doc", fingerprint: "fp-b")
        let manifest = try XCTUnwrap(store.loadValidManifest(
            identity: "doc", textHash: "hash", sentenceCount: 2,
            settingsFingerprint: "fp-b"))
        XCTAssertEqual(manifest.sentences.count, 1)
    }

    // MARK: - P1-2 circuit breaker on timeout

    func testTimeoutIsModelLevelForCircuitBreaker() {
        XCTAssertTrue(ModelLevelFailure.isModelLevel(
            TTSEngine.EngineError.timedOut("hung")))
        XCTAssertTrue(ModelLevelFailure.isModelLevel(
            TTSEngine.EngineError.modelUnavailable(
                "The previous generation is still finishing on-device.")))
        XCTAssertFalse(ModelLevelFailure.isModelLevel(
            TTSEngine.EngineError.emptyText))
        XCTAssertFalse(ModelLevelFailure.isModelLevel(
            NSError(domain: NSURLErrorDomain,
                    code: NSURLErrorNotConnectedToInternet, userInfo: nil)))
    }

    // MARK: - P1-9 enqueue must not unpause

    @MainActor
    func testEnqueueDoesNotClearQueuePause() throws {
        let dir = try makeTempDir("QueuePause")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        queue.pauseAll(reason: "Circuit breaker")
        XCTAssertTrue(queue.enqueue(
            clipID: UUID(), chapterIndex: nil, title: "Ch",
            voice: PresetVoices.defaultVoice))
        XCTAssertTrue(queue.isPaused)
        XCTAssertEqual(queue.pauseReason, "Circuit breaker")
        XCTAssertEqual(queue.jobs.first?.status, .paused)
        XCTAssertNil(queue.nextPendingJob())
        queue.resumeAll()
        XCTAssertFalse(queue.isPaused)
        XCTAssertEqual(queue.jobs.first?.status, .pending)
    }

    @MainActor
    func testQueueLoadDedupesJobs() throws {
        let dir = try makeTempDir("QueueDedupe")
        let url = dir.appendingPathComponent("generation-queue.json")
        let clipID = UUID()
        let job = GenerationQueueJob(
            id: UUID(), clipID: clipID, chapterIndex: 0, title: "Ch",
            voicePresetID: "alba", voiceID: nil, voiceName: "Alba",
            languageRaw: nil, status: .pending)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([job, job]).write(to: url)
        let queue = OfflineGenerationQueue(queueURL: url)
        XCTAssertEqual(queue.jobs.count, 1)
    }

    @MainActor
    func testGenerationGuardIsTrueRefcount() throws {
        let suite = "Guard-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let guardInstance = GenerationGuard()
        guardInstance.applyIdleTimerDisabled = { _ in }
        guardInstance.acquireKeepAwake(reason: "tts-long", defaults: defaults)
        guardInstance.acquireKeepAwake(reason: "tts-long", defaults: defaults)
        guardInstance.releaseKeepAwake(reason: "tts-long")
        XCTAssertEqual(guardInstance.activeReasonCount, 1)
        XCTAssertTrue(guardInstance.isKeepAwakeActive)
        guardInstance.releaseKeepAwake(reason: "tts-long")
        XCTAssertFalse(guardInstance.isKeepAwakeActive)
    }

    // MARK: - P1-7 / P1-16 M4B disclosure + fail-fast

    func testExportM4BFailsOnMissingChapterAndDiscloses() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["POCKETVOICE_HEADLESS_CODEC_SKIP"] == "1", "headless HAL hang on Codemagic (#39 restart); still runs on GitHub CI")
        let dir = try makeTempDir("M4B")
        let rate = 24_000
        let tone = (0..<rate).map { idx -> Int16 in
            Int16(sin(2.0 * Double.pi * 440.0 * Double(idx) / Double(rate)) * 10_000)
        }
        let chapterURL = dir.appendingPathComponent("ch1.wav")
        try makeWAV(samples: tone).write(to: chapterURL)
        let outURL = dir.appendingPathComponent("book.m4b")

        do {
            try await AudioProcessing.exportM4B(
                chapters: [
                    .init(title: "One", url: chapterURL),
                    .init(title: "Missing", url: dir.appendingPathComponent("nope.wav")),
                ],
                title: "Book", to: outURL)
            XCTFail("M4B export must fail, not silently skip a chapter")
        } catch {
            // expected
        }

        try await AudioProcessing.exportM4B(
            chapters: [.init(title: "One", url: chapterURL)],
            title: "Book", disclosureVoiceName: "My Clone", to: outURL)
        let asset = AVURLAsset(url: outURL)
        let common = try await asset.load(.commonMetadata) + (try await asset.load(.metadata))
        var values: [String] = []
        for item in common {
            if let value = try? await item.load(.stringValue) {
                values.append(value)
            }
        }
        XCTAssertTrue(
            values.joined(separator: " ").contains("Synthetic speech"),
            "M4B must carry synthetic-voice disclosure, got: \(values)")
    }

    // MARK: - P1-12 clone analysis hears the encoder signal

    func testAnalyseWindowMixesStereoToMono() throws {
        let dir = try makeTempDir("CloneStereo")
        let rate = 24_000
        var interleaved: [Int16] = []
        for idx in 0..<(rate * 6) {
            let sample = Int16(sin(2.0 * Double.pi * 220.0 * Double(idx) / Double(rate)) * 16_000)
            interleaved.append(sample)
            interleaved.append(-sample) // out of phase: mono mix cancels
        }
        let url = dir.appendingPathComponent("stereo.wav")
        try makeWAV(samples: interleaved, channels: 2).write(to: url)
        let report = try XCTUnwrap(CloneSafety.analyseWindow(
            url: url, startSeconds: 0, durationSeconds: 10))
        XCTAssertLessThan(report.peak, 0.08)
        XCTAssertFalse(report.isUsable)
    }

    func testVoiceAudioProcessorMixesStereoDown() {
        let wav = makeWAV(samples: [16_384, -16_384, 8_192, 8_192], channels: 2)
        let decoded = VoiceAudioProcessor.decodeWAV(wav)
        XCTAssertEqual(decoded?.samples.count, 2)
        XCTAssertEqual(decoded?.samples.first ?? 1, 0, accuracy: 0.001)
    }

    // MARK: - P1-17 / P1-18 clone import + designed parser bounds

    func testExtractRejectsSourceEqualsDestination() async throws {
        let dir = try makeTempDir("ExtractSame")
        let url = dir.appendingPathComponent("in.wav")
        try makeWAV(samples: [Int16](repeating: 1_000, count: 24_000)).write(to: url)
        do {
            _ = try await CloneSafety.extractMono24kWAV(from: url, to: url)
            XCTFail("extract must reject source == destination")
        } catch {
            // expected; source untouched
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testDesignedVariantRejectsTruncatedAndNaNRecipe() {
        let recipe = DesignedVoiceRecipe(
            id: "x", name: "X", character: "Test", seedPresetID: "alba",
            seedName: "Alba", licence: "CC BY 4.0",
            pitchSemitones: .nan, paceFactor: .nan, brightness: .nan)
        // Truncated fmt chunk claiming more bytes than the file holds.
        var truncated = Data("RIFF".utf8)
        truncated.append(Data(count: 4))
        truncated.append(Data("WAVEfmt ".utf8))
        truncated.append(Data([40, 0, 0, 0]))
        truncated.append(Data(count: 30))
        XCTAssertNil(CloneSafety.designedVariantWAV(from: truncated, recipe: recipe))
        // NaN recipe on a valid WAV must not trap.
        let tone = (0..<24_000).map { idx -> Int16 in
            Int16(sin(2.0 * Double.pi * 220.0 * Double(idx) / 24_000) * 10_000)
        }
        XCTAssertNotNil(CloneSafety.designedVariantWAV(
            from: makeWAV(samples: tone), recipe: recipe))
    }

    func testDisclosureNotSuppressedByNonSyntheticListChunk() {
        let wav = VoiceAudioProcessor.encodeWAV(
            samples: [Float](repeating: 0.05, count: 240), sampleRate: 24_000)
        let disclosed = CloneSafety.addingDisclosure(to: wav, voiceName: "Clone")
        XCTAssertEqual(
            CloneSafety.addingDisclosure(to: disclosed, voiceName: "Clone"),
            disclosed, "synthetic disclosure dedupes")
        var relabelled = disclosed
        let marker = Data("Synthetic audio generated".utf8)
        let replacement = Data("Something else entirely!!".utf8)
        XCTAssertEqual(marker.count, replacement.count)
        if let range = relabelled.range(of: marker) {
            relabelled.replaceSubrange(range, with: replacement)
        }
        let redisclosed = CloneSafety.addingDisclosure(to: relabelled, voiceName: "Clone")
        XCTAssertGreaterThan(redisclosed.count, relabelled.count)
        XCTAssertNotNil(redisclosed.range(of: marker))
    }

    // MARK: - P1-8 model pack path safety, P2-6 download classification

    func testModelPackPathSafety() {
        XCTAssertFalse(TTSEngine.isSafeModelPackPath("/tmp/pocket-tts/model"))
        XCTAssertFalse(TTSEngine.isSafeModelPackPath("/"))
        let caches = FileManager.default.urls(
            for: .cachesDirectory, in: .userDomainMask)[0]
        let safe = caches.appendingPathComponent("FluidAudio/pocket-tts/model").path
        XCTAssertTrue(TTSEngine.isSafeModelPackPath(safe))
        let escape = caches.appendingPathComponent("FluidAudio/../../etc").path
        XCTAssertFalse(TTSEngine.isSafeModelPackPath(escape))
    }

    func testDownloadErrorClassification() {
        XCTAssertTrue(TTSEngine.isNonRetryableDownloadError(
            NSError(domain: NSURLErrorDomain,
                    code: NSURLErrorBadServerResponse, userInfo: nil)))
        XCTAssertTrue(TTSEngine.isNonRetryableDownloadError(
            NSError(domain: "PocketVoice", code: 1,
                    userInfo: ["HTTPStatusCode": 404])))
        XCTAssertFalse(TTSEngine.isNonRetryableDownloadError(
            NSError(domain: NSURLErrorDomain,
                    code: NSURLErrorNotConnectedToInternet, userInfo: nil)))
    }

    func testSynthesisCacheKeyIncludesCompatibilityMode() {
        let voice = PresetVoices.defaultVoice
        let standard = TTSEngine.synthesisCacheURL(
            text: "hello", voice: voice, precision: .full,
            expressiveness: .natural, normalized: true)
        let compat = TTSEngine.synthesisCacheURL(
            text: "hello", voice: voice, precision: .full,
            expressiveness: .natural, normalized: true,
            compatibilityComputeUnits: true)
        XCTAssertNotEqual(standard, compat)
    }

    // MARK: - Dialogue labels, LiveStream drop surfacing

    func testDialogueNoteLineIsNotASpeaker() {
        let segments = SpeechMarkup.parse(
            "Note: this is an aside for the reader.\nAlba: hello there friend.",
            dialogue: true)
        let voiceIndices = segments.compactMap { segment -> Int? in
            if case .speech(_, let voiceIndex, _) = segment { return voiceIndex }
            return nil
        }
        XCTAssertFalse(voiceIndices.contains(1))
    }

    @MainActor
    func testLiveStreamSurfacesDroppedAudioWithoutEngine() {
        let stream = LiveStreamPlayer()
        stream.configureBufferStateForTesting(
            isActive: true, isPaused: true, inFlightBuffers: 0, bufferedSamples: 0)
        stream.enqueue(samples: [0.1, 0.2, 0.3])
        XCTAssertEqual(stream.droppedFrames, 1)
        XCTAssertTrue(stream.didDropAudio)
    }

    // MARK: - Durable synthesis cache (all generated audio saved)

    func testSynthesisCacheDirectoryIsDurableNotPurgeableCaches() {
        let dir = TTSEngine.synthesisCacheDirectory
        XCTAssertTrue(dir.path.contains("/Library/SynthesisCache"), dir.path)
        XCTAssertFalse(dir.path.contains("/Caches/"), dir.path)
        XCTAssertTrue(
            TTSEngine.legacySynthesisCacheDirectory.path.contains("/Caches/"))
    }

    func testStoreAndAdoptDurableCacheRoundTripAndCorruptEviction() throws {
        let dir = try makeTempDir("DurableCache")
        let cacheURL = dir.appendingPathComponent("abc.wav")
        let wav = makeWAV(samples: [Int16](repeating: 1_000, count: 2_400))
        XCTAssertTrue(TTSEngine.storeInSynthesisCache(
            wavData: wav, cacheURL: cacheURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
        XCTAssertTrue(TTSEngine.adoptAndValidateCachedWAV(at: cacheURL))
        // Corrupt/truncated entry is removed, never replayed.
        try Data("not a wav".utf8).write(to: cacheURL)
        XCTAssertFalse(TTSEngine.adoptAndValidateCachedWAV(at: cacheURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
        // Invalid audio is never stored.
        XCTAssertFalse(TTSEngine.storeInSynthesisCache(
            wavData: Data("junk".utf8), cacheURL: cacheURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    func testCachePruneIsLRUBoundedAndKeepsNewestAndProtected() throws {
        let dir = try makeTempDir("CachePrune")
        func writeWAV(_ name: String, samples: Int, ageDays: Double) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try makeWAV(samples: [Int16](repeating: 500, count: samples))
                .write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-ageDays * 86_400)],
                ofItemAtPath: url.path)
            return url
        }
        let oldest = try writeWAV("oldest.wav", samples: 24_000, ageDays: 10)
        let protected = try writeWAV("protected.wav", samples: 24_000, ageDays: 9)
        let newest = try writeWAV("newest.wav", samples: 24_000, ageDays: 0)
        let timings = dir.appendingPathComponent("oldest.timings.json")
        try Data("[]".utf8).write(to: timings)
        // Cap fits roughly one file; oldest evicted (with timings),
        // protected and newest survive even though total stays > cap.
        TTSEngine.pruneSynthesisCache(
            in: dir, maxBytes: 60_000, excluding: [protected])
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldest.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: timings.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: protected.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newest.path))
    }

    func testCacheKeyIncludesDesignedRecipeAndPrecision() {
        func designed(pitch: Double) -> VoiceProfile {
            VoiceProfile(
                id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
                name: "Designed", kind: .cloned, presetID: "alba",
                designedRecipe: DesignedVoiceRecipe(
                    id: "r1", name: "R", character: "Warm",
                    seedPresetID: "alba", seedName: "Alba", licence: "CC0",
                    pitchSemitones: pitch, paceFactor: 1, brightness: 0))
        }
        let a = TTSEngine.synthesisCacheURL(
            text: "hello", voice: designed(pitch: -1), precision: .full,
            expressiveness: .natural, normalized: true)
        let b = TTSEngine.synthesisCacheURL(
            text: "hello", voice: designed(pitch: -2), precision: .full,
            expressiveness: .natural, normalized: true)
        let compact = TTSEngine.synthesisCacheURL(
            text: "hello", voice: designed(pitch: -1), precision: .compact,
            expressiveness: .natural, normalized: true)
        XCTAssertNotEqual(a, b, "designedRecipe change must bust cache")
        XCTAssertNotEqual(a, compact, "precision change must bust cache")
        XCTAssertTrue(a.path.contains("/Library/SynthesisCache"))
    }

    func testAssembledRenderCacheKeyMaterialIsNamespaced() {
        let short = TTSEngine.synthesisCacheURL(forKeyMaterial: "short-v1|x.wav")
        let mixed = TTSEngine.synthesisCacheURL(forKeyMaterial: "mixed-v1|x.wav|a>b")
        let controlled = TTSEngine.synthesisCacheURL(
            forKeyMaterial: "controlled-v1|hello")
        XCTAssertNotEqual(short, mixed)
        XCTAssertNotEqual(short, controlled)
        XCTAssertEqual(
            short,
            TTSEngine.synthesisCacheURL(forKeyMaterial: "short-v1|x.wav"),
            "same fingerprint must hit the same durable file")
    }

    // MARK: - Background GPU denial (2026-12-31 device screenshot)

    func testBackgroundGPUErrorIsPauseNotModelFailure() {
        let inner = NSError(
            domain: "com.apple.CoreML", code: 0,
            userInfo: [NSLocalizedDescriptionKey:
                "E5RT: Submit Async failed for [4:33]: Insufficient Permission "
                + "(to submit GPU work from background) "
                + "(00000006:kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted)"])
        let outer = NSError(
            domain: "com.apple.CoreML", code: 0,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Unable to compute the asynchronous prediction using ML Program.",
                NSUnderlyingErrorKey: inner,
            ])
        XCTAssertTrue(BackgroundSynthesisPolicy.isBackgroundGPUError(outer))
        XCTAssertTrue(BackgroundSynthesisPolicy.isBackgroundGPUError(
            TTSEngine.EngineError.backgroundPaused("paused")))
        // Must not trip circuit breaker / manager recreation / int8 fallback.
        XCTAssertFalse(ModelLevelFailure.isModelLevel(outer))
        XCTAssertFalse(ModelLevelFailure.isModelLevel(
            TTSEngine.EngineError.backgroundPaused("paused")))
        // Friendly card: no raw CoreML/E5RT dump.
        let message = TTSEngine.friendlyMessage(for: outer)
        XCTAssertEqual(message, BackgroundSynthesisPolicy.pausedMessage)
        XCTAssertFalse(message.contains("E5RT"))
        XCTAssertFalse(message.contains("kIOGPU"))
        XCTAssertFalse(message.contains("com.apple.CoreML"))
    }

    func testModelFailureMessageHasNoRawDiagnostic() {
        let error = NSError(
            domain: "com.apple.CoreML", code: 0,
            userInfo: [NSLocalizedDescriptionKey:
                "Unable to compute the asynchronous prediction using ML Program."])
        XCTAssertTrue(ModelLevelFailure.isModelLevel(error))
        let message = TTSEngine.friendlyMessage(for: error)
        XCTAssertFalse(message.contains("ML Program"))
        XCTAssertFalse(message.contains("com.apple.CoreML"))
        XCTAssertTrue(message.contains("generated audio is saved"))
    }

    func testBackgroundSynthesisStateMachine() {
        // Foreground: GPU/ANE manager may submit.
        XCTAssertTrue(BackgroundSynthesisPolicy.canSubmitInference(
            appIsActive: true, isBackgroundCPUMode: false))
        // Background + GPU manager: never submit (the device bug).
        XCTAssertFalse(BackgroundSynthesisPolicy.canSubmitInference(
            appIsActive: false, isBackgroundCPUMode: false))
        // Background + CPU-only BGProcessingTask manager: may submit.
        XCTAssertTrue(BackgroundSynthesisPolicy.canSubmitInference(
            appIsActive: false, isBackgroundCPUMode: true))
        XCTAssertTrue(BackgroundSynthesisPolicy.canSubmitInference(
            appIsActive: true, isBackgroundCPUMode: true))
    }

    func testBackgroundCPURefillWatermarkThermalBattery() {
        typealias Policy = BackgroundSynthesisPolicy
        XCTAssertTrue(Policy.shouldRefillInBackground(
            bufferedAheadSeconds: 60, wantsPlayback: true,
            thermalState: .nominal, lowPowerMode: false))
        XCTAssertFalse(Policy.shouldRefillInBackground(
            bufferedAheadSeconds: 150, wantsPlayback: true,
            thermalState: .nominal, lowPowerMode: false))
        XCTAssertFalse(Policy.shouldRefillInBackground(
            bufferedAheadSeconds: 60, wantsPlayback: true,
            thermalState: .nominal, lowPowerMode: true))
        XCTAssertTrue(Policy.shouldRefillInBackground(
            bufferedAheadSeconds: 20, wantsPlayback: true,
            thermalState: .fair, lowPowerMode: true))
        XCTAssertFalse(Policy.shouldRefillInBackground(
            bufferedAheadSeconds: 0, wantsPlayback: true,
            thermalState: .serious, lowPowerMode: false))
        XCTAssertFalse(Policy.shouldRefillInBackground(
            bufferedAheadSeconds: 0, wantsPlayback: false,
            thermalState: .nominal, lowPowerMode: false))
    }

    func testPrebufferPolicyBanksMinutesAhead() {
        XCTAssertEqual(BackgroundSynthesisPolicy.prebufferTargetSeconds, 180)
        XCTAssertTrue(BackgroundSynthesisPolicy.shouldGenerateAhead(
            bufferedAheadSeconds: 30, isCurrentReady: true))
        XCTAssertFalse(BackgroundSynthesisPolicy.shouldGenerateAhead(
            bufferedAheadSeconds: 180, isCurrentReady: true))
        // Current sentence always generates, however much is banked.
        XCTAssertTrue(BackgroundSynthesisPolicy.shouldGenerateAhead(
            bufferedAheadSeconds: 600, isCurrentReady: false))
    }

    // MARK: - Task B generation/offline/background conflicts

    @MainActor
    func testRetryFailedResumesPausedJobsInsteadOfStrandingThem() throws {
        let dir = try makeTempDir("QueueRetryPaused")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipA = UUID()
        let clipB = UUID()
        XCTAssertTrue(queue.enqueue(
            clipID: clipA, chapterIndex: nil, title: "A",
            voice: PresetVoices.defaultVoice))
        XCTAssertTrue(queue.enqueue(
            clipID: clipB, chapterIndex: nil, title: "B",
            voice: PresetVoices.defaultVoice))
        let idA = try XCTUnwrap(queue.jobs.first { $0.clipID == clipA }?.id)
        queue.markRunning(idA)
        queue.markFailedOrRetry(idA, error: "boom", retryable: false)
        queue.pauseAll(reason: "User pause")
        XCTAssertTrue(queue.isPaused)
        XCTAssertEqual(queue.pausedCount, 1)
        XCTAssertEqual(queue.retryFailed(), 1)
        XCTAssertFalse(queue.isPaused)
        XCTAssertEqual(queue.pausedCount, 0)
        XCTAssertEqual(queue.pendingCount, 2)
        XCTAssertNotNil(queue.nextPendingJob())
    }

    @MainActor
    func testQueueLoadReconcilesTornStateAndJobsWrites() throws {
        // Torn pause: state unpaused, every live job paused. Must load
        // as paused (resumable), not strand paused jobs unpaused.
        let dir = try makeTempDir("QueueTorn")
        let url = dir.appendingPathComponent("generation-queue.json")
        let job = GenerationQueueJob(
            id: UUID(), clipID: UUID(), chapterIndex: 0, title: "Ch",
            voicePresetID: "alba", voiceID: nil, voiceName: "Alba",
            languageRaw: nil, status: .paused)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([job]).write(to: url)
        try Data(#"{"isPaused":false}"#.utf8).write(
            to: URL(fileURLWithPath: url.path + ".state.json"))
        let queue = OfflineGenerationQueue(queueURL: url)
        XCTAssertTrue(queue.isPaused)
        XCTAssertNil(queue.nextPendingJob())
        queue.resumeAll()
        XCTAssertEqual(queue.pendingCount, 1)

        // Torn resume (state-first save): state paused, jobs pending.
        // Pending jobs reconcile to paused under the paused state.
        let dir2 = try makeTempDir("QueueTorn2")
        let url2 = dir2.appendingPathComponent("generation-queue.json")
        var pendingJob = job
        pendingJob.status = .pending
        try encoder.encode([pendingJob]).write(to: url2)
        try Data(#"{"isPaused":true,"pauseReason":"User pause"}"#.utf8).write(
            to: URL(fileURLWithPath: url2.path + ".state.json"))
        let queue2 = OfflineGenerationQueue(queueURL: url2)
        XCTAssertTrue(queue2.isPaused)
        XCTAssertEqual(queue2.pausedCount, 1)
        XCTAssertEqual(queue2.pendingCount, 0)
    }

    @MainActor
    func testRemoveJobsForDeletedVoiceAndContainsJob() throws {
        let dir = try makeTempDir("QueueVoiceDelete")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        let voiceID = UUID()
        var clone = PresetVoices.defaultVoice
        clone.id = voiceID
        clone.kind = .cloned
        XCTAssertTrue(queue.enqueue(
            clipID: UUID(), chapterIndex: 0, title: "Clone ch",
            voice: clone))
        XCTAssertTrue(queue.enqueue(
            clipID: UUID(), chapterIndex: nil, title: "Preset",
            voice: PresetVoices.defaultVoice))
        let cloneJobID = try XCTUnwrap(
            queue.jobs.first { $0.voiceID == voiceID }?.id)
        XCTAssertTrue(queue.containsJob(id: cloneJobID))
        XCTAssertEqual(queue.removeJobs(forVoiceID: voiceID), 1)
        XCTAssertFalse(queue.containsJob(id: cloneJobID))
        XCTAssertEqual(queue.jobs.count, 1)
        XCTAssertNil(queue.jobs.first?.voiceID)
    }

    @MainActor
    func testBackgroundCPUModeIsRefcountedAcrossOwners() async {
        let engine = TTSEngine()
        engine.applicationStateForBackgroundCPUMode = { .background }
        XCTAssertFalse(engine.isBackgroundCPUMode)
        await engine.acquireBackgroundCPUMode(owner: "live-reader-refill")
        await engine.acquireBackgroundCPUMode(owner: "offline-queue")
        XCTAssertTrue(engine.isBackgroundCPUMode)
        await engine.releaseBackgroundCPUMode(owner: "offline-queue")
        XCTAssertTrue(
            engine.isBackgroundCPUMode,
            "one owner finishing must not swap GPU back under the other")
        // A release by an owner holding nothing must not steal the
        // reader's hold (foreground resume vs BG drain race).
        await engine.releaseBackgroundCPUMode(owner: "offline-queue")
        XCTAssertTrue(engine.isBackgroundCPUMode)
        await engine.releaseBackgroundCPUMode(owner: "live-reader-refill")
        XCTAssertFalse(engine.isBackgroundCPUMode)
        await engine.releaseBackgroundCPUMode(owner: "live-reader-refill")
        XCTAssertFalse(engine.isBackgroundCPUMode)

        // Inactive is not background: a refill acquire is refused
        // and records no hold (transient interruption gate).
        engine.applicationStateForBackgroundCPUMode = { .inactive }
        let refused = await engine.acquireBackgroundCPUMode(
            owner: "live-reader-refill")
        XCTAssertFalse(refused)
        XCTAssertFalse(engine.backgroundCPUModeIsHeld(by: "live-reader-refill"))
        XCTAssertFalse(engine.isBackgroundCPUMode)
    }

    func testBackgroundCPUModeOwnersPerOwnerRelease() {
        var owners = BackgroundCPUModeOwners()
        XCTAssertTrue(owners.acquire(owner: "reader"))
        XCTAssertFalse(owners.acquire(owner: "queue"))
        XCTAssertFalse(owners.release(owner: "queue"))
        XCTAssertFalse(owners.release(owner: "queue"))
        XCTAssertTrue(owners.holds(owner: "reader"))
        XCTAssertTrue(owners.release(owner: "reader"))
        XCTAssertTrue(owners.isEmpty)
    }

    func testBackgroundQueueThermalContinueGate() {
        XCTAssertTrue(BackgroundSynthesisPolicy.canContinueBackgroundQueue(
            thermalState: .nominal))
        XCTAssertTrue(BackgroundSynthesisPolicy.canContinueBackgroundQueue(
            thermalState: .fair))
        XCTAssertFalse(BackgroundSynthesisPolicy.canContinueBackgroundQueue(
            thermalState: .serious))
        XCTAssertFalse(BackgroundSynthesisPolicy.canContinueBackgroundQueue(
            thermalState: .critical))
    }

    // MARK: - Invariants I4-I7 (generation/offline/background matrix)

    @MainActor
    func testQueueSingleRunningAndPausedNeverRuns() throws {
        let dir = try makeTempDir("QueueSingleRunning")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipA = UUID()
        let clipB = UUID()
        XCTAssertTrue(queue.enqueue(
            clipID: clipA, chapterIndex: nil, title: "A",
            voice: PresetVoices.defaultVoice))
        XCTAssertTrue(queue.enqueue(
            clipID: clipB, chapterIndex: nil, title: "B",
            voice: PresetVoices.defaultVoice))
        let idA = try XCTUnwrap(queue.jobs.first { $0.clipID == clipA }?.id)
        let idB = try XCTUnwrap(queue.jobs.first { $0.clipID == clipB }?.id)
        XCTAssertTrue(queue.markRunning(idA))
        XCTAssertFalse(queue.markRunning(idB), "I5: at most one running job")
        XCTAssertEqual(queue.jobs.filter { $0.status == .running }.count, 1)
        queue.pauseAll(reason: "User pause")
        XCTAssertFalse(queue.markRunning(idB), "I5: paused queue never runs")
        XCTAssertEqual(queue.runningJob, nil)
    }

    @MainActor
    func testQueueAttemptRefundedExactlyOnceAcrossPauseAndYield() throws {
        let dir = try makeTempDir("QueueRefundOnce")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipID = UUID()
        XCTAssertTrue(queue.enqueue(
            clipID: clipID, chapterIndex: nil, title: "A",
            voice: PresetVoices.defaultVoice))
        let id = try XCTUnwrap(queue.jobs.first?.id)
        XCTAssertTrue(queue.markRunning(id))
        XCTAssertEqual(queue.jobs.first?.attempts, 1)
        queue.pauseAll(reason: "User pause")
        XCTAssertEqual(queue.jobs.first?.attempts, 0, "I6: pause refunds")
        queue.yieldRunningJobToPending(id)
        XCTAssertEqual(queue.jobs.first?.attempts, 0, "I6: yield after pause must not refund twice")
        queue.resumeAll()
        XCTAssertTrue(queue.markRunning(id))
        XCTAssertEqual(queue.jobs.first?.attempts, 1)
        queue.yieldRunningJobToPending(id)
        XCTAssertEqual(queue.jobs.first?.attempts, 0, "I6: yield refunds once")
        queue.yieldRunningJobToPending(id)
        XCTAssertEqual(queue.jobs.first?.attempts, 0)
        // Real failure never refunds.
        XCTAssertTrue(queue.markRunning(id))
        queue.markFailedOrRetry(id, error: "boom", retryable: true, backoffSeconds: 10)
        XCTAssertEqual(queue.jobs.first?.attempts, 1)
        XCTAssertEqual(queue.jobs.first?.status, .pending)
        XCTAssertNotNil(queue.jobs.first?.nextAttemptAt)
    }

    @MainActor
    func testQueueTerminalJobsNeverResurrectedExceptRetryOrReenqueue() throws {
        let dir = try makeTempDir("QueueTerminal")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipA = UUID()
        let clipB = UUID()
        XCTAssertTrue(queue.enqueue(
            clipID: clipA, chapterIndex: nil, title: "A",
            voice: PresetVoices.defaultVoice))
        XCTAssertTrue(queue.enqueue(
            clipID: clipB, chapterIndex: nil, title: "B",
            voice: PresetVoices.defaultVoice))
        let idA = try XCTUnwrap(queue.jobs.first { $0.clipID == clipA }?.id)
        let idB = try XCTUnwrap(queue.jobs.first { $0.clipID == clipB }?.id)
        XCTAssertTrue(queue.markRunning(idA))
        queue.markCompleted(idA)
        queue.markFailedOrRetry(idB, error: "nope", retryable: false)
        XCTAssertEqual(queue.jobs.first { $0.id == idB }?.status, .failed)
        queue.pauseAll()
        queue.resumeAll()
        XCTAssertFalse(queue.markRunning(idA), "I7: completed never runs again")
        XCTAssertFalse(queue.markRunning(idB), "I7: failed never runs without retry")
        XCTAssertEqual(queue.jobs.first { $0.id == idA }?.status, .completed)
        XCTAssertEqual(queue.jobs.first { $0.id == idB }?.status, .failed)
        XCTAssertEqual(queue.retryFailed(), 1, "explicit retry resurrects failed only")
        XCTAssertEqual(queue.jobs.first { $0.id == idA }?.status, .completed)
        XCTAssertEqual(queue.jobs.first { $0.id == idB }?.status, .pending)
        XCTAssertEqual(queue.jobs.first { $0.id == idB }?.attempts, 0)
    }

    @MainActor
    func testQueuePendingFailureBacksOffInsteadOfTightLoop() throws {
        let dir = try makeTempDir("QueuePendingBackoff")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipA = UUID()
        let clipB = UUID()
        XCTAssertTrue(queue.enqueue(
            clipID: clipA, chapterIndex: nil, title: "A",
            voice: PresetVoices.defaultVoice))
        XCTAssertTrue(queue.enqueue(
            clipID: clipB, chapterIndex: nil, title: "B",
            voice: PresetVoices.defaultVoice))
        let idA = try XCTUnwrap(queue.jobs.first { $0.clipID == clipA }?.id)
        queue.markFailedOrRetry(idA, error: "transient", retryable: true)
        let jobA = try XCTUnwrap(queue.jobs.first { $0.id == idA })
        XCTAssertEqual(jobA.status, .pending)
        XCTAssertEqual(jobA.attempts, 0, "never ran: no attempt consumed")
        XCTAssertNotNil(jobA.nextAttemptAt, "but must back off, not tight-loop")
        XCTAssertEqual(queue.nextPendingJob(respectBackoff: true)?.clipID, clipB)
    }

    @MainActor
    func testQueueReenqueuePendingUpdatesVoiceSnapshot() throws {
        let dir = try makeTempDir("QueueReenqueueVoice")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipID = UUID()
        XCTAssertTrue(queue.enqueue(
            clipID: clipID, chapterIndex: 0, title: "Ch",
            voice: PresetVoices.defaultVoice))
        XCTAssertFalse(queue.enqueue(
            clipID: clipID, chapterIndex: 0, title: "Ch",
            voice: PresetVoices.defaultVoice), "identical re-enqueue dedupes")
        let other = try XCTUnwrap(PresetVoices.all.first {
            $0.presetID != PresetVoices.defaultVoice.presetID
        })
        XCTAssertTrue(queue.enqueue(
            clipID: clipID, chapterIndex: 0, title: "Ch", voice: other),
            "changed voice updates the pending job")
        XCTAssertEqual(queue.jobs.count, 1)
        XCTAssertEqual(queue.jobs.first?.voicePresetID, other.presetID)
        XCTAssertEqual(queue.jobs.first?.status, .pending)
    }

    func testCheckpointLegacyManifestCannotAdoptFingerprint() throws {
        let root = try makeTempDir("CheckpointLegacyAdopt")
        let store = GenerationCheckpointStore(root: root)
        let hash = GenerationStorage.textHash("Chapter text.")
        // Legacy manifest: chunks with no fingerprint.
        _ = try store.saveChunk(
            identity: "legacy", index: 0, samples: [0.1, 0.2], peak: 0.2,
            voiceKey: "alba", textHash: hash, chunkTotal: 2)
        XCTAssertThrowsError(try store.saveChunk(
            identity: "legacy", index: 1, samples: [0.1], peak: 0.1,
            voiceKey: "anna", textHash: hash, chunkTotal: 2,
            fingerprint: "voice-b"),
            "I4: unknown-voice chunks must not adopt a fingerprint")
        XCTAssertThrowsError(try store.saveChunk(
            identity: "legacy", index: 5, samples: [0.1], peak: 0.1,
            voiceKey: "alba", textHash: hash, chunkTotal: 2),
            "I4: index beyond chunkTotal rejected")
        let manifest = try XCTUnwrap(store.loadValidManifest(
            identity: "legacy", textHash: hash, chunkTotal: 2))
        XCTAssertEqual(manifest.chunks.count, 1)
        XCTAssertNil(manifest.fingerprint)
    }

    func testCacheValidWAVWithLargeMetadataChunkBeforeData() throws {
        let dir = try makeTempDir("CacheLargeList")
        // RIFF with a >4 KB LIST chunk before data: the old fixed
        // header-window scan rejected and deleted such saved audio.
        var wav = Data()
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { wav.append(contentsOf: $0) }
        }
        let listPayload = 8192
        let dataBytes = 480
        wav.append(Data("RIFF".utf8))
        append32(UInt32(4 + (8 + listPayload) + (8 + 16) + (8 + dataBytes)))
        wav.append(Data("WAVE".utf8))
        wav.append(Data("LIST".utf8))
        append32(UInt32(listPayload))
        wav.append(Data(count: listPayload))
        wav.append(Data("fmt ".utf8))
        append32(16)
        append16(1); append16(1); append32(24_000); append32(48_000)
        append16(2); append16(16)
        wav.append(Data("data".utf8))
        append32(UInt32(dataBytes))
        wav.append(Data(count: dataBytes))
        let url = dir.appendingPathComponent("disclosed.wav")
        try wav.write(to: url)
        XCTAssertTrue(TTSEngine.isValidCachedWAV(at: url))
        // Truncated data payload still rejected.
        try wav.dropLast(100).write(to: url)
        XCTAssertFalse(TTSEngine.isValidCachedWAV(at: url))
    }

    func testCacheStoreWithoutTimingsRemovesStaleSidecar() throws {
        let dir = try makeTempDir("CacheStaleTimings")
        let cacheURL = dir.appendingPathComponent("render.wav")
        let timingsURL = dir.appendingPathComponent("render.timings.json")
        let source = dir.appendingPathComponent("source.wav")
        try makeWAV(samples: [Int16](repeating: 100, count: 240)).write(to: source)
        try Data("[]".utf8).write(to: timingsURL)
        XCTAssertTrue(TTSEngine.storeInSynthesisCache(
            fileAt: source, cacheURL: cacheURL, timings: []))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: timingsURL.path),
                       "stale timings must not describe a new render")
    }

    func testClearSynthesisCacheKeepsProtectedWAVAndTimings() throws {
        let dir = try makeTempDir("CacheClear")
        let kept = dir.appendingPathComponent("kept.wav")
        let keptTimings = dir.appendingPathComponent("kept.timings.json")
        let dropped = dir.appendingPathComponent("dropped.wav")
        let droppedTimings = dir.appendingPathComponent("dropped.timings.json")
        for url in [kept, keptTimings, dropped, droppedTimings] {
            try Data("x".utf8).write(to: url)
        }
        TTSEngine.clearSynthesisCache(in: [dir], excluding: [kept])
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptTimings.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dropped.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: droppedTimings.path))
    }
}

// MARK: - Matrix fix batch 2 (queue / background)

@MainActor
final class MatrixFix2QueueTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeQueue(in dir: URL) -> OfflineGenerationQueue {
        OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
    }

    // markRunning itself refuses a job still in backoff.
    func testMatrixFix2MarkRunningRespectsBackoff() throws {
        let dir = try makeTempDir("MatrixBackoff")
        let queue = makeQueue(in: dir)
        XCTAssertTrue(queue.enqueue(
            clipID: UUID(), chapterIndex: nil, title: "A",
            voice: PresetVoices.defaultVoice))
        let id = try XCTUnwrap(queue.jobs.first?.id)
        queue.markFailedOrRetry(id, error: "transient", retryable: true,
                                backoffSeconds: 600)
        XCTAssertEqual(queue.jobs.first?.status, .pending)
        XCTAssertFalse(queue.markRunning(id),
                       "backoff job must not run early via a stale caller")
        XCTAssertEqual(queue.jobs.first?.status, .pending)
        XCTAssertEqual(queue.jobs.first?.attempts, 0)
        // Once the backoff instant has passed it may run.
        XCTAssertTrue(queue.markRunning(
            id, now: Date().addingTimeInterval(601)))
    }

    // preserveAttempt (text-edit yield) never terminally fails, even
    // at/over the attempt cap.
    func testMatrixFix2PreserveAttemptNeverTerminallyFails() throws {
        let dir = try makeTempDir("MatrixPreserve")
        let url = dir.appendingPathComponent("generation-queue.json")
        let job = GenerationQueueJob(
            id: UUID(), clipID: UUID(), chapterIndex: 0, title: "Ch",
            voicePresetID: "alba", voiceID: nil, voiceName: "Alba",
            languageRaw: nil, status: .pending,
            attempts: GenerationQueuePolicy.maxAttempts)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([job]).write(to: url)
        let queue = OfflineGenerationQueue(queueURL: url)
        XCTAssertTrue(queue.markRunning(job.id))
        queue.markFailedOrRetry(
            job.id, error: "Text kept changing while generating; will retry shortly.",
            retryable: true, preserveAttempt: true, backoffSeconds: 60)
        XCTAssertEqual(queue.jobs.first?.status, .pending,
                       "text-edit yield must not terminally fail the job")
        XCTAssertNotNil(queue.jobs.first?.nextAttemptAt)
    }

    // First pause reason wins; later pauses never overwrite it.
    func testMatrixFix2PauseAllNeverOverwritesReason() throws {
        let dir = try makeTempDir("MatrixPauseReason")
        let queue = makeQueue(in: dir)
        XCTAssertTrue(queue.enqueue(
            clipID: UUID(), chapterIndex: nil, title: "A",
            voice: PresetVoices.defaultVoice))
        queue.pauseAll(reason: "Download the French pack in Settings first, then Resume.")
        queue.pauseAll(reason: "Speech model keeps failing on-device.")
        queue.pauseAll()
        XCTAssertTrue(queue.isPaused)
        XCTAssertEqual(queue.pauseReason,
                       "Download the French pack in Settings first, then Resume.")
        queue.resumeAll()
        XCTAssertNil(queue.pauseReason)
    }

    // A future-envelope queue file is preserved, never recovered
    // over from .bak or overwritten by enqueue.
    func testMatrixFix2FutureEnvelopeQueuePreserved() throws {
        let dir = try makeTempDir("MatrixFutureQueue")
        let url = dir.appendingPathComponent("generation-queue.json")
        let envelope = Data(#"{"schemaVersion":99,"jobs":[]}"#.utf8)
        try envelope.write(to: url)
        let bakJob = GenerationQueueJob(
            id: UUID(), clipID: UUID(), chapterIndex: 0, title: "Old",
            voicePresetID: "alba", voiceID: nil, voiceName: "Alba",
            languageRaw: nil, status: .pending)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([bakJob]).write(
            to: URL(fileURLWithPath: url.path + ".bak"))

        let queue = OfflineGenerationQueue(queueURL: url)
        XCTAssertTrue(queue.jobs.isEmpty,
                      "older .bak must not be recovered over a future envelope")
        XCTAssertFalse(queue.enqueue(
            clipID: UUID(), chapterIndex: nil, title: "New",
            voice: PresetVoices.defaultVoice))
        XCTAssertEqual(try Data(contentsOf: url), envelope,
                       "future envelope must be preserved byte-for-byte")
    }

    // Inactive pauses generation; only background may refill. The
    // foreground queue drain likewise starts only while active.
    func testMatrixFix2InactiveIsNotBackgroundRefill() {
        XCTAssertFalse(BackgroundSynthesisPolicy.canStartBackgroundRefill(
            appState: .inactive))
        XCTAssertFalse(BackgroundSynthesisPolicy.canStartBackgroundRefill(
            appState: .active))
        XCTAssertTrue(BackgroundSynthesisPolicy.canStartBackgroundRefill(
            appState: .background))
        XCTAssertFalse(BackgroundSynthesisPolicy.shouldRefillInBackground(
            bufferedAheadSeconds: 0, wantsPlayback: true,
            thermalState: .nominal, lowPowerMode: false,
            appIsBackground: false))
        XCTAssertTrue(GenerationQueuePolicy.canStartForegroundDrain(
            appIsActive: true))
        XCTAssertFalse(GenerationQueuePolicy.canStartForegroundDrain(
            appIsActive: false))
    }

    /// Pending offline jobs explain why they are waiting instead
    /// of a bare "Queued": paused (with its reason), thermal,
    /// voice-model preparation/failure, live reading owning the
    /// model, retry backoff, and Low Power Mode slowing (never
    /// blocking) generation. Pause wins over every other reason
    /// because it is the only state needing a Resume tap.
    func testOfflineQueueWaitingReasonMessages() {
        func reason(
            isPaused: Bool = false,
            pauseReason: String? = nil,
            pendingCount: Int = 3,
            hasRunningJob: Bool = false,
            modelState: GenerationQueuePolicy.WaitingModelState = .ready,
            modelPhaseText: String = "",
            isModelCached: Bool = true,
            thermalState: ProcessInfo.ThermalState = .nominal,
            lowPowerMode: Bool = false,
            isForegroundBusy: Bool = false,
            nextBackoffDate: Date? = nil,
            missingLanguagePackName: String? = nil,
            individuallyPausedCount: Int = 0
        ) -> String {
            GenerationQueuePolicy.waitingReason(
                isPaused: isPaused, pauseReason: pauseReason,
                pendingCount: pendingCount, hasRunningJob: hasRunningJob,
                modelState: modelState, modelPhaseText: modelPhaseText,
                isModelCached: isModelCached, thermalState: thermalState,
                lowPowerMode: lowPowerMode,
                isForegroundBusy: isForegroundBusy,
                nextBackoffDate: nextBackoffDate,
                now: Date(timeIntervalSince1970: 1_000),
                missingLanguagePackName: missingLanguagePackName,
                individuallyPausedCount: individuallyPausedCount)
        }

        XCTAssertEqual(
            reason(isPaused: true, pauseReason: "Device too warm."),
            "Waiting — queue paused: Device too warm.")
        XCTAssertEqual(
            reason(isPaused: true),
            "Waiting — queue paused. Tap Resume to continue.")
        // Pause outranks thermal + low power: Resume is the action.
        XCTAssertTrue(reason(
            isPaused: true, thermalState: .critical, lowPowerMode: true
        ).contains("queue paused"))
        XCTAssertTrue(reason(thermalState: .critical).contains("too warm"))
        XCTAssertTrue(reason(thermalState: .serious).contains("device is warm"))
        XCTAssertTrue(reason(modelState: .failed("Model files missing."))
            .contains("voice model problem: Model files missing."))
        XCTAssertTrue(reason(
            modelState: .preparing,
            modelPhaseText: "Downloading voice model… 42%")
            .contains("Downloading voice model… 42%"))
        XCTAssertTrue(reason(modelState: .loading)
            .contains("loading voice model"))
        XCTAssertTrue(reason(modelState: .notPrepared, isModelCached: false)
            .contains("needs to download"))
        XCTAssertTrue(reason(isForegroundBusy: true)
            .contains("live reading is using the voice model"))
        XCTAssertTrue(reason(
            nextBackoffDate: Date(timeIntervalSince1970: 1_060))
            .contains("retrying soon"))
        XCTAssertTrue(reason(lowPowerMode: true)
            .contains("Low Power Mode is on"))
        XCTAssertTrue(reason(hasRunningJob: true, lowPowerMode: true)
            .contains("Queued behind the chapter generating now"))
        XCTAssertTrue(reason(hasRunningJob: true, lowPowerMode: true)
            .contains("Low Power Mode"))
        XCTAssertEqual(reason(), "Waiting to start…")
        XCTAssertEqual(reason(pendingCount: 0, hasRunningJob: true),
                       "Generating now…")
        XCTAssertEqual(reason(pendingCount: 0), "")
        // M4: job-language pack + individually-paused are named,
        // not hidden behind current-language/idle wording.
        XCTAssertTrue(reason(missingLanguagePackName: "French")
            .contains("download the French pack in Settings"))
        XCTAssertTrue(reason(pendingCount: 0, individuallyPausedCount: 2)
            .contains("2 downloads are paused individually"))
        XCTAssertTrue(reason(pendingCount: 0, individuallyPausedCount: 1)
            .contains("1 download is paused individually"))
    }

    /// M1: a reasonless first pause must not hide a later
    /// actionable reason; first actionable reason still wins.
    func testPauseAllReasonlessFirstPauseUpgradesToActionableReason() throws {
        let dir = try makeTempDir("MatrixPauseReasonUpgrade")
        let queue = makeQueue(in: dir)
        XCTAssertTrue(queue.enqueue(
            clipID: UUID(), chapterIndex: nil, title: "A",
            voice: PresetVoices.defaultVoice))
        queue.pauseAll()
        XCTAssertNil(queue.pauseReason)
        queue.pauseAll(reason: "Download the French pack in Settings first, then Resume.")
        XCTAssertEqual(queue.pauseReason,
                       "Download the French pack in Settings first, then Resume.")
        XCTAssertEqual(queue.jobs.first?.lastError, queue.pauseReason,
                       "already-paused job picks up the upgraded reason")
        queue.pauseAll(reason: "Speech model keeps failing on-device.")
        XCTAssertEqual(queue.pauseReason,
                       "Download the French pack in Settings first, then Resume.",
                       "first actionable reason wins")
        queue.pauseAll()
        XCTAssertEqual(queue.pauseReason,
                       "Download the French pack in Settings first, then Resume.")
    }

    /// Concurrent acquire/release are serialised FIFO: no stranded
    /// CPU mode with zero owners, no GPU swap-back under a holder,
    /// and a second acquire during the first swap reports the mode
    /// it will actually get.
    @MainActor
    func testBackgroundCPUModeConcurrentAcquireReleaseSerialised() async {
        let engine = TTSEngine()
        engine.applicationStateForBackgroundCPUMode = { .background }
        // Two owners acquire concurrently; both must observe CPU on.
        async let first = engine.acquireBackgroundCPUMode(owner: "live-reader-refill")
        async let second = engine.acquireBackgroundCPUMode(owner: "offline-queue")
        let results = await [first, second]
        XCTAssertEqual(results, [true, true])
        XCTAssertTrue(engine.isBackgroundCPUMode)
        XCTAssertTrue(engine.backgroundCPUModeIsHeld(by: "live-reader-refill"))
        XCTAssertTrue(engine.backgroundCPUModeIsHeld(by: "offline-queue"))

        // Release one concurrently with a third acquire: mode stays
        // on throughout for the remaining holders.
        async let release: Void = engine.releaseBackgroundCPUMode(owner: "offline-queue")
        async let third = engine.acquireBackgroundCPUMode(owner: "legacy")
        _ = await release
        let thirdResult = await third
        XCTAssertTrue(thirdResult)
        XCTAssertTrue(engine.isBackgroundCPUMode)
        XCTAssertFalse(engine.backgroundCPUModeIsHeld(by: "offline-queue"))

        // Release all concurrently: final state is off, no owners.
        async let r1: Void = engine.releaseBackgroundCPUMode(owner: "live-reader-refill")
        async let r2: Void = engine.releaseBackgroundCPUMode(owner: "legacy")
        _ = await [r1, r2]
        XCTAssertFalse(engine.isBackgroundCPUMode,
                       "last release swaps back; CPU mode never stranded ownerless")
        XCTAssertFalse(engine.backgroundCPUModeIsHeld(by: "live-reader-refill"))
        XCTAssertFalse(engine.backgroundCPUModeIsHeld(by: "legacy"))
        XCTAssertEqual(engine.backgroundCPUModeOperationsInFlight, 0)

        // Acquire racing its own release: whichever order the two
        // operations enqueue in, owners and mode must agree at the
        // end (never CPU on with no owner, never a hold with the
        // GPU manager swapped back under it).
        async let acq = engine.acquireBackgroundCPUMode(owner: "offline-queue")
        async let rel: Void = engine.releaseBackgroundCPUMode(owner: "offline-queue")
        _ = await acq
        _ = await rel
        XCTAssertEqual(engine.isBackgroundCPUMode,
                       engine.backgroundCPUModeIsHeld(by: "offline-queue"))
        await engine.releaseBackgroundCPUMode(owner: "offline-queue")
        XCTAssertFalse(engine.isBackgroundCPUMode)
    }
}

/// PR #116 matrix fixes (F6, F12, F13, F16): queue behaviour.
/// OfflineGenerationQueue is @MainActor; without this the class
/// fails to compile (main-actor-isolated init/methods called from
/// a synchronous nonisolated context).
@MainActor
final class Matrix116QueueTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeQueue(in dir: URL) -> OfflineGenerationQueue {
        OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
    }

    /// F13: resumeAll releases global pauses only; an individually
    /// paused job stays paused until explicitly resumed.
    func testResumeAllLeavesIndividuallyPausedJob() throws {
        let queue = makeQueue(in: try makeTempDir("Matrix116Resume"))
        let clipA = UUID(), clipB = UUID()
        XCTAssertTrue(queue.enqueue(clipID: clipA, chapterIndex: nil, title: "A",
                                    voice: PresetVoices.defaultVoice))
        XCTAssertTrue(queue.enqueue(clipID: clipB, chapterIndex: nil, title: "B",
                                    voice: PresetVoices.defaultVoice))
        let idA = try XCTUnwrap(queue.jobs.first { $0.clipID == clipA }?.id)
        let idB = try XCTUnwrap(queue.jobs.first { $0.clipID == clipB }?.id)
        queue.markPaused(idA)
        queue.pauseAll()
        queue.resumeAll()
        XCTAssertEqual(queue.jobs.first { $0.id == idA }?.status, .paused,
                       "individual pause survives resumeAll")
        XCTAssertEqual(queue.jobs.first { $0.id == idB }?.status, .pending,
                       "global pause released by resumeAll")
        XCTAssertTrue(queue.resumeJob(id: idA))
        XCTAssertEqual(queue.jobs.first { $0.id == idA }?.status, .pending)
    }

    /// F6: missing-language head can be skipped for a runnable job.
    func testNextPendingJobSkipsExcludedHead() throws {
        let queue = makeQueue(in: try makeTempDir("Matrix116Skip"))
        let clipA = UUID(), clipB = UUID()
        XCTAssertTrue(queue.enqueue(clipID: clipA, chapterIndex: nil, title: "FR",
                                    voice: PresetVoices.defaultVoice, languageRaw: "fr"))
        XCTAssertTrue(queue.enqueue(clipID: clipB, chapterIndex: nil, title: "EN",
                                    voice: PresetVoices.defaultVoice, languageRaw: "en"))
        let head = try XCTUnwrap(queue.nextPendingJob())
        XCTAssertEqual(head.clipID, clipA)
        let skipped = queue.nextPendingJob(excludingIDs: [head.id], respectBackoff: true)
        XCTAssertEqual(skipped?.clipID, clipB,
                       "cached-language job runs behind missing-pack head")
    }

    /// F12/F16: re-enqueue of a running job with a changed snapshot
    /// appends a follow-up; running jobs count as schedulable.
    func testRunningReenqueueChangedVoiceAppendsFollowUp() throws {
        let queue = makeQueue(in: try makeTempDir("Matrix116FollowUp"))
        let clip = UUID()
        XCTAssertTrue(queue.enqueue(clipID: clip, chapterIndex: 0, title: "Ch",
                                    voice: PresetVoices.all[0]))
        let runningID = try XCTUnwrap(queue.jobs.first?.id)
        XCTAssertTrue(queue.markRunning(runningID))
        XCTAssertEqual(queue.schedulableCount, 1, "running counts for BG scheduling")
        XCTAssertTrue(queue.hasSchedulableJobWithCachedLanguage(
            { _ in true }, fallbackLanguage: .english))
        XCTAssertTrue(queue.enqueue(clipID: clip, chapterIndex: 0, title: "Ch",
                                    voice: PresetVoices.all[2]),
                      "changed snapshot while running queues a follow-up")
        XCTAssertEqual(queue.jobs.count, 2)
        XCTAssertEqual(queue.jobs.filter { $0.status == .running }.count, 1)
        XCTAssertEqual(queue.jobs.filter { $0.status == .pending }.count, 1)
        XCTAssertFalse(queue.enqueue(clipID: clip, chapterIndex: 0, title: "Ch",
                                     voice: PresetVoices.all[2]),
                       "identical follow-up snapshot dedupes")
    }
}
