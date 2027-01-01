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
        // 2 chapter .txt + 1 chapter .wav + its fingerprint sidecar,
        // which must travel with the audio it describes.
        XCTAssertEqual(backedUp, 4)

        // Wipe local books folder and restore from remoteSync
        try FileManager.default.removeItem(at: localLib.appendingPathComponent("books", isDirectory: true))
        XCTAssertNil(try? store.chapterText(clipID: book.id, chapterIndex: 0))

        let restored = try ICloudBookSync.restoreBooks(from: remoteSync, to: localLib)
        XCTAssertEqual(restored, 4)
        XCTAssertEqual(try store.chapterText(clipID: book.id, chapterIndex: 0), "Chapter one text for iCloud sync.")
        XCTAssertEqual(try store.chapterText(clipID: book.id, chapterIndex: 1), "Chapter two text for iCloud sync.")
        // Pin the sidecar itself BEFORE savedChapterAudioURL: that call
        // legacy-adopts (and re-stamps) audio with no sidecar, so it
        // cannot detect a backup/restore that drops the fingerprint.
        XCTAssertTrue(FileManager.default.fileExists(atPath:
            AppDirectories.chapterAudioFingerprintURL(
                clipID: book.id, index: 0, under: localLib).path))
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

        // Downloaded counts only for a stored clip whose saved file's
        // fingerprint matches text+voice; a synthetic isDownloaded flag
        // no longer counts, so seed a real fingerprint-stamped clip.
        let doneWAV = dir.appendingPathComponent("done.wav")
        try makeMinimalPCM16WAV(sampleCount: 2400).write(to: doneWAV)
        let downloadedClip = try appState.libraryStore.add(
            wavFileURL: doneWAV,
            text: "Already generated audio clip. \(UUID().uuidString)",
            voiceName: PresetVoices.defaultVoice.name,
            voicePresetID: PresetVoices.defaultVoice.presetID)
        defer { appState.deleteClip(downloadedClip) }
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
        // Single-item estimator: 50 MB headroom + 12 KB/char.
        XCTAssertEqual(GenerationStorage.estimatedRequiredBytes(characterCount: 10_000), 170_000_000)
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

        await fulfillment(of: [bgStarted], timeout: 10.0)
        let fgResult = try await engine.withInferenceGate(isBackgroundJob: false) {
            return "foreground-ok"
        }
        XCTAssertEqual(fgResult, "foreground-ok")
        await fulfillment(of: [bgCancelled], timeout: 10.0)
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
        XCTAssertLessThanOrEqual(peak, 0.708 + 0.001)
        // Gain is capped at 4x (PR #94): a 0.02-peak quiet sample must not be
        // amplified to full scale, which also amplified room noise into garbled
        // clones. Expect ~0.08, not the old 12x-levelled >0.12.
        XCTAssertGreaterThan(peak, 0.06)
        XCTAssertLessThan(peak, 0.10)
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

    // MARK: - 17. Line-by-line audit (2026-12-30) regression tests

    private func makeMinimalPCM16WAV(sampleCount: Int, sampleRate: Int = 24_000, oddTrailingByte: Bool = false) -> Data {
        let dataBytes = UInt32(sampleCount * 2 + (oddTrailingByte ? 1 : 0))
        var wav = Data(capacity: 44 + Int(dataBytes))
        func u16(_ v: UInt16) {
            wav.append(UInt8(v & 0xFF))
            wav.append(UInt8((v >> 8) & 0xFF))
        }
        func u32(_ v: UInt32) {
            for shift in [0, 8, 16, 24] {
                wav.append(UInt8((v >> shift) & 0xFF))
            }
        }
        wav.append(Data("RIFF".utf8)); u32(36 + dataBytes)
        wav.append(Data("WAVEfmt ".utf8)); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2))
        u16(2); u16(16)
        wav.append(Data("data".utf8)); u32(dataBytes)
        wav.append(Data(repeating: 0, count: Int(dataBytes)))
        return wav
    }

    @MainActor
    func testContainedFileURLAndDeleteEmptyFilenameBookPreservesLibrary() async throws {
        let parent = try makeTempDir(prefix: "ContainmentParent")
        let libDir = parent.appendingPathComponent("Library", isDirectory: true)
        let outsideFile = parent.appendingPathComponent("outside.wav")
        try Data("keep-outside".utf8).write(to: outsideFile)

        // Strict filename containment checks.
        XCTAssertNil(LibraryStore.containedFileURL(filename: "", under: libDir))
        XCTAssertNil(LibraryStore.containedFileURL(filename: "   ", under: libDir))
        XCTAssertNil(LibraryStore.containedFileURL(filename: ".", under: libDir))
        XCTAssertNil(LibraryStore.containedFileURL(filename: "..", under: libDir))
        XCTAssertNil(LibraryStore.containedFileURL(filename: "../outside.wav", under: libDir))
        XCTAssertNil(LibraryStore.containedFileURL(filename: "sub/file.wav", under: libDir))
        XCTAssertNil(LibraryStore.containedFileURL(filename: "sub\\file.wav", under: libDir))
        XCTAssertNil(LibraryStore.containedFileURL(filename: "bad\0.wav", under: libDir))
        XCTAssertNotNil(LibraryStore.containedFileURL(filename: "valid.wav", under: libDir))

        let store = LibraryStore(libraryRoot: libDir)
        let sourceWAV = parent.appendingPathComponent("source.wav")
        try makeMinimalPCM16WAV(sampleCount: 2400).write(to: sourceWAV)

        let sibling = try store.add(
            wavFileURL: sourceWAV,
            text: "Sibling clip that must survive book deletion.",
            voiceName: "Alba",
            sourceTitle: "Survivor"
        )
        let siblingURL = libDir.appendingPathComponent(sibling.filename)
        XCTAssertTrue(FileManager.default.fileExists(atPath: siblingURL.path))

        let (book, _) = try await store.addBookAsync(
            title: "Multi-chapter Book",
            sourceKind: .epub,
            chapters: [ImportedChapter(title: "Ch 1", text: "Chapter one text.")],
            voice: PresetVoices.defaultVoice
        )
        // PR #98: async books store the canonical per-clip filename, never ""
        // (empty resolved to the library root and delete wiped the library).
        XCTAssertEqual(book.filename, "\(book.id.uuidString).wav")

        store.delete(book)
        XCTAssertTrue(FileManager.default.fileExists(atPath: libDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: libDir.appendingPathComponent("clips.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: siblingURL.path))
        XCTAssertNotNil(store.clip(withID: sibling.id))

        // Direct traversal removal and updateText/deleteDownload/restoreDownload never delete root or escape files.
        LibraryStore.removeContainedFile(filename: "../outside.wav", under: libDir)
        LibraryStore.removeContainedFile(filename: "", under: libDir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: libDir.path))

        let traversalClip = LibraryClip(
            id: UUID(),
            text: "Old text",
            voiceName: "Alba",
            filename: "../outside.wav",
            createdAt: Date(),
            isDownloaded: true
        )
        let emptyClip = LibraryClip(
            id: UUID(),
            text: "Old empty filename clip",
            voiceName: "Alba",
            filename: "",
            createdAt: Date(),
            isDownloaded: true
        )
        let edgeLibDir = parent.appendingPathComponent("EdgeLibrary", isDirectory: true)
        try FileManager.default.createDirectory(at: edgeLibDir, withIntermediateDirectories: true)
        let edgeSibling = edgeLibDir.appendingPathComponent("survivor.wav")
        try Data("survivor".utf8).write(to: edgeSibling)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let seededData = try encoder.encode([traversalClip, emptyClip])
        try seededData.write(to: edgeLibDir.appendingPathComponent("clips.json"), options: .atomic)
        let edgeStore = LibraryStore(libraryRoot: edgeLibDir)

        // Load-time sanitisation rewrites empty/traversing persisted
        // filenames to the canonical per-clip name, so no later delete,
        // update, attach or restore can resolve outside the library.
        XCTAssertEqual(edgeStore.clip(withID: traversalClip.id)?.filename, "\(traversalClip.id.uuidString).wav")
        XCTAssertEqual(edgeStore.clip(withID: emptyClip.id)?.filename, "\(emptyClip.id.uuidString).wav")

        edgeStore.deleteDownload(traversalClip)
        edgeStore.deleteDownload(emptyClip)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: edgeLibDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: edgeSibling.path))

        XCTAssertTrue(edgeStore.updateText(clipID: emptyClip.id, text: "Updated empty filename clip"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: edgeLibDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: edgeSibling.path))

        _ = try await edgeStore.attachAudioAsync(to: emptyClip.id, wavFileURL: sourceWAV, voice: PresetVoices.defaultVoice)
        XCTAssertTrue(FileManager.default.fileExists(atPath: edgeLibDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: edgeSibling.path))

        let restored = try edgeStore.restoreDownload(traversalClip, wavFileURL: sourceWAV)
        XCTAssertTrue(restored)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: edgeSibling.path))
    }

    func testCorruptZIP64AndLocalHeaderDoNotTrap() async throws {
        let dir = try makeTempDir(prefix: "ZIP64Overflow")
        func appendU16(_ data: inout Data, _ v: UInt16) {
            data.append(UInt8(v & 0xFF))
            data.append(UInt8((v >> 8) & 0xFF))
        }
        func appendU32(_ data: inout Data, _ v: UInt32) {
            for shift in [0, 8, 16, 24] { data.append(UInt8((v >> shift) & 0xFF)) }
        }
        func appendU64(_ data: inout Data, _ v: UInt64) {
            for shift in stride(from: 0, to: 64, by: 8) { data.append(UInt8((v >> shift) & 0xFF)) }
        }

        // Case 1: ZIP64 EOCD locator with zip64Offset = UInt64.max (must throw cleanly, not trap).
        var zip1 = Data()
        appendU32(&zip1, 0x0706_4B50) // ZIP64 EOCD locator signature
        appendU32(&zip1, 0)           // disk number
        appendU64(&zip1, UInt64.max)  // overflowing zip64 EOCD offset
        appendU32(&zip1, 1)           // total disks
        appendU32(&zip1, 0x0605_4B50) // classic EOCD signature
        appendU16(&zip1, 0); appendU16(&zip1, 0)
        appendU16(&zip1, 0xFFFF); appendU16(&zip1, 0xFFFF)
        appendU32(&zip1, 0xFFFF_FFFF)
        appendU32(&zip1, 0xFFFF_FFFF)
        appendU16(&zip1, 0)
        let url1 = dir.appendingPathComponent("overflow-z64.epub")
        try zip1.write(to: url1)
        do {
            _ = try await DocumentImporter.extractEPUBBook(from: url1)
            XCTFail("Expected unreadable error for overflowing ZIP64 EOCD offset")
        } catch is DocumentImporter.ImportError {
            // Expected
        }

        // Case 2: Central directory entry with ZIP64 localHeaderOffset = UInt64.max.
        var zip2 = Data()
        let entryName = Data("META-INF/container.xml".utf8)
        var extra = Data()
        appendU16(&extra, 0x0001)     // ZIP64 extra field tag
        appendU16(&extra, 8)          // only local header offset present
        appendU64(&extra, UInt64.max) // overflowing local header offset

        let cdStart = UInt32(zip2.count)
        appendU32(&zip2, 0x0201_4B50) // CD header signature
        appendU16(&zip2, 45); appendU16(&zip2, 45)
        appendU16(&zip2, 0); appendU16(&zip2, 0) // flags, method=stored
        appendU16(&zip2, 0); appendU16(&zip2, 0) // time, date
        appendU32(&zip2, 0)           // crc32
        appendU32(&zip2, 0); appendU32(&zip2, 0) // compressed, uncompressed
        appendU16(&zip2, UInt16(entryName.count))
        appendU16(&zip2, UInt16(extra.count))
        appendU16(&zip2, 0)           // comment len
        appendU16(&zip2, 0); appendU16(&zip2, 0) // disk start, internal attrs
        appendU32(&zip2, 0)           // external attrs
        appendU32(&zip2, 0xFFFF_FFFF) // sentinel -> read from ZIP64 extra
        zip2.append(entryName)
        zip2.append(extra)
        let cdSize = UInt32(zip2.count) - cdStart

        appendU32(&zip2, 0x0605_4B50)
        appendU16(&zip2, 0); appendU16(&zip2, 0)
        appendU16(&zip2, 1); appendU16(&zip2, 1)
        appendU32(&zip2, cdSize)
        appendU32(&zip2, cdStart)
        appendU16(&zip2, 0)

        let url2 = dir.appendingPathComponent("overflow-local.epub")
        try zip2.write(to: url2)
        do {
            _ = try await DocumentImporter.extractEPUBBook(from: url2)
            XCTFail("Expected unreadable error for overflowing ZIP local header offset")
        } catch is DocumentImporter.ImportError {
            // Expected
        }
    }

    func testDecodeBoundedImageForOCRAndSymlinkedEPUBBundle() async throws {
        XCTAssertEqual(OCRService.maxImagePixels, 40_000_000)
        XCTAssertThrowsError(try DocumentImporter.decodeBoundedImageForOCR(data: Data("not-an-image".utf8)))

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 32))
        let pngData = renderer.pngData { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 32))
        }
        let decoded = try DocumentImporter.decodeBoundedImageForOCR(data: pngData)
        XCTAssertNotNil(decoded.cgImage)

        // Symlinked file inside a directory-bundle EPUB must be ignored.
        let dir = try makeTempDir(prefix: "SymlinkEPUB")
        let secret = dir.appendingPathComponent("secret.xml")
        try Data("<container/>".utf8).write(to: secret)
        let bundle = dir.appendingPathComponent("book.epub", isDirectory: true)
        let metaDir = bundle.appendingPathComponent("META-INF", isDirectory: true)
        try FileManager.default.createDirectory(at: metaDir, withIntermediateDirectories: true)
        let linkURL = metaDir.appendingPathComponent("container.xml")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: secret)
        do {
            _ = try await DocumentImporter.extractEPUBBook(from: bundle)
            XCTFail("Expected symlinked container.xml to be ignored")
        } catch is DocumentImporter.ImportError {
            // Expected
        }
    }

    @MainActor
    func testCorruptCollectionsAndOfflineQueueArePreserved() throws {
        let dir = try makeTempDir(prefix: "PreserveCorrupt")
        let collectionsURL = dir.appendingPathComponent("collections.json")
        let corruptCollections = "{not valid collections json"
        try corruptCollections.write(to: collectionsURL, atomically: true, encoding: .utf8)

        let store = LibraryStore(libraryRoot: dir)
        _ = store.saveCollection(name: "New Folder", icon: "folder.fill", rawDomains: "example.com")
        XCTAssertEqual(try String(contentsOf: collectionsURL, encoding: .utf8), corruptCollections)

        let queueURL = dir.appendingPathComponent("generation-queue.json")
        let backupURL = URL(fileURLWithPath: queueURL.path + ".bak")
        let corruptQueue = "{not valid queue json"
        let corruptBak = "{not valid bak json"
        try corruptQueue.write(to: queueURL, atomically: true, encoding: .utf8)
        try corruptBak.write(to: backupURL, atomically: true, encoding: .utf8)

        let queue = OfflineGenerationQueue(queueURL: queueURL)
        _ = queue.enqueue(clipID: UUID(), chapterIndex: nil, title: "Should Not Overwrite", voice: PresetVoices.defaultVoice)
        XCTAssertEqual(try String(contentsOf: queueURL, encoding: .utf8), corruptQueue)
        XCTAssertEqual(try String(contentsOf: backupURL, encoding: .utf8), corruptBak)
    }

    func testCloneSafetyStreamingDisclosureAppendsValidLISTINFO() throws {
        let dir = try makeTempDir(prefix: "StreamingDisclosure")
        for isOdd in [false, true] {
            let wavURL = dir.appendingPathComponent(isOdd ? "odd.wav" : "even.wav")
            try makeMinimalPCM16WAV(sampleCount: 80, oddTrailingByte: isOdd).write(to: wavURL)

            CloneSafety.addingDisclosure(toFileAt: wavURL, voiceName: "Test Clone")
            let data = try Data(contentsOf: wavURL)
            XCTAssertGreaterThan(data.count, 60)

            let riffSize = UInt32(data[4])
                | (UInt32(data[5]) << 8)
                | (UInt32(data[6]) << 16)
                | (UInt32(data[7]) << 24)
            XCTAssertEqual(Int(riffSize), data.count - 8)

            let disclosedText = String(bytes: data, encoding: .isoLatin1) ?? ""
            XCTAssertTrue(disclosedText.contains("LIST"))
            XCTAssertTrue(disclosedText.contains("INFO"))
            XCTAssertTrue(disclosedText.contains("ICMT"))
            XCTAssertTrue(disclosedText.contains("Test Clone"))
            XCTAssertTrue(disclosedText.contains("ISFT"))
            XCTAssertTrue(disclosedText.contains("Pocket Reader"))
        }
    }

    func testExportM4AAndM4BRejectSourceEqualsDestinationAndPreserveExisting() async throws {
        let dir = try makeTempDir(prefix: "ExportSafety")
        let wavURL = dir.appendingPathComponent("input.wav")
        let original = makeMinimalPCM16WAV(sampleCount: 4800)
        try original.write(to: wavURL)

        do {
            try await AudioProcessing.exportM4A(from: wavURL, to: wavURL)
            XCTFail("exportM4A must reject source == destination")
        } catch {
            // Expected
        }
        XCTAssertEqual(try Data(contentsOf: wavURL), original)

        do {
            try await AudioProcessing.exportM4B(
                chapters: [.init(title: "Ch 1", url: wavURL)],
                title: "Same Path",
                to: wavURL
            )
            XCTFail("exportM4B must reject destination matching an input chapter")
        } catch {
            // Expected
        }
        XCTAssertEqual(try Data(contentsOf: wavURL), original)

        let existingDest = dir.appendingPathComponent("existing.m4b")
        let sentinel = Data("existing-audiobook".utf8)
        try sentinel.write(to: existingDest)
        let badChapter = dir.appendingPathComponent("missing.wav")
        do {
            try await AudioProcessing.exportM4B(
                chapters: [.init(title: "Missing", url: badChapter)],
                title: "Should Fail",
                to: existingDest
            )
            XCTFail("exportM4B must fail for missing chapter")
        } catch {
            // Expected
        }
        XCTAssertEqual(try Data(contentsOf: existingDest), sentinel)
    }

    func testClipboardShareRejectsNonFiniteOrNegativeExpires() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        for bad in ["inf", "-inf", "nan", "-10", "0", "1e30"] {
            let raw = "\(ClipboardSharePayload.marker)\nExpires: \(bad)\n---\nHello world"
            XCTAssertEqual(ClipboardSharePayload.parse(raw, now: now), .expired, "Expected .expired for Expires: \(bad)")
        }

        let validFuture = Int(now.addingTimeInterval(600).timeIntervalSince1970)
        let validRaw = "\(ClipboardSharePayload.marker)\nTitle: Good\nExpires: \(validFuture)\n---\nHello world"
        guard case .valid(let payload) = ClipboardSharePayload.parse(validRaw, now: now) else {
            return XCTFail("Expected valid clipboard share payload")
        }
        XCTAssertEqual(payload.title, "Good")
        XCTAssertEqual(payload.body, "Hello world")
    }

    @MainActor
    func testLibraryStoreRejectsNonFiniteAndNegativeNumericMutations() throws {
        let dir = try makeTempDir(prefix: "NumericGuards")
        let store = LibraryStore(libraryRoot: dir)
        let clip = try XCTUnwrap(store.addOrFindText(text: "Guard test body.", voice: PresetVoices.defaultVoice)?.clip)

        store.setPreferredRate(clipID: clip.id, rate: 1.25)
        store.setDuration(clip, seconds: 120)
        store.updatePosition(clipID: clip.id, position: 30)
        store.addBookmark(clip, position: 15, label: "Valid")

        for badFloat in [Float.nan, .infinity, -.infinity, 0, -1.0] {
            store.setPreferredRate(clipID: clip.id, rate: badFloat)
        }
        for badDouble in [Double.nan, .infinity, -.infinity, -5.0] {
            store.setDuration(clip, seconds: badDouble)
            store.updatePosition(clipID: clip.id, position: badDouble)
            store.addBookmark(clip, position: badDouble, label: "Invalid")
        }

        let updated = try XCTUnwrap(store.clip(withID: clip.id))
        XCTAssertEqual(updated.preferredRate, 1.25)
        XCTAssertEqual(updated.durationSeconds, 120)
        XCTAssertEqual(updated.lastPosition, 30)
        XCTAssertEqual(updated.bookmarks.count, 1)
        XCTAssertEqual(updated.bookmarks.first?.label, "Valid")
    }

    // MARK: - 18. Wave 2 Storage & State P1 regression tests

    func testCheckpointSanitizedIdentityAndDuplicateIndexDoNotCrash() {
        XCTAssertEqual(GenerationStorage.sanitizedIdentity(""), "anonymous")
        XCTAssertEqual(GenerationStorage.sanitizedIdentity("."), "anonymous")
        XCTAssertEqual(GenerationStorage.sanitizedIdentity(".."), "anonymous")
        XCTAssertEqual(GenerationStorage.sanitizedIdentity("..."), "anonymous")
        XCTAssertFalse(GenerationStorage.sanitizedIdentity(".hidden").hasPrefix("."))

        let prefix = String(repeating: "a", count: 130)
        let idA = GenerationStorage.sanitizedIdentity(prefix + "-one")
        let idB = GenerationStorage.sanitizedIdentity(prefix + "-two")
        XCTAssertLessThanOrEqual(idA.count, 120)
        XCTAssertLessThanOrEqual(idB.count, 120)
        XCTAssertNotEqual(idA, idB)

        let manifest = GenerationCheckpointManifest(
            identity: "dup",
            textHash: "h",
            chunkTotal: 2,
            chunks: [
                GenerationChunkRecord(index: 0, sampleCount: 10, peak: 0.2, voiceKey: "v", filename: "0000.f32"),
                GenerationChunkRecord(index: 0, sampleCount: 10, peak: 0.3, voiceKey: "v", filename: "0000.f32"),
                GenerationChunkRecord(index: 1, sampleCount: 10, peak: 0.2, voiceKey: "v", filename: "0001.f32"),
            ]
        )
        XCTAssertEqual(manifest.completedPrefixCount, 2)
    }

    func testCheckpointSaveChunkValidationAndContainment() throws {
        let dir = try makeTempDir(prefix: "CheckpointValidation")
        let store = GenerationCheckpointStore(root: dir)
        let identity = "clip-validation"
        let samples = [Float](repeating: 0.1, count: 64)

        XCTAssertThrowsError(try store.saveChunk(
            identity: identity,
            index: -1,
            samples: samples,
            peak: 0.1,
            voiceKey: "alba",
            textHash: "hash-a",
            chunkTotal: 2
        ))

        try store.prepare(identity: identity, textHash: "hash-a", chunkTotal: 2)
        _ = try store.saveChunk(
            identity: identity,
            index: 0,
            samples: samples,
            peak: 0.1,
            voiceKey: "alba",
            textHash: "hash-a",
            chunkTotal: 2
        )

        // Mismatched textHash and chunkTotal must fail without corrupting existing manifest.
        XCTAssertThrowsError(try store.saveChunk(
            identity: identity,
            index: 1,
            samples: samples,
            peak: 0.1,
            voiceKey: "alba",
            textHash: "hash-b",
            chunkTotal: 2
        ))
        XCTAssertThrowsError(try store.saveChunk(
            identity: identity,
            index: 1,
            samples: samples,
            peak: 0.1,
            voiceKey: "alba",
            textHash: "hash-a",
            chunkTotal: 5
        ))

        let valid = try XCTUnwrap(store.loadValidManifest(identity: identity, textHash: "hash-a", chunkTotal: 2))
        XCTAssertEqual(valid.chunks.count, 1)
        XCTAssertEqual(valid.chunks.first?.index, 0)

        // Path-traversal filename in tampered manifest must be dropped on load.
        let tampered = GenerationCheckpointManifest(
            identity: identity,
            textHash: "hash-a",
            chunkTotal: 2,
            chunks: [
                GenerationChunkRecord(index: 0, sampleCount: 64, peak: 0.1, voiceKey: "alba", filename: "0000.f32"),
                GenerationChunkRecord(index: 1, sampleCount: 64, peak: 0.1, voiceKey: "alba", filename: "../secret.f32"),
            ]
        )
        let data = try JSONEncoder().encode(tampered)
        try data.write(to: store.manifestURL(for: identity), options: .atomic)
        let filtered = try XCTUnwrap(store.loadValidManifest(identity: identity, textHash: "hash-a", chunkTotal: 2))
        XCTAssertEqual(filtered.chunks.map(\.index), [0])
        XCTAssertNil(store.loadChunkSamples(identity: identity, record: tampered.chunks[1]))
    }

    func testCheckpointConcurrentSaveChunkPreservesAllRecords() async throws {
        let dir = try makeTempDir(prefix: "CheckpointConcurrent")
        let store = GenerationCheckpointStore(root: dir)
        let identity = "clip-concurrent"
        let total = 8
        try store.prepare(identity: identity, textHash: "concurrent-hash", chunkTotal: total)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<total {
                group.addTask {
                    let workerStore = GenerationCheckpointStore(root: dir)
                    let samples = [Float](repeating: Float(idx + 1) * 0.05, count: 32)
                    _ = try workerStore.saveChunk(
                        identity: identity,
                        index: idx,
                        samples: samples,
                        peak: 0.5,
                        voiceKey: "alba",
                        textHash: "concurrent-hash",
                        chunkTotal: total
                    )
                }
            }
            try await group.waitForAll()
        }

        let loaded = try XCTUnwrap(store.loadValidManifest(identity: identity, textHash: "concurrent-hash", chunkTotal: total))
        XCTAssertEqual(loaded.chunks.count, total)
        XCTAssertEqual(loaded.completedPrefixCount, total)
    }

    @MainActor
    func testBookDedupeDoesNotCollideOnSameTitleKindAndCounts() async throws {
        let dir = try makeTempDir(prefix: "BookDedupe")
        let store = LibraryStore(libraryRoot: dir)
        let chaptersA = [
            ImportedChapter(title: "Ch 1", text: "AAAA"),
            ImportedChapter(title: "Ch 2", text: "BBBB"),
        ]
        let chaptersB = [
            ImportedChapter(title: "Part 1", text: "AA"),
            ImportedChapter(title: "Part 2", text: "BBBBBB"),
        ]

        let first = try store.addBook(
            title: "Digest",
            sourceURL: "https://example.com/1",
            sourceKind: .epub,
            chapters: chaptersA,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertTrue(first.isNew)

        let sameSourceAndChapters = try store.addBook(
            title: "Digest",
            sourceURL: "https://example.com/1",
            sourceKind: .epub,
            chapters: chaptersA,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertFalse(sameSourceAndChapters.isNew)
        XCTAssertEqual(sameSourceAndChapters.clip.id, first.clip.id)

        let differentSource = try store.addBook(
            title: "Digest",
            sourceURL: "https://example.com/2",
            sourceKind: .epub,
            chapters: chaptersA,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertTrue(differentSource.isNew)

        let differentChapters = try await store.addBookAsync(
            title: "Digest",
            sourceURL: "https://example.com/1",
            sourceKind: .epub,
            chapters: chaptersB,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertTrue(differentChapters.isNew)
        XCTAssertEqual(store.clips.count, 3)
    }

    @MainActor
    func testFlushPendingSaveAndQueueSaveErrorReporting() throws {
        let dir = try makeTempDir(prefix: "FlushAndQueueErr")
        let store = LibraryStore(libraryRoot: dir)
        let clip = try XCTUnwrap(store.addOrFindText(text: "Flush me safely.", voice: PresetVoices.defaultVoice)?.clip)
        store.updatePosition(clipID: clip.id, position: 77.25)
        store.flushPendingSave()
        // Calling flushPendingSave again drains any in-flight saveQueue work cleanly.
        store.flushPendingSave()

        let reloaded = LibraryStore(libraryRoot: dir)
        XCTAssertEqual(reloaded.clip(withID: clip.id)?.lastPosition ?? 0, 77.25, accuracy: 0.01)

        // Point queueURL beneath a regular file so load() sees missing, then save() fails loudly.
        let blockerFile = dir.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: blockerFile)
        let badQueueURL = blockerFile.appendingPathComponent("generation-queue.json")
        let queue = OfflineGenerationQueue(queueURL: badQueueURL)
        XCTAssertNil(queue.lastRecoveryNotice)
        _ = queue.enqueue(clipID: UUID(), chapterIndex: nil, title: "Fail Write", voice: PresetVoices.defaultVoice)
        XCTAssertTrue(queue.lastRecoveryNotice?.contains("Could not save offline queue") == true)
    }

    // MARK: - 19. UI/UX polish invariants

    @MainActor
    func testLastDocumentClipResolvesByUUIDAfterRename() throws {
        let appState = AppState()
        let prevID = UserDefaults.standard.object(forKey: AppState.lastDocClipIDKey)
        let prevTitle = UserDefaults.standard.object(forKey: AppState.lastDocTitleKey)
        let clip = try XCTUnwrap(
            appState.libraryStore.addOrFindText(
                text: "Testing UUID-based resolution for the Continue hero card.",
                voice: PresetVoices.defaultVoice,
                sourceTitle: "Original Title"
            )?.clip
        )
        defer {
            appState.deleteClip(clip)
            if let prevID {
                UserDefaults.standard.set(prevID, forKey: AppState.lastDocClipIDKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AppState.lastDocClipIDKey)
            }
            if let prevTitle {
                UserDefaults.standard.set(prevTitle, forKey: AppState.lastDocTitleKey)
            } else {
                UserDefaults.standard.removeObject(forKey: AppState.lastDocTitleKey)
            }
        }

        UserDefaults.standard.set(clip.id.uuidString, forKey: AppState.lastDocClipIDKey)
        UserDefaults.standard.set("Original Title", forKey: AppState.lastDocTitleKey)
        XCTAssertEqual(appState.lastDocumentClip?.id, clip.id)

        // Rename the clip; lookup must still resolve by UUID and reflect the updated title.
        appState.libraryStore.rename(clip, to: "Renamed Essay")
        XCTAssertEqual(appState.lastDocumentClip?.id, clip.id)
        XCTAssertEqual(appState.lastDocumentClip?.displayTitle, "Renamed Essay")

        // After deletion, lookup must cleanly return nil instead of dangling.
        appState.deleteClip(clip)
        XCTAssertNil(appState.lastDocumentClip)
    }

    @MainActor
    func testBundledVoicePreviewsResolveAndSkipActivePlaybackSafeWhenIdle() {
        let appState = AppState()
        // 30 permanent presets: 22 upstream (19 original +
        // estelle/giovanni/lola) + 8 designed voices bundled like
        // default voices, no generate/save step.
        XCTAssertEqual(PresetVoices.all.count, 30)
        XCTAssertEqual(PresetVoices.upstream.count, 22)
        let ids = Set(PresetVoices.all.compactMap(\.presetID))
        XCTAssertEqual(ids.count, 30, "Preset IDs must be unique")
        XCTAssertTrue(ids.isDisjoint(with: PresetVoices.excludedIDs),
                      "Non-commercial / unstated-licence voices must never ship")
        for id in ids {
            let licence = PresetVoices.licences[id]
            XCTAssertTrue(licence == "CC0" || licence == "CC BY 4.0",
                          "Preset \(id) has no clear commercial licence: \(licence ?? "missing")")
        }
        XCTAssertTrue(PresetVoices.bundledPreviewIDs.isSubset(of: ids))
        // Every preset has a bundled preview (estelle/giovanni/lola
        // embedded like the designed voices): a new preset without
        // one fails here instead of synthesising on first tap.
        XCTAssertEqual(ids.subtracting(PresetVoices.bundledPreviewIDs), [],
                       "Preset without a bundled preview: render and bundle it")
        for voice in PresetVoices.all where PresetVoices.bundledPreviewIDs.contains(voice.presetID ?? "") {
            let url = PresetVoices.bundledPreviewURL(for: voice)
            XCTAssertNotNil(url, "Missing bundled preview for preset voice \(voice.name)")
            if let url {
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: url.path),
                    "Bundled preview file missing on disk for \(voice.name): \(url.path)"
                )
            }
        }

        let clone = VoiceProfile(
            id: UUID(),
            name: "Clone Sample",
            kind: .cloned,
            presetID: nil,
            referenceFilename: "ref.wav",
            voiceDataFilename: "voice.bin",
            createdAt: Date()
        )
        XCTAssertNil(PresetVoices.bundledPreviewURL(for: clone))

        // Idle skip must be a safe no-op without throwing or mutating playingKey.
        appState.player.stop(persistPosition: false)
        appState.skipActivePlayback(by: -15)
        appState.skipActivePlayback(by: 15)
        XCTAssertNil(appState.player.playingKey)
        XCTAssertFalse(appState.player.isPlaying)
    }

    @MainActor
    func testQueueLibraryClipStartsWhenIdleAndSkipsActiveOrBusy() throws {
        let appState = AppState()
        let clipA = try XCTUnwrap(
            appState.libraryStore.addOrFindText(
                text: "First clip body for queue regression test.",
                voice: PresetVoices.defaultVoice,
                sourceTitle: "Queue A"
            )?.clip
        )
        let clipB = try XCTUnwrap(
            appState.libraryStore.addOrFindText(
                text: "Second clip body for queue regression test.",
                voice: PresetVoices.defaultVoice,
                sourceTitle: "Queue B"
            )?.clip
        )
        let settings = LiveReaderSettings(
            voice: PresetVoices.defaultVoice,
            secondVoice: PresetVoices.all[1],
            controls: VoiceControls(),
            expressiveness: .natural,
            dialogue: false
        )
        defer {
            appState.liveReader.stop()
            appState.player.stop(persistPosition: false)
            appState.readerQueue = []
            appState.libraryStore.endDownload(clipID: clipA.id)
            appState.deleteClip(clipA)
            appState.deleteClip(clipB)
        }

        // Idle Play-next starts immediately instead of dead-ending in readerQueue.
        appState.liveReader.stop()
        appState.player.stop(persistPosition: false)
        appState.readerQueue = []
        let idleOutcome = appState.queueLibraryClip(clipA, placement: .next)
        XCTAssertEqual(idleOutcome, .started)
        XCTAssertEqual(appState.liveReaderClipID, clipA.id)
        XCTAssertFalse(appState.readerQueue.contains(clipA.id))

        // While clipA is active in LiveReader, queuing clipA must not re-queue it.
        appState.liveReader.configureOfflineSessionForTesting(text: clipA.text, settings: settings)
        XCTAssertEqual(appState.queueLibraryClip(clipA, placement: .next), .alreadyPlaying)
        XCTAssertEqual(appState.queueLibraryClip(clipA, placement: .end), .alreadyPlaying)

        // While clipA is active, clipB queues cleanly at front/end without duplicate.
        XCTAssertEqual(appState.queueLibraryClip(clipB, placement: .end), .addedToEnd)
        XCTAssertEqual(appState.queueLibraryClip(clipB, placement: .end), .alreadyQueued)
        XCTAssertEqual(appState.queueLibraryClip(clipB, placement: .next), .queuedNext)
        XCTAssertEqual(appState.readerQueue, [clipB.id])

        // playLibraryQueue must skip a clip that is currently downloading.
        appState.readerQueue = []
        appState.libraryStore.beginDownload(clipID: clipA.id, isResuming: false)
        appState.playLibraryQueue([clipA, clipB])
        XCTAssertEqual(appState.liveReaderClipID, clipB.id)
        XCTAssertFalse(appState.readerQueue.contains(clipA.id))
    }

    // MARK: - Section 20: Audit Waves 3–6 Regression Tests

    @MainActor
    func testAudioOwnershipMutualExclusionAndInterruptionToken() {
        let ownership = AudioOwnership.shared
        let prevClear = ownership.clearNowPlayingHandler
        let prevDeactivate = ownership.deactivateSessionHandler
        var clears = 0
        var deactivates = 0
        ownership.resetForTesting()
        ownership.clearNowPlayingHandler = { clears += 1 }
        ownership.deactivateSessionHandler = { deactivates += 1 }
        defer {
            ownership.resetForTesting()
            ownership.clearNowPlayingHandler = prevClear
            ownership.deactivateSessionHandler = prevDeactivate
        }

        ownership.claim(.audioPlayer)
        XCTAssertFalse(ownership.clearNowPlayingIfOwner(.liveReader))
        XCTAssertFalse(ownership.deactivateSessionIfOwner(.liveStream))
        XCTAssertFalse(ownership.release(.liveReader))
        XCTAssertEqual(clears, 0)
        XCTAssertEqual(deactivates, 0)

        ownership.beginInterruption(for: .liveReader, wasPlaying: true)
        XCTAssertFalse(ownership.consumeResumePermission(for: .liveReader, shouldResume: true))

        ownership.beginInterruption(for: .audioPlayer, wasPlaying: true)
        XCTAssertTrue(ownership.consumeResumePermission(for: .audioPlayer, shouldResume: true))
        XCTAssertFalse(ownership.consumeResumePermission(for: .audioPlayer, shouldResume: true))

        ownership.beginInterruption(for: .audioPlayer, wasPlaying: true)
        ownership.claim(.liveReader)
        XCTAssertFalse(ownership.consumeResumePermission(for: .audioPlayer, shouldResume: true))

        XCTAssertTrue(ownership.release(.liveReader))
        XCTAssertEqual(clears, 1)
        XCTAssertEqual(deactivates, 1)
    }

    @MainActor
    func testLiveStreamPlayerBoundedBufferDropsWhenPausedOrFull() {
        let stream = LiveStreamPlayer()
        stream.configureBufferStateForTesting(isActive: true, isPaused: true, inFlightBuffers: 0, bufferedSamples: 0)
        stream.enqueue(samples: [0.1, 0.2, 0.3])
        XCTAssertEqual(stream.droppedFrames, 1)

        stream.configureBufferStateForTesting(
            isActive: true,
            isPaused: false,
            inFlightBuffers: 0,
            bufferedSamples: 24_000 * 120
        )
        XCTAssertFalse(stream.canAcceptFrame(sampleCount: 1920))
        stream.enqueue(samples: [0.1, 0.2])
        XCTAssertEqual(stream.droppedFrames, 1)
    }

    func testSpeechTextNormalizerSplitsOversizedParagraph() {
        let sentence = "This is a deliberately long sentence meant to push a single paragraph past the synthesis chunk limit."
        let giant = Array(repeating: sentence, count: 24).joined(separator: " ")
        XCTAssertGreaterThan(giant.count, SpeechTextNormalizer.maxParagraphCharacters)

        let parts = SpeechTextNormalizer.paragraphs(from: giant)
        XCTAssertGreaterThan(parts.count, 1)
        for part in parts {
            XCTAssertFalse(part.isEmpty)
            XCTAssertLessThanOrEqual(part.count, SpeechTextNormalizer.maxParagraphCharacters)
        }
    }

    @MainActor
    func testTTSEngineValidatesCachedWAVHeaderAndPersistsPrecision() throws {
        let dir = try makeTempDir(prefix: "WAVCache")
        let validURL = dir.appendingPathComponent("valid.wav")
        var wav = Data()
        wav.append(contentsOf: Array("RIFF".utf8))
        let payloadLen: UInt32 = 100
        var riffLen = UInt32(36 + payloadLen).littleEndian
        wav.append(Data(bytes: &riffLen, count: 4))
        wav.append(contentsOf: Array("WAVEfmt ".utf8))
        var fmtLen = UInt32(16).littleEndian
        wav.append(Data(bytes: &fmtLen, count: 4))
        var audioFmt = UInt16(1).littleEndian
        var channels = UInt16(1).littleEndian
        var sampleRate = UInt32(24_000).littleEndian
        var byteRate = UInt32(48_000).littleEndian
        var blockAlign = UInt16(2).littleEndian
        var bits = UInt16(16).littleEndian
        wav.append(Data(bytes: &audioFmt, count: 2))
        wav.append(Data(bytes: &channels, count: 2))
        wav.append(Data(bytes: &sampleRate, count: 4))
        wav.append(Data(bytes: &byteRate, count: 4))
        wav.append(Data(bytes: &blockAlign, count: 2))
        wav.append(Data(bytes: &bits, count: 2))
        wav.append(contentsOf: Array("data".utf8))
        var dataLen = payloadLen.littleEndian
        wav.append(Data(bytes: &dataLen, count: 4))
        wav.append(Data(repeating: 0, count: Int(payloadLen)))
        try wav.write(to: validURL)
        XCTAssertTrue(TTSEngine.isValidCachedWAV(at: validURL))

        let truncatedURL = dir.appendingPathComponent("truncated.wav")
        try wav.prefix(wav.count - 10).write(to: truncatedURL)
        XCTAssertFalse(TTSEngine.isValidCachedWAV(at: truncatedURL))

        let bogusURL = dir.appendingPathComponent("bogus.wav")
        try Data(repeating: 0x41, count: 128).write(to: bogusURL)
        XCTAssertFalse(TTSEngine.isValidCachedWAV(at: bogusURL))

        let defaults = UserDefaults.standard
        let key = "modelPrecision"
        let previous = defaults.object(forKey: key)
        defer {
            if let previous { defaults.set(previous, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        defaults.set(TTSEngine.ModelPrecision.compact.rawValue, forKey: key)
        let engine = TTSEngine()
        XCTAssertEqual(engine.precision, .compact)
    }

    func testNetworkSecurityBlocksNonCanonicalIPsAndStripsCredentials() {
        XCTAssertTrue(NetworkSecurity.isBlockedHost("0x7f000001"))
        XCTAssertTrue(NetworkSecurity.isBlockedHost("2130706433"))
        XCTAssertTrue(NetworkSecurity.isBlockedHost("100.64.0.1"))
        XCTAssertTrue(NetworkSecurity.isBlockedHost("::ffff:127.0.0.1"))
        XCTAssertTrue(NetworkSecurity.isBlockedHost("localhost."))
        XCTAssertFalse(NetworkSecurity.isBlockedHost("example.com"))

        let credURL = URL(string: "https://user:secret@example.com/feed.xml?a=1")!
        XCTAssertEqual(NetworkSecurity.strippingCredentials(from: credURL).absoluteString, "https://example.com/feed.xml?a=1")
        XCTAssertEqual(ClipboardSharePayload.strippingCredentials(from: credURL).absoluteString, "https://example.com/feed.xml?a=1")

        let encoded = ClipboardSharePayload(
            title: "T",
            sourceURL: "https://alice:pw@example.com/post",
            body: "Hello world",
            expiresAt: Date().addingTimeInterval(600)
        ).encodedString()
        if case .valid(let parsed) = ClipboardSharePayload.parse(encoded) {
            XCTAssertEqual(parsed.sourceURL, "https://example.com/post")
        } else {
            XCTFail("Expected valid ClipboardSharePayload")
        }
    }

    @MainActor
    func testReaderAppearanceBookmarksAndMarkdownExportResilience() throws {
        let raw = Data(#"{"fontSize":22,"theme":"future-theme","sideMargin":14,"highlightMode":"unknown"}"#.utf8)
        let decoded = try JSONDecoder().decode(ReaderAppearance.self, from: raw)
        XCTAssertEqual(decoded.fontSize, 22)
        XCTAssertEqual(decoded.sideMargin, 14)
        XCTAssertEqual(decoded.theme, .system)
        XCTAssertEqual(decoded.highlightMode, .word)

        let dir = try makeTempDir(prefix: "ReaderBookmarks")
        let store = ReaderBookmarkStore(fileURL: dir.appendingPathComponent("bookmarks.json"))
        store.toggle(documentID: "book", sentenceIndex: 9, snippet: "Ch 0 later", chapterIndex: 0)
        store.toggle(documentID: "book", sentenceIndex: 2, snippet: "Ch 1 early", chapterIndex: 1)
        store.toggle(documentID: "book", sentenceIndex: 3, snippet: "Ch 0 early", chapterIndex: 0)
        let sorted = store.bookmarks(for: "book")
        XCTAssertEqual(sorted.map(\.sentenceIndex), [3, 9, 2])

        let dupChapters = [
            BookChapter(index: 0, title: "Intro *Raw*", characterCount: 10),
            BookChapter(index: 0, title: "Duplicate", characterCount: 10),
        ]
        let md = ReaderMarkdownExporter.export(
            title: "Test Book",
            chapters: dupChapters,
            bookmarks: [ReaderBookmark(sentenceIndex: 0, snippet: "Check #1 [link]", chapterIndex: 0, note: "_note_")],
            highlights: []
        )
        XCTAssertTrue(md.contains("## Intro \\*Raw\\*"))
        XCTAssertTrue(md.contains("> Check \\#1 \\[link\\]"))
        XCTAssertTrue(md.contains("_Note:_ \\_note\\_"))
    }

    @MainActor
    func testWave6SanitizationResilientDecodeQueuePauseAndPhraseSafety() throws {
        let cleaned = PronunciationStore.sanitized([
            PronunciationEntry(word: "   ", spoken: "blank"),
            PronunciationEntry(word: "AI", spoken: "  "),
            PronunciationEntry(word: "  API ", spoken: " A P I "),
            PronunciationEntry(word: "api", spoken: "duplicate"),
        ])
        XCTAssertEqual(cleaned.count, 1)
        XCTAssertEqual(cleaned.first?.word, "API")
        XCTAssertEqual(cleaned.first?.spoken, "A P I")

        XCTAssertEqual(try JSONDecoder().decode(BookSourceKind.self, from: Data(#""alien""#.utf8)), .document)
        XCTAssertEqual(try JSONDecoder().decode(VoiceProfile.Kind.self, from: Data(#""alien""#.utf8)), .preset)
        XCTAssertEqual(try JSONDecoder().decode(SpeechLanguage.self, from: Data(#""xx""#.utf8)), .english)

        let dir = try makeTempDir(prefix: "Wave6")
        let queueURL = dir.appendingPathComponent("queue.json")
        let q1 = OfflineGenerationQueue(queueURL: queueURL)
        q1.pauseAll(reason: "Battery low")
        XCTAssertTrue(q1.isPaused)
        let q2 = OfflineGenerationQueue(queueURL: queueURL)
        XCTAssertTrue(q2.isPaused)
        q2.resumeAll()
        let q3 = OfflineGenerationQueue(queueURL: queueURL)
        XCTAssertFalse(q3.isPaused)

        let suiteName = "PhraseSafety-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let corrupt = Data("{not-json".utf8)
        defaults.set(corrupt, forKey: "savedPhrases")
        let phraseStore = PhraseStore(defaults: defaults, key: "savedPhrases")
        XCTAssertTrue(phraseStore.loadFailed)
        XCTAssertNotNil(phraseStore.errorMessage)
        phraseStore.add(text: "Should not overwrite", category: "Test")
        XCTAssertEqual(defaults.data(forKey: "savedPhrases"), corrupt)

        XCTAssertNil(LibraryStore.containedFileURL(filename: "", under: dir))
        XCTAssertNil(LibraryStore.containedFileURL(filename: "../escape.wav", under: dir))
        XCTAssertNotNil(LibraryStore.containedFileURL(filename: "clip.wav", under: dir))
    }

    func testCheckpointAndManifestHardeningAndListInfoWAV() throws {
        // Distinct raw identities that sanitize alike must not collide.
        XCTAssertNotEqual(
            GenerationStorage.sanitizedIdentity("a/b"),
            GenerationStorage.sanitizedIdentity("a-b")
        )
        // Integer overflow guard on sampleCount.
        let dir = try makeTempDir(prefix: "Hardening")
        let dummyFile = dir.appendingPathComponent("0000.f32")
        try Data(count: 16).write(to: dummyFile)
        XCTAssertNil(GenerationAudioIO.readFloats(from: dummyFile, sampleCount: Int.max))

        // Non-finite peak rejected on saveChunk.
        let cpStore = GenerationCheckpointStore(root: dir)
        XCTAssertThrowsError(try cpStore.saveChunk(
            identity: "nan-peak", index: 0, samples: [0.1],
            peak: .nan, voiceKey: "alba", textHash: "h", chunkTotal: 1
        ))

        // LiveReaderManifest settingsFingerprint gate & truncated WAV rejection.
        let readerStore = LiveReaderDiskStore(root: dir.appendingPathComponent("reader", isDirectory: true))
        _ = try readerStore.prepare(
            identity: "fp", textHash: "hash", sentenceCount: 2,
            settingsFingerprint: "voice-a"
        )
        let wav = VoiceAudioProcessor.encodeWAV(
            samples: [Float](repeating: 0.05, count: 240), sampleRate: 24_000
        )
        _ = try readerStore.saveSentence(
            identity: "fp", index: 0, wavData: wav,
            sampleCount: 240, duration: 0.01, voiceKey: "alba"
        )
        XCTAssertNotNil(readerStore.loadValidManifest(
            identity: "fp", textHash: "hash", sentenceCount: 2,
            settingsFingerprint: "voice-a"
        ))
        XCTAssertNil(readerStore.loadValidManifest(
            identity: "fp", textHash: "hash", sentenceCount: 2,
            settingsFingerprint: "voice-b"
        ))
        XCTAssertThrowsError(try readerStore.saveSentence(
            identity: "fp", index: 1, wavData: Data(count: 60),
            sampleCount: 240, duration: 0.01, voiceKey: "alba"
        ))

        // Chunk-walking isValidCachedWAV accepts disclosed WAVs containing LIST/INFO chunks.
        let disclosed = CloneSafety.addingDisclosure(to: wav, voiceName: "Alba")
        let disclosedURL = dir.appendingPathComponent("disclosed.wav")
        try disclosed.write(to: disclosedURL)
        XCTAssertTrue(TTSEngine.isValidCachedWAV(at: disclosedURL))
    }

    // MARK: - Area 4 (Library/Voices/Settings/Home) contracts

    func testLibraryMetadataSearchDoesNotScanBodyText() {
        let clip = LibraryClip(
            id: UUID(),
            text: "The body mentions zebrafish repeatedly.",
            voiceName: "Alba",
            filename: "clip.wav",
            createdAt: Date(),
            title: "Morning Notes",
            author: "A. Writer"
        )
        XCTAssertTrue(LibraryView.matchesMetadataSearch(clip, query: "morning"))
        XCTAssertTrue(LibraryView.matchesMetadataSearch(clip, query: "writer"))
        XCTAssertTrue(LibraryView.matchesMetadataSearch(clip, query: "alba"))
        // Body-only terms are explicit article/chapter search, never
        // the per-render metadata filter.
        XCTAssertFalse(LibraryView.matchesMetadataSearch(clip, query: "zebrafish"))
    }

    func testVoicePickerArmedFreshnessWindow() {
        let now = Date()
        XCTAssertTrue(VoicePickerGrid.isArmedFresh(armedAt: now, now: now))
        XCTAssertTrue(VoicePickerGrid.isArmedFresh(
            armedAt: now.addingTimeInterval(-9), now: now))
        XCTAssertFalse(VoicePickerGrid.isArmedFresh(
            armedAt: now.addingTimeInterval(-10), now: now))
        XCTAssertFalse(VoicePickerGrid.isArmedFresh(armedAt: nil, now: now))
        // Clock moved backwards: a future arm must not stay fresh.
        XCTAssertFalse(VoicePickerGrid.isArmedFresh(
            armedAt: now.addingTimeInterval(60), now: now))
    }

    func testPreviewTuningFingerprintIsDeterministicAndAudible() {
        let base = VoiceStudioTuning()
        XCTAssertEqual(
            VoicePickerGrid.tuningFingerprint(base),
            VoicePickerGrid.tuningFingerprint(VoiceStudioTuning())
        )
        var faster = VoiceStudioTuning()
        faster.pace = 1.2
        XCTAssertNotEqual(
            VoicePickerGrid.tuningFingerprint(base),
            VoicePickerGrid.tuningFingerprint(faster)
        )
        XCTAssertNotEqual(
            VoicePickerGrid.tuningFingerprint(base, extra: "recipe-a"),
            VoicePickerGrid.tuningFingerprint(base, extra: "recipe-b")
        )
    }

    @MainActor
    func testPhraseStoreCorruptRecoveryKeepsBackupAndSaves() throws {
        let suiteName = "PhraseRecovery-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let corrupt = Data("{not-json".utf8)
        defaults.set(corrupt, forKey: "savedPhrases")
        let store = PhraseStore(defaults: defaults, key: "savedPhrases")
        XCTAssertTrue(store.loadFailed)
        XCTAssertEqual(store.corruptBackupText, "{not-json")

        store.recoverFromCorruptData()
        XCTAssertFalse(store.loadFailed)
        XCTAssertNil(store.errorMessage)
        // Backup of the corrupt payload is preserved…
        XCTAssertEqual(defaults.data(forKey: "savedPhrases.corruptBackup"), corrupt)
        // …and saving works again.
        store.add(text: "Recovered phrase", category: "Test")
        let reloaded = PhraseStore(defaults: defaults, key: "savedPhrases")
        XCTAssertFalse(reloaded.loadFailed)
        XCTAssertTrue(reloaded.phrases.contains { $0.text == "Recovered phrase" })
    }

    // MARK: - Matrix verify: UI/library/voices/settings (2026-12-31)

    func testLibraryActionVerificationDetectsSilentRollback() {
        let id = UUID()
        let collectionID = UUID()
        var clip = LibraryClip(
            id: id, text: "Body", voiceName: "Alba",
            filename: "clip.wav", createdAt: Date(), title: "Old")
        XCTAssertFalse(LibraryView.renameVerified(clips: [clip], id: id, title: "New"))
        clip.title = "New"
        XCTAssertTrue(LibraryView.renameVerified(clips: [clip], id: id, title: "New"))
        XCTAssertFalse(LibraryView.deletionVerified(clips: [clip], id: id))
        XCTAssertTrue(LibraryView.deletionVerified(clips: [], id: id))
        XCTAssertFalse(LibraryView.collectionMoveVerified(
            clips: [clip], id: id, collectionID: collectionID))
        clip.collectionID = collectionID
        XCTAssertTrue(LibraryView.collectionMoveVerified(
            clips: [clip], id: id, collectionID: collectionID))
        XCTAssertFalse(LibraryView.collectionMoveVerified(
            clips: [], id: id, collectionID: nil))
        let collection = LibraryCollection(id: collectionID, name: "Shelf")
        XCTAssertFalse(LibraryView.collectionDeletionVerified(
            collections: [collection], id: collectionID))
        XCTAssertTrue(LibraryView.collectionDeletionVerified(
            collections: [], id: collectionID))
    }

    func testAboutProtectedPathCheckKeepsPlayingPreview() {
        let dir = URL(fileURLWithPath: "/tmp/Caches/VoicePreviews")
        let playing = dir.appendingPathComponent("voice-preview-alba.wav")
        let idle = dir.appendingPathComponent("voice-preview-other.wav")
        XCTAssertTrue(AboutView.isProtected(
            playing, protectedPaths: [playing.standardizedFileURL.path]))
        XCTAssertFalse(AboutView.isProtected(
            idle, protectedPaths: [playing.standardizedFileURL.path]))
        // A protected file inside a directory protects the directory.
        XCTAssertTrue(AboutView.isProtected(
            dir, protectedPaths: [playing.standardizedFileURL.path]))
        // Sibling with a shared prefix is not protected.
        let sibling = URL(fileURLWithPath: "/tmp/Caches/VoicePreviews2/x.wav")
        XCTAssertFalse(AboutView.isProtected(
            sibling, protectedPaths: [dir.standardizedFileURL.path]))
    }

    func testAboutAtomicReplacePreservesDestinationOnFailure() throws {
        let dir = try makeTempDir(prefix: "AtomicReplace")
        let source = dir.appendingPathComponent("source.bin")
        let dest = dir.appendingPathComponent("dest.bin")
        try Data(repeating: 0x41, count: 16).write(to: source)
        try Data(repeating: 0x42, count: 8).write(to: dest)
        try AboutView.replaceFileAtomically(from: source, to: dest)
        XCTAssertEqual(try Data(contentsOf: dest).count, 16)
        // Missing source: previous backup survives untouched.
        XCTAssertThrowsError(try AboutView.replaceFileAtomically(
            from: dir.appendingPathComponent("missing.bin"), to: dest))
        XCTAssertEqual(try Data(contentsOf: dest).count, 16)
        // No temp litter.
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertFalse(names.contains { $0.hasPrefix(".pv-replace-") })
    }

    func testDailyGoalLogicClampsStaleStoredValues() {
        XCTAssertEqual(DailyGoalLogic.clamped(0), 5)
        XCTAssertEqual(DailyGoalLogic.clamped(-30), 5)
        XCTAssertEqual(DailyGoalLogic.clamped(10_000), 120)
        XCTAssertEqual(DailyGoalLogic.stepped(0, by: -5), 5)
        XCTAssertEqual(DailyGoalLogic.stepped(119, by: 5), 120)
        XCTAssertEqual(DailyGoalLogic.fraction(todayMinutes: 15, goalMinutes: 0), 1)
        XCTAssertEqual(DailyGoalLogic.fraction(todayMinutes: .nan, goalMinutes: 30), 0)
        XCTAssertEqual(DailyGoalLogic.fraction(todayMinutes: 15, goalMinutes: 30), 0.5)
    }

    // MARK: - Preview restore coordinator + duplicate voice names

    func testPreviewKeyClassificationCoversEveryPreviewSurface() {
        for key in [
            "voice-preview-alba-en", "voice-preview-quick-\(UUID().uuidString)",
            "designed-audition-rowan", "studio-preview-a", "studio-preview-b",
            "pronunciation-preview-\(UUID().uuidString)",
            "phrase-\(UUID().uuidString)", "onboarding-voice-alba",
            "onboarding-sample-alba", "clone-preview", "clone-ready-test",
        ] {
            XCTAssertTrue(AudioPlayer.isPreviewKey(key), key)
        }
        for key in [UUID().uuidString, "speak-preview", "live-reader"] {
            XCTAssertFalse(AudioPlayer.isPreviewKey(key), key)
        }
        XCTAssertFalse(AudioPlayer.isPreviewKey(nil))
    }

    @MainActor
    func testPreviewRestoresInterruptedClipQueueAndRate() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["POCKETVOICE_HEADLESS_CODEC_SKIP"] == "1", "headless HAL hang on Codemagic (#39 restart); still runs on GitHub CI")
        let dir = try makeTempDir(prefix: "PreviewRestore")
        func wav(_ name: String) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try VoiceAudioProcessor.encodeWAV(
                samples: [Float](repeating: 0.05, count: 24_000 * 3),
                sampleRate: 24_000
            ).write(to: url)
            return url
        }
        let clipURL = try wav("clip.wav")
        let queuedURL = try wav("queued.wav")
        let previewURL = try wav("preview.wav")
        let clipKey = UUID().uuidString
        let queuedKey = UUID().uuidString

        AudioOwnership.shared.resetForTesting()
        let player = AudioPlayer()
        var willStartCount = 0
        var didEndRestoredClip: Bool?
        player.onPreviewWillStart = { willStartCount += 1 }
        player.onPreviewDidEnd = { didEndRestoredClip = $0 }
        defer {
            player.stop(supersedingPreview: true)
            AudioOwnership.shared.resetForTesting()
        }

        player.play(url: clipURL, key: clipKey, title: "Clip", preferredRate: 1.5)
        XCTAssertEqual(player.playingKey, clipKey)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.enqueue(
            AudioPlayer.QueueItem(url: queuedURL, key: queuedKey, title: "Queued")))

        // Preview must not clear the queue or stop the clip session.
        player.play(url: previewURL, key: "voice-preview-test", title: "Preview")
        XCTAssertTrue(player.isPreviewActive)
        XCTAssertEqual(player.playingKey, "voice-preview-test")
        XCTAssertEqual(player.queue.map(\.key), [queuedKey])
        XCTAssertEqual(AudioOwnership.shared.activeOwner, .preview)
        XCTAssertEqual(willStartCount, 1)

        // A second preview replaces the first without re-snapshotting.
        player.play(url: previewURL, key: "studio-preview-a", title: "Preview 2")
        XCTAssertEqual(willStartCount, 1)
        XCTAssertEqual(player.queue.map(\.key), [queuedKey])

        // Remote next during preview ends it and restores, never
        // advancing the clip queue or reaching the reader.
        XCTAssertTrue(player.handlePreviewRemote(.nextTrack))
        XCTAssertFalse(player.isPreviewActive)
        XCTAssertEqual(didEndRestoredClip, true)
        XCTAssertEqual(player.playingKey, clipKey)
        XCTAssertTrue(player.isPlaying, "clip was playing before preview")
        XCTAssertEqual(player.queue.map(\.key), [queuedKey])
        XCTAssertEqual(player.playbackRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(AudioOwnership.shared.activeOwner, .audioPlayer)

        // Paused clip restores paused.
        player.pause()
        player.play(url: previewURL, key: "phrase-test", title: "Phrase")
        XCTAssertTrue(player.isPreviewActive)
        player.stop()
        XCTAssertEqual(player.playingKey, clipKey)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.queue.map(\.key), [queuedKey])

        // A deliberate non-preview play supersedes the snapshot:
        // stopping afterwards must not resurrect the old clip.
        var discarded = false
        player.onPreviewDiscarded = { discarded = true }
        player.play(url: previewURL, key: "voice-preview-test", title: "Preview")
        player.play(url: queuedURL, key: queuedKey, title: "Queued")
        XCTAssertTrue(discarded)
        XCTAssertFalse(player.isPreviewActive)
        XCTAssertEqual(player.playingKey, queuedKey)
        player.stop()
        XCTAssertNil(player.playingKey)
    }

    @MainActor
    func testDuplicateVoiceNamesAreDisambiguated() throws {
        let dir = try makeTempDir(prefix: "DuplicateVoiceNames")
        let store = VoiceStore(voicesDirectory: dir)
        func clone(_ name: String) -> VoiceProfile {
            VoiceProfile(
                id: UUID(), name: name, kind: .cloned, presetID: nil,
                referenceFilename: "ref.wav", voiceDataFilename: "voice.bin",
                createdAt: Date())
        }
        // Preset collision, exact duplicate, and folded duplicate.
        store.add(clone(PresetVoices.defaultVoice.name))
        store.add(clone("My Voice"))
        store.add(clone("my  voice"))
        store.add(clone("MY VOICE 2"))
        XCTAssertEqual(
            store.clonedVoices.map(\.name),
            ["\(PresetVoices.defaultVoice.name) 2", "My Voice",
             "my  voice 2", "MY VOICE 2 2"])
        // Rename into a collision suffixes; renaming to own name is stable.
        let mine = try XCTUnwrap(store.clonedVoices.first { $0.name == "My Voice" })
        store.rename(mine, to: PresetVoices.defaultVoice.name)
        XCTAssertEqual(
            store.clonedVoices.first { $0.id == mine.id }?.name,
            "\(PresetVoices.defaultVoice.name) 3")
        let renamed = try XCTUnwrap(store.clonedVoices.first { $0.id == mine.id })
        XCTAssertEqual(
            store.uniqueVoiceName(renamed.name, excludingID: mine.id),
            renamed.name)
        // Static core: suffix skips taken variants.
        XCTAssertEqual(
            VoiceStore.uniqueVoiceName(
                "Alba", takenFoldedNames: ["alba", "alba 2", "alba 3"]),
            "Alba 4")
        XCTAssertEqual(VoiceStore.foldedVoiceName("  ÁLBÀ   Voice "), "alba voice")
    }
}
