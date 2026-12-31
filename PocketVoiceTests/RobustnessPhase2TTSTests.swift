import XCTest
@testable import PocketVoice

/// Regression tests for the 2026-12-31 robustness Phase 2 verification
/// (TTS/audio/checkpoint gaps left by PR #91/#92/#93 on main 43b1982).
final class RobustnessPhase2TTSTests: XCTestCase {

    private func makeTempDir(prefix: String = "Phase2TTS") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    // MARK: - Checkpoint identity / crafted manifest safety (#9)

    func testSanitizedIdentityDoesNotCollideAfterSanitisation() {
        XCTAssertNotEqual(
            GenerationStorage.sanitizedIdentity("a/b"),
            GenerationStorage.sanitizedIdentity("a-b")
        )
        XCTAssertNotEqual(
            GenerationStorage.sanitizedIdentity(".."),
            GenerationStorage.sanitizedIdentity(".")
        )
        // Canonical identities are unchanged (existing caches still hit).
        let uuid = UUID().uuidString
        XCTAssertEqual(GenerationStorage.sanitizedIdentity(uuid), uuid)
        XCTAssertEqual(
            GenerationStorage.sanitizedIdentity("\(uuid)-ch3"),
            "\(uuid)-ch3"
        )
    }

    func testCheckpointManifestOverflowAndDuplicatesRejected() throws {
        let root = try makeTempDir(prefix: "CheckpointCrafted")
        let store = GenerationCheckpointStore(root: root)
        let identity = "crafted"
        let dir = store.directory(for: identity)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // One valid chunk file.
        let samples: [Float] = [0.1, -0.1, 0.2, -0.2]
        _ = try store.saveChunk(
            identity: identity, index: 0, samples: samples,
            peak: 0.2, voiceKey: "alba", textHash: "hash", chunkTotal: 2
        )
        // Craft a manifest with an overflowing sampleCount, a duplicate
        // index, and an out-of-range index alongside the valid record.
        let crafted = GenerationCheckpointManifest(
            identity: identity,
            textHash: "hash",
            chunkTotal: 2,
            chunks: [
                GenerationChunkRecord(index: 0, sampleCount: 4, peak: 0.2, voiceKey: "alba", filename: "0000.f32"),
                GenerationChunkRecord(index: 0, sampleCount: 4, peak: 0.2, voiceKey: "alba", filename: "0000.f32"),
                GenerationChunkRecord(index: 1, sampleCount: Int.max, peak: 0.2, voiceKey: "alba", filename: "0001.f32"),
                GenerationChunkRecord(index: 7, sampleCount: 4, peak: 0.2, voiceKey: "alba", filename: "0007.f32"),
            ]
        )
        let data = try JSONEncoder().encode(crafted)
        try data.write(to: store.manifestURL(for: identity), options: .atomic)

        let loaded = try XCTUnwrap(
            store.loadValidManifest(identity: identity, textHash: "hash", chunkTotal: 2)
        )
        XCTAssertEqual(loaded.chunks.count, 1)
        XCTAssertEqual(loaded.chunks.first?.index, 0)
        XCTAssertNil(GenerationAudioIO.readFloats(
            from: dir.appendingPathComponent("0000.f32"),
            sampleCount: Int.max
        ))
    }

    func testSaveChunkRejectsNonFinitePeak() throws {
        let root = try makeTempDir(prefix: "CheckpointPeak")
        let store = GenerationCheckpointStore(root: root)
        XCTAssertThrowsError(try store.saveChunk(
            identity: "peak", index: 0, samples: [0.1],
            peak: .nan, voiceKey: "alba", textHash: "h", chunkTotal: 1
        ))
    }

    // MARK: - Live-reader cache fingerprint (#14)

    func testLiveReaderManifestFingerprintGate() throws {
        let root = try makeTempDir(prefix: "ReaderFingerprint")
        let store = LiveReaderDiskStore(root: root)
        let identity = "reader-fp"
        _ = try store.prepare(
            identity: identity, textHash: "hash", sentenceCount: 2,
            settingsFingerprint: "voice-a"
        )
        let wav = VoiceAudioProcessor.encodeWAV(
            samples: [Float](repeating: 0.05, count: 240), sampleRate: 24_000
        )
        _ = try store.saveSentence(
            identity: identity, index: 0, wavData: wav,
            sampleCount: 240, duration: 0.01, voiceKey: "alba"
        )
        XCTAssertNotNil(store.loadValidManifest(
            identity: identity, textHash: "hash", sentenceCount: 2,
            settingsFingerprint: "voice-a"
        ))
        XCTAssertNil(store.loadValidManifest(
            identity: identity, textHash: "hash", sentenceCount: 2,
            settingsFingerprint: "voice-b"
        ), "stale-voice cache must not restore")
        // Truncated sentence file is rejected by size validation.
        let file = store.sentenceURL(identity: identity, index: 0)
        try Data(count: 60).write(to: file)
        let loaded = store.loadValidManifest(
            identity: identity, textHash: "hash", sentenceCount: 2,
            settingsFingerprint: "voice-a"
        )
        XCTAssertEqual(loaded?.sentences.count, 0)
    }

    func testSaveSentenceRejectsTruncatedWAV() throws {
        let root = try makeTempDir(prefix: "SentenceTruncated")
        let store = LiveReaderDiskStore(root: root)
        _ = try store.prepare(identity: "s", textHash: "h", sentenceCount: 1)
        XCTAssertThrowsError(try store.saveSentence(
            identity: "s", index: 0, wavData: Data(count: 60),
            sampleCount: 240, duration: 0.01, voiceKey: "alba"
        ))
    }

    // MARK: - Synthesis cache WAV validation (#14)

    func testIsValidCachedWAV() throws {
        let dir = try makeTempDir(prefix: "CacheWAV")
        let valid = dir.appendingPathComponent("valid.wav")
        try VoiceAudioProcessor.encodeWAV(
            samples: [Float](repeating: 0.1, count: 480), sampleRate: 24_000
        ).write(to: valid)
        XCTAssertTrue(TTSEngine.isValidCachedWAV(at: valid))

        let truncated = dir.appendingPathComponent("truncated.wav")
        let full = try Data(contentsOf: valid)
        try full.prefix(100).write(to: truncated)
        XCTAssertFalse(TTSEngine.isValidCachedWAV(at: truncated))

        let garbage = dir.appendingPathComponent("garbage.wav")
        try Data(count: 200).write(to: garbage)
        XCTAssertFalse(TTSEngine.isValidCachedWAV(at: garbage))
        XCTAssertFalse(TTSEngine.isValidCachedWAV(at: dir.appendingPathComponent("missing.wav")))
    }

    func testSynthesisCacheKeyChangesWithVoiceDataFilename() {
        var voice = PresetVoices.defaultVoice
        voice.presetID = nil
        voice.referenceFilename = "ref-a.wav"
        voice.voiceDataFilename = "data-a.bin"
        let urlA = TTSEngine.synthesisCacheURL(
            text: "Hello", voice: voice, precision: .full,
            expressiveness: .natural, normalized: true
        )
        voice.voiceDataFilename = "data-b.bin"
        let urlB = TTSEngine.synthesisCacheURL(
            text: "Hello", voice: voice, precision: .full,
            expressiveness: .natural, normalized: true
        )
        XCTAssertNotEqual(urlA, urlB)
    }

    // MARK: - Paragraph cap (#16)

    func testParagraphsAreCapped() {
        let sentence = "This is a sentence that keeps going with more words. "
        let giant = String(repeating: sentence, count: 200) // ~10k chars, no blank lines
        let paragraphs = SpeechTextNormalizer.paragraphs(from: giant)
        XCTAssertGreaterThan(paragraphs.count, 1)
        for paragraph in paragraphs {
            XCTAssertLessThanOrEqual(
                paragraph.count,
                SpeechTextNormalizer.maxParagraphCharacters
            )
        }
        // No text is lost (modulo boundary whitespace).
        let rejoined = paragraphs.joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace }).count
        let original = giant.split(whereSeparator: { $0.isWhitespace }).count
        XCTAssertEqual(rejoined, original)
    }

    // MARK: - Mini-player source follows playback (#15)

    func testNowPlayingSourceFollowsActualPlayback() {
        // Paused reader + playing clip -> clip.
        XCTAssertEqual(
            NowPlayingBar.resolveSource(
                readerActive: true, readerPlaying: false,
                clipActive: true, clipPlaying: true,
                liveActive: false, livePaused: false
            ),
            .clip
        )
        // Paused reader + live stream -> live.
        XCTAssertEqual(
            NowPlayingBar.resolveSource(
                readerActive: true, readerPlaying: false,
                clipActive: false, clipPlaying: false,
                liveActive: true, livePaused: false
            ),
            .live
        )
        // Playing reader wins over paused clip.
        XCTAssertEqual(
            NowPlayingBar.resolveSource(
                readerActive: true, readerPlaying: true,
                clipActive: true, clipPlaying: false,
                liveActive: false, livePaused: false
            ),
            .reader
        )
        // Everything paused: reader session remains the surface.
        XCTAssertEqual(
            NowPlayingBar.resolveSource(
                readerActive: true, readerPlaying: false,
                clipActive: true, clipPlaying: false,
                liveActive: true, livePaused: true
            ),
            .reader
        )
    }

    // MARK: - Gate: foreground cancels all background jobs (#13)

    @MainActor
    func testForegroundGateCancelsAllQueuedBackgroundJobs() async throws {
        let engine = TTSEngine()
        let started = expectation(description: "first background job started")
        var cancelledCount = 0
        // Two background jobs: first holds the gate, second queues behind.
        let first = Task { @MainActor in
            try? await engine.withInferenceGate(isBackgroundJob: true) {
                started.fulfill()
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    cancelledCount += 1
                    throw error
                }
            }
        }
        await fulfillment(of: [started], timeout: 5)
        let second = Task { @MainActor in
            try? await engine.withInferenceGate(isBackgroundJob: true) {
                // Should never run: foreground preempts the whole queue.
                XCTFail("queued background job ran ahead of foreground")
            }
        }
        // Let the second job register in the gate queue.
        try await Task.sleep(nanoseconds: 200_000_000)
        let foreground = Task { @MainActor in
            try? await engine.withInferenceGate(isBackgroundJob: false) { }
        }
        _ = await foreground.value
        _ = await first.value
        _ = await second.value
        XCTAssertEqual(cancelledCount, 1)
    }
}
