import XCTest
@testable import PocketVoice

/// Regression tests for the 2026-12-31 line-by-line audit, Area 1
/// (core/storage), findings P1 #1-#8, P2 #9-#22, P3 #23-#32 where they
/// land in core/storage-owned files.
final class Area1CoreStorageTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // P1 #2: reserved filenames never resolve inside a store root.
    func testReservedFilenamesAreRejected() throws {
        let dir = try makeTempDir("Reserved")
        for name in ["clips.json", "collections.json", "generation-queue.json",
                     "voices.json", "clips.json.bak", "generation-queue.json.state.json",
                     "manifest.json", ".hidden.wav", "clips.corrupt-1-abcd.json"] {
            XCTAssertNil(LibraryStore.containedFileURL(filename: name, under: dir), name)
        }
        XCTAssertNotNil(LibraryStore.containedFileURL(filename: "\(UUID().uuidString).wav", under: dir))
    }

    // P1 #7: deleting a clip the store does not hold deletes nothing.
    @MainActor
    func testDeleteStaleClipDoesNotDeleteFiles() throws {
        let dir = try makeTempDir("DeleteStale")
        let store = LibraryStore(libraryRoot: dir)
        let added = try XCTUnwrap(store.addOrFindText(text: "Keep me.", voice: PresetVoices.defaultVoice)?.clip)
        let clipsURL = dir.appendingPathComponent("clips.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipsURL.path))

        var stale = added
        stale.id = UUID()
        stale.filename = "clips.json"
        XCTAssertFalse(store.delete(stale))
        store.deleteDownload(stale)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipsURL.path))
        XCTAssertEqual(store.clips.count, 1)
    }

    // P1 #1: sidecar deletion/overwrite is deferred until after commit.
    @MainActor
    func testSidecarChangesAreStagedUntilCommit() throws {
        let dir = try makeTempDir("SidecarStage")
        let clipID = UUID()
        let longText = String(repeating: "Long sentence. ", count: 300)
        var clip = LibraryClip(
            id: clipID, text: longText, voiceName: "Alba",
            filename: "\(clipID.uuidString).wav", createdAt: Date(),
            isDownloaded: false, hasExternalText: true
        )
        let sidecar = AppDirectories.clipTextURL(for: clipID, under: dir)
        try FileManager.default.createDirectory(
            at: sidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(longText.utf8).write(to: sidecar)

        // Shrink: prepare must not delete the sidecar before commit.
        clip.text = "Short now."
        let shrink = LibraryStore.prepareClipsForPersistence([clip], libraryRoot: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path),
                      "sidecar deleted before metadata commit")
        XCTAssertFalse(shrink.clips[0].hasExternalText)
        shrink.discardPending()
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))
        shrink.commitSidecars()
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))

        // Long edit: prepare stages, old sidecar intact until commit.
        try Data(longText.utf8).write(to: sidecar)
        let edited = String(repeating: "Edited sentence. ", count: 300)
        clip.text = edited
        clip.hasExternalText = true
        let edit = LibraryStore.prepareClipsForPersistence([clip], libraryRoot: dir)
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), longText,
                       "sidecar overwritten before metadata commit")
        XCTAssertEqual(edit.clips[0].externalTextFingerprint,
                       LibraryStore.textFingerprint(edited))
        edit.discardPending()
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), longText)

        let edit2 = LibraryStore.prepareClipsForPersistence([clip], libraryRoot: dir)
        edit2.commitSidecars()
        XCTAssertEqual(try String(contentsOf: sidecar, encoding: .utf8), edited)
    }

    // P1 #3: screenshot seed never touches a corrupt/real library or stats.
    func testScreenshotSeedPreservesCorruptLibraryAndStats() throws {
        let dir = try makeTempDir("SeedCorrupt")
        let clipsURL = dir.appendingPathComponent("clips.json")
        let corrupt = Data("{not-json".utf8)
        try corrupt.write(to: clipsURL)
        let suite = "SeedTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["2020-01-01"], forKey: "listeningDays")

        let applied = ScreenshotSeed.applyIfRequested(
            enabled: true, defaults: defaults, libraryRoot: dir)
        XCTAssertFalse(applied)
        XCTAssertEqual(try Data(contentsOf: clipsURL), corrupt)
        XCTAssertEqual(defaults.stringArray(forKey: "listeningDays"), ["2020-01-01"])
        XCTAssertFalse(defaults.bool(forKey: "hasSeenOnboarding"))
    }

    func testScreenshotSeedAppliesToEmptyLibrary() throws {
        let dir = try makeTempDir("SeedEmpty")
        let suite = "SeedTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(ScreenshotSeed.applyIfRequested(
            enabled: true, defaults: defaults, libraryRoot: dir))
        let data = try Data(contentsOf: dir.appendingPathComponent("clips.json"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode([LibraryClip].self, from: data).count, 3)
    }

    // P1 #4 / P3 #27: forged far-future expiry and duplicate headers.
    func testClipboardExpiryCapAndDuplicateHeaders() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let forged = "PocketVoiceShare:v1\nExpires: \(Int(now.timeIntervalSince1970) + 86_400 * 365)\n---\nBody"
        XCTAssertEqual(ClipboardSharePayload.parse(forged, now: now), .expired)

        let duplicate = """
        PocketVoiceShare:v1
        Title: First
        Title: Second
        Expires: \(Int(now.timeIntervalSince1970) + 600)
        Expires: \(Int(now.timeIntervalSince1970) + 86_400 * 365)
        ---
        Body
        """
        guard case .valid(let payload) = ClipboardSharePayload.parse(duplicate, now: now) else {
            return XCTFail("expected valid payload")
        }
        XCTAssertEqual(payload.title, "First")
    }

    // P1 #5: queue persistence failure rolls back and reports failure.
    @MainActor
    func testQueueEnqueueRollsBackOnSaveFailure() throws {
        let dir = try makeTempDir("QueueFail")
        // Parent path is a regular file: directory creation must fail.
        let blocker = dir.appendingPathComponent("blocker")
        try Data("x".utf8).write(to: blocker)
        let queue = OfflineGenerationQueue(
            queueURL: blocker.appendingPathComponent("generation-queue.json"))
        let added = queue.enqueue(
            clipID: UUID(), chapterIndex: nil, title: "T",
            voice: PresetVoices.defaultVoice)
        XCTAssertFalse(added)
        XCTAssertTrue(queue.jobs.isEmpty)
        XCTAssertNotNil(queue.lastSaveError)
    }

    // P2 #22: duplicate job IDs / (clip, chapter) pairs deduped at load.
    @MainActor
    func testQueueLoadDedupesJobs() throws {
        let dir = try makeTempDir("QueueDedupe")
        let queueURL = dir.appendingPathComponent("generation-queue.json")
        let clipID = UUID()
        func job(id: UUID) -> GenerationQueueJob {
            GenerationQueueJob(
                id: id, clipID: clipID, chapterIndex: 0, title: "Ch",
                voicePresetID: "alba", voiceID: nil, voiceName: "Alba",
                languageRaw: nil, status: .pending)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let dupID = UUID()
        try encoder.encode([job(id: dupID), job(id: dupID), job(id: UUID())])
            .write(to: queueURL)
        let queue = OfflineGenerationQueue(queueURL: queueURL)
        XCTAssertEqual(queue.jobs.count, 1)
    }

    // P1 #6: chapter index is identity, not array position.
    @MainActor
    func testSparseChapterIndicesResolveByIdentity() throws {
        let dir = try makeTempDir("SparseChapters")
        let clipID = UUID()
        let chapters = [
            BookChapter(index: 5, title: "Five", characterCount: 10),
            BookChapter(index: 9, title: "Nine", characterCount: 10),
        ]
        let clip = LibraryClip(
            id: clipID, text: "Preview", voiceName: "Alba",
            filename: "\(clipID.uuidString).wav", createdAt: Date(),
            isDownloaded: false, chapters: chapters, bookSourceKind: .epub,
            currentChapterIndex: 9)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([clip]).write(to: dir.appendingPathComponent("clips.json"))
        for chapter in chapters {
            let url = AppDirectories.chapterTextURL(clipID: clipID, index: chapter.index, under: dir)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("Chapter \(chapter.index) text.".utf8).write(to: url)
        }
        let store = LibraryStore(libraryRoot: dir)
        store.updateChapterProgress(clipID: clipID, chapterIndex: 9, sentence: 7, completed: true)
        let loaded = try XCTUnwrap(store.clip(withID: clipID))
        XCTAssertEqual(loaded.chapters?.first(where: { $0.index == 9 })?.lastSentence, 7)
        XCTAssertEqual(loaded.chapters?.first(where: { $0.index == 5 })?.lastSentence, 0)
        XCTAssertTrue(loaded.isCompleted)
        XCTAssertGreaterThan(loaded.bookProgressFraction, 0)
    }

    // P2 #10: decode clamps numeric ranges.
    func testModelDecodeClampsRanges() throws {
        let json = """
        {"id":"11111111-1111-1111-1111-111111111111","text":"Body","voiceName":"Alba",
         "filename":"a.wav","createdAt":"2026-01-01T00:00:00Z",
         "durationSeconds":1e30,"lastPosition":-50,"preferredRate":99,
         "chapters":[{"index":-5,"title":"C","characterCount":999999999,"lastSentence":-3}]}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let clip = try decoder.decode(LibraryClip.self, from: Data(json.utf8))
        XCTAssertEqual(clip.durationSeconds, 604_800)
        XCTAssertEqual(clip.lastPosition, 0)
        XCTAssertEqual(clip.preferredRate, 4)
        XCTAssertEqual(clip.chapters?.first?.index, 0)
        XCTAssertEqual(clip.chapters?.first?.characterCount, 50_000_000)
        XCTAssertEqual(clip.chapters?.first?.lastSentence, 0)
    }

    // P2 #9: future schema preserved; corrupt copies capped/deduped.
    func testResilientStoreFutureSchemaAndCorruptCap() throws {
        let dir = try makeTempDir("Schema")
        let url = dir.appendingPathComponent("clips.json")
        try Data("[]".utf8).write(to: url)
        try Data(#"{"schemaVersion":99}"#.utf8)
            .write(to: ResilientJSONStore.schemaURL(for: url))
        let result: ResilientJSONStore.LoadResult<[LibraryClip]> =
            ResilientJSONStore.load(from: url, label: "library")
        guard case .failed = result else { return XCTFail("expected failed") }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "[]")

        let corruptURL = dir.appendingPathComponent("voices.json")
        try Data("{bad".utf8).write(to: corruptURL)
        for _ in 0..<5 { XCTAssertTrue(backupCorruptFile(at: corruptURL)) }
        let copies = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("voices.corrupt-") }
        XCTAssertEqual(copies.count, 1, "identical corrupt content preserved once")
    }

    // P1 #5 / P2 #15: bookmark mutation rolls back when save cannot land.
    @MainActor
    func testBookmarkToggleRollsBackWhenLoadFailed() throws {
        let dir = try makeTempDir("BookmarkRollback")
        let url = dir.appendingPathComponent("reader-bookmarks.json")
        try Data("{corrupt".utf8).write(to: url)
        let store = ReaderBookmarkStore(fileURL: url)
        XCTAssertTrue(store.hasLoadError)
        XCTAssertFalse(store.toggle(documentID: "doc", sentenceIndex: 1, snippet: "Line"))
        XCTAssertTrue(store.bookmarks(for: "doc").isEmpty)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{corrupt")
    }

    func testDocumentIDStableAcrossRenameAndEdit() {
        var clip = LibraryClip(
            id: UUID(), text: "Original", voiceName: "Alba",
            filename: "a.wav", createdAt: Date())
        let before = ReaderBookmarkStore.documentID(for: clip)
        clip.title = "Renamed"
        clip.text = "Edited"
        XCTAssertEqual(ReaderBookmarkStore.documentID(for: clip), before)
    }

    // P2 #16: foreign manifest identity is not adopted.
    func testCheckpointManifestIdentityValidated() throws {
        let dir = try makeTempDir("ManifestIdentity")
        let store = GenerationCheckpointStore(root: dir)
        _ = try store.prepare(identity: "alpha", textHash: "h", chunkTotal: 1)
        let alphaManifest = store.manifestURL(for: "alpha")
        let betaDir = store.directory(for: "beta")
        try FileManager.default.createDirectory(at: betaDir, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: alphaManifest, to: store.manifestURL(for: "beta"))
        XCTAssertNil(store.loadValidManifest(identity: "beta", textHash: "h", chunkTotal: 1))
        XCTAssertThrowsError(try store.saveChunk(
            identity: "beta", index: 0, samples: [0.1], peak: 0.1, voiceKey: "alba"))
    }

    func testLiveReaderSentenceDurationConsistency() throws {
        let dir = try makeTempDir("SentenceDuration")
        let store = LiveReaderDiskStore(root: dir)
        let wav = Data(repeating: 0, count: 44 + 480)
        XCTAssertThrowsError(try store.saveSentence(
            identity: "doc", index: 0, wavData: wav,
            sampleCount: 240, duration: 100, voiceKey: "alba"))
    }

    func testVoiceKeyChangesWithCloneSample() {
        var voice = VoiceProfile(
            id: UUID(), name: "Clone", kind: .cloned, presetID: "alba",
            referenceFilename: "ref1.wav", voiceDataFilename: "data1.bin", createdAt: Date())
        let before = GenerationStorage.voiceKey(for: voice)
        voice.referenceFilename = "ref2.wav"
        XCTAssertNotEqual(GenerationStorage.voiceKey(for: voice), before)
        // Cloned voice with a seed presetID must not collide with preset.
        XCTAssertEqual(VoiceStore.favouriteKey(for: voice), voice.id.uuidString)
    }

    // P3 #26: draft title-only is not empty; corrupt primary recovers .bak.
    @MainActor
    func testSpeakDraftRecoveryAndTitleOnly() throws {
        let dir = try makeTempDir("Draft")
        let store = SpeakDraftStore(directory: dir, debounceSeconds: .infinity)
        let titleOnly = SpeakDraft(
            text: "", urlText: "", importedTitle: "Article",
            importedSourceURL: "https://example.com", updatedAt: Date())
        XCTAssertFalse(titleOnly.isEmpty)
        store.flush(titleOnly)
        XCTAssertEqual(store.load()?.importedTitle, "Article")

        let second = SpeakDraft(
            text: "Second", urlText: "", importedTitle: nil,
            importedSourceURL: nil, updatedAt: Date())
        store.flush(second)
        let file = dir.appendingPathComponent("speak-draft.json")
        try Data("{corrupt".utf8).write(to: file)
        XCTAssertEqual(store.load()?.importedTitle, "Article")
    }

    // P2 #20: true refcount.
    @MainActor
    func testGenerationGuardTrueRefcount() {
        let suite = "GuardTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let guardObj = GenerationGuard()
        var states: [Bool] = []
        guardObj.applyIdleTimerDisabled = { states.append($0) }
        guardObj.acquireKeepAwake(reason: "batch", defaults: defaults)
        guardObj.acquireKeepAwake(reason: "batch", defaults: defaults)
        XCTAssertEqual(guardObj.activeReasonCount, 2)
        guardObj.releaseKeepAwake(reason: "batch")
        XCTAssertTrue(guardObj.isKeepAwakeActive)
        guardObj.releaseKeepAwake(reason: "batch")
        XCTAssertFalse(guardObj.isKeepAwakeActive)
        XCTAssertEqual(states, [true, false])
    }

    // P2 #18: pronunciation caps and single-pass replacement.
    @MainActor
    func testPronunciationCapsAndApply() throws {
        let raw = (0..<600).map {
            PronunciationEntry(word: "word\($0)", spoken: "spoken\($0)")
        } + [PronunciationEntry(word: String(repeating: "w", count: 100), spoken: "x")]
        XCTAssertEqual(PronunciationStore.sanitized(raw).count, PronunciationStore.maxEntries)

        let dir = try makeTempDir("Pronunciation")
        let store = PronunciationStore(fileURL: dir.appendingPathComponent("p.json"))
        store.add(word: "Kyutai", spoken: "Q-tie")
        XCTAssertEqual(store.apply(to: "Kyutai kyutai MyKyutai"), "Q-tie Q-tie MyKyutai")
    }

    // P3 #24: search cap, leading-only front matter, markdown escaping.
    func testReaderSearchCapFrontMatterAndMarkdown() {
        let sentences = Array(repeating: "a a a a a", count: 300)
        XCTAssertEqual(ReaderSearch.matches(query: "a", sentences: sentences).count,
                       ReaderSearch.maxMatches)

        let chapters = [
            BookChapter(index: 0, title: "Copyright", characterCount: 100),
            BookChapter(index: 1, title: "Chapter 1", characterCount: 9_000),
            BookChapter(index: 2, title: "About the Author", characterCount: 100),
        ]
        let partitioned = FrontMatterDetector.partition(chapters: chapters, skipFrontMatter: true)
        XCTAssertEqual(partitioned.skipped.map(\.index), [0])
        XCTAssertEqual(partitioned.queueable.map(\.index), [1, 2])

        let md = ReaderMarkdownExporter.export(
            title: "Title\n# Injected", author: "A *B*",
            sourceURL: "https://example.com",
            bookmarks: [ReaderBookmark(sentenceIndex: 0, snippet: "Line")],
            highlights: [])
        XCTAssertFalse(md.contains("\n# Injected"))
        XCTAssertTrue(md.contains("A \\*B\\*"))
    }

    // P3 #32 / P2 #10: NaN-safe progress, overflow-safe estimates.
    func testProgressAndEstimatesAreSafe() {
        let progress = LibraryDownloadProgress(
            clipID: UUID(),
            progress: TTSEngine.GenerationProgress(
                fraction: .nan, chunkDone: Int.max, chunkTotal: 5,
                generatedAudioSeconds: 0, estimatedTotalAudioSeconds: 0,
                elapsedSeconds: 0, etaSeconds: nil, speedRTFx: nil),
            isResuming: false)
        XCTAssertEqual(progress.percent, 0)
        XCTAssertEqual(progress.chunkLabel, "Part 5 of 5")
        XCTAssertGreaterThan(
            GenerationStorage.estimatedBatchQueueRequiredBytes(
                itemCharacterCounts: [Int.max, Int.max]), 0)
    }
}
