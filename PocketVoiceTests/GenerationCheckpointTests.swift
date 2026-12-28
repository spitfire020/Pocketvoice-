import XCTest
@testable import PocketVoice

final class GenerationCheckpointTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func samples(_ count: Int, value: Float = 0.25) -> [Float] {
        [Float](repeating: value, count: count)
    }

    // MARK: - Checkpoint save & resume after interruption

    func testCheckpointSaveAndResumeAfterInterruption() throws {
        let root = try makeTempDir("CheckpointResume")
        let store = GenerationCheckpointStore(root: root)
        let identity = "clip-resume"
        let textHash = GenerationStorage.textHash("Hello world.\n\nSecond paragraph.")
        _ = try store.prepare(identity: identity, textHash: textHash, chunkTotal: 3)

        _ = try store.saveChunk(identity: identity, index: 0, samples: samples(8, value: 0.1), peak: 0.1, voiceKey: "alba")
        _ = try store.saveChunk(identity: identity, index: 1, samples: samples(10, value: 0.2), peak: 0.2, voiceKey: "alba")

        // Simulate process death: a new store instance reads the same directory.
        let relaunched = GenerationCheckpointStore(root: root)
        let manifest = try XCTUnwrap(
            relaunched.loadValidManifest(identity: identity, textHash: textHash, chunkTotal: 3)
        )
        XCTAssertEqual(manifest.completedPrefixCount, 2)
        XCTAssertEqual(manifest.chunks.count, 2)
        XCTAssertTrue(relaunched.hasResumableProgress(identity: identity, textHash: textHash, chunkTotal: 3))

        let first = try XCTUnwrap(relaunched.loadChunkSamples(identity: identity, record: manifest.chunks[0]))
        XCTAssertEqual(first.count, 8)
        XCTAssertEqual(first[0], 0.1, accuracy: 0.0001)

        // Resume writes the remaining chunk, then commit cleanup removes the directory.
        _ = try relaunched.saveChunk(identity: identity, index: 2, samples: samples(6, value: 0.3), peak: 0.3, voiceKey: "alba")
        let finished = try XCTUnwrap(
            relaunched.loadValidManifest(identity: identity, textHash: textHash, chunkTotal: 3)
        )
        XCTAssertEqual(finished.completedPrefixCount, 3)
        XCTAssertFalse(relaunched.hasResumableProgress(identity: identity, textHash: textHash, chunkTotal: 3))

        relaunched.remove(identity: identity)
        XCTAssertNil(relaunched.loadValidManifest(identity: identity, textHash: textHash, chunkTotal: 3))
        XCTAssertFalse(FileManager.default.fileExists(atPath: relaunched.directory(for: identity).path))
    }

    func testTruncatedChunkIsDroppedOnResume() throws {
        let root = try makeTempDir("CheckpointTruncated")
        let store = GenerationCheckpointStore(root: root)
        let identity = "clip-truncated"
        let textHash = "abc"
        _ = try store.prepare(identity: identity, textHash: textHash, chunkTotal: 2)
        let record = try store.saveChunk(identity: identity, index: 0, samples: samples(12), peak: 0.25, voiceKey: "alba")
        let url = store.chunkURL(identity: identity, filename: record.filename)
        try Data([0x00, 0x01]).write(to: url)

        let manifest = try XCTUnwrap(store.loadValidManifest(identity: identity, textHash: textHash, chunkTotal: 2))
        XCTAssertEqual(manifest.completedPrefixCount, 0)
        XCTAssertTrue(manifest.chunks.isEmpty)
    }

    func testTextChangeInvalidatesCheckpoint() throws {
        let root = try makeTempDir("CheckpointTextChange")
        let store = GenerationCheckpointStore(root: root)
        let identity = "clip-text"
        _ = try store.prepare(identity: identity, textHash: "old", chunkTotal: 2)
        _ = try store.saveChunk(identity: identity, index: 0, samples: samples(4), peak: 0.2, voiceKey: "alba")

        XCTAssertNil(store.loadValidManifest(identity: identity, textHash: "new", chunkTotal: 2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.directory(for: identity).path))
    }

    // MARK: - Mid-generation voice switch preserves finished chunks

    func testMidGenerationVoiceSwitchPreservesFinishedChunks() throws {
        let root = try makeTempDir("CheckpointVoiceSwitch")
        let store = GenerationCheckpointStore(root: root)
        let identity = "clip-voice"
        let textHash = "voice-switch-text"
        _ = try store.prepare(identity: identity, textHash: textHash, chunkTotal: 3)

        _ = try store.saveChunk(identity: identity, index: 0, samples: samples(5, value: 0.11), peak: 0.11, voiceKey: "alba")
        _ = try store.saveChunk(identity: identity, index: 1, samples: samples(7, value: 0.22), peak: 0.22, voiceKey: "anna")

        let manifest = try XCTUnwrap(store.loadValidManifest(identity: identity, textHash: textHash, chunkTotal: 3))
        XCTAssertEqual(manifest.completedPrefixCount, 2)
        XCTAssertTrue(manifest.mixedVoice)
        XCTAssertEqual(manifest.chunks.map(\.voiceKey), ["alba", "anna"])

        let kept = try XCTUnwrap(store.loadChunkSamples(identity: identity, record: manifest.chunks[0]))
        XCTAssertEqual(kept[0], 0.11, accuracy: 0.0001)

        // Remaining chunk uses the new voice; earlier chunks stay intact.
        _ = try store.saveChunk(identity: identity, index: 2, samples: samples(4, value: 0.33), peak: 0.33, voiceKey: "anna")
        let finished = try XCTUnwrap(store.loadValidManifest(identity: identity, textHash: textHash, chunkTotal: 3))
        XCTAssertEqual(finished.chunks.map(\.voiceKey), ["alba", "anna", "anna"])
        XCTAssertEqual(finished.completedPrefixCount, 3)
    }

    func testLiveReaderVoiceOnlyChangeDetection() {
        let alba = PresetVoices.all[0]
        let anna = PresetVoices.all[1]
        let current = LiveReaderSettings(
            voice: alba,
            secondVoice: anna,
            controls: VoiceControls(speed: 1.0, pitchSemitones: 0),
            expressiveness: .natural,
            dialogue: false
        )
        var voiceChanged = current
        voiceChanged.voice = anna
        XCTAssertTrue(LiveReaderPlayer.isVoiceOnlyChange(from: current, to: voiceChanged))

        var speedChanged = current
        speedChanged.controls.speed = 1.25
        XCTAssertFalse(LiveReaderPlayer.isVoiceOnlyChange(from: current, to: speedChanged))
    }

    // MARK: - Live-reader disk persistence across reloads

    @MainActor
    func testLiveReaderDiskPersistenceAcrossReloads() throws {
        let root = try makeTempDir("LiveReaderPersist")
        let store = LiveReaderDiskStore(root: root)
        let text = "First sentence. Second sentence."
        let identity = "reader-reload"
        let sentences = LiveReaderPlayer.sentences(for: text)
        XCTAssertGreaterThanOrEqual(sentences.count, 2)

        _ = try store.prepare(
            identity: identity,
            textHash: GenerationStorage.textHash(text),
            sentenceCount: sentences.count
        )
        let wav = VoiceAudioProcessor.encodeWAV(samples: samples(240, value: 0.05), sampleRate: 24_000)
        _ = try store.saveSentence(
            identity: identity,
            index: 0,
            wavData: wav,
            sampleCount: 240,
            duration: 0.01,
            voiceKey: "alba"
        )

        let player = LiveReaderPlayer()
        player.restorePersistedSessionForTesting(text: text, identity: identity, store: store)
        XCTAssertEqual(player.persistedReadyCountForTesting(), 1)
        XCTAssertEqual(player.states[0], .ready(duration: 0.01))
        XCTAssertEqual(player.states[1], .pending)

        // A second restore (app relaunch / switching back) still sees the file.
        let relaunchedStore = LiveReaderDiskStore(root: root)
        let relaunched = LiveReaderPlayer()
        relaunched.restorePersistedSessionForTesting(text: text, identity: identity, store: relaunchedStore)
        XCTAssertEqual(relaunched.persistedReadyCountForTesting(), 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: relaunchedStore.sentenceURL(identity: identity, index: 0).path))
    }

    func testLiveReaderTextMismatchDoesNotRestoreOldAudio() throws {
        let root = try makeTempDir("LiveReaderMismatch")
        let store = LiveReaderDiskStore(root: root)
        let original = "Original sentence."
        let identity = "reader-mismatch"
        let sentences = LiveReaderPlayer.sentences(for: original)
        _ = try store.prepare(
            identity: identity,
            textHash: GenerationStorage.textHash(original),
            sentenceCount: sentences.count
        )
        let wav = VoiceAudioProcessor.encodeWAV(samples: samples(120), sampleRate: 24_000)
        _ = try store.saveSentence(
            identity: identity, index: 0, wavData: wav, sampleCount: 120, duration: 0.005, voiceKey: "alba"
        )

        XCTAssertNil(
            store.loadValidManifest(
                identity: identity,
                textHash: GenerationStorage.textHash("Edited sentence."),
                sentenceCount: sentences.count
            )
        )
    }

    // MARK: - Library download progress state

    @MainActor
    func testLibraryDownloadProgressState() throws {
        let dir = try makeTempDir("LibraryDownloadProgress")
        let store = LibraryStore(libraryRoot: dir)
        let clipID = UUID()
        store.beginDownload(clipID: clipID, isResuming: true)
        let started = try XCTUnwrap(store.downloadProgress)
        XCTAssertEqual(started.clipID, clipID)
        XCTAssertTrue(started.isResuming)
        XCTAssertEqual(started.percent, 0)

        store.updateDownloadProgress(
            clipID: clipID,
            progress: TTSEngine.GenerationProgress(
                fraction: 0.42,
                chunkDone: 2,
                chunkTotal: 5,
                generatedAudioSeconds: 8,
                estimatedTotalAudioSeconds: 20,
                elapsedSeconds: 6,
                etaSeconds: 9,
                speedRTFx: 1.3
            )
        )
        let updated = try XCTUnwrap(store.downloadProgress)
        XCTAssertEqual(updated.percent, 42)
        XCTAssertEqual(updated.chunkLabel, "Part 3 of 5")
        XCTAssertEqual(updated.progress.etaSeconds, 9)

        // Progress for a different clip must not overwrite the active download.
        store.updateDownloadProgress(
            clipID: UUID(),
            progress: TTSEngine.GenerationProgress(
                fraction: 1, chunkDone: 1, chunkTotal: 1,
                generatedAudioSeconds: 1, estimatedTotalAudioSeconds: 1,
                elapsedSeconds: 1, etaSeconds: 0, speedRTFx: 1
            )
        )
        XCTAssertEqual(store.downloadProgress?.percent, 42)

        store.endDownload(clipID: clipID)
        XCTAssertNil(store.downloadProgress)
    }

    @MainActor
    func testLibraryDeleteCleansCheckpointsAndLiveReaderCache() throws {
        let dir = try makeTempDir("LibraryCleanup")
        let store = LibraryStore(libraryRoot: dir)
        let added = store.addOrFindText(text: "Cleanup me please.", voice: PresetVoices.defaultVoice)
        let clip = try XCTUnwrap(added?.clip)

        let checkpoints = GenerationCheckpointStore()
        let live = LiveReaderDiskStore()
        _ = try checkpoints.prepare(identity: clip.id.uuidString, textHash: "hash", chunkTotal: 1)
        _ = try live.prepare(identity: clip.id.uuidString, textHash: "hash", sentenceCount: 1)
        addTeardownBlock {
            checkpoints.removeAll(clipID: clip.id)
            live.removeAll(clipID: clip.id)
        }

        store.delete(clip)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpoints.directory(for: clip.id.uuidString).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: live.directory(for: clip.id.uuidString).path))
    }
}
