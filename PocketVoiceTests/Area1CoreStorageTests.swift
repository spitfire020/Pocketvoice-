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
        // Duplicate headers are ambiguous: rejected outright
        // (stricter PR #104 rule, aligned here pre-merge).
        XCTAssertEqual(ClipboardSharePayload.parse(duplicate, now: now), .expired)
        let unknown = "PocketVoiceShare:v1\nX-Forged: 1\nExpires: \(Int(now.timeIntervalSince1970) + 600)\n---\nBody"
        XCTAssertEqual(ClipboardSharePayload.parse(unknown, now: now), .expired)
        let markerPrefix = "PocketVoiceShare:v1evil\nExpires: \(Int(now.timeIntervalSince1970) + 600)\n---\nBody"
        XCTAssertEqual(ClipboardSharePayload.parse(markerPrefix, now: now), .notSharePayload)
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
        // Resume settings must use the same canonical key: a clone
        // with a seed presetID resolves to itself, never the preset,
        // and a deleted clone invalidates instead of falling back.
        XCTAssertEqual(ReaderResumeSettings.voiceKey(for: voice),
                       voice.id.uuidString)
        let snapshot = ReaderResumeSettings(
            voice: voice, secondVoice: PresetVoices.defaultVoice)
        XCTAssertEqual(snapshot.resolvedSettings(
            presetVoices: PresetVoices.all, clonedVoices: [voice])?
            .settings.voice.id, voice.id)
        XCTAssertNil(snapshot.resolvedSettings(
            presetVoices: PresetVoices.all, clonedVoices: []))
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

    // MARK: - Durable resume (force-close) regression tests

    @MainActor
    func testResumeStateSurvivesRelaunchWithOffsetVoiceSettings() throws {
        let dir = try makeTempDir("ResumeRelaunch")
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let clipID = UUID()
        let state = ReaderResumeState(
            updatedAt: Date(timeIntervalSince1970: 1_767_225_600),
            clipID: clipID, chapterIndex: 7, title: "Book",
            sentenceIndex: 42, sentenceOffsetSeconds: 3.25,
            characterOffset: 12_345, audioPositionSeconds: 600,
            voiceKey: "alba", secondVoiceKey: "marius",
            speed: 1.5, pitchSemitones: -2,
            expressivenessRaw: "natural", dialogue: true,
            languageRaw: "en", textFingerprint: "abc123",
            isPaused: true
        )
        let store = ReaderResumeStore(fileURL: file)
        XCTAssertTrue(store.recordSession(state))
        XCTAssertTrue(store.recordGlobalVoice(key: "marius"))

        // Relaunch: a fresh instance over the same file.
        let relaunched = ReaderResumeStore(fileURL: file)
        XCTAssertEqual(relaunched.lastSession, state)
        XCTAssertEqual(relaunched.state(forBook: clipID), state)
        XCTAssertEqual(relaunched.globalLastVoiceKey, "marius")
        XCTAssertFalse(relaunched.loadFailed)
    }

    @MainActor
    func testResumeCorruptPrimaryRecoversBackupAndFuturePreserved() throws {
        let dir = try makeTempDir("ResumeCorrupt")
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let clipID = UUID()
        let store = ReaderResumeStore(fileURL: file)
        XCTAssertTrue(store.recordSession(ReaderResumeState(
            clipID: clipID, chapterIndex: 1, title: "Book", sentenceIndex: 10)))
        XCTAssertTrue(store.recordSession(ReaderResumeState(
            clipID: clipID, chapterIndex: 1, title: "Book", sentenceIndex: 20)))

        // Torn/corrupt primary: previous committed state recovers.
        try Data("{torn".utf8).write(to: file)
        let recovered = ReaderResumeStore(fileURL: file)
        XCTAssertEqual(recovered.lastSession?.sentenceIndex, 10)
        XCTAssertNotNil(recovered.recoveryNotice)

        // Future schema: refused-and-preserved, saves do not overwrite.
        let future = Data(#"{"schemaVersion":99,"updatedAt":"2026-01-01T00:00:00Z","perBook":{}}"#.utf8)
        try future.write(to: file)
        let futureStore = ReaderResumeStore(fileURL: file)
        XCTAssertTrue(futureStore.loadFailed)
        XCTAssertFalse(futureStore.recordSession(ReaderResumeState(
            clipID: clipID, title: "Book", sentenceIndex: 1)))
        XCTAssertEqual(try Data(contentsOf: file), future)
    }

    @MainActor
    func testResumeSaveFailureRollsBackInMemoryState() throws {
        let dir = try makeTempDir("ResumeRollback")
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let clipID = UUID()
        let store = ReaderResumeStore(fileURL: file)
        XCTAssertTrue(store.recordSession(ReaderResumeState(
            clipID: clipID, title: "Book", sentenceIndex: 5)))

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: dir.path)
        }
        XCTAssertFalse(store.recordSession(ReaderResumeState(
            clipID: clipID, title: "Book", sentenceIndex: 9)))
        XCTAssertEqual(store.lastSession?.sentenceIndex, 5,
                       "failed save must roll back, not diverge from disk")
        XCTAssertNotNil(store.lastSaveError)
    }

    @MainActor
    func testResumePositionPreservesVoiceAndOffsetRules() throws {
        let dir = try makeTempDir("ResumePosition")
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let clipID = UUID()
        let store = ReaderResumeStore(fileURL: file)
        XCTAssertTrue(store.recordSession(ReaderResumeState(
            clipID: clipID, chapterIndex: 2, title: "Book",
            sentenceIndex: 10, sentenceOffsetSeconds: 2.5,
            voiceKey: "alba", speed: 1.25)))

        // Chapter-progress hook: same sentence, no offset supplied.
        XCTAssertTrue(store.recordPosition(
            clipID: clipID, chapterIndex: 2, sentenceIndex: 10))
        XCTAssertEqual(store.state(forBook: clipID)?.sentenceOffsetSeconds, 2.5)
        XCTAssertEqual(store.state(forBook: clipID)?.voiceKey, "alba")

        // Sentence advance without offset resets intra-sentence offset.
        XCTAssertTrue(store.recordPosition(
            clipID: clipID, chapterIndex: 2, sentenceIndex: 11))
        XCTAssertEqual(store.state(forBook: clipID)?.sentenceOffsetSeconds, 0)

        // Per-book voice change keeps position.
        XCTAssertTrue(store.recordBookVoice(
            clipID: clipID, voiceKey: "marius", speed: 0.75))
        XCTAssertEqual(store.state(forBook: clipID)?.sentenceIndex, 11)
        XCTAssertEqual(store.state(forBook: clipID)?.voiceKey, "marius")
        XCTAssertEqual(store.lastSession?.voiceKey, "marius")

        // Deleted book clears per-book + last session.
        XCTAssertTrue(store.clearBook(clipID))
        XCTAssertNil(store.state(forBook: clipID))
        XCTAssertNil(store.lastSession)
    }

    @MainActor
    func testResumePerBookStatesAreBounded() throws {
        let dir = try makeTempDir("ResumeCap")
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let store = ReaderResumeStore(fileURL: file)
        var lastClipID = UUID()
        for index in 0..<205 {
            lastClipID = UUID()
            XCTAssertTrue(store.recordSession(ReaderResumeState(
                updatedAt: Date(timeIntervalSince1970: Double(index)),
                clipID: lastClipID, title: "Book \(index)",
                sentenceIndex: index)))
        }
        XCTAssertLessThanOrEqual(
            store.envelope.perBook.count, ReaderResumeStore.maxPerBookStates)
        XCTAssertNotNil(store.state(forBook: lastClipID))
    }

    func testResumeStateDecodeClampsHostileValues() throws {
        let json = Data(#"""
        {"sentenceIndex":-5,"sentenceOffsetSeconds":1e20,
         "characterOffset":-1,"speed":99,"pitchSemitones":-99,
         "chapterIndex":-3,"title":"T"}
        """#.utf8)
        let state = try JSONDecoder().decode(ReaderResumeState.self, from: json)
        XCTAssertEqual(state.sentenceIndex, 0)
        XCTAssertEqual(state.sentenceOffsetSeconds, 3_600)
        XCTAssertEqual(state.characterOffset, 0)
        XCTAssertEqual(state.speed, 4)
        XCTAssertEqual(state.pitchSemitones, -12)
        XCTAssertEqual(state.chapterIndex, 0)
    }

    // MARK: - Generated-audio cache bounds

    func testCacheBudgetEvictsOldestAndProtectsResume() throws {
        let liveRoot = try makeTempDir("CacheLive")
        let checkpointRoot = try makeTempDir("CacheCheckpoint")
        func makeCache(root: URL, identity: String, bytes: Int, ageDays: Double) throws -> URL {
            let dir = root.appendingPathComponent(identity, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 1, count: bytes)
                .write(to: dir.appendingPathComponent("sentence-0.wav"))
            let manifest = dir.appendingPathComponent("manifest.json")
            try Data("{}".utf8).write(to: manifest)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-ageDays * 86_400)],
                ofItemAtPath: manifest.path)
            return dir
        }
        let oldest = try makeCache(root: liveRoot, identity: "old-book", bytes: 4_000, ageDays: 30)
        let middle = try makeCache(root: checkpointRoot, identity: "mid-book", bytes: 4_000, ageDays: 10)
        let newest = try makeCache(root: liveRoot, identity: "new-book", bytes: 4_000, ageDays: 1)

        let store = LiveReaderDiskStore(root: liveRoot)
        let index = store.cacheIndex(roots: [liveRoot, checkpointRoot])
        XCTAssertEqual(index.map(\.identity), ["old-book", "mid-book", "new-book"])

        // Budget fits two; oldest is protected (resume session), so
        // the middle (next-oldest unprotected) is evicted instead.
        let remaining = store.enforceCacheBudget(
            maxTotalBytes: 9_000,
            excluding: [oldest.standardizedFileURL.path],
            roots: [liveRoot, checkpointRoot]
        )
        XCTAssertLessThanOrEqual(remaining, 9_000)
        XCTAssertTrue(FileManager.default.fileExists(atPath: oldest.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: middle.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: newest.path))
    }

    func testCorruptManifestQuarantinedFutureManifestPreserved() throws {
        let dir = try makeTempDir("ManifestGuard")
        let store = LiveReaderDiskStore(root: dir)
        _ = try store.prepare(identity: "doc", textHash: "h", sentenceCount: 2)
        let manifest = store.manifestURL(for: "doc")

        // Corrupt: prepare rebuilds and quarantines the bad manifest.
        try Data("{corrupt".utf8).write(to: manifest)
        let rebuilt = try store.prepare(identity: "doc", textHash: "h", sentenceCount: 2)
        XCTAssertTrue(rebuilt.sentences.isEmpty)
        let quarantined = try FileManager.default
            .contentsOfDirectory(atPath: dir.path)
            .filter { $0.contains(".manifest.corrupt-") }
        XCTAssertFalse(quarantined.isEmpty)

        // Future version: prepare refuses and preserves the cache.
        let future = Data(#"{"version":2,"identity":"doc","textHash":"h","sentenceCount":2,"sentences":[]}"#.utf8)
        try future.write(to: manifest)
        XCTAssertThrowsError(
            try store.prepare(identity: "doc", textHash: "h", sentenceCount: 2))
        XCTAssertEqual(try Data(contentsOf: manifest), future)
    }

    @MainActor
    func testSpeakDraftFutureSchemaPreserved() throws {
        let dir = try makeTempDir("DraftFuture")
        let file = dir.appendingPathComponent("speak-draft.json")
        let future = Data(#"{"schemaVersion":99,"text":"New","urlText":"","updatedAt":0}"#.utf8)
        try future.write(to: file)
        let store = SpeakDraftStore(directory: dir, debounceSeconds: .infinity)
        XCTAssertNil(store.load())
        store.flush(SpeakDraft(
            text: "Old build draft", urlText: "", updatedAt: Date()))
        XCTAssertEqual(try Data(contentsOf: file), future)
    }
}

// MARK: - Cross-action state machine invariants (Task D, 2026-12-31)
//
// No new store: these pin precedence between the existing owners
// (OfflineGenerationQueue here; LiveReaderPlayer intent/buffering in
// PR #105; TTSEngine/background generation in PR #106; LibraryStore /
// AppState delete+import in this PR). Precedence encoded below:
// global pause > enqueue; delete > queued work; terminal
// (completed/failed) > pause/resume; explicit resume/retry is the
// only action that clears a global pause; persisted state ==
// in-memory state after every transition (relaunch-safe).
@MainActor
final class CrossActionStateMachineTests: XCTestCase {

    private func makeQueue(_ prefix: String) throws -> (OfflineGenerationQueue, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("generation-queue.json")
        return (OfflineGenerationQueue(queueURL: url), url)
    }

    private func enqueue(_ queue: OfflineGenerationQueue, clipID: UUID = UUID(),
                         chapter: Int? = nil) -> Bool {
        queue.enqueue(clipID: clipID, chapterIndex: chapter, title: "T",
                      voice: PresetVoices.defaultVoice)
    }

    // Pause (user / circuit breaker / background) outranks enqueue:
    // adding work must never silently resume everything paused.
    // Aligns this PR with PR #106 P1-9; previously enqueue cleared
    // isPaused here, so merge order decided user-visible behaviour.
    func testEnqueueWhilePausedWaitsPausedAndKeepsGlobalPause() throws {
        let (queue, url) = try makeQueue("CrossPauseEnqueue")
        XCTAssertTrue(enqueue(queue))
        queue.pauseAll(reason: "breaker")
        XCTAssertTrue(queue.isPaused)

        let clipID = UUID()
        XCTAssertTrue(enqueue(queue, clipID: clipID))
        XCTAssertTrue(queue.isPaused, "enqueue cleared the global pause")
        XCTAssertEqual(queue.jobs.first { $0.clipID == clipID }?.status, .paused)
        XCTAssertNil(queue.nextPendingJob(), "paused queue must not drain")

        let added = queue.enqueueBookChapters(
            clipID: UUID(), bookTitle: "B",
            chapters: [(index: 0, title: "One"), (index: 1, title: "Two")],
            voice: PresetVoices.defaultVoice)
        XCTAssertEqual(added, 2)
        XCTAssertTrue(queue.isPaused)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.status == .paused })

        // Relaunch: persisted pause + paused jobs survive verbatim.
        let reloaded = OfflineGenerationQueue(queueURL: url)
        XCTAssertTrue(reloaded.isPaused)
        XCTAssertEqual(reloaded.jobs.count, queue.jobs.count)
        XCTAssertTrue(reloaded.jobs.allSatisfy { $0.status == .paused })

        // Only explicit resume releases the pause.
        queue.resumeAll()
        XCTAssertFalse(queue.isPaused)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.status == .pending })
        XCTAssertNotNil(queue.nextPendingJob())
    }

    // Background yield after pauseAll must not decrement attempts
    // twice: pauseAll already refunded the running attempt, and
    // yield on a non-running job is a no-op.
    func testPauseThenYieldRefundsAttemptExactlyOnce() throws {
        let (queue, _) = try makeQueue("CrossYield")
        XCTAssertTrue(enqueue(queue))
        let id = try XCTUnwrap(queue.jobs.first?.id)
        queue.markRunning(id)
        XCTAssertEqual(queue.jobs.first?.attempts, 1)

        queue.pauseAll()
        XCTAssertEqual(queue.jobs.first?.status, .paused)
        XCTAssertEqual(queue.jobs.first?.attempts, 0)

        queue.yieldRunningJobToPending(id)
        XCTAssertEqual(queue.jobs.first?.status, .paused)
        XCTAssertEqual(queue.jobs.first?.attempts, 0, "attempt refunded twice")
    }

    // Yield without a global pause returns running -> pending with
    // the attempt refunded (background GPU error is not a failure).
    func testYieldRunningRefundsAttemptAndReturnsPending() throws {
        let (queue, _) = try makeQueue("CrossYieldPending")
        XCTAssertTrue(enqueue(queue))
        let id = try XCTUnwrap(queue.jobs.first?.id)
        queue.markRunning(id)
        queue.yieldRunningJobToPending(id)
        XCTAssertEqual(queue.jobs.first?.status, .pending)
        XCTAssertEqual(queue.jobs.first?.attempts, 0)
        XCTAssertNil(queue.jobs.first?.lastError)
    }

    // Terminal states outrank pause/resume/markRunning; delete
    // outranks queued work for that clip only.
    func testTerminalStatesAndDeleteWinOverQueueActions() throws {
        let (queue, _) = try makeQueue("CrossTerminal")
        let keepClip = UUID()
        let dropClip = UUID()
        XCTAssertTrue(enqueue(queue, clipID: keepClip, chapter: 0))
        XCTAssertTrue(enqueue(queue, clipID: dropClip, chapter: 0))
        XCTAssertTrue(enqueue(queue, clipID: dropClip, chapter: 1))
        let keepID = try XCTUnwrap(queue.jobs.first { $0.clipID == keepClip }?.id)

        queue.markRunning(keepID)
        queue.markCompleted(keepID)
        queue.pauseAll()
        queue.resumeAll()
        queue.markRunning(keepID)
        XCTAssertEqual(queue.jobs.first { $0.id == keepID }?.status, .completed,
                       "completed job was resurrected by pause/resume/run")

        queue.removeJobs(forClipID: dropClip)
        XCTAssertEqual(queue.jobs.map(\.clipID), [keepClip],
                       "delete must prune every queued job for the clip")
    }

    // Explicit retry is the one enqueue-like action allowed to
    // clear a global pause (user intent), unlike plain enqueue.
    func testExplicitRetryFailedClearsPauseButEnqueueDoesNot() throws {
        let (queue, _) = try makeQueue("CrossRetry")
        XCTAssertTrue(enqueue(queue))
        let id = try XCTUnwrap(queue.jobs.first?.id)
        queue.markRunning(id)
        queue.markFailedOrRetry(id, error: "boom", retryable: false)
        XCTAssertEqual(queue.jobs.first?.status, .failed)

        queue.pauseAll()
        XCTAssertTrue(enqueue(queue, clipID: UUID()))
        XCTAssertTrue(queue.isPaused)

        XCTAssertEqual(queue.retryFailed(), 1)
        XCTAssertFalse(queue.isPaused)
        XCTAssertEqual(queue.jobs.first { $0.id == id }?.status, .pending)
        XCTAssertEqual(queue.jobs.first { $0.id == id }?.attempts, 0)
    }
}

/// Critical verify 2026-12-31 (storage/import/trust, PR #104+#108):
/// invariants I5, I8-I10, I12 and missed-action rows. Each test
/// names the invariant it pins; see
/// docs/audits/2026-12-31-storage-import-trust-verify.md.
@MainActor
final class StorageImportTrustVerifyTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // I5: markRunning itself enforces not-paused + at most one
    // running, even if a caller skips nextPendingJob.
    func testMarkRunningEnforcesPauseAndSingleRunning() throws {
        let dir = try makeTempDir("I5MarkRunning")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        XCTAssertTrue(queue.enqueue(clipID: UUID(), chapterIndex: 0,
                                    title: "A", voice: PresetVoices.defaultVoice))
        XCTAssertTrue(queue.enqueue(clipID: UUID(), chapterIndex: 0,
                                    title: "B", voice: PresetVoices.defaultVoice))
        let first = try XCTUnwrap(queue.jobs.first?.id)
        let second = try XCTUnwrap(queue.jobs.last?.id)
        queue.markRunning(first)
        queue.markRunning(second)
        XCTAssertEqual(queue.jobs.filter { $0.status == .running }.count, 1)
        XCTAssertEqual(queue.jobs.first { $0.id == second }?.status, .pending)

        queue.pauseAll()
        queue.resumeAll()
        queue.pauseAll()
        // Paused jobs are .paused, so also craft the pending-while-
        // paused state via retry: retry clears pause, pause again
        // leaves .paused; direct markRunning must still refuse.
        queue.markRunning(first)
        XCTAssertEqual(queue.jobs.filter { $0.status == .running }.count, 0)
    }

    // I5/D: explicit retry resumes paused jobs alongside failures
    // (PR #106 semantics); nothing is stranded .paused unpaused.
    func testRetryFailedResumesPausedJobsToo() throws {
        let dir = try makeTempDir("I5RetryPaused")
        let queue = OfflineGenerationQueue(
            queueURL: dir.appendingPathComponent("generation-queue.json"))
        XCTAssertTrue(queue.enqueue(clipID: UUID(), chapterIndex: nil,
                                    title: "Fail", voice: PresetVoices.defaultVoice))
        XCTAssertTrue(queue.enqueue(clipID: UUID(), chapterIndex: nil,
                                    title: "Wait", voice: PresetVoices.defaultVoice))
        let failID = try XCTUnwrap(queue.jobs.first?.id)
        queue.markRunning(failID)
        queue.markFailedOrRetry(failID, error: "boom", retryable: false)
        queue.pauseAll()
        XCTAssertEqual(queue.retryFailed(), 1)
        XCTAssertFalse(queue.isPaused)
        XCTAssertTrue(queue.jobs.allSatisfy { $0.status == .pending },
                      "paused job stranded after retry cleared the pause")
        XCTAssertNotNil(queue.nextPendingJob())
    }

    // I10: corrupt schema sidecar = unknown version, queue refuses.
    func testQueueCorruptSchemaSidecarPreserved() throws {
        let dir = try makeTempDir("I10QueueSchema")
        let queueURL = dir.appendingPathComponent("generation-queue.json")
        try Data("[]".utf8).write(to: queueURL)
        try Data("{bad".utf8).write(
            to: URL(fileURLWithPath: queueURL.path + ".schema.json"))
        let queue = OfflineGenerationQueue(queueURL: queueURL)
        XCTAssertFalse(queue.enqueue(clipID: UUID(), chapterIndex: nil,
                                     title: "T", voice: PresetVoices.defaultVoice))
        XCTAssertEqual(try String(contentsOf: queueURL, encoding: .utf8), "[]")
    }

    // I9/I10: a store whose load failed refuses overwrite and rolls
    // the mutation back, for library, voices and pronunciations.
    func testLoadFailedStoresRefuseOverwrite() throws {
        let dir = try makeTempDir("I10LoadFailed")
        let clipsURL = dir.appendingPathComponent("clips.json")
        try Data("{corrupt".utf8).write(to: clipsURL)
        let library = LibraryStore(libraryRoot: dir)
        XCTAssertNil(library.addOrFindText(
            text: "New clip.", voice: PresetVoices.defaultVoice))
        XCTAssertTrue(library.clips.isEmpty)
        XCTAssertEqual(try String(contentsOf: clipsURL, encoding: .utf8), "{corrupt")

        let voicesDir = try makeTempDir("I10Voices")
        let voicesURL = voicesDir.appendingPathComponent("voices.json")
        try Data("{corrupt".utf8).write(to: voicesURL)
        let voices = VoiceStore(voicesDirectory: voicesDir)
        let clone = VoiceProfile(
            id: UUID(), name: "Clone", kind: .cloned, presetID: nil,
            referenceFilename: "ref.wav", voiceDataFilename: nil,
            createdAt: Date())
        voices.add(clone)
        XCTAssertTrue(voices.clonedVoices.isEmpty, "add must roll back")
        XCTAssertEqual(try String(contentsOf: voicesURL, encoding: .utf8), "{corrupt")
        XCTAssertFalse(voices.delete(clone))

        let pronURL = dir.appendingPathComponent("pronunciations.json")
        try Data("{corrupt".utf8).write(to: pronURL)
        let pronunciations = PronunciationStore(fileURL: pronURL)
        pronunciations.add(word: "Kyutai", spoken: "Q-tie")
        XCTAssertTrue(pronunciations.entries.isEmpty)
        XCTAssertEqual(try String(contentsOf: pronURL, encoding: .utf8), "{corrupt")
    }

    // I10: future envelope without a sidecar is preserved by save,
    // and explicit bookmark recovery refuses to delete it.
    func testFutureEnvelopePreservedWithoutSidecar() throws {
        let dir = try makeTempDir("I10FutureEnvelope")
        let url = dir.appendingPathComponent("reader-bookmarks.json")
        let future = #"{"schemaVersion":99,"bookmarks":{}}"#
        try Data(future.utf8).write(to: url)
        let store = ReaderBookmarkStore(fileURL: url)
        XCTAssertTrue(store.hasLoadError)
        store.recoverFromCorruptFile()
        XCTAssertTrue(store.hasLoadError)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), future)
        XCTAssertThrowsError(
            try ResilientJSONStore.save(
                [String: [ReaderBookmark]](), to: url))
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), future)
    }

    // I10: future SpeakDraft that cannot decode is preserved by
    // load, write and clear alike.
    func testFutureSpeakDraftPreserved() throws {
        let dir = try makeTempDir("I10Draft")
        let store = SpeakDraftStore(directory: dir, debounceSeconds: .infinity)
        let file = dir.appendingPathComponent("speak-draft.json")
        let future = #"{"schemaVersion":99,"text":{"nested":true}}"#
        try Data(future.utf8).write(to: file)
        XCTAssertNil(store.load())
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), future)
        store.flush(SpeakDraft(text: "New", urlText: "", updatedAt: Date()))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), future)
        store.clear()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), future)
    }

    // I8/resume: recordPosition for a new clip must not inherit
    // another clip's voice/settings/fingerprint from lastSession.
    func testResumePositionDoesNotInheritOtherClip() throws {
        let dir = try makeTempDir("ResumeContamination")
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let store = ReaderResumeStore(fileURL: file)
        let clipA = UUID()
        let clipB = UUID()
        XCTAssertTrue(store.recordSession(ReaderResumeState(
            clipID: clipA, title: "A", sentenceIndex: 5,
            voiceKey: "alba", textFingerprint: "hash-a")))
        XCTAssertTrue(store.recordPosition(
            clipID: clipB, chapterIndex: nil, sentenceIndex: 2))
        let stateB = try XCTUnwrap(store.state(forBook: clipB))
        XCTAssertNil(stateB.voiceKey)
        XCTAssertNil(stateB.textFingerprint)
        XCTAssertEqual(stateB.sentenceIndex, 2)
        // Delete prunes per-book, per-session and last-session.
        XCTAssertTrue(store.recordSession(ReaderResumeState(
            clipID: clipA, title: "A", sentenceIndex: 6,
            sessionKey: "session-a")))
        XCTAssertTrue(store.clearBook(clipA))
        XCTAssertNil(store.state(forBook: clipA))
        XCTAssertNil(store.state(forSessionKey: "session-a"))
        XCTAssertNil(store.lastSession)
    }

    // Duplicate-resume reconciliation: canonical store round-trips
    // the PR #105 fields (sessionKey/count/finished/rate/global).
    func testResumeCanonicalStoreHoldsReaderFields() throws {
        let dir = try makeTempDir("ResumeCanonical")
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let store = ReaderResumeStore(fileURL: file)
        XCTAssertTrue(store.recordSession(ReaderResumeState(
            clipID: nil, title: "Ad hoc", sentenceIndex: 9,
            sessionKey: "adhoc-1", sentenceCount: 40,
            isFinished: false, playbackRate: 1.25)))
        XCTAssertTrue(store.recordGlobalSettings(ReaderResumeGlobalSettings(
            voiceKey: "alba", secondVoiceKey: "marius", speed: 1.5,
            pitchSemitones: -2, expressivenessRaw: "natural",
            dialogue: true, playbackRate: 1.25)))
        let reloaded = ReaderResumeStore(fileURL: file)
        let state = try XCTUnwrap(reloaded.state(forSessionKey: "adhoc-1"))
        XCTAssertEqual(state.sentenceCount, 40)
        XCTAssertEqual(state.playbackRate, 1.25)
        XCTAssertEqual(reloaded.globalSettings?.secondVoiceKey, "marius")
        XCTAssertEqual(reloaded.globalLastVoiceKey, "alba")
        // Legacy envelope without the new keys still loads.
        let legacy = #"{"schemaVersion":1,"perBook":{}}"#
        try Data(legacy.utf8).write(to: file)
        try? FileManager.default.removeItem(
            at: ResilientJSONStore.backupURL(for: file))
        let legacyStore = ReaderResumeStore(fileURL: file)
        XCTAssertFalse(legacyStore.loadFailed)
    }

    // I12: one-shot confirmation gate (double-confirm reconcile).
    func testExternalConfirmationGateOneShotAndExpiry() {
        ExternalImportConfirmationGate.resetForTesting()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        ExternalImportConfirmationGate.markConfirmed(
            url: "https://example.com/a", text: nil, now: now)
        XCTAssertFalse(ExternalImportConfirmationGate.consume(
            url: "https://example.com/other", text: nil, now: now))
        XCTAssertTrue(ExternalImportConfirmationGate.consume(
            url: " https://example.com/a ", text: nil, now: now))
        XCTAssertFalse(ExternalImportConfirmationGate.consume(
            url: "https://example.com/a", text: nil, now: now),
            "gate must be one-shot")
        ExternalImportConfirmationGate.markConfirmed(
            url: nil, text: "Shared body", now: now)
        XCTAssertFalse(ExternalImportConfirmationGate.consume(
            url: nil, text: "Shared body",
            now: now.addingTimeInterval(121)), "gate must expire")
        ExternalImportConfirmationGate.resetForTesting()
    }

    // I12: concurrent duplicate book imports produce one clip.
    func testConcurrentDuplicateBookImportOneClip() async throws {
        let dir = try makeTempDir("I12ConcurrentBook")
        let store = LibraryStore(libraryRoot: dir)
        let chapters = (0..<8).map {
            ImportedChapter(
                title: "Chapter \($0 + 1)",
                text: String(repeating: "Sentence \($0). ", count: 200))
        }
        async let first = store.addBookAsync(
            title: "Same Book", sourceURL: "https://example.com/book",
            sourceKind: .epub, chapters: chapters,
            voice: PresetVoices.defaultVoice)
        async let second = store.addBookAsync(
            title: "Same Book", sourceURL: "https://example.com/book",
            sourceKind: .epub, chapters: chapters,
            voice: PresetVoices.defaultVoice)
        let (a, b) = try await (first, second)
        XCTAssertEqual(a.clip.id, b.clip.id)
        XCTAssertEqual(store.clips.count, 1)
        XCTAssertNotEqual(a.isNew, b.isNew)
    }

    // I8: deleteDownload reports unknown clips and deletes nothing.
    func testDeleteDownloadUnknownClip() throws {
        let dir = try makeTempDir("I8DeleteDownload")
        let store = LibraryStore(libraryRoot: dir)
        let added = try XCTUnwrap(store.addOrFindText(
            text: "Keep.", voice: PresetVoices.defaultVoice)?.clip)
        var stale = added
        stale.id = UUID()
        XCTAssertFalse(store.deleteDownload(stale))
        XCTAssertEqual(store.clips.count, 1)
    }

    // iCloud copyTree: same-size edited chapter copies, symlinks
    // are not followed, destination is replaced atomically.
    func testICloudCopyTreeSameSizeEditAndSymlink() throws {
        let dir = try makeTempDir("ICloudCopy")
        let library = dir.appendingPathComponent("Library", isDirectory: true)
        let remote = dir.appendingPathComponent("Remote", isDirectory: true)
        let chapterDir = library.appendingPathComponent(
            "books/book1/chapters", isDirectory: true)
        try FileManager.default.createDirectory(
            at: chapterDir, withIntermediateDirectories: true)
        let chapter = chapterDir.appendingPathComponent("0.txt")
        try Data("aaaa".utf8).write(to: chapter)
        XCTAssertEqual(try ICloudBookSync.backupBooks(
            from: library, to: remote), 1)
        // Same size, same mtime, different bytes: must still copy.
        let dest = remote.appendingPathComponent(
            "LibraryBooks/book1/chapters/0.txt")
        let mtime = try XCTUnwrap(
            chapter.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate)
        try Data("bbbb".utf8).write(to: chapter)
        try FileManager.default.setAttributes(
            [.modificationDate: mtime], ofItemAtPath: chapter.path)
        try FileManager.default.setAttributes(
            [.modificationDate: mtime], ofItemAtPath: dest.path)
        XCTAssertEqual(try ICloudBookSync.backupBooks(
            from: library, to: remote), 1)
        XCTAssertEqual(try String(contentsOf: dest, encoding: .utf8), "bbbb")
        // Symlink in the source tree is skipped, not followed.
        let outside = dir.appendingPathComponent("outside.txt")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(
            at: chapterDir.appendingPathComponent("link.txt"),
            withDestinationURL: outside)
        _ = try ICloudBookSync.backupBooks(from: library, to: remote)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: remote.appendingPathComponent(
                "LibraryBooks/book1/chapters/link.txt").path))
    }
}

// MARK: - Matrix fix batch 2 (storage)

@MainActor
final class MatrixFix2StorageTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeBookStore(in dir: URL) throws -> (LibraryStore, LibraryClip) {
        let clipID = UUID()
        let clip = LibraryClip(
            id: clipID, text: "Preview", voiceName: "Alba",
            filename: "\(clipID.uuidString).wav", createdAt: Date(),
            isDownloaded: false,
            chapters: [BookChapter(index: 0, title: "One", characterCount: 12)],
            bookSourceKind: .epub, currentChapterIndex: 0)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([clip]).write(to: dir.appendingPathComponent("clips.json"))
        let textURL = AppDirectories.chapterTextURL(clipID: clipID, index: 0, under: dir)
        try FileManager.default.createDirectory(
            at: textURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("Chapter text.".utf8).write(to: textURL)
        return (LibraryStore(libraryRoot: dir), clip)
    }

    // Seed must not overwrite a library recoverable from .bak or a
    // schema/collections sidecar when the primary is missing/empty.
    func testMatrixFix2SeedRefusesWhenBackupOrSidecarExists() throws {
        for sidecar in ["clips.json.bak", "clips.json.schema.json",
                        "collections.json", "collections.json.bak"] {
            let dir = try makeTempDir("MatrixSeedSidecar")
            try Data("[]".utf8).write(to: dir.appendingPathComponent(sidecar))
            let suite = "MatrixSeed.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(["2020-01-01"], forKey: "listeningDays")
            XCTAssertFalse(ScreenshotSeed.applyIfRequested(
                enabled: true, defaults: defaults, libraryRoot: dir), sidecar)
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("clips.json").path), sidecar)
            XCTAssertEqual(defaults.stringArray(forKey: "listeningDays"),
                           ["2020-01-01"], sidecar)
        }
        // Empty-array primary plus a backup holding the real library.
        let dir = try makeTempDir("MatrixSeedEmptyPrimary")
        try Data("[]".utf8).write(to: dir.appendingPathComponent("clips.json"))
        try Data("[]".utf8).write(to: dir.appendingPathComponent("clips.json.bak"))
        let suite = "MatrixSeed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(ScreenshotSeed.applyIfRequested(
            enabled: true, defaults: defaults, libraryRoot: dir))
    }

    // Changing chapter text invalidates saved audio for the old
    // text; re-saving identical text keeps it.
    func testMatrixFix2SaveChapterTextInvalidatesSavedAudioOnChange() throws {
        let dir = try makeTempDir("MatrixChapterText")
        let (store, clip) = try makeBookStore(in: dir)
        let audioURL = AppDirectories.chapterAudioURL(
            clipID: clip.id, index: 0, ext: "m4a", under: dir)
        try FileManager.default.createDirectory(
            at: audioURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("audio".utf8).write(to: audioURL)
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))

        try store.saveChapterText("Chapter text.", clipID: clip.id, chapterIndex: 0)
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                        "identical text must keep saved audio")

        try store.saveChapterText("Edited chapter text.", clipID: clip.id, chapterIndex: 0)
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                     "stale audio must not be served for edited text")
        XCTAssertEqual(try store.chapterText(clipID: clip.id, chapterIndex: 0),
                       "Edited chapter text.")
    }

    // Book deleteDownload commits logically (tombstone) even when
    // file removal partially fails: the audio immediately stops
    // counting as downloaded, and cleanup retries to completion
    // once the obstruction is gone — no resurrection, no orphans.
    func testMatrixFix2BookDeleteDownloadReportsPartialRemoval() throws {
        let dir = try makeTempDir("MatrixDeleteDownload")
        let (store, clip) = try makeBookStore(in: dir)
        let audioDir = AppDirectories.bookAudioDirectory(for: clip.id, under: dir)
        try FileManager.default.createDirectory(
            at: audioDir, withIntermediateDirectories: true)
        let audioFile = audioDir.appendingPathComponent("0.m4a")
        try Data("audio".utf8).write(to: audioFile)
        // Immutable flag, not 0o555: Darwin removeItem force-removes
        // an owner-owned read-only tree, so permissions do not
        // obstruct cleanup; the immutable flag must be cleared
        // explicitly and recursive removal cannot override it.
        try FileManager.default.setAttributes(
            [.immutable: true], ofItemAtPath: audioDir.path)

        let removed = store.deleteDownload(clip)
        let stillExists = FileManager.default.fileExists(atPath: audioFile.path)
        let message = store.errorMessage
        let countsDownloaded = store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0) != nil
        let pending = store.pendingDeletions()
        try FileManager.default.setAttributes(
            [.immutable: false], ofItemAtPath: audioDir.path)

        XCTAssertTrue(removed, "download deletion committed via tombstone")
        XCTAssertTrue(stillExists, "obstructed file remains for retry")
        XCTAssertFalse(countsDownloaded,
                       "tombstoned audio must not count as downloaded")
        XCTAssertEqual(pending.count, 1, "cleanup owed via tombstone")
        XCTAssertNotNil(message, "pending cleanup must be surfaced")
        XCTAssertNotNil(store.clip(withID: clip.id), "clip itself is kept")

        XCTAssertTrue(store.finishPendingDeletionsAfterPrune(),
                      "retry completes cleanup")
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioFile.path))
        XCTAssertTrue(store.pendingDeletions().isEmpty)
    }

    // delete() commits metadata but surfaces leftover files instead
    // of silently orphaning them.
    func testMatrixFix2DeleteSurfacesPruneFailure() throws {
        let dir = try makeTempDir("MatrixDeletePrune")
        let (store, clip) = try makeBookStore(in: dir)
        let chaptersDir = AppDirectories.chapterTextURL(
            clipID: clip.id, index: 0, under: dir).deletingLastPathComponent()
        // Immutable flag: see deleteDownload partial-removal test —
        // 0o555 does not obstruct owner recursive removal on Darwin.
        try FileManager.default.setAttributes(
            [.immutable: true], ofItemAtPath: chaptersDir.path)

        let deleted = store.delete(clip)
        let message = store.errorMessage
        let pending = store.pendingDeletions()
        try FileManager.default.setAttributes(
            [.immutable: false], ofItemAtPath: chaptersDir.path)

        XCTAssertTrue(deleted, "metadata commit stands")
        XCTAssertNil(store.clip(withID: clip.id))
        XCTAssertNotNil(message, "leftover files must be surfaced")
        XCTAssertEqual(pending.count, 1, "leftover cleanup is tombstoned")

        XCTAssertTrue(store.finishPendingDeletionsAfterPrune())
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: AppDirectories.bookDirectory(for: clip.id, under: dir).path))
        XCTAssertTrue(store.pendingDeletions().isEmpty)
    }
}

// MARK: - Matrix exceptions C: saved-audio fingerprints + deletion tombstones

@MainActor
final class MatrixExcCSavedAudioAndDeleteTests: XCTestCase {

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private var alba: VoiceProfile { PresetVoices.all[0] }
    private var anna: VoiceProfile { PresetVoices.all[1] }

    private func makeBook(in dir: URL, voice: VoiceProfile? = nil) throws -> (LibraryStore, LibraryClip) {
        let store = LibraryStore(libraryRoot: dir)
        let (clip, _) = try store.addBook(
            title: "Fingerprint Book", sourceKind: .epub,
            chapters: [
                ImportedChapter(title: "One", text: "Chapter one text for fingerprinting."),
                ImportedChapter(title: "Two", text: "Chapter two text for fingerprinting."),
            ],
            voice: voice ?? alba)
        return (store, clip)
    }

    private func dummyAudio(in dir: URL, bytes: Int = 2_048) throws -> URL {
        let url = dir.appendingPathComponent("dummy-\(UUID().uuidString).wav")
        try Data(repeating: 0x2A, count: bytes).write(to: url)
        return url
    }

    // Saved chapter audio is stamped and validates only for its
    // voice/text; wrong voice counts missing, stale text serves nil.
    func testChapterFingerprintWrongVoiceAndStaleText() throws {
        let dir = try makeTempDir("ExcCChapterFP")
        let (store, clip) = try makeBook(in: dir)
        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        _ = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: alba, expectedText: text, languageRaw: "en")

        let sidecar = AppDirectories.chapterAudioFingerprintURL(
            clipID: clip.id, index: 0, under: dir)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(
            SavedAudioFingerprint.self, from: Data(contentsOf: sidecar))
        XCTAssertEqual(record.voiceKey, "alba")
        XCTAssertEqual(record.textHash, GenerationStorage.textHash(text))
        XCTAssertFalse(record.legacyAdopted)

        XCTAssertNotNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: alba))
        XCTAssertNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: anna),
            "wrong-voice audio must not count as downloaded")
        XCTAssertEqual(
            store.missingOfflineChapters(
                for: clip, skipFrontMatter: false, expectedVoice: anna).count, 2)
        XCTAssertEqual(
            store.missingOfflineChapters(
                for: clip, skipFrontMatter: false, expectedVoice: alba).count, 1)

        // Text changed outside saveChapterText (crash/external edit):
        // fingerprint mismatch must stop serving the old render.
        let textURL = AppDirectories.chapterTextURL(
            clipID: clip.id, index: 0, under: dir)
        try Data("Edited chapter text, different length.".utf8).write(to: textURL)
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                     "stale-text audio must not be served")
    }

    // Legacy chapter audio (no sidecar) adopts once against the
    // recorded narrator, never validates for another voice first,
    // and invalidates when the narrator later changes.
    func testLegacyChapterAdoption() throws {
        let dir = try makeTempDir("ExcCLegacyChapter")
        let (store, clip) = try makeBook(in: dir)
        let audioURL = AppDirectories.chapterAudioURL(
            clipID: clip.id, index: 0, ext: "m4a", under: dir)
        try FileManager.default.createDirectory(
            at: audioURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 1_024).write(to: audioURL)
        let sidecar = AppDirectories.chapterAudioFingerprintURL(
            clipID: clip.id, index: 0, under: dir)

        XCTAssertNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: anna),
            "legacy audio must not validate for a non-recorded voice")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path),
                       "failed strict check must not adopt")

        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let record = try decoder.decode(
            SavedAudioFingerprint.self, from: Data(contentsOf: sidecar))
        XCTAssertTrue(record.legacyAdopted)
        XCTAssertEqual(record.voiceKey, "alba")

        store.setPreferredVoice(clipID: clip.id, voice: anna)
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                     "narrator change invalidates adopted audio")
    }

    // Corrupt / future-schema sidecars: not downloaded, preserved.
    func testCorruptAndFutureSidecarPreserved() throws {
        let dir = try makeTempDir("ExcCCorruptSidecar")
        let (store, clip) = try makeBook(in: dir)
        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        _ = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: alba, expectedText: text)
        let sidecar = AppDirectories.chapterAudioFingerprintURL(
            clipID: clip.id, index: 0, under: dir)

        let corrupt = Data("{not-json".utf8)
        try corrupt.write(to: sidecar)
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))
        XCTAssertEqual(try Data(contentsOf: sidecar), corrupt,
                       "corrupt sidecar must not be adopted over")

        let future = Data("""
        {"schemaVersion":99,"clipID":"\(clip.id.uuidString)","chapterIndex":0,\
        "audioFilename":"0.wav","textHash":"x","voiceKey":"alba"}
        """.utf8)
        try future.write(to: sidecar)
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))
        XCTAssertEqual(try Data(contentsOf: sidecar), future,
                       "future sidecar must be preserved")
    }

    // Empty/truncated/replaced audio does not count downloaded.
    func testEmptyAndResizedAudioNotDownloaded() throws {
        let dir = try makeTempDir("ExcCEmptyAudio")
        let (store, clip) = try makeBook(in: dir)
        let audioURL = AppDirectories.chapterAudioURL(
            clipID: clip.id, index: 0, ext: "wav", under: dir)
        try FileManager.default.createDirectory(
            at: audioURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: audioURL)
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                     "empty file is not a download")

        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        let saved = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: alba, expectedText: text)
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0))
        let handle = try FileHandle(forWritingTo: saved)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0x00]))
        try handle.close()
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                     "size-changed audio must not validate")
    }

    // Clip audio: restore stamps the generating voice; narrator
    // change invalidates; text edit removes audio + sidecar.
    func testClipFingerprintLifecycle() throws {
        let dir = try makeTempDir("ExcCClipFP")
        let store = LibraryStore(libraryRoot: dir)
        let added = try XCTUnwrap(store.addOrFindText(
            text: "A clip worth fingerprinting.", voice: alba)?.clip)
        XCTAssertTrue(try store.restoreDownload(
            added, wavFileURL: try dummyAudio(in: dir),
            voice: anna, expectedText: added.text))
        let stored = try XCTUnwrap(store.clip(withID: added.id))
        XCTAssertTrue(store.isClipAudioDownloaded(stored, expectedVoice: anna))
        XCTAssertFalse(store.isClipAudioDownloaded(stored, expectedVoice: alba))
        let sidecar = AppDirectories.clipAudioFingerprintURL(
            clipID: added.id, under: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))

        store.setPreferredVoice(clipID: added.id, voice: alba)
        let changed = try XCTUnwrap(store.clip(withID: added.id))
        XCTAssertFalse(store.isClipAudioDownloaded(changed),
                       "recorded narrator change invalidates clip audio")
        XCTAssertTrue(store.hasSavedAudioFiles(for: changed),
                      "stale audio remains deletable")

        XCTAssertTrue(store.updateText(clipID: added.id, text: "Edited clip text."))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path),
                       "text edit removes fingerprint sidecar")
        XCTAssertFalse(store.hasSavedAudioFiles(
            for: try XCTUnwrap(store.clip(withID: added.id))))
    }

    // Collection default narrator is the recorded identity for
    // inheriting books; changing it revalidates saved chapters.
    func testCollectionNarratorFingerprint() throws {
        let dir = try makeTempDir("ExcCCollectionFP")
        let (store, clip) = try makeBook(in: dir)
        let collection = try XCTUnwrap(store.saveCollection(
            name: "Shelf", icon: "folder.fill", rawDomains: "",
            preferredVoicePresetID: "anna", preferredVoiceName: "Anna"))
        store.setCollection(collection.id, for: clip)
        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        _ = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: anna, expectedText: text)
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                        "collection narrator audio counts downloaded")

        _ = store.saveCollection(
            id: collection.id, name: "Shelf", icon: "folder.fill", rawDomains: "",
            preferredVoicePresetID: "alba", preferredVoiceName: "Alba")
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                     "collection narrator change invalidates saved audio")
    }

    // F11: dialogue chapter audio must not validate for a
    // caller that did not assert dialogue/second voice, while
    // Bool-only existence (counts/missing) still counts it.
    func testDialogueChapterStrictPlaybackVsExistence() throws {
        let dir = try makeTempDir("F11DialogueChapter")
        let (store, clip) = try makeBook(in: dir)
        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        _ = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id,
            chapterIndex: 0, voice: alba, expectedText: text,
            secondVoice: anna, dialogue: true, languageRaw: "en")

        XCTAssertNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: alba),
            "unasserted dialogue must not serve as single-voice")
        XCTAssertNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: alba,
            expectedDialogue: false))
        XCTAssertNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: alba,
            expectedDialogue: true),
            "dialogue without asserted second voice must not serve")
        XCTAssertNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: alba,
            expectedSecondVoice: alba, expectedDialogue: true),
            "wrong second voice must not serve")
        XCTAssertNotNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0, expectedVoice: alba,
            expectedSecondVoice: anna, expectedDialogue: true,
            expectedLanguageRaw: "en"))
        XCTAssertTrue(store.hasDownloadedChapterAudioForExistence(
            clipID: clip.id, chapterIndex: 0, expectedVoice: alba),
            "existence counts legit dialogue downloads")
        XCTAssertEqual(store.missingOfflineChapters(
            for: clip, skipFrontMatter: false, expectedVoice: alba).count, 1,
            "dialogue chapter is not missing (no single-voice overwrite)")
        XCTAssertEqual(store.downloadedChapterAudio(for: clip).count, 1,
                       "export existence includes dialogue chapters")
    }

    // F11 clip path + language: wrong-language and dialogue
    // clip audio fail strict validation; existence counts the
    // dialogue clip; nil-language legacy records cannot prove
    // a non-default language.
    func testDialogueAndLanguageClipStrictVsExistence() async throws {
        let dir = try makeTempDir("F11DialogueClip")
        let store = LibraryStore(libraryRoot: dir)
        let added = try XCTUnwrap(store.addOrFindText(
            text: "Dialogue clip text.", voice: alba)?.clip)
        _ = try await store.attachAudioAsync(
            to: added.id, wavFileURL: try dummyAudio(in: dir),
            voice: alba, expectedText: added.text,
            secondVoice: anna, dialogue: true, languageRaw: "en")
        let stored = try XCTUnwrap(store.clip(withID: added.id))
        XCTAssertNil(store.validatedClipAudioURL(for: stored))
        XCTAssertFalse(store.isClipAudioDownloaded(stored))
        XCTAssertTrue(store.hasDownloadedClipAudioForExistence(stored))
        XCTAssertNotNil(store.validatedClipAudioURL(
            for: stored, expectedVoice: alba, expectedSecondVoice: anna,
            expectedDialogue: true, expectedLanguageRaw: "en"))
        XCTAssertNil(store.validatedClipAudioURL(
            for: stored, expectedVoice: alba, expectedSecondVoice: anna,
            expectedDialogue: true, expectedLanguageRaw: "fr"),
            "wrong language must not serve")

        // Strip language from the sidecar (pre-fix stamp shape):
        // default expectation still validates, explicit French
        // cannot be proven from a nil-language record.
        let sidecar = AppDirectories.clipAudioFingerprintURL(
            clipID: added.id, under: dir)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var record = try decoder.decode(
            SavedAudioFingerprint.self, from: Data(contentsOf: sidecar))
        record.languageRaw = nil
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(record).write(to: sidecar)
        XCTAssertNotNil(store.validatedClipAudioURL(
            for: stored, expectedVoice: alba, expectedSecondVoice: anna,
            expectedDialogue: true))
        XCTAssertNil(store.validatedClipAudioURL(
            for: stored, expectedVoice: alba, expectedSecondVoice: anna,
            expectedDialogue: true, expectedLanguageRaw: "fr"))
    }

    // F11: an existence query over legacy audio must not stamp
    // an adoption record certifying unverified dialogue/language.
    func testExistenceQueryDoesNotStampLegacyAdoption() throws {
        let dir = try makeTempDir("F11LegacyExistence")
        let (store, clip) = try makeBook(in: dir)
        let audioURL = AppDirectories.chapterAudioURL(
            clipID: clip.id, index: 0, ext: "m4a", under: dir)
        try FileManager.default.createDirectory(
            at: audioURL.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data(repeating: 0x11, count: 1_024).write(to: audioURL)
        let sidecar = AppDirectories.chapterAudioFingerprintURL(
            clipID: clip.id, index: 0, under: dir)
        XCTAssertTrue(store.hasDownloadedChapterAudioForExistence(
            clipID: clip.id, chapterIndex: 0))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path),
                       "existence must not certify legacy audio")
        XCTAssertNotNil(store.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path),
                      "strict path adopts and stamps")
    }

    // F8: scoped settings tag changes only for settings that
    // affect this render (its voices, words in its text).
    func testScopedGenerationSettingsTagRelevance() throws {
        let dir = try makeTempDir("F8ScopedTag")
        let pronURL = dir.appendingPathComponent("pronunciations.json")
        let tuningsURL = dir.appendingPathComponent("voice_tunings.json")
        func writePron(_ entries: [PronunciationEntry]) throws {
            try JSONEncoder().encode(entries).write(to: pronURL)
        }
        func writeTunings(_ tunings: [String: VoiceStudioTuning]) throws {
            try JSONEncoder().encode(tunings).write(to: tuningsURL)
        }
        func tag() -> String {
            TTSEngine.generationSettingsTag(
                voiceKeys: ["alba"], text: "The Kirloskar pump runs.",
                pronunciationsURL: pronURL, tuningsURL: tuningsURL)
        }
        try writePron([PronunciationEntry(word: "Kirloskar", spoken: "keer-los-kar")])
        try writeTunings(["anna": VoiceStudioTuning(pace: 1.0)])
        let base = tag()
        XCTAssertTrue(base.hasPrefix(TTSEngine.scopedSettingsTagPrefix))

        // Unrelated dictionary word + other voice's tuning: no change.
        try writePron([
            PronunciationEntry(word: "Kirloskar", spoken: "keer-los-kar"),
            PronunciationEntry(word: "Zebra", spoken: "zee-bra"),
        ])
        try writeTunings(["anna": VoiceStudioTuning(pace: 1.4)])
        XCTAssertEqual(tag(), base,
                       "unrelated edits must not invalidate this render")

        // Relevant pronunciation change: tag changes.
        try writePron([PronunciationEntry(word: "Kirloskar", spoken: "kur-los-kar")])
        XCTAssertNotEqual(tag(), base)

        // This voice's tuning change: tag changes.
        try writePron([PronunciationEntry(word: "Kirloskar", spoken: "keer-los-kar")])
        try writeTunings(["alba": VoiceStudioTuning(pace: 1.2)])
        XCTAssertNotEqual(tag(), base)
    }

    // Phased clip delete: metadata commits first, files remain
    // until finish (files last), tombstone clears after verify.
    func testPhasedDeleteFilesLast() throws {
        let dir = try makeTempDir("ExcCPhasedDelete")
        let (store, clip) = try makeBook(in: dir)
        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        _ = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: alba, expectedText: text)
        let bookDir = AppDirectories.bookDirectory(for: clip.id, under: dir)

        let tombstone = try XCTUnwrap(store.beginDeleteClip(clip))
        XCTAssertNil(store.clip(withID: clip.id), "metadata committed first")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bookDir.path),
                      "files are deleted last, after prune")
        XCTAssertEqual(store.pendingDeletions().count, 1)

        XCTAssertTrue(store.finishDeletion(tombstone))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bookDir.path))
        XCTAssertTrue(store.pendingDeletions().isEmpty)

        let relaunched = LibraryStore(libraryRoot: dir)
        XCTAssertTrue(relaunched.pendingDeletions().isEmpty)
        XCTAssertNil(relaunched.clip(withID: clip.id))
    }

    // Download tombstone blocks saves (no resurrection) until
    // cleanup finishes; explicit re-save works afterwards.
    func testDownloadTombstoneBlocksResurrection() throws {
        let dir = try makeTempDir("ExcCTombstoneBlock")
        let (store, clip) = try makeBook(in: dir)
        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        _ = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: alba, expectedText: text)

        let tombstone = try XCTUnwrap(store.beginDeleteDownload(clip))
        XCTAssertNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                     "tombstoned audio does not count downloaded")
        XCTAssertThrowsError(try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: alba, expectedText: text),
            "save racing a pending deletion must be refused")

        XCTAssertTrue(store.finishDeletion(tombstone))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: AppDirectories.bookAudioDirectory(for: clip.id, under: dir).path))
        _ = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: alba, expectedText: text)
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: clip.id, chapterIndex: 0),
                        "explicit re-download after cleanup works")
    }

    // Crash between download commit and cleanup: a fresh store
    // sees the tombstone, audio stays uncounted, retry finishes.
    func testDownloadTombstoneRecoveryAcrossStores() throws {
        let dir = try makeTempDir("ExcCTombstoneRecovery")
        let (store, clip) = try makeBook(in: dir)
        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        _ = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: alba, expectedText: text)
        _ = try XCTUnwrap(store.beginDeleteDownload(clip))

        let relaunched = LibraryStore(libraryRoot: dir)
        XCTAssertEqual(relaunched.pendingDeletions().count, 1)
        XCTAssertNil(relaunched.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0))
        XCTAssertTrue(relaunched.finishPendingDeletionsAfterPrune())
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: AppDirectories.bookAudioDirectory(for: clip.id, under: dir).path))
        XCTAssertTrue(relaunched.pendingDeletions().isEmpty)
        XCTAssertNotNil(relaunched.clip(withID: clip.id), "book text kept")
    }

    // Crash before the metadata commit (intent + clip present):
    // recovery aborts the tombstone and deletes nothing.
    func testAbortedDeleteIntentRecovery() throws {
        let dir = try makeTempDir("ExcCAbortedIntent")
        let (store, clip) = try makeBook(in: dir)
        let text = try store.chapterText(clipID: clip.id, chapterIndex: 0)
        _ = try store.saveChapterAudio(
            wavFileURL: try dummyAudio(in: dir), clipID: clip.id, chapterIndex: 0,
            voice: alba, expectedText: text)

        let intent = LibraryDeletionTombstone(
            clipID: clip.id, kind: .clip, phase: .intent, isBook: true,
            audioFilename: clip.filename)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([intent]).write(
            to: dir.appendingPathComponent(".deletion-tombstones.json"))

        let relaunched = LibraryStore(libraryRoot: dir)
        XCTAssertTrue(relaunched.pendingDeletions().isEmpty,
                      "intent with clip present is aborted, not completed")
        XCTAssertNotNil(relaunched.clip(withID: clip.id))
        XCTAssertNotNil(relaunched.savedChapterAudioURL(
            clipID: clip.id, chapterIndex: 0),
            "aborted delete must not remove downloaded audio")
    }

    // Tolerant decoding: minimal/old sidecar + tombstone JSON.
    func testFingerprintAndTombstoneTolerantDecode() throws {
        let clipID = UUID()
        let fingerprintJSON = Data("""
        {"clipID":"\(clipID.uuidString)","audioFilename":"0.wav",\
        "textHash":"abc","voiceKey":"alba"}
        """.utf8)
        let fingerprint = try JSONDecoder().decode(
            SavedAudioFingerprint.self, from: fingerprintJSON)
        XCTAssertEqual(fingerprint.schemaVersion, 1)
        XCTAssertFalse(fingerprint.dialogue)
        XCTAssertFalse(fingerprint.legacyAdopted)
        XCTAssertNil(fingerprint.audioByteCount)

        let tombstoneJSON = Data("""
        {"clipID":"\(clipID.uuidString)","kind":"download"}
        """.utf8)
        let tombstone = try JSONDecoder().decode(
            LibraryDeletionTombstone.self, from: tombstoneJSON)
        XCTAssertEqual(tombstone.phase, .intent)
        XCTAssertFalse(tombstone.isBook)
        XCTAssertTrue(tombstone.documentIDs.isEmpty)
    }

    // HxI tombstone: an import that started before the delete must
    // not resurrect the book on commit (async or sync path); an
    // import started after the delete is an explicit re-import.
    @MainActor
    func testImportAfterDeleteTombstoneBookAsyncAndSync() async throws {
        let dir = try makeTempDir("HxITombstoneBook")
        let store = LibraryStore(libraryRoot: dir)
        let chapters = [ImportedChapter(title: "One", text: "Chapter one body.")]
        let added = try store.addBook(
            title: "Doomed Book", sourceURL: "https://example.com/doomed",
            sourceKind: .epub, chapters: chapters,
            voice: PresetVoices.defaultVoice)
        // Extraction of the same book began before the delete.
        let staleToken = store.importIntentToken()
        XCTAssertTrue(store.delete(added.clip))
        XCTAssertTrue(store.clips.isEmpty)

        do {
            _ = try await store.addBookAsync(
                title: "Doomed Book", sourceURL: "https://example.com/doomed",
                sourceKind: .epub, chapters: chapters,
                voice: PresetVoices.defaultVoice, intentToken: staleToken)
            XCTFail("pre-delete async import resurrected the deleted book")
        } catch {
            XCTAssertEqual((error as NSError).code, 22)
        }
        XCTAssertThrowsError(try store.addBook(
            title: "Doomed Book", sourceURL: "https://example.com/doomed",
            sourceKind: .epub, chapters: chapters,
            voice: PresetVoices.defaultVoice, intentToken: staleToken))
        XCTAssertTrue(store.clips.isEmpty)

        // Explicit re-import after the delete succeeds.
        let readded = try await store.addBookAsync(
            title: "Doomed Book", sourceURL: "https://example.com/doomed",
            sourceKind: .epub, chapters: chapters,
            voice: PresetVoices.defaultVoice,
            intentToken: store.importIntentToken())
        XCTAssertTrue(readded.isNew)
        XCTAssertEqual(store.clips.count, 1)
    }

    @MainActor
    func testImportAfterDeleteTombstoneText() throws {
        let dir = try makeTempDir("HxITombstoneText")
        let store = LibraryStore(libraryRoot: dir)
        let added = try XCTUnwrap(store.addOrFindText(
            text: "Shared body to delete.",
            voice: PresetVoices.defaultVoice,
            sourceURL: "https://example.com/story")?.clip)
        let staleToken = store.importIntentToken()
        XCTAssertTrue(store.delete(added))
        XCTAssertNil(store.addOrFindText(
            text: "Shared body to delete.",
            voice: PresetVoices.defaultVoice,
            sourceURL: "https://example.com/story",
            intentToken: staleToken))
        XCTAssertTrue(store.clips.isEmpty)
        XCTAssertNotNil(store.addOrFindText(
            text: "Shared body to delete.",
            voice: PresetVoices.defaultVoice,
            sourceURL: "https://example.com/story",
            intentToken: store.importIntentToken()))
    }

    // A different book imported with a pre-delete token is not
    // blocked by another book's tombstone.
    @MainActor
    func testTombstoneDoesNotBlockDifferentBook() async throws {
        let dir = try makeTempDir("HxITombstoneOther")
        let store = LibraryStore(libraryRoot: dir)
        let added = try store.addBook(
            title: "Deleted Book", sourceKind: .epub,
            chapters: [ImportedChapter(title: "One", text: "Alpha body.")],
            voice: PresetVoices.defaultVoice)
        let token = store.importIntentToken()
        XCTAssertTrue(store.delete(added.clip))
        let other = try await store.addBookAsync(
            title: "Other Book", sourceKind: .epub,
            chapters: [ImportedChapter(title: "One", text: "Beta body.")],
            voice: PresetVoices.defaultVoice, intentToken: token)
        XCTAssertTrue(other.isNew)
    }
}
