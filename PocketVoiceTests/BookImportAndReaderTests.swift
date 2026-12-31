import XCTest
import PDFKit
import UIKit
@testable import PocketVoice

final class BookImportAndReaderTests: XCTestCase {

    // MARK: - 1. Model backward-compatible decoding & round-trip

    func testLibraryClipBackwardCompatibleDecodingAndBookRoundTrip() throws {
        // Legacy clips.json payload without any Phase 2 book keys (plus an unknown key).
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "text": "Legacy clip body",
          "voiceName": "Alba",
          "filename": "11111111-1111-1111-1111-111111111111.wav",
          "createdAt": "2026-01-01T00:00:00Z",
          "futureUnknownField": true
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacy = try decoder.decode(LibraryClip.self, from: Data(legacyJSON.utf8))
        XCTAssertFalse(legacy.isBook)
        XCTAssertNil(legacy.chapters)
        XCTAssertNil(legacy.bookSourceKind)
        XCTAssertNil(legacy.currentChapterIndex)

        // Book round-trip
        let chapters = [
            BookChapter(index: 0, title: "Chapter 1", characterCount: 1200, sourceRef: "ch1.xhtml", needsOCR: false, lastSentence: 5, isCompleted: true),
            BookChapter(index: 1, title: "Chapter 2", characterCount: 3400, sourceRef: "ch2.xhtml", needsOCR: true, lastSentence: 2, isCompleted: false),
        ]
        let book = LibraryClip(
            id: UUID(),
            text: "Short preview...",
            voiceName: "Alba",
            voicePresetID: "alba",
            filename: "book.wav",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            sourceTitle: "Test Novel",
            isDownloaded: false,
            chapters: chapters,
            bookSourceKind: .epub,
            currentChapterIndex: 1
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(book)
        let decoded = try decoder.decode(LibraryClip.self, from: encoded)
        XCTAssertTrue(decoded.isBook)
        XCTAssertEqual(decoded.bookSourceKind, .epub)
        XCTAssertEqual(decoded.currentChapterIndex, 1)
        XCTAssertEqual(decoded.chapters, chapters)
    }

    // MARK: - 2. LibraryStore external chapter storage, dedupe, progress & delete cleanup

    @MainActor
    func testLibraryStoreAddBookChapterTextProgressAndDeleteCleanup() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PocketVoiceBookStoreTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let store = LibraryStore(libraryRoot: tempRoot)
        let chapters: [ImportedChapter] = (0..<60).map { idx in
            ImportedChapter(
                title: "Chapter \(idx + 1)",
                text: "Opening of chapter \(idx + 1). " + String(repeating: "Word ", count: 400),
                sourceRef: "OEBPS/ch\(idx + 1).xhtml"
            )
        }

        let first = try store.addBook(
            title: "Sixty Chapter Epic",
            sourceKind: .epub,
            chapters: chapters,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertTrue(first.isNew)
        XCTAssertTrue(first.clip.isBook)
        XCTAssertEqual(first.clip.chapters?.count, 60)
        XCTAssertLessThanOrEqual(first.clip.text.count, 1_000)

        // clips.json stays compact despite 60 chapters (~120k+ total chars on disk).
        let metadataURL = tempRoot.appendingPathComponent("clips.json")
        let metadataBytes = (try? Data(contentsOf: metadataURL).count) ?? 0
        XCTAssertGreaterThan(metadataBytes, 0)
        XCTAssertLessThan(metadataBytes, 30_000)

        // Re-importing the same book deduplicates.
        let duplicate = try store.addBook(
            title: "Sixty Chapter Epic",
            sourceKind: .epub,
            chapters: chapters,
            voice: PresetVoices.defaultVoice
        )
        XCTAssertFalse(duplicate.isNew)
        XCTAssertEqual(duplicate.clip.id, first.clip.id)

        // Reading back an external chapter file matches exactly.
        let ch30 = try store.chapterText(clipID: first.clip.id, chapterIndex: 29)
        XCTAssertEqual(ch30, chapters[29].text)

        // Updating progress updates metadata.
        store.updateChapterProgress(
            clipID: first.clip.id,
            chapterIndex: 4,
            sentence: 12,
            completed: true,
            forceSave: true
        )
        let updated = try XCTUnwrap(store.clips.first(where: { $0.id == first.clip.id }))
        XCTAssertEqual(updated.currentChapterIndex, 4)
        XCTAssertEqual(updated.chapters?[4].lastSentence, 12)
        XCTAssertEqual(updated.chapters?[4].isCompleted, true)

        // Deleting removes the entire external book directory.
        let bookDir = AppDirectories.bookDirectory(for: first.clip.id, under: tempRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: bookDir.path))
        store.delete(updated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bookDir.path))
    }

    // MARK: - 3. EPUB book extraction (multi-chapter, >60k chars, oversized split)

    func testEPUBBookMultiChapterOver60kAndOversizedChapterSplit() throws {
        let container = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Long Multi-Chapter Book</dc:title>
          </metadata>
          <manifest>
            <item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="ch2.xhtml" media-type="application/xhtml+xml"/>
            <item id="c3" href="ch3.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="c1"/>
            <itemref idref="c2"/>
            <itemref idref="c3"/>
          </spine>
        </package>
        """
        // Each chapter ~26,000 chars -> 78,000+ chars total (> 60k flat cap).
        let block = String(repeating: "This is a full-length book sentence for testing. ", count: 520)
        let ch1 = "<html><body><h1>Arrival</h1><p>\(block)</p></body></html>"
        let ch2 = "<html><body><h1>Journey</h1><p>\(block)</p></body></html>"
        let ch3 = "<html><body><h1>Return</h1><p>\(block)</p></body></html>"

        let epubDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestBookEPUB-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: epubDir) }
        try FileManager.default.createDirectory(at: epubDir.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: epubDir.appendingPathComponent("OEBPS"), withIntermediateDirectories: true)
        try container.write(to: epubDir.appendingPathComponent("META-INF/container.xml"), atomically: true, encoding: .utf8)
        try opf.write(to: epubDir.appendingPathComponent("OEBPS/content.opf"), atomically: true, encoding: .utf8)
        try ch1.write(to: epubDir.appendingPathComponent("OEBPS/ch1.xhtml"), atomically: true, encoding: .utf8)
        try ch2.write(to: epubDir.appendingPathComponent("OEBPS/ch2.xhtml"), atomically: true, encoding: .utf8)
        try ch3.write(to: epubDir.appendingPathComponent("OEBPS/ch3.xhtml"), atomically: true, encoding: .utf8)

        let book = try DocumentImporter.epubBook(fromDirectory: epubDir, title: "Fallback")
        XCTAssertEqual(book.title, "Long Multi-Chapter Book")
        XCTAssertEqual(book.sourceKind, .epub)
        XCTAssertEqual(book.chapters.count, 3)
        XCTAssertEqual(book.chapters.map(\.title), ["Arrival", "Journey", "Return"])
        XCTAssertTrue(book.chapters[0].text.contains("# Arrival"))
        XCTAssertTrue(book.chapters[1].text.contains("# Journey"))
        XCTAssertTrue(book.chapters[2].text.contains("# Return"))
        let totalChars = book.chapters.reduce(0) { $0 + $1.text.count }
        XCTAssertGreaterThan(totalChars, 60_000)

        // Oversized single chapter (> 60k chars) splits cleanly into parts.
        let para = String(repeating: "Paragraph sentence content here. ", count: 200) // ~6,600 chars
        let hugeText = Array(repeating: para, count: 14).joined(separator: "\n\n")  // ~92,000 chars
        let split = DocumentImporter.splitOversizedChapter(title: "Epic Chapter", text: hugeText, sourceRef: "epic.xhtml")
        XCTAssertEqual(split.count, 2)
        XCTAssertEqual(split[0].title, "Epic Chapter (1/2)")
        XCTAssertEqual(split[1].title, "Epic Chapter (2/2)")
        XCTAssertLessThanOrEqual(split[0].text.count, DocumentImporter.maxChapterCharacters)
        XCTAssertLessThanOrEqual(split[1].text.count, DocumentImporter.maxChapterCharacters)
    }

    // MARK: - 4. PDF book extraction (outline split, fixed chunking, needsOCR)

    private func makePDF(pages: [String], outline: [(title: String, pageIndex: Int)] = []) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestBook-\(UUID().uuidString).pdf")
        let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let data = renderer.pdfData { ctx in
            let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12)]
            for text in pages {
                ctx.beginPage()
                if !text.isEmpty {
                    (text as NSString).draw(in: pageRect.insetBy(dx: 36, dy: 36), withAttributes: attrs)
                }
            }
        }
        try data.write(to: url)

        if !outline.isEmpty, let doc = PDFDocument(url: url) {
            let root = PDFOutline()
            for (idx, entry) in outline.enumerated() {
                guard let page = doc.page(at: entry.pageIndex) else { continue }
                let child = PDFOutline()
                child.label = entry.title
                child.destination = PDFDestination(page: page, at: CGPoint(x: 0, y: 792))
                root.insertChild(child, at: idx)
            }
            doc.outlineRoot = root
            doc.write(to: url)
        }
        return url
    }

    func testPDFBookOutlineFixedChunkingAndNeedsOCR() async throws {
        let richPage = String(repeating: "Born-digital PDF sentence with plenty of embedded text. ", count: 16) // > 600 chars

        // 1) Outline-based split
        let outlineURL = try makePDF(
            pages: [richPage, richPage, richPage, richPage],
            outline: [("Part One", 0), ("Part Two", 2)]
        )
        defer { try? FileManager.default.removeItem(at: outlineURL) }
        let outlineBook = try await AdvancedImporter.extractPDFBook(from: outlineURL)
        XCTAssertEqual(outlineBook.sourceKind, .pdf)
        XCTAssertEqual(outlineBook.chapters.count, 2)
        XCTAssertEqual(outlineBook.chapters[0].title, "Part One")
        XCTAssertEqual(outlineBook.chapters[0].sourceRef, "pdf:1-2")
        XCTAssertEqual(outlineBook.chapters[1].title, "Part Two")
        XCTAssertEqual(outlineBook.chapters[1].sourceRef, "pdf:3-4")
        XCTAssertFalse(outlineBook.chapters[0].needsOCR)

        // 2) Fixed-range chunking (25 pages -> 20 + 5)
        let chunkURL = try makePDF(pages: Array(repeating: richPage, count: 25))
        defer { try? FileManager.default.removeItem(at: chunkURL) }
        let chunkBook = try await AdvancedImporter.extractPDFBook(from: chunkURL)
        XCTAssertEqual(chunkBook.chapters.count, 2)
        XCTAssertEqual(chunkBook.chapters[0].sourceRef, "pdf:1-20")
        XCTAssertEqual(chunkBook.chapters[1].sourceRef, "pdf:21-25")

        // 3) Thin text layer flags needsOCR and preserves sourcePDFURL
        let thinURL = try makePDF(pages: ["", "Short header"])
        defer { try? FileManager.default.removeItem(at: thinURL) }
        let thinBook = try await AdvancedImporter.extractPDFBook(from: thinURL)
        XCTAssertEqual(thinBook.chapters.count, 1)
        XCTAssertTrue(thinBook.chapters[0].needsOCR)
        XCTAssertEqual(thinBook.sourcePDFURL, thinURL)
    }

    // MARK: - 5. ID-based resume, legacy fallback, deleted-clip cleanup

    @MainActor
    func testUserDefaultsIDBasedResumeLegacyFallbackAndDeletedClipCleanup() throws {
        let suiteName = "PocketVoiceResumeTest-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState()
        let added = try appState.libraryStore.addBook(
            title: "Resume Test Book",
            sourceKind: .epub,
            chapters: [
                ImportedChapter(title: "Ch 1", text: "First chapter sentence one. Sentence two."),
                ImportedChapter(title: "Ch 2", text: "Second chapter sentence one. Sentence two. Sentence three."),
            ],
            voice: PresetVoices.defaultVoice
        )
        defer { appState.libraryStore.delete(added.clip) }

        // Persist ID-based book resume (should NOT write lastReaderText).
        appState.liveReaderClipID = added.clip.id
        appState.liveReaderChapterIndex = 1
        appState.liveReaderTitle = added.clip.displayTitle
        appState.liveReaderText = "Second chapter sentence one. Sentence two. Sentence three."
        appState.persistLastDocument(sentence: 2, defaults: defaults)

        XCTAssertEqual(defaults.string(forKey: AppState.lastDocClipIDKey), added.clip.id.uuidString)
        XCTAssertEqual(defaults.integer(forKey: AppState.lastDocChapterKey), 1)
        XCTAssertEqual(defaults.integer(forKey: AppState.lastDocSentenceKey), 2)
        XCTAssertNil(defaults.string(forKey: AppState.lastDocTextKey))

        let summary = appState.lastDocumentSummary(defaults: defaults)
        XCTAssertEqual(summary?.title, "Resume Test Book")
        XCTAssertEqual(summary?.sentence, 2)

        let resumed = appState.resumeLastDocumentIfNeeded(autoplay: true, defaults: defaults)
        XCTAssertTrue(resumed)
        XCTAssertEqual(appState.liveReaderClipID, added.clip.id)
        XCTAssertEqual(appState.liveReaderChapterIndex, 1)
        XCTAssertEqual(appState.liveReaderResumeSentence, 2)

        // Reset crash guard & delete clip -> resume clears keys and returns false.
        defaults.removeObject(forKey: "lastReaderResumePending")
        appState.libraryStore.delete(added.clip)
        XCTAssertNil(appState.lastDocumentSummary(defaults: defaults))
        XCTAssertNil(defaults.string(forKey: AppState.lastDocClipIDKey))

        // Legacy text fallback still works when no clip ID is stored.
        defaults.set("Legacy saved paragraph.", forKey: AppState.lastDocTextKey)
        defaults.set("Legacy Doc", forKey: AppState.lastDocTitleKey)
        defaults.set(3, forKey: AppState.lastDocSentenceKey)
        let legacySummary = appState.lastDocumentSummary(defaults: defaults)
        XCTAssertEqual(legacySummary?.title, "Legacy Doc")
        XCTAssertEqual(legacySummary?.sentence, 3)
    }

    // MARK: - 6. LiveReaderPlayer chapter auto-advance & sleep boundary

    @MainActor
    func testLiveReaderPlayerChapterAutoAdvanceFinalChapterAndSleepBoundary() {
        let player = LiveReaderPlayer()
        let bookID = UUID()

        // Non-final chapter finishing triggers onChapterFinished and does NOT set isFinished.
        var advanced = false
        player.onChapterFinished = { advanced = true }
        player.loadSentencesForTesting(
            ["Only sentence in chapter 1."],
            chapterContext: .init(clipID: bookID, chapterIndex: 0, chapterCount: 3)
        )
        player.advanceAfterSentence(0)
        XCTAssertTrue(advanced)
        XCTAssertFalse(player.isFinished)

        // Sleep-at-chapter-end pauses at boundary WITHOUT calling onChapterFinished.
        advanced = false
        player.loadSentencesForTesting(
            ["Final sentence before sleep."],
            chapterContext: .init(clipID: bookID, chapterIndex: 1, chapterCount: 3)
        )
        player.setSleepTimer(stopAtSentence: 1)
        player.advanceAfterSentence(0)
        XCTAssertFalse(advanced)
        XCTAssertFalse(player.isFinished)
        XCTAssertFalse(player.isPlaying)

        // Final chapter finishing sets isFinished = true.
        advanced = false
        player.loadSentencesForTesting(
            ["Last sentence of the whole book."],
            chapterContext: .init(clipID: bookID, chapterIndex: 2, chapterCount: 3)
        )
        player.advanceAfterSentence(0)
        XCTAssertFalse(advanced)
        XCTAssertTrue(player.isFinished)
    }

    // MARK: - 7. Area 3 reader/player P1 regressions (2026-12-31 audit)

    private func area3Settings(voiceIndex: Int = 0, secondIndex: Int = 1) -> LiveReaderSettings {
        LiveReaderSettings(
            voice: PresetVoices.all[voiceIndex],
            secondVoice: PresetVoices.all[secondIndex],
            controls: VoiceControls(speed: 1.0, pitchSemitones: 0),
            expressiveness: .natural,
            dialogue: false
        )
    }

    /// P1-1: a voice-only change invalidates ready lookahead past the
    /// current sentence instead of playing it in the old voice.
    @MainActor
    func testVoiceChangeInvalidatesReadyUnplayedLookahead() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence. Fourth sentence.",
            settings: area3Settings(),
            currentIndex: 1
        )
        XCTAssertEqual(player.states[2], .ready(duration: 1.0))

        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)

        XCTAssertEqual(player.states[0], .ready(duration: 1.0), "played sentence untouched")
        XCTAssertEqual(player.states[1], .ready(duration: 1.0), "current sentence untouched")
        XCTAssertEqual(player.states[2], .pending, "ready lookahead regenerates in new voice")
        XCTAssertEqual(player.states[3], .pending)
        XCTAssertEqual(player.appliesFromIndex, 2)
    }

    /// P1-1/P1-7: second-voice change and external-input invalidation
    /// (language / skip-noise) also rebuild unplayed sentences only.
    @MainActor
    func testSecondVoiceChangeAndInvalidateAllUnplayed() {
        let player = LiveReaderPlayer()
        var dialogue = area3Settings()
        dialogue.dialogue = true
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: dialogue,
            currentIndex: 0
        )
        var updated = dialogue
        updated.secondVoice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertEqual(player.states[0], .ready(duration: 1.0))
        XCTAssertEqual(player.states[1], .pending)
        XCTAssertEqual(player.states[2], .pending)

        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(),
            currentIndex: 1
        )
        let invalidated = player.invalidateAllUnplayedSentences()
        XCTAssertEqual(invalidated, [2])
        XCTAssertEqual(player.states[1], .ready(duration: 1.0))
        XCTAssertEqual(player.states[2], .pending)
    }

    /// P1-2: scrub/next/previous while paused stay paused, and
    /// next/previous at the ends are no-ops instead of restarts.
    @MainActor
    func testNextPreviousPreservePausedStateAndNoOpAtEnds() {
        let player = LiveReaderPlayer()
        player.loadSentencesForTesting(["One.", "Two.", "Three."])
        player.pause()
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isPlaybackRequested)

        player.previous()
        XCTAssertEqual(player.currentIndex, 0, "previous on first sentence is a no-op")

        player.next()
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertFalse(player.isPlaying, "next while paused must not autoplay")
        XCTAssertFalse(player.isPlaybackRequested)

        player.seekPreservingPlayState(toSentence: 2)
        XCTAssertEqual(player.currentIndex, 2)
        XCTAssertFalse(player.isPlaying, "scrub while paused must not autoplay")

        player.next()
        XCTAssertEqual(player.currentIndex, 2, "next on last sentence is a no-op")
        XCTAssertFalse(player.isPlaying)

        player.previous()
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertFalse(player.isPlaying)
    }

    /// P1-3: ±15 s landing maths — forward skip inside a long
    /// sentence moves forward within it, never backwards.
    func testSkipTargetLandsInsideSentence() {
        let durations = [40.0, 10.0, 10.0]
        var target = LiveReaderPlayer.skipTarget(elapsed: 5, bySeconds: 15, durations: durations)
        XCTAssertEqual(target.index, 0)
        XCTAssertEqual(target.offset, 20, accuracy: 0.001)

        target = LiveReaderPlayer.skipTarget(elapsed: 35, bySeconds: 15, durations: durations)
        XCTAssertEqual(target.index, 1)
        XCTAssertEqual(target.offset, 10 - 0.05, accuracy: 0.001)

        target = LiveReaderPlayer.skipTarget(elapsed: 45, bySeconds: -15, durations: durations)
        XCTAssertEqual(target.index, 0)
        XCTAssertEqual(target.offset, 30, accuracy: 0.001)

        target = LiveReaderPlayer.skipTarget(elapsed: 5, bySeconds: -15, durations: durations)
        XCTAssertEqual(target.index, 0)
        XCTAssertEqual(target.offset, 0, accuracy: 0.001)

        target = LiveReaderPlayer.skipTarget(elapsed: 55, bySeconds: 15, durations: durations)
        XCTAssertEqual(target.index, 2)
        XCTAssertLessThan(target.offset, 10)
    }

    /// P1-3/P1-2: a paused offset seek keeps the intra-sentence
    /// position for resume instead of restarting the sentence.
    @MainActor
    func testPausedOffsetSeekKeepsPosition() {
        let player = LiveReaderPlayer()
        player.loadSentencesForTesting(["One sentence here.", "Two sentence here."])
        player.pause()
        player.seek(toSentence: 1, offset: 0.4, autoplay: false)
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.positionInSentence, 0.4, accuracy: 0.001)
        XCTAssertFalse(player.isPlaying)
    }

    /// P1-4: whole-book search matches carry their own chapter's
    /// sentence as the snippet.
    func testCrossChapterSearchSnippetComesFromMatchChapter() {
        let matches = ReaderSearch.matches(
            query: "needle",
            chapters: [
                (index: 0, sentences: ["Alpha opening.", "Nothing here."]),
                (index: 1, sentences: ["Beta opening.", "The needle hides here."]),
            ]
        )
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.chapterIndex, 1)
        XCTAssertEqual(matches.first?.sentenceIndex, 1)
        XCTAssertEqual(matches.first?.snippet, "The needle hides here.")
    }

    /// P1-9: offline-to-live transition preserves the intra-sentence
    /// position instead of restarting the current sentence.
    @MainActor
    func testOfflineToLivePreservesSentencePosition() {
        let player = LiveReaderPlayer()
        player.configureOfflineSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(),
            currentIndex: 1,
            positionInSentence: 0.6
        )
        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        XCTAssertTrue(player.transitionOfflineToLive(newSettings: updated, startHardware: false))
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertEqual(player.positionInSentence, 0.6, accuracy: 0.001)
    }

    /// P1-11: bookmark store instances for the same file share one
    /// backing copy, and a save failure rolls back with an error.
    @MainActor
    func testBookmarkStoreInstancesShareBackingAndRollBackOnFailure() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("area3-bookmarks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("bookmarks.json")

        let first = ReaderBookmarkStore(fileURL: file)
        let second = ReaderBookmarkStore(fileURL: file)
        XCTAssertTrue(first.toggle(documentID: "doc", sentenceIndex: 3, snippet: "Snippet"))
        XCTAssertNil(first.errorMessage)
        XCTAssertEqual(second.bookmarks(for: "doc").count, 1,
                       "second instance sees the first instance's bookmark")
        XCTAssertTrue(second.isBookmarked(documentID: "doc", sentenceIndex: 3))

        // Corrupt file: load fails, toggle must roll back and report.
        let corruptFile = dir.appendingPathComponent("corrupt.json")
        try Data("not json".utf8).write(to: corruptFile)
        let corrupt = ReaderBookmarkStore(fileURL: corruptFile)
        XCTAssertNotNil(corrupt.errorMessage)
        _ = corrupt.toggle(documentID: "doc", sentenceIndex: 0, snippet: "Nope")
        XCTAssertTrue(corrupt.bookmarks(for: "doc").isEmpty,
                      "failed save rolls the bookmark back")
        XCTAssertNotNil(corrupt.errorMessage)
    }

    /// P1-11: highlight store instances share backing too.
    @MainActor
    func testHighlightStoreInstancesShareBacking() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("area3-highlights-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("highlights.json")

        let first = ReaderHighlightStore(fileURL: file)
        let second = ReaderHighlightStore(fileURL: file)
        first.upsert(documentID: "doc", sentenceIndex: 1, snippet: "Line", note: "Note")
        XCTAssertNil(first.errorMessage)
        XCTAssertEqual(second.highlights(for: "doc").count, 1)
        XCTAssertEqual(second.highlight(documentID: "doc", sentenceIndex: 1, chapterIndex: nil)?.note, "Note")
    }
}
