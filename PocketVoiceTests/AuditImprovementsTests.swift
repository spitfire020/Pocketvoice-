import XCTest
import UIKit
import AVFoundation
import FluidAudio
@testable import PocketVoice

final class AuditImprovementsTests: XCTestCase {

    private func makeTempDir(prefix: String = "AuditTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    // MARK: - 1. Auto-chapter >60k text instead of truncating

    @MainActor
    func testAutoChapterLongArticleAndText() throws {
        let dir = try makeTempDir(prefix: "AutoChapter")
        let store = LibraryStore(libraryRoot: dir)
        let longParagraph = String(repeating: "This is a long paragraph for auto-chapter testing. ", count: 25)
        let longText = (0..<110).map { "Section \($0). \(longParagraph)" }.joined(separator: "\n\n")
        XCTAssertGreaterThan(longText.count, ArticleExtractor.maxCharacters)

        let chapters = DocumentImporter.splitOversizedChapter(
            title: "Deep Dive Article",
            text: longText,
            sourceRef: nil,
            limit: ArticleExtractor.maxCharacters
        )
        XCTAssertGreaterThanOrEqual(chapters.count, 2)
        for chapter in chapters {
            XCTAssertLessThanOrEqual(chapter.text.count, ArticleExtractor.maxCharacters)
        }

        let added = try store.addBook(
            title: "Deep Dive Article",
            sourceURL: "https://example.com/deep-dive",
            sourceKind: .article,
            chapters: chapters,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertTrue(added.isNew)
        XCTAssertTrue(added.clip.isBook)
        XCTAssertEqual(added.clip.bookSourceKind, .article)
        XCTAssertEqual(added.clip.chapters?.count, chapters.count)

        let restoredTotalChars = try (0..<chapters.count).reduce(0) { acc, idx in
            acc + (try store.chapterText(clipID: added.clip.id, chapterIndex: idx).count)
        }
        XCTAssertGreaterThan(restoredTotalChars, ArticleExtractor.maxCharacters)
    }

    // MARK: - 2. Safari Share clipboard payload deduplication

    @MainActor
    func testPendingClipboardSharePayloadGuard() {
        let pasteboard = UIPasteboard.withUniqueName()
        let suiteName = "AuditTests-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            XCTFail("Could not create isolated UserDefaults suite")
            return
        }
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }

        let appState = AppState()
        defaults.set(pasteboard.changeCount, forKey: "lastClipboardChangeCount")
        XCTAssertFalse(appState.hasPendingClipboardSharePayload(pasteboard: pasteboard, defaults: defaults))

        let payload = ClipboardSharePayload(
            title: "Shared Story",
            sourceURL: "https://example.com/story",
            body: "Full article body from Safari Share Extension.",
            expiresAt: nil
        )
        if let data = payload.encodedString().data(using: .utf8) {
            pasteboard.setData(data, forPasteboardType: ClipboardSharePayload.pasteboardType)
        }
        XCTAssertTrue(appState.hasPendingClipboardSharePayload(pasteboard: pasteboard, defaults: defaults))

        // Once marked seen, pending guard returns false so legacy deep links still work.
        defaults.set(pasteboard.changeCount, forKey: "lastClipboardChangeCount")
        XCTAssertFalse(appState.hasPendingClipboardSharePayload(pasteboard: pasteboard, defaults: defaults))
    }

    // MARK: - 3. Book progress filters & chapter search

    @MainActor
    func testBookProgressFiltersAndChapterSearch() throws {
        let dir = try makeTempDir(prefix: "BookFilters")
        let store = LibraryStore(libraryRoot: dir)
        let chapters = [
            ImportedChapter(title: "Introduction", text: String(repeating: "Opening preview words. ", count: 60)),
            ImportedChapter(title: "The Hidden Observatory", text: "Deep inside chapter two lies the unique keyword xylophonequartet."),
            ImportedChapter(title: "Epilogue", text: "Final chapter closing words.")
        ]
        let (book, _) = try store.addBook(
            title: "Starlight Atlas",
            sourceKind: .epub,
            chapters: chapters,
            voice: PresetVoices.defaultVoice
        )

        // Freshly imported book is unplayed
        XCTAssertTrue(book.isClipUnplayed)
        XCTAssertFalse(book.isClipInProgress)
        XCTAssertFalse(book.isClipFinished)
        XCTAssertEqual(book.bookProgressFraction, 0, accuracy: 0.001)

        // Search matches chapter title and deep chapter text beyond 1,000-char preview
        XCTAssertTrue(store.matchesSearch(book, query: "Hidden Observatory"))
        XCTAssertTrue(store.matchesSearch(book, query: "xylophonequartet"))
        XCTAssertFalse(store.matchesSearch(book, query: "nonexistenttokenxyz"))

        // Advance progress into chapter 1 -> now inProgress
        store.updateChapterProgress(clipID: book.id, chapterIndex: 0, sentence: 4, completed: nil, forceSave: true)
        let inProg = try XCTUnwrap(store.clip(withID: book.id))
        XCTAssertFalse(inProg.isClipUnplayed)
        XCTAssertTrue(inProg.isClipInProgress)
        XCTAssertFalse(inProg.isClipFinished)
        XCTAssertGreaterThan(inProg.bookProgressFraction, 0)

        // Complete all chapters -> finished
        store.updateChapterProgress(clipID: book.id, chapterIndex: 0, sentence: 10, completed: true, forceSave: true)
        store.updateChapterProgress(clipID: book.id, chapterIndex: 1, sentence: 10, completed: true, forceSave: true)
        store.updateChapterProgress(clipID: book.id, chapterIndex: 2, sentence: 10, completed: true, forceSave: true)
        let finished = try XCTUnwrap(store.clip(withID: book.id))
        XCTAssertTrue(finished.isClipFinished)
        XCTAssertFalse(finished.isClipInProgress)
        XCTAssertEqual(finished.bookProgressFraction, 1.0, accuracy: 0.001)
    }

    // MARK: - 4. iCloud backup & restore includes books/

    @MainActor
    func testICloudBookBackupAndRestore() throws {
        let localLib = try makeTempDir(prefix: "ICloudLocal")
        let remoteSync = try makeTempDir(prefix: "ICloudRemote")
        let store = LibraryStore(libraryRoot: localLib)
        let chapters = [
            ImportedChapter(title: "Ch 1", text: "Chapter one text for iCloud sync."),
            ImportedChapter(title: "Ch 2", text: "Chapter two text for iCloud sync.")
        ]
        let (book, _) = try store.addBook(
            title: "Cloud Novel",
            sourceKind: .epub,
            chapters: chapters,
            voice: PresetVoices.defaultVoice
        )

        // Also save a dummy chapter audio file
        let dummyWAV = localLib.appendingPathComponent("dummy.wav")
        try Data([0x52, 0x49, 0x46, 0x46, 0x00, 0x00, 0x00, 0x00]).write(to: dummyWAV)
        _ = try store.saveChapterAudio(wavFileURL: dummyWAV, clipID: book.id, chapterIndex: 0)

        let backedUp = try ICloudBookSync.backupBooks(from: localLib, to: remoteSync)
        XCTAssertEqual(backedUp, 3) // 2 chapter .txt + 1 chapter .wav

        // Wipe local books folder and restore from remoteSync
        try FileManager.default.removeItem(at: localLib.appendingPathComponent("books", isDirectory: true))
        XCTAssertNil(try? store.chapterText(clipID: book.id, chapterIndex: 0))

        let restored = try ICloudBookSync.restoreBooks(from: remoteSync, to: localLib)
        XCTAssertEqual(restored, 3)
        XCTAssertEqual(try store.chapterText(clipID: book.id, chapterIndex: 0), "Chapter one text for iCloud sync.")
        XCTAssertEqual(try store.chapterText(clipID: book.id, chapterIndex: 1), "Chapter two text for iCloud sync.")
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: book.id, chapterIndex: 0))
    }

    // MARK: - 5. Compact clips.json, debounced save flush & addBookAsync

    @MainActor
    func testAsyncBookWriteAndDebouncedPositionFlush() async throws {
        let dir = try makeTempDir(prefix: "AsyncSave")
        let store = LibraryStore(libraryRoot: dir)

        let added = try await store.addBookAsync(
            title: "Async Book",
            sourceKind: .text,
            chapters: [
                ImportedChapter(title: "Part 1", text: "First part written off MainActor."),
                ImportedChapter(title: "Part 2", text: "Second part written off MainActor.")
            ],
            voice: PresetVoices.defaultVoice
        )
        XCTAssertTrue(added.isNew)
        XCTAssertEqual(try store.chapterText(clipID: added.clip.id, chapterIndex: 1), "Second part written off MainActor.")

        // Verify clips.json is compact (not pretty-printed with newlines/indentation)
        let jsonString = try String(contentsOf: dir.appendingPathComponent("clips.json"), encoding: .utf8)
        XCTAssertFalse(jsonString.contains("\n  \"id\""))

        // Verify debounced position update flushes cleanly
        let regular = try XCTUnwrap(store.addOrFindText(text: "Hello world.", voice: PresetVoices.defaultVoice))
        store.updatePosition(clipID: regular.clip.id, position: 42.5)
        store.flushPendingSave()

        let reloaded = LibraryStore(libraryRoot: dir)
        let reloadedClip = try XCTUnwrap(reloaded.clip(withID: regular.clip.id))
        XCTAssertEqual(reloadedClip.lastPosition, 42.5, accuracy: 0.01)
    }

    // MARK: - 6. Exact clipID resolution & bidirectional sentence/audio timing sync

    @MainActor
    func testExactClipIDLookupAndBidirectionalTimingSync() throws {
        let dir = try makeTempDir(prefix: "ClipIDSync")
        let store = LibraryStore(libraryRoot: dir)
        let first = try XCTUnwrap(store.addOrFindText(
            text: "First version body.",
            voice: PresetVoices.defaultVoice,
            sourceTitle: "Same Title"
        )).clip
        let second = try XCTUnwrap(store.addOrFindText(
            text: "Second version body.",
            voice: PresetVoices.defaultVoice,
            sourceTitle: "Same Title"
        )).clip

        XCTAssertEqual(store.clip(withID: first.id)?.text, "First version body.")
        XCTAssertEqual(store.clip(withID: second.id)?.text, "Second version body.")
        XCTAssertNil(store.clip(withID: nil))

        // Bidirectional sentence <-> audio fraction mapping with paragraph timings
        let sentences = [
            LiveReaderPlayer.Sentence(id: 0, text: "Short one.", paragraphIndex: 0, blockKind: .paragraph, estimatedDuration: 1),
            LiveReaderPlayer.Sentence(id: 1, text: "Second sentence in para zero.", paragraphIndex: 0, blockKind: .paragraph, estimatedDuration: 2),
            LiveReaderPlayer.Sentence(id: 2, text: "Paragraph one starts here.", paragraphIndex: 1, blockKind: .paragraph, estimatedDuration: 2),
            LiveReaderPlayer.Sentence(id: 3, text: "Paragraph two ends here.", paragraphIndex: 2, blockKind: .paragraph, estimatedDuration: 2),
        ]
        let timings = [
            ParagraphTiming(paragraphIndex: 0, startFraction: 0.0, endFraction: 0.4),
            ParagraphTiming(paragraphIndex: 1, startFraction: 0.4, endFraction: 0.7),
            ParagraphTiming(paragraphIndex: 2, startFraction: 0.7, endFraction: 1.0),
        ]

        XCTAssertEqual(LiveReaderPlayer.sentenceIndex(forAudioFraction: 0.5, in: sentences, paragraphTimings: timings), 2)
        XCTAssertEqual(LiveReaderPlayer.sentenceIndex(forAudioFraction: 0.85, in: sentences, paragraphTimings: timings), 3)

        let fracForPara1 = LiveReaderPlayer.audioFraction(forSentenceIndex: 2, in: sentences, paragraphTimings: timings)
        XCTAssertEqual(fracForPara1, 0.4, accuracy: 0.01)
    }

    // MARK: - 7. PDF book size cap & BookSourceKind round-trip

    func testPDFBookLimitAndBookSourceKinds() throws {
        XCTAssertEqual(AdvancedImporter.maxBookPDFBytes, 150_000_000)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for kind in [BookSourceKind.epub, .pdf, .article, .document, .text] {
            let data = try encoder.encode(kind)
            let decoded = try decoder.decode(BookSourceKind.self, from: data)
            XCTAssertEqual(decoded, kind)
        }
    }

    // MARK: - 8. Audit review fixes regression tests

    @MainActor
    func testUnreadableExternalTextSidecarIsPreservedAcrossSave() throws {
        let dir = try makeTempDir(prefix: "MissingSidecar")
        let longBody = String(repeating: "Preserved sentence text. ", count: 120)
        let clipID: UUID
        do {
            let store = LibraryStore(libraryRoot: dir)
            let added = try XCTUnwrap(store.addOrFindText(text: longBody, voice: PresetVoices.defaultVoice, sourceTitle: "Long Article"))
            clipID = added.clip.id
            store.flushPendingSave()
        }

        let sidecar = AppDirectories.clipTextURL(for: clipID, under: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sidecar.path))

        // Simulate missing sidecar during load (e.g. partial restore or transient I/O error).
        try FileManager.default.removeItem(at: sidecar)
        let degradedStore = LibraryStore(libraryRoot: dir)
        let degradedClip = try XCTUnwrap(degradedStore.clip(withID: clipID))
        XCTAssertTrue(degradedClip.hasExternalText)
        // Trigger a save while the sidecar is unreadable.
        degradedStore.rename(degradedClip, to: "Renamed Long Article")
        degradedStore.flushPendingSave()

        let clipsData = try Data(contentsOf: dir.appendingPathComponent("clips.json"))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let persisted = try decoder.decode([LibraryClip].self, from: clipsData)
        let persistedClip = try XCTUnwrap(persisted.first { $0.id == clipID })
        XCTAssertTrue(persistedClip.hasExternalText)

        // Restore the sidecar later and confirm full text recovers intact.
        try Data(longBody.trimmingCharacters(in: .whitespacesAndNewlines).utf8).write(to: sidecar, options: .atomic)
        let recoveredStore = LibraryStore(libraryRoot: dir)
        let recoveredClip = try XCTUnwrap(recoveredStore.clip(withID: clipID))
        XCTAssertEqual(recoveredClip.title, "Renamed Long Article")
        XCTAssertEqual(recoveredClip.text, longBody.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    @MainActor
    func testDeleteDownloadForBookRemovesAudioAndPreservesText() throws {
        let dir = try makeTempDir(prefix: "BookDeleteDL")
        let store = LibraryStore(libraryRoot: dir)
        let (book, _) = try store.addBook(
            title: "Audio Book",
            sourceKind: .epub,
            chapters: [
                ImportedChapter(title: "Ch 1", text: "Chapter one survives deleteDownload."),
                ImportedChapter(title: "Ch 2", text: "Chapter two survives deleteDownload.")
            ],
            voice: PresetVoices.defaultVoice
        )
        let dummyWAV = dir.appendingPathComponent("dummy.wav")
        try Data(repeating: 0x11, count: 1024).write(to: dummyWAV)
        _ = try store.saveChapterAudio(wavFileURL: dummyWAV, clipID: book.id, chapterIndex: 0)
        XCTAssertNotNil(store.savedChapterAudioURL(clipID: book.id, chapterIndex: 0))
        XCTAssertGreaterThan(store.downloadedBytes, 0)

        store.deleteDownload(book)
        XCTAssertNil(store.savedChapterAudioURL(clipID: book.id, chapterIndex: 0))
        XCTAssertEqual(store.downloadedBytes, 0)
        XCTAssertEqual(try store.chapterText(clipID: book.id, chapterIndex: 0), "Chapter one survives deleteDownload.")
        XCTAssertEqual(try store.chapterText(clipID: book.id, chapterIndex: 1), "Chapter two survives deleteDownload.")
    }

    @MainActor
    func testOfflineQueueBackoffAndCachedLanguageCheck() throws {
        let dir = try makeTempDir(prefix: "QueueHelpers")
        let queue = OfflineGenerationQueue(queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipID = UUID()
        queue.enqueue(clipID: clipID, chapterIndex: nil, title: "French Article", voice: PresetVoices.defaultVoice, languageRaw: SpeechLanguage.french.rawValue)

        XCTAssertNil(queue.nextBackoffDate())
        XCTAssertTrue(queue.hasPendingJobWithCachedLanguage({ $0 == .french }, fallbackLanguage: .english))
        XCTAssertFalse(queue.hasPendingJobWithCachedLanguage({ $0 == .english }, fallbackLanguage: .english))

        let job = try XCTUnwrap(queue.nextPendingJob())
        queue.markRunning(job.id)
        queue.markFailedOrRetry(job.id, error: "Temporary", retryable: true, backoffSeconds: 30)
        XCTAssertNil(queue.nextPendingJob(respectBackoff: true))
        let wakeup = try XCTUnwrap(queue.nextBackoffDate())
        XCTAssertGreaterThan(wakeup.timeIntervalSinceNow, 15)
    }

    func testICloudCoversBackupAndRestoreRoundTrip() throws {
        let localLib = try makeTempDir(prefix: "ICloudCoverLocal")
        let remoteSync = try makeTempDir(prefix: "ICloudCoverRemote")
        let coversDir = localLib.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        let coverFile = coversDir.appendingPathComponent("cover-1.jpg")
        let payload = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x01, 0x02, 0x03])
        try payload.write(to: coverFile)

        XCTAssertEqual(try ICloudBookSync.backupCovers(from: localLib, to: remoteSync), 1)
        try FileManager.default.removeItem(at: coversDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: coverFile.path))

        XCTAssertEqual(try ICloudBookSync.restoreCovers(from: remoteSync, to: localLib), 1)
        XCTAssertEqual(try Data(contentsOf: coverFile), payload)
    }

    @MainActor
    func testOfflineQueueHasActiveJobAndClipChapterHelpers() throws {
        let dir = try makeTempDir(prefix: "OfflineActiveJob")
        let queue = OfflineGenerationQueue(queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipID = UUID()
        let otherClipID = UUID()

        XCTAssertFalse(queue.hasActiveJob(forClipID: clipID))
        XCTAssertFalse(queue.hasActiveJob(forClipID: clipID, chapterIndex: 0))

        XCTAssertTrue(queue.enqueue(clipID: clipID, chapterIndex: 1, title: "Ch 2", voice: PresetVoices.defaultVoice))
        XCTAssertTrue(queue.hasActiveJob(forClipID: clipID))
        XCTAssertTrue(queue.hasActiveJob(forClipID: clipID, chapterIndex: 1))
        XCTAssertFalse(queue.hasActiveJob(forClipID: clipID, chapterIndex: 0))
        XCTAssertFalse(queue.hasActiveJob(forClipID: otherClipID))

        let job = try XCTUnwrap(queue.nextPendingJob())
        queue.markRunning(job.id)
        XCTAssertTrue(queue.hasActiveJob(forClipID: clipID, chapterIndex: 1))

        queue.markPaused(job.id, reason: "Thermal pause", preserveAttempt: true)
        XCTAssertTrue(queue.hasActiveJob(forClipID: clipID, chapterIndex: 1))

        queue.markCompleted(job.id)
        XCTAssertFalse(queue.hasActiveJob(forClipID: clipID))

        let appState = AppState()
        let emptyClip = LibraryClip(
            id: UUID(),
            text: "   ",
            voiceName: "Alba",
            filename: "empty.wav",
            createdAt: Date(),
            isDownloaded: false
        )
        let emptyRes = appState.enqueueClipDownload(emptyClip)
        XCTAssertEqual(emptyRes.added, 0)
        XCTAssertNotNil(emptyRes.error)

        let downloadedClip = LibraryClip(
            id: UUID(),
            text: "Already generated audio clip.",
            voiceName: "Alba",
            filename: "done.wav",
            createdAt: Date(),
            isDownloaded: true
        )
        let doneRes = appState.enqueueClipDownload(downloadedClip)
        XCTAssertEqual(doneRes.added, 0)
        XCTAssertNil(doneRes.error)
    }

    @MainActor
    func testOfflineQueueYieldRunningJobToPending() throws {
        let dir = try makeTempDir(prefix: "OfflineYield")
        let queue = OfflineGenerationQueue(queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipID = UUID()

        XCTAssertTrue(queue.enqueue(clipID: clipID, chapterIndex: 0, title: "Ch 1", voice: PresetVoices.defaultVoice))
        let job = try XCTUnwrap(queue.nextPendingJob())
        queue.markRunning(job.id)
        XCTAssertEqual(queue.jobs.first?.attempts, 1)

        // Foreground preemption returns running job to pending without incrementing attempts or error.
        queue.yieldRunningJobToPending(job.id)
        XCTAssertEqual(queue.jobs.first?.status, .pending)
        XCTAssertEqual(queue.jobs.first?.attempts, 0)
        XCTAssertNil(queue.jobs.first?.lastError)

        // If queue is already paused, yielding keeps it paused without double-decrementing attempts.
        queue.markRunning(job.id)
        queue.pauseAll(reason: "User pause")
        XCTAssertEqual(queue.jobs.first?.status, .paused)
        XCTAssertEqual(queue.jobs.first?.attempts, 0)
        queue.yieldRunningJobToPending(job.id)
        XCTAssertEqual(queue.jobs.first?.status, .paused)
        XCTAssertEqual(queue.jobs.first?.attempts, 0)
    }

    func testBatchQueueStorageEstimators() {
        XCTAssertEqual(GenerationStorage.estimatedCompressedAudioBytes(characterCount: -10), 0)
        XCTAssertEqual(GenerationStorage.estimatedCompressedAudioBytes(characterCount: 10_000), 6_500_000)
        XCTAssertEqual(GenerationStorage.estimatedBatchQueueRequiredBytes(itemCharacterCounts: []), 0)
        let counts = [5_000, 10_000, 4_000]
        let expected = GenerationStorage.estimatedCompressedAudioBytes(characterCount: 19_000)
            + GenerationStorage.estimatedRequiredBytes(characterCount: 10_000)
        XCTAssertEqual(GenerationStorage.estimatedBatchQueueRequiredBytes(itemCharacterCounts: counts), expected)
        // Original single-item estimator contract remains untouched.
        XCTAssertEqual(GenerationStorage.estimatedRequiredBytes(characterCount: 10_000), 350_000_000)
    }

    @MainActor
    func testLibraryStoreChapterTimingsRoundTripAndCleanup() throws {
        let dir = try makeTempDir(prefix: "ChapterTimings")
        let store = LibraryStore(libraryRoot: dir)
        let (book, _) = try store.addBook(
            title: "Timed Book",
            sourceKind: .epub,
            chapters: [ImportedChapter(title: "Ch 1", text: "First paragraph.\n\nSecond paragraph.")],
            voice: PresetVoices.defaultVoice
        )
        let dummyWAV = dir.appendingPathComponent("dummy.wav")
        try Data(repeating: 1, count: 128).write(to: dummyWAV)
        _ = try store.saveChapterAudio(wavFileURL: dummyWAV, clipID: book.id, chapterIndex: 0)
        let sizeBefore = store.fileSize(of: book)

        let timings = [
            ParagraphTiming(paragraphIndex: 0, startFraction: 0.0, endFraction: 0.45),
            ParagraphTiming(paragraphIndex: 1, startFraction: 0.45, endFraction: 1.0)
        ]
        store.saveChapterTimings(timings, clipID: book.id, chapterIndex: 0)
        XCTAssertEqual(store.savedChapterTimings(clipID: book.id, chapterIndex: 0), timings)
        XCTAssertEqual(store.fileSize(of: book), sizeBefore)

        store.deleteDownload(book)
        XCTAssertNil(store.savedChapterTimings(clipID: book.id, chapterIndex: 0))
    }

    @MainActor
    func testTTSEngineInferenceGateForegroundPreemption() async throws {
        let engine = TTSEngine()
        var idleCount = 0
        engine.onForegroundIdle = { idleCount += 1 }
        let bgStarted = expectation(description: "bg started")
        let bgCancelled = expectation(description: "bg cancelled")

        let bgTask = Task {
            do {
                try await engine.withInferenceGate(isBackgroundJob: true) {
                    bgStarted.fulfill()
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                }
            } catch is CancellationError {
                bgCancelled.fulfill()
            }
        }

        await fulfillment(of: [bgStarted], timeout: 2.0)
        let fgResult = try await engine.withInferenceGate(isBackgroundJob: false) {
            return "foreground-ok"
        }
        XCTAssertEqual(fgResult, "foreground-ok")
        await fulfillment(of: [bgCancelled], timeout: 2.0)
        _ = await bgTask.result
        XCTAssertEqual(engine.activeForegroundWaiters, 0)
        XCTAssertGreaterThanOrEqual(idleCount, 1)
    }

    @MainActor
    func testLiveReaderOfflineToLiveTransition() {
        let reader = LiveReaderPlayer()
        let initial = LiveReaderSettings(
            voice: PresetVoices.all[0],
            secondVoice: PresetVoices.all[1],
            controls: VoiceControls(speed: 1.0, pitchSemitones: 0),
            expressiveness: .natural,
            dialogue: false
        )
        var updated = initial
        updated.voice = PresetVoices.all[1]

        reader.configureOfflineSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: initial,
            currentIndex: 1
        )
        XCTAssertTrue(reader.isOfflinePlayback)
        XCTAssertEqual(reader.currentIndex, 1)

        XCTAssertTrue(reader.transitionOfflineToLive(newSettings: updated, startHardware: false))
        XCTAssertFalse(reader.isOfflinePlayback)
        XCTAssertEqual(reader.currentIndex, 1)
        XCTAssertEqual(reader.settings?.voice, PresetVoices.all[1])
        XCTAssertEqual(reader.states[0], .pending)
        XCTAssertEqual(reader.states[1], .pending)
        XCTAssertEqual(reader.states[2], .pending)
    }

    // MARK: - 13. Front-matter detection, smart rewind & queue removal

    func testFrontMatterDetectorAndPartitionFallback() {
        XCTAssertTrue(FrontMatterDetector.isFrontMatter(title: "Copyright", characterCount: 300))
        XCTAssertTrue(FrontMatterDetector.isFrontMatter(title: "Table of Contents", characterCount: 800))
        XCTAssertTrue(FrontMatterDetector.isFrontMatter(title: "Dedication:", characterCount: 120))
        XCTAssertTrue(FrontMatterDetector.isFrontMatter(title: "Also by J.M. Clarke", characterCount: 400))

        // Protected headings and long chapters are never skipped.
        XCTAssertFalse(FrontMatterDetector.isFrontMatter(title: "Chapter 1: Copyright", characterCount: 500))
        XCTAssertFalse(FrontMatterDetector.isFrontMatter(title: "Prologue", characterCount: 900))
        XCTAssertFalse(FrontMatterDetector.isFrontMatter(title: "Copyright", characterCount: 8_500))

        let mixed = [
            BookChapter(index: 0, title: "Copyright", characterCount: 300),
            BookChapter(index: 1, title: "Dedication", characterCount: 90),
            BookChapter(index: 2, title: "Chapter 1: The Summoning", characterCount: 12_000),
        ]
        let partitioned = FrontMatterDetector.partition(chapters: mixed, skipFrontMatter: true)
        XCTAssertEqual(partitioned.queueable.map(\.index), [2])
        XCTAssertEqual(partitioned.skipped.map(\.index), [0, 1])

        // All front-matter fallback ensures explicit Download never silently queues 0 items.
        let allFM = [
            BookChapter(index: 0, title: "Copyright", characterCount: 200),
            BookChapter(index: 1, title: "Contents", characterCount: 150),
        ]
        let fallback = FrontMatterDetector.partition(chapters: allFM, skipFrontMatter: true)
        XCTAssertEqual(fallback.queueable.count, 2)
        XCTAssertTrue(fallback.skipped.isEmpty)
    }

    func testSmartRewindPolicy() {
        XCTAssertEqual(SmartRewindPolicy.rewindSeconds(pausedDuration: 30, currentPosition: 60), 0)
        XCTAssertEqual(SmartRewindPolicy.rewindSeconds(pausedDuration: 119.9, currentPosition: 60), 0)
        XCTAssertEqual(SmartRewindPolicy.rewindSeconds(pausedDuration: 120, currentPosition: 60), 4)
        XCTAssertEqual(SmartRewindPolicy.rewindSeconds(pausedDuration: 600, currentPosition: 0.8), 0)
        XCTAssertEqual(SmartRewindPolicy.rewindSeconds(pausedDuration: 600, currentPosition: 2.5), 2.5)
    }

    @MainActor
    func testOfflineQueueRemoveJobAndPendingFilter() throws {
        let dir = try makeTempDir(prefix: "QueueRemove")
        let queue = OfflineGenerationQueue(queueURL: dir.appendingPathComponent("generation-queue.json"))
        let clipID = UUID()
        let voice = PresetVoices.defaultVoice

        queue.enqueueBookChapters(
            clipID: clipID,
            bookTitle: "Novel",
            chapters: [
                (index: 0, title: "Copyright"),
                (index: 1, title: "Chapter 1"),
                (index: 2, title: "Dedication"),
            ],
            voice: voice
        )
        XCTAssertEqual(queue.jobs.count, 3)

        // Running job must not be removed by removePendingJobs.
        let firstID = queue.jobs[0].id
        queue.markRunning(firstID)
        let removed = queue.removePendingJobs { $0.chapterIndex == 0 || $0.chapterIndex == 2 }
        XCTAssertEqual(removed, 1) // Only chapterIndex 2 (pending) removed; 0 is running.
        XCTAssertEqual(queue.jobs.map(\.chapterIndex), [0, 1])

        // Explicit removeJob removes the remaining pending chapter cleanly.
        let ch1ID = try XCTUnwrap(queue.jobs.first(where: { $0.chapterIndex == 1 })?.id)
        queue.removeJob(id: ch1ID)
        XCTAssertEqual(queue.jobs.map(\.chapterIndex), [0])

        let suite = try XCTUnwrap(UserDefaults(suiteName: "QueueSkipFMTest-\(UUID().uuidString)"))
        XCTAssertTrue(OfflineGenerationQueue.isSkipFrontMatterEnabled(defaults: suite))
        suite.set(false, forKey: OfflineGenerationQueue.skipFrontMatterDefaultsKey)
        XCTAssertFalse(OfflineGenerationQueue.isSkipFrontMatterEnabled(defaults: suite))
    }

    // MARK: - 14. Voice cloning conditioning, cache validation & temperature clamp

    func testCloneSafetyConditionReferenceSamplesNormalizesTrimsAndCaps() {
        let rate = 24_000.0
        // 1 s silence + 4 s quiet sine with DC offset + 1 s long pause + 2 s quiet sine + 1 s silence
        let silent1s = [Float](repeating: 0.05, count: Int(rate))
        let tone4s = (0..<Int(rate * 4)).map { i in
            0.05 + 0.02 * sinf(Float(2.0 * Double.pi * 220.0 * Double(i) / rate))
        }
        let tone2s = (0..<Int(rate * 2)).map { i in
            0.05 + 0.02 * sinf(Float(2.0 * Double.pi * 240.0 * Double(i) / rate))
        }
        let raw = silent1s + tone4s + silent1s + tone2s + silent1s
        let conditioned = CloneSafety.conditionReferenceSamples(raw, sampleRate: rate)

        XCTAssertGreaterThanOrEqual(conditioned.count, Int(rate * 5.5))
        XCTAssertLessThan(conditioned.count, raw.count - Int(rate * 1.5))
        XCTAssertLessThanOrEqual(conditioned.count, Int(rate * 10.0))

        let peak = conditioned.map { abs($0) }.max() ?? 0
        XCTAssertLessThanOrEqual(peak, 0.99)
        XCTAssertGreaterThan(peak, 0.12)
        // Edge fades should bring exact boundary samples close to 0.
        XCTAssertLessThan(abs(conditioned.first ?? 1), 0.01)
        XCTAssertLessThan(abs(conditioned.last ?? 1), 0.01)
        // Long 14 s input must be capped at 10 s (240,000 samples).
        let longRaw = (0..<Int(rate * 14)).map { i in
            0.2 * sinf(Float(2.0 * Double.pi * 200.0 * Double(i) / rate))
        }
        XCTAssertEqual(CloneSafety.conditionReferenceSamples(longRaw, sampleRate: rate).count, 240_000)
    }

    func testCloneSafetyPrepareReferenceWAVResamplesTo24kMono() throws {
        let dir = try makeTempDir(prefix: "PrepareRefWAV")
        let srcURL = dir.appendingPathComponent("src48k.wav")
        let dstURL = dir.appendingPathComponent("ref24k.wav")

        // Write a finalized 4 s 48 kHz mono 16-bit LE PCM WAV atomically (matching AudioRecorder output).
        let srcRate = 48_000
        let frameCount = srcRate * 4
        let dataByteCount = UInt32(frameCount * 2)
        var wav = Data(capacity: 44 + Int(dataByteCount))
        func appendU16(_ v: UInt16) {
            wav.append(UInt8(v & 0xFF))
            wav.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32(_ v: UInt32) {
            for shift in [0, 8, 16, 24] {
                wav.append(UInt8((v >> shift) & 0xFF))
            }
        }
        wav.append(Data("RIFF".utf8)); appendU32(36 + dataByteCount)
        wav.append(Data("WAVEfmt ".utf8)); appendU32(16); appendU16(1); appendU16(1)
        appendU32(UInt32(srcRate)); appendU32(UInt32(srcRate * 2))
        appendU16(2); appendU16(16)
        wav.append(Data("data".utf8)); appendU32(dataByteCount)
        for i in 0..<frameCount {
            let s = sin(2.0 * Double.pi * 220.0 * Double(i) / Double(srcRate)) * 0.15
            let pcm = Int16((s * 32_767.0).rounded())
            appendU16(UInt16(bitPattern: pcm))
        }
        try wav.write(to: srcURL, options: .atomic)

        let outDuration = try CloneSafety.prepareReferenceWAV(
            sourceURL: srcURL,
            destinationURL: dstURL,
            startSeconds: 0,
            durationSeconds: 10
        )
        XCTAssertGreaterThanOrEqual(outDuration, 3.0)
        XCTAssertLessThanOrEqual(outDuration, 10.0)

        let outFile = try AVAudioFile(forReading: dstURL)
        XCTAssertEqual(Int(outFile.fileFormat.sampleRate.rounded()), 24_000)
        XCTAssertEqual(outFile.fileFormat.channelCount, 1)
    }

    @MainActor
    func testTTSEngineClonedTemperatureClampAndValidation() {
        XCTAssertEqual(
            TTSEngine.effectiveTemperature(for: .lively, language: .english, isCloned: true),
            0.35,
            accuracy: 0.001
        )
        XCTAssertEqual(
            TTSEngine.effectiveTemperature(for: .steady, language: .english, isCloned: true),
            0.20,
            accuracy: 0.001
        )
        XCTAssertEqual(
            TTSEngine.effectiveTemperature(for: .lively, language: .english, isCloned: false),
            0.65,
            accuracy: 0.001
        )
        XCTAssertEqual(
            TTSEngine.effectiveTemperature(for: .lively, language: .spanish, isCloned: true),
            0.65,
            accuracy: 0.001
        )

        let dim = PocketTtsConstants.embeddingDim
        let valid = PocketTtsVoiceData(audioPrompt: [Float](repeating: 0.1, count: 10 * dim), promptLength: 10)
        let tooShort = PocketTtsVoiceData(audioPrompt: [Float](repeating: 0.1, count: 2 * dim), promptLength: 2)
        let nanData = PocketTtsVoiceData(audioPrompt: [Float](repeating: .nan, count: 10 * dim), promptLength: 10)
        let silentData = PocketTtsVoiceData(audioPrompt: [Float](repeating: 0, count: 10 * dim), promptLength: 10)
        let hugeData = PocketTtsVoiceData(audioPrompt: [Float](repeating: 1e5, count: 10 * dim), promptLength: 10)

        XCTAssertTrue(TTSEngine.isValidClonedVoiceData(valid))
        XCTAssertFalse(TTSEngine.isValidClonedVoiceData(tooShort))
        XCTAssertFalse(TTSEngine.isValidClonedVoiceData(nanData))
        XCTAssertFalse(TTSEngine.isValidClonedVoiceData(silentData))
        XCTAssertFalse(TTSEngine.isValidClonedVoiceData(hugeData))
    }

    @MainActor
    func testVoiceStoreDeletesPerLanguageCachedVoiceData() throws {
        let dir = try makeTempDir(prefix: "VoiceStoreCache")
        let store = VoiceStore(voicesDirectory: dir)
        let id = UUID()
        let voice = VoiceProfile(
            id: id,
            name: "Clone A",
            kind: .cloned,
            presetID: nil,
            referenceFilename: "\(id.uuidString)-reference.wav",
            voiceDataFilename: "\(id.uuidString)-voice.bin",
            createdAt: Date()
        )
        store.add(voice)

        let enCache = TTSEngine.cachedVoiceDataURL(for: id, language: .english, voicesDir: dir)
        let esCache = TTSEngine.cachedVoiceDataURL(for: id, language: .spanish, voicesDir: dir)
        let otherID = UUID()
        let otherCache = TTSEngine.cachedVoiceDataURL(for: otherID, language: .english, voicesDir: dir)
        try Data([1, 2, 3]).write(to: enCache)
        try Data([4, 5, 6]).write(to: esCache)
        try Data([7, 8, 9]).write(to: otherCache)

        store.replaceSample(
            for: id,
            referenceFilename: "\(id.uuidString)-new-reference.wav",
            voiceDataFilename: "\(id.uuidString)-new-voice.bin"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: enCache.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: esCache.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherCache.path))

        try Data([1, 2, 3]).write(to: enCache)
        store.delete(voice)
        XCTAssertFalse(FileManager.default.fileExists(atPath: enCache.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherCache.path))
    }

    // MARK: - 15. Offline generation reliability & front-matter parity

    func testCheckpointHasResumableProgressDoesNotDeleteOnMismatch() throws {
        let dir = try makeTempDir(prefix: "CheckpointNonDestructive")
        let store = GenerationCheckpointStore(root: dir)
        let identity = "clip-non-destructive"
        let validHash = GenerationStorage.textHash("Paragraph one\n\nParagraph two\n\nParagraph three")
        try store.prepare(identity: identity, textHash: validHash, chunkTotal: 3)
        _ = try store.saveChunk(
            identity: identity,
            index: 0,
            samples: [Float](repeating: 0.1, count: 480),
            peak: 0.1,
            voiceKey: "alba",
            textHash: validHash,
            chunkTotal: 3
        )

        XCTAssertFalse(store.hasResumableProgress(identity: identity, textHash: validHash, chunkTotal: 5))
        XCTAssertFalse(store.hasResumableProgress(identity: identity, textHash: "wrong-hash", chunkTotal: 3))

        let reloaded = try XCTUnwrap(store.loadValidManifest(identity: identity, textHash: validHash, chunkTotal: 3))
        XCTAssertEqual(reloaded.chunks.count, 1)
        XCTAssertEqual(reloaded.completedPrefixCount, 1)
    }

    func testTTSEngineSpeakableParagraphFilter() {
        XCTAssertFalse(TTSEngine.isSpeakableParagraph("* * *"))
        XCTAssertFalse(TTSEngine.isSpeakableParagraph("• • •"))
        XCTAssertFalse(TTSEngine.isSpeakableParagraph("—"))
        XCTAssertFalse(TTSEngine.isSpeakableParagraph("   ...   "))
        XCTAssertTrue(TTSEngine.isSpeakableParagraph("Chapter 1"))
        XCTAssertTrue(TTSEngine.isSpeakableParagraph("Hello!"))
    }

    @MainActor
    func testOfflineQueueRetryFailedAndPauseAll() throws {
        let dir = try makeTempDir(prefix: "QueueRetryPause")
        let queue = OfflineGenerationQueue(queueURL: dir.appendingPathComponent("generation-queue.json"))
        let voice = PresetVoices.defaultVoice
        let clipA = UUID()
        let clipB = UUID()

        XCTAssertTrue(queue.enqueue(clipID: clipA, chapterIndex: nil, title: "A", voice: voice))
        XCTAssertTrue(queue.enqueue(clipID: clipB, chapterIndex: nil, title: "B", voice: voice))
        let idA = try XCTUnwrap(queue.jobs.first(where: { $0.clipID == clipA })?.id)
        let idB = try XCTUnwrap(queue.jobs.first(where: { $0.clipID == clipB })?.id)

        queue.markRunning(idA)
        queue.pauseAll(reason: "Device is warm")
        XCTAssertTrue(queue.isPaused)
        XCTAssertEqual(queue.jobs.first(where: { $0.id == idA })?.status, .paused)
        XCTAssertEqual(queue.jobs.first(where: { $0.id == idA })?.attempts, 0)
        XCTAssertEqual(queue.jobs.first(where: { $0.id == idA })?.lastError, "Device is warm")
        XCTAssertEqual(queue.jobs.first(where: { $0.id == idB })?.status, .paused)

        queue.resumeAll()
        XCTAssertFalse(queue.isPaused)
        queue.markRunning(idA)
        queue.markFailedOrRetry(idA, error: "Corrupted text", retryable: false)
        XCTAssertEqual(queue.failedCount, 1)

        XCTAssertEqual(queue.retryFailed(), 1)
        XCTAssertEqual(queue.failedCount, 0)
        let retried = try XCTUnwrap(queue.jobs.first(where: { $0.id == idA }))
        XCTAssertEqual(retried.status, .pending)
        XCTAssertEqual(retried.attempts, 0)
        XCTAssertNil(retried.lastError)
    }

    @MainActor
    func testLibraryStoreMissingOfflineChaptersRespectsSkipFrontMatterAndRevision() throws {
        let dir = try makeTempDir(prefix: "BookMissingFM")
        let store = LibraryStore(libraryRoot: dir)
        let chapters = [
            ImportedChapter(title: "Copyright", text: String(repeating: "c", count: 300)),
            ImportedChapter(title: "Chapter 1", text: String(repeating: "a", count: 4_000)),
        ]
        let added = try store.addBook(
            title: "Test Book",
            sourceKind: .epub,
            chapters: chapters,
            voice: PresetVoices.defaultVoice
        )
        let book = added.clip

        let wavURL = dir.appendingPathComponent("ch1.wav")
        let header = Data(repeating: 0, count: 44)
        try header.write(to: wavURL)
        let beforeRev = store.chapterAudioRevision
        try store.saveChapterAudio(wavFileURL: wavURL, clipID: book.id, chapterIndex: 1)
        XCTAssertGreaterThan(store.chapterAudioRevision, beforeRev)

        XCTAssertTrue(store.missingOfflineChapters(for: book, skipFrontMatter: true).isEmpty)
        let withFM = store.missingOfflineChapters(for: book, skipFrontMatter: false)
        XCTAssertEqual(withFM.map(\.title), ["Copyright"])
    }

    // MARK: - 16. Cross-subsystem conflict resolution

    @MainActor
    func testOpenSettingsAndImportCoordinatorDismissMutualPresentations() {
        let previousOnboarding = UserDefaults.standard.object(forKey: "hasSeenOnboarding")
        UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
        let appState = AppState()
        defer {
            appState.importCoordinator.dismissAllPresentations()
            appState.cancelPendingSettingsPresentation()
            if let previousOnboarding {
                UserDefaults.standard.set(previousOnboarding, forKey: "hasSeenOnboarding")
            } else {
                UserDefaults.standard.removeObject(forKey: "hasSeenOnboarding")
            }
        }

        appState.importCoordinator.request(.write)
        XCTAssertNotNil(appState.importCoordinator.activeSheet)

        appState.openSettings()
        XCTAssertNil(appState.importCoordinator.activeSheet)

        appState.importCoordinator.dismissAllPresentations()
        appState.presentSettings = true
        appState.importCoordinator.request(.addPicker)
        XCTAssertFalse(appState.presentSettings)
    }

    @MainActor
    func testDeleteClipAndDownloadCleanUpOfflineQueueAndLiveReader() throws {
        let appState = AppState()
        let clip = try XCTUnwrap(
            appState.libraryStore.addOrFindText(
                text: "Conflict test text for cleanup.",
                voice: PresetVoices.defaultVoice,
                sourceTitle: "Cleanup Test"
            )?.clip
        )
        defer { appState.deleteClip(clip) }

        XCTAssertTrue(appState.offlineQueue.enqueue(
            clipID: clip.id,
            chapterIndex: nil,
            title: clip.displayTitle,
            voice: PresetVoices.defaultVoice
        ))
        let settings = LiveReaderSettings(
            voice: PresetVoices.defaultVoice,
            secondVoice: PresetVoices.all[1],
            controls: VoiceControls(),
            expressiveness: .natural,
            dialogue: false
        )

        appState.liveReaderClipID = clip.id
        appState.presentLiveReader = true
        appState.liveReader.configureOfflineSessionForTesting(text: clip.text, settings: settings)
        appState.deleteClipDownload(clip)
        XCTAssertFalse(appState.offlineQueue.hasActiveJob(forClipID: clip.id))
        XCTAssertFalse(appState.presentLiveReader)

        XCTAssertTrue(appState.offlineQueue.enqueue(
            clipID: clip.id,
            chapterIndex: nil,
            title: clip.displayTitle,
            voice: PresetVoices.defaultVoice
        ))
        appState.liveReaderClipID = clip.id
        appState.presentLiveReader = true
        appState.deleteClip(clip)
        XCTAssertFalse(appState.offlineQueue.hasActiveJob(forClipID: clip.id))
        XCTAssertNil(appState.liveReaderClipID)
        XCTAssertFalse(appState.presentLiveReader)
    }

    @MainActor
    func testVoicePronunciationTransformUsesTargetVoiceWithoutMutatingGlobalExpressiveness() {
        let appState = AppState()
        let originalVoice = appState.selectedVoice
        let originalExp = appState.engine.expressiveness
        let targetVoice = PresetVoices.all[1]
        let originalTuning = appState.voiceStore.tuning(for: targetVoice)
        defer {
            appState.voiceStore.setTuning(originalTuning, for: targetVoice)
            appState.select(originalVoice)
            appState.engine.expressiveness = originalExp
        }

        appState.select(PresetVoices.all[0])
        appState.engine.expressiveness = .steady
        var updatedTuning = originalTuning
        updatedTuning.pronunciations = [PronunciationEntry(word: "Pocket", spoken: "Pok-it")]
        appState.voiceStore.setTuning(updatedTuning, for: targetVoice)

        let targetInfo = appState.engine.preparedCheckpointInfo(for: "Pocket reader", voice: targetVoice)
        let otherInfo = appState.engine.preparedCheckpointInfo(for: "Pocket reader", voice: PresetVoices.all[0])
        XCTAssertNotEqual(targetInfo.textHash, otherInfo.textHash)
        XCTAssertEqual(appState.engine.expressiveness, .steady)
    }
}
