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
        appState.clearLastDocument(defaults: defaults)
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

    /// Generation lag is buffering, not pause: intent + pause
    /// affordance survive, toggle during buffering pauses (cancels
    /// auto-resume), seek/voice change preserve intent.
    @MainActor
    func testBufferingIsNotPausedAndTogglePauses() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 1])
        player.simulateBufferingForTesting()
        XCTAssertEqual(player.playbackState, .buffering)
        XCTAssertTrue(player.isPlaybackRequested)
        XCTAssertTrue(player.showsPauseAffordance)
        XCTAssertFalse(player.isPlaying)

        // Seek while buffering keeps intent (auto-resume at target).
        player.seekPreservingPlayState(toSentence: 2)
        XCTAssertTrue(player.isPlaybackRequested)
        XCTAssertTrue(player.showsPauseAffordance)

        // Voice change while buffering keeps intent.
        player.simulateBufferingForTesting()
        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertTrue(player.isPlaybackRequested)

        // Tap during buffering is a real pause.
        player.simulateBufferingForTesting()
        player.togglePlayPause()
        XCTAssertEqual(player.playbackState, .paused)
        XCTAssertFalse(player.isPlaybackRequested)
        XCTAssertFalse(player.isBuffering)
        XCTAssertFalse(player.showsPauseAffordance)
    }

    /// Pause is playback-only: generation intent survives pause and
    /// voice change while paused; only cancelGeneration clears it.
    @MainActor
    func testPauseDoesNotPauseGeneration() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 0, readyIndices: [0, 1, 2])
        player.simulateBufferingForTesting()
        player.togglePlayPause() // real pause
        XCTAssertEqual(player.playbackState, .paused)
        XCTAssertFalse(player.isPlaybackRequested)
        XCTAssertTrue(player.isGenerationRequested)

        // Voice change while paused keeps generation requested
        // (unplayed lookahead invalidated + regenerated ahead).
        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertFalse(player.isPlaybackRequested)
        XCTAssertTrue(player.isGenerationRequested)

        // Explicit cancel is distinct from pause.
        player.cancelGeneration()
        XCTAssertFalse(player.isGenerationRequested)
    }

    func testPausedGenerationPolicyBounds() {
        typealias P = LiveReaderPlayer
        XCTAssertEqual(P.pausedGenerationTargetSeconds(
            thermalState: .nominal, lowPowerMode: false, freeBytes: nil), 180)
        XCTAssertEqual(P.pausedGenerationTargetSeconds(
            thermalState: .nominal, lowPowerMode: true, freeBytes: nil), 45)
        XCTAssertEqual(P.pausedGenerationTargetSeconds(
            thermalState: .fair, lowPowerMode: false, freeBytes: nil), 90)
        XCTAssertNil(P.pausedGenerationTargetSeconds(
            thermalState: .serious, lowPowerMode: false, freeBytes: nil))
        XCTAssertNil(P.pausedGenerationTargetSeconds(
            thermalState: .critical, lowPowerMode: false, freeBytes: nil))
        XCTAssertNil(P.pausedGenerationTargetSeconds(
            thermalState: .nominal, lowPowerMode: false, freeBytes: 100_000_000))
        XCTAssertEqual(P.pausedGenerationTargetSeconds(
            thermalState: .nominal, lowPowerMode: false, freeBytes: 1_000_000_000), 60)
    }

    /// State machine: pause/resume on empty or finished sessions
    /// never resurrect generation; resume after finish restarts.
    @MainActor
    func testTransportGuardsEmptyAndFinished() {
        let empty = LiveReaderPlayer()
        empty.pause()
        XCTAssertFalse(empty.isGenerationRequested)
        empty.resume()
        XCTAssertFalse(empty.isPlaybackRequested)
        XCTAssertEqual(empty.playbackState, .paused)

        let player = LiveReaderPlayer()
        player.loadSentencesForTesting(["One.", "Two."])
        player.advanceAfterSentence(0)
        player.advanceAfterSentence(1)
        XCTAssertTrue(player.isFinished)
        XCTAssertEqual(player.playbackState, .finished)
        player.pause()
        XCTAssertFalse(player.isGenerationRequested, "pause after finish is a no-op")
        player.resume()
        XCTAssertFalse(player.isFinished, "resume after finish restarts")
        XCTAssertEqual(player.currentIndex, 0)
        XCTAssertTrue(player.isPlaybackRequested)
    }

    /// Sleep timer counts playing time only: set while paused it
    /// banks, resume arms it, pause banks the remainder again.
    @MainActor
    func testSleepTimerPauseAware() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: area3Settings(), currentIndex: 0)
        player.setSleepTimer(minutes: 5)
        XCTAssertEqual(player.sleepRemainingSeconds ?? -1, 300, accuracy: 1)
        player.resume()
        let armed = player.sleepRemainingSeconds ?? -1
        XCTAssertTrue(armed > 290 && armed <= 300, "resume arms banked sleep time")
        player.pause()
        let banked = player.sleepRemainingSeconds ?? -1
        XCTAssertTrue(banked > 290 && banked <= 300)
        player.pause()
        XCTAssertEqual(player.sleepRemainingSeconds ?? -1, banked, accuracy: 0.001,
                       "second pause does not drain banked sleep time")
        player.cancelSleepTimer()
        XCTAssertNil(player.sleepRemainingSeconds)
        XCTAssertFalse(player.isSleepTimerActive)
    }

    /// Background generation pause sticks even with no task, and
    /// buffering (play intent) is not treated as paused.
    @MainActor
    func testBackgroundGenerationPauseFlag() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: area3Settings(), currentIndex: 0)
        player.pauseGenerationForBackground()
        XCTAssertTrue(player.isGenerationPausedForBackgroundForTesting)
        player.resumeGenerationIfNeeded()
        XCTAssertFalse(player.isGenerationPausedForBackgroundForTesting)

        // Lifecycle safety outranks play intent: backgrounding pauses
        // synthesis even while buffering (no GPU in background), but
        // buffering intent is preserved, never converted to paused.
        player.simulateBufferingForTesting()
        player.pauseGenerationIfNotPlaying()
        XCTAssertTrue(player.isGenerationPausedForBackgroundForTesting,
                      "background pauses generation even while buffering")
        XCTAssertEqual(player.playbackState, .buffering)
        XCTAssertTrue(player.isPlaybackRequested)
        player.resumeGenerationIfNeeded()
        XCTAssertFalse(player.isGenerationPausedForBackgroundForTesting)
    }

    /// Voice change while the current sentence is mid-generation
    /// (buffering, unplayed) discards it; applies from current.
    @MainActor
    func testVoiceChangeMidGeneratedCurrentSentence() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 2])
        player.simulateGeneratingForTesting(index: 1)
        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertEqual(player.states[1], .pending, "stale in-flight sentence discarded")
        XCTAssertEqual(player.states[2], .pending, "lookahead invalidated")
        XCTAssertEqual(player.appliesFromIndex, 1)
        XCTAssertTrue(player.isPlaybackRequested, "buffering intent preserved")
        XCTAssertEqual(player.playbackState, .buffering)
    }

    // MARK: - Matrix invariants I1-I3/I11 + precedence (2026-12-31 verify)

    /// I1: exactly one audio owner; release/clear/deactivate by a
    /// non-owner is a no-op; interruption resume belongs only to
    /// the interrupted owner.
    @MainActor
    func testInvariantI1AudioOwnershipSingleOwner() {
        let ownership = AudioOwnership()
        var cleared = 0
        var deactivated = 0
        ownership.clearNowPlayingHandler = { cleared += 1 }
        ownership.deactivateSessionHandler = { deactivated += 1 }

        ownership.claim(.none)
        XCTAssertEqual(ownership.activeOwner, .none)
        ownership.claim(.liveReader)
        XCTAssertEqual(ownership.activeOwner, .liveReader)
        // Non-owner release/clear/deactivate: no-ops, no side effects.
        XCTAssertFalse(ownership.release(.audioPlayer))
        XCTAssertFalse(ownership.clearNowPlayingIfOwner(.liveStream))
        XCTAssertFalse(ownership.deactivateSessionIfOwner(.recorder))
        XCTAssertEqual(ownership.activeOwner, .liveReader)
        XCTAssertEqual(cleared, 0)
        XCTAssertEqual(deactivated, 0)
        // Interruption resume only for the interrupted owner.
        ownership.beginInterruption(for: .audioPlayer, wasPlaying: true)
        XCTAssertEqual(ownership.interruptedOwner, .none)
        ownership.beginInterruption(for: .liveReader, wasPlaying: true)
        XCTAssertFalse(ownership.consumeResumePermission(for: .audioPlayer, shouldResume: true))
        XCTAssertTrue(ownership.consumeResumePermission(for: .liveReader, shouldResume: true))
        XCTAssertFalse(ownership.consumeResumePermission(for: .liveReader, shouldResume: true),
                       "resume permission is consumed once")
        // A new claim replaces the single owner; old owner cannot release it.
        ownership.claim(.audioPlayer)
        XCTAssertFalse(ownership.release(.liveReader))
        XCTAssertEqual(ownership.activeOwner, .audioPlayer)
        XCTAssertTrue(ownership.release(.audioPlayer))
        XCTAssertEqual(ownership.activeOwner, .none)
        XCTAssertEqual(cleared, 1)
        XCTAssertEqual(deactivated, 1)
    }

    /// I1/AxE: buffering claims ownership when free (so Now Playing
    /// and interruption-resume are the reader's before audio is
    /// audible) but never steals it from a playing clip/preview;
    /// stop releases it.
    @MainActor
    func testInvariantI1BufferingClaimsOwnershipOnlyWhenFree() {
        AudioOwnership.shared.resetForTesting()
        defer { AudioOwnership.shared.resetForTesting() }
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: area3Settings(), currentIndex: 0, readyIndices: [])
        player.resume()
        XCTAssertEqual(player.playbackState, .buffering)
        XCTAssertEqual(AudioOwnership.shared.activeOwner, .liveReader)
        player.stop()
        XCTAssertEqual(AudioOwnership.shared.activeOwner, .none)

        AudioOwnership.shared.claim(.audioPlayer)
        let other = LiveReaderPlayer()
        other.configureLiveSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: area3Settings(), currentIndex: 0, readyIndices: [])
        other.resume()
        XCTAssertEqual(other.playbackState, .buffering)
        XCTAssertEqual(AudioOwnership.shared.activeOwner, .audioPlayer,
                       "buffering must not steal ownership from a playing clip")
        other.stop()
        XCTAssertEqual(AudioOwnership.shared.activeOwner, .audioPlayer,
                       "stopping a non-owner reader must not clear clip ownership")
    }

    /// I2: buffering implies play intent and not finished; paused
    /// implies no intent; explicit generation cancel while
    /// buffering is an honest pause, not eternal buffering.
    @MainActor
    func testInvariantI2BufferingPausedFinished() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 1])
        player.simulateBufferingForTesting()
        XCTAssertTrue(player.isBuffering && player.isPlaybackRequested && !player.isFinished)
        player.cancelGeneration()
        XCTAssertEqual(player.playbackState, .paused)
        XCTAssertFalse(player.isBuffering)
        XCTAssertFalse(player.isPlaybackRequested)
        XCTAssertFalse(player.isGenerationRequested)

        player.loadSentencesForTesting(["One.", "Two."])
        player.advanceAfterSentence(0)
        player.advanceAfterSentence(1)
        XCTAssertEqual(player.playbackState, .finished)
        XCTAssertFalse(player.isBuffering)
        XCTAssertFalse(player.isPlaybackRequested)
        player.seekPreservingPlayState(toSentence: 0)
        XCTAssertFalse(player.isFinished, "seek clears finished")
        XCTAssertEqual(player.playbackState, .paused)
    }

    /// I3: a mid-generated current sentence is unplayed even while
    /// paused (paused prebuffering) — voice and pronunciation
    /// changes discard it and regenerate ahead without autoplay.
    @MainActor
    func testInvariantI3PausedMidGeneratedCurrentRegenerates() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 2])
        player.simulateGeneratingForTesting(index: 1)
        player.pause()
        XCTAssertEqual(player.playbackState, .paused)
        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertEqual(player.states[1], .pending, "paused mid-generated current discarded")
        XCTAssertEqual(player.states[2], .pending)
        XCTAssertEqual(player.appliesFromIndex, 1)
        XCTAssertEqual(player.playbackState, .paused, "regenerate ahead, no autoplay")
        XCTAssertFalse(player.isBuffering)
        XCTAssertTrue(player.isGenerationRequested)

        let pron = LiveReaderPlayer()
        pron.configureLiveSessionForTesting(
            text: "First sentence. The zebra sleeps. Third sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 2])
        pron.simulateGeneratingForTesting(index: 1)
        pron.pause()
        let invalidated = pron.invalidateUnplayedSentences(containingWords: ["zebra"])
        XCTAssertEqual(invalidated, [1])
        XCTAssertEqual(pron.states[1], .pending)
        XCTAssertEqual(pron.playbackState, .paused)
    }

    /// I3 finished row: voice change on a finished session
    /// invalidates every sentence, because restart replays all.
    @MainActor
    func testInvariantI3FinishedVoiceChangeInvalidatesAll() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 2)
        player.advanceAfterSentence(2)
        XCTAssertTrue(player.isFinished)
        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertEqual(player.states[0], .pending)
        XCTAssertEqual(player.states[1], .pending)
        XCTAssertEqual(player.states[2], .pending)
        XCTAssertFalse(player.isPlaybackRequested)
    }

    /// I11: cancel/seek/settings-discard each invalidate the
    /// generation identity a stale result would be applied under.
    @MainActor
    func testInvariantI11GenerationIdentityInvalidation() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 2])
        var session = player.currentSessionTokenForTesting
        var generation = player.currentGenerationIDForTesting
        XCTAssertTrue(player.isCurrentGeneration(sessionToken: session, generationID: generation))
        player.cancelGeneration()
        XCTAssertFalse(player.isCurrentGeneration(sessionToken: session, generationID: generation),
                       "cancel invalidates in-flight generation")

        session = player.currentSessionTokenForTesting
        generation = player.currentGenerationIDForTesting
        player.seekPreservingPlayState(toSentence: 2)
        XCTAssertFalse(player.isCurrentGeneration(sessionToken: session, generationID: generation),
                       "seek invalidates previous session generation")

        player.simulateGeneratingForTesting(index: 2)
        session = player.currentSessionTokenForTesting
        generation = player.currentGenerationIDForTesting
        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertFalse(player.isCurrentGeneration(sessionToken: session, generationID: generation),
                       "settings discard invalidates stale generation")
    }

    /// Precedence: remote chapter jumps preserve play state
    /// (paused stays paused, buffering keeps playing).
    @MainActor
    func testRemoteChapterJumpPreservesPlayState() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: area3Settings(), currentIndex: 0,
            chapterContext: .init(clipID: UUID(), chapterIndex: 0, chapterCount: 3))
        var autoplayValues: [Bool] = []
        player.onRemoteNextChapter = { autoplayValues.append($0) }
        player.onRemotePreviousChapter = { autoplayValues.append($0) }
        XCTAssertTrue(player.handleRemoteCommand(.nextTrack))
        player.simulateBufferingForTesting()
        XCTAssertTrue(player.handleRemoteCommand(.previousTrack))
        XCTAssertEqual(autoplayValues, [false, true])
    }

    /// Missed failed-state row: tap/seek-to-play on a failed
    /// sentence is an explicit retry, not a silent pause.
    @MainActor
    func testSeekAutoplayToFailedSentenceRetries() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 0, readyIndices: [0, 2])
        player.simulateFailedForTesting(index: 1)
        player.seek(toSentence: 1)
        XCTAssertEqual(player.states[1], .pending)
        XCTAssertTrue(player.isPlaybackRequested)
        XCTAssertEqual(player.playbackState, .buffering)
    }

    /// Async autoplay capture: explicit transport bumps the intent
    /// version; natural sentence advance does not.
    @MainActor
    func testPlayIntentVersionExplicitTransportOnly() {
        let player = LiveReaderPlayer()
        player.loadSentencesForTesting(["One.", "Two.", "Three."])
        let initial = player.playIntentVersion
        player.advanceAfterSentence(0)
        XCTAssertEqual(player.playIntentVersion, initial)
        player.simulateBufferingForTesting()
        player.pause()
        XCTAssertEqual(player.playIntentVersion, initial + 1)
        player.resume()
        XCTAssertEqual(player.playIntentVersion, initial + 2)
        player.seekPreservingPlayState(toSentence: 2)
        XCTAssertEqual(player.playIntentVersion, initial + 3)
    }

    /// Lock-screen remote actions preserve paused state; rate is
    /// clamped and non-finite rates fall back to 1x.
    @MainActor
    func testRemoteCommandsPreservePausedAndRateClamp() {
        let player = LiveReaderPlayer()
        player.loadSentencesForTesting(["One.", "Two.", "Three."])
        player.pause()
        XCTAssertTrue(player.handleRemoteCommand(.nextTrack))
        XCTAssertEqual(player.currentIndex, 1)
        XCTAssertFalse(player.isPlaybackRequested)
        XCTAssertTrue(player.handleRemoteCommand(.previousTrack))
        XCTAssertEqual(player.currentIndex, 0)
        XCTAssertTrue(player.handleRemoteCommand(.skipForward(seconds: 15)))
        XCTAssertFalse(player.isPlaybackRequested)
        XCTAssertTrue(player.handleRemoteCommand(.changeRate(99)))
        XCTAssertEqual(player.playbackRate, 4.0, accuracy: 0.001)
        player.playbackRate = .nan
        XCTAssertEqual(player.playbackRate, 1.0, accuracy: 0.001)
        XCTAssertTrue(player.handleRemoteCommand(.pause))
        XCTAssertFalse(player.isPlaybackRequested)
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

    // MARK: - 8. Force-close resume: exact sentence + voice/settings

    private func resumeSettings(
        voiceIndex: Int = 2, secondIndex: Int = 3
    ) -> LiveReaderSettings {
        LiveReaderSettings(
            voice: PresetVoices.all[voiceIndex],
            secondVoice: PresetVoices.all[secondIndex],
            controls: VoiceControls(speed: 1.25, pitchSemitones: 2),
            expressiveness: .expressive,
            dialogue: true
        )
    }

    /// Simulated relaunch: save through one store, drop the shared
    /// backing (as a fresh process would), decode from disk with a
    /// new store, and restore exact sentence/offset/chapter/voice.
    @MainActor
    func testResumeRecordSurvivesSimulatedRelaunchDecode() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("resume-relaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let clipID = UUID()
        let text = "First sentence. Second sentence. Third sentence. Fourth sentence."
        let key = GenerationStorage.liveReaderIdentity(
            clipID: clipID, chapterIndex: 4, text: text)

        let store = ReaderResumeStore(fileURL: file)
        let record = ReaderResumeRecord(
            sessionKey: key,
            clipID: clipID,
            chapterIndex: 4,
            title: "Book — Chapter 5",
            textHash: GenerationStorage.textHash(text),
            sentenceCount: 4,
            sentenceIndex: 2,
            offsetSeconds: 1.75,
            finished: false,
            settings: ReaderResumeSettings(
                settings: resumeSettings(), playbackRate: 1.5)
        )
        XCTAssertTrue(store.save(record))

        // Relaunch: no in-memory backing, decode from disk only.
        ReaderResumeStore.resetSharedBackingForTesting(fileURL: file)
        let relaunched = ReaderResumeStore(fileURL: file)
        let decoded = try XCTUnwrap(relaunched.record(for: key))
        XCTAssertEqual(decoded.clipID, clipID)
        XCTAssertEqual(decoded.chapterIndex, 4)
        XCTAssertEqual(decoded.sentenceIndex, 2)
        XCTAssertEqual(decoded.offsetSeconds, 1.75, accuracy: 0.001)
        XCTAssertFalse(decoded.finished)
        XCTAssertEqual(relaunched.lastRecord?.sessionKey, key)

        let position = try XCTUnwrap(decoded.validatedPosition(
            textHash: GenerationStorage.textHash(text), sentenceCount: 4))
        XCTAssertEqual(position.sentenceIndex, 2)
        XCTAssertEqual(position.offsetSeconds, 1.75, accuracy: 0.001)

        // Exact voice/settings, incl. second voice + rate, and the
        // same snapshot promoted to the global default.
        let resolved = try XCTUnwrap(decoded.settings.resolvedSettings(
            presetVoices: PresetVoices.all, clonedVoices: []))
        XCTAssertEqual(resolved.settings.voice.presetID,
                       PresetVoices.all[2].presetID)
        XCTAssertEqual(resolved.settings.secondVoice.presetID,
                       PresetVoices.all[3].presetID)
        XCTAssertEqual(resolved.settings.controls.speed, 1.25, accuracy: 0.001)
        XCTAssertEqual(resolved.settings.controls.pitchSemitones, 2, accuracy: 0.001)
        XCTAssertEqual(resolved.settings.expressiveness, .expressive)
        XCTAssertTrue(resolved.settings.dialogue)
        XCTAssertEqual(resolved.playbackRate, 1.5, accuracy: 0.001)
        XCTAssertEqual(relaunched.globalDefaultSettings?.voiceKey,
                       PresetVoices.all[2].presetID)
        XCTAssertNotNil(relaunched.globalDefaultUpdatedAt)
    }

    /// Player writes the record itself on sentence change, seek,
    /// pause, settings and rate change — with no view on screen
    /// (minimised/backgrounded playback) and no clean exit.
    @MainActor
    func testPlayerPersistsResumeOnSentencePauseSettingsAndRate() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("resume-player-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let clipID = UUID()
        let text = "First sentence. Second sentence. Third sentence."
        let key = GenerationStorage.liveReaderIdentity(
            clipID: clipID, chapterIndex: 1, text: text)
        let store = ReaderResumeStore(fileURL: file)

        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: text,
            settings: area3Settings(),
            currentIndex: 0,
            persistenceIdentity: key,
            resumeStore: store,
            chapterContext: .init(clipID: clipID, chapterIndex: 1, chapterCount: 3)
        )
        // Sentence advance alone (no view, no pause, no exit).
        player.advanceAfterSentence(0)
        XCTAssertEqual(store.record(for: key)?.sentenceIndex, 1)

        // Voice/settings change persists immediately, exact.
        player.applySettings(resumeSettings())
        var saved = try XCTUnwrap(store.record(for: key))
        XCTAssertEqual(saved.settings.voiceKey, PresetVoices.all[2].presetID)
        XCTAssertEqual(saved.settings.secondVoiceKey, PresetVoices.all[3].presetID)
        XCTAssertEqual(saved.sentenceIndex, 1)

        // Seek with offset, then pause: offset is exact.
        player.seek(toSentence: 2, offset: 0.4, autoplay: false)
        player.pause()
        saved = try XCTUnwrap(store.record(for: key))
        XCTAssertEqual(saved.sentenceIndex, 2)
        XCTAssertEqual(saved.offsetSeconds, 0.4, accuracy: 0.001)
        XCTAssertEqual(saved.chapterIndex, 1)
        XCTAssertEqual(saved.clipID, clipID)

        // Playback rate persists too.
        player.playbackRate = 1.75
        saved = try XCTUnwrap(store.record(for: key))
        XCTAssertEqual(saved.settings.playbackRate, 1.75, accuracy: 0.001)

        // Background snapshot keeps the same exact state.
        player.persistResumeStateForBackground()
        saved = try XCTUnwrap(store.record(for: key))
        XCTAssertEqual(saved.sentenceIndex, 2)
        XCTAssertEqual(saved.offsetSeconds, 0.4, accuracy: 0.001)

        // Simulated relaunch decode of what the player wrote.
        ReaderResumeStore.resetSharedBackingForTesting(fileURL: file)
        let relaunched = ReaderResumeStore(fileURL: file)
        let decoded = try XCTUnwrap(relaunched.record(for: key))
        XCTAssertEqual(decoded.sentenceIndex, 2)
        XCTAssertEqual(decoded.settings.voiceKey, PresetVoices.all[2].presetID)
    }

    /// Changed text / finished session / deleted voice invalidate
    /// the saved position or settings instead of restoring wrongly.
    @MainActor
    func testResumeInvalidationForChangedTextFinishedAndDeletedVoice() throws {
        let text = "First sentence. Second sentence."
        let record = ReaderResumeRecord(
            sessionKey: "clip-ch0",
            clipID: UUID(),
            chapterIndex: 0,
            title: "Book",
            textHash: GenerationStorage.textHash(text),
            sentenceCount: 2,
            sentenceIndex: 1,
            offsetSeconds: 0.5,
            finished: false,
            settings: ReaderResumeSettings(
                settings: resumeSettings(), playbackRate: 1)
        )
        // Edited/re-OCR'd text: position invalid.
        XCTAssertNil(record.validatedPosition(
            textHash: GenerationStorage.textHash("Edited text. Entirely new."),
            sentenceCount: 2))
        // Sentence split changed: position invalid.
        XCTAssertNil(record.validatedPosition(
            textHash: GenerationStorage.textHash(text), sentenceCount: 3))
        // Finished: no resume position (settings may still apply).
        var finished = record
        finished.finished = true
        XCTAssertNil(finished.validatedPosition(
            textHash: GenerationStorage.textHash(text), sentenceCount: 2))
        // Out-of-range sentence clamps instead of crashing.
        var outOfRange = record
        outOfRange.sentenceIndex = 99
        XCTAssertEqual(outOfRange.validatedPosition(
            textHash: GenerationStorage.textHash(text),
            sentenceCount: 2)?.sentenceIndex, 1)

        // Deleted cloned voice: whole snapshot invalid.
        let deletedClone = VoiceProfile(
            id: UUID(), name: "Gone", kind: .cloned,
            referenceFilename: "gone.wav")
        let cloneSettings = ReaderResumeSettings(
            voice: deletedClone,
            secondVoice: PresetVoices.all[1])
        XCTAssertNil(cloneSettings.resolvedSettings(
            presetVoices: PresetVoices.all, clonedVoices: []))
        // Same clone still present: resolves to the live profile.
        let liveClone = VoiceProfile(
            id: deletedClone.id, name: "Gone", kind: .cloned,
            referenceFilename: "gone-v2.wav")
        let resolved = try XCTUnwrap(cloneSettings.resolvedSettings(
            presetVoices: PresetVoices.all, clonedVoices: [liveClone]))
        XCTAssertEqual(resolved.settings.voice.referenceFilename, "gone-v2.wav")
    }

    /// Per-session records are independent; the global default is
    /// the last played session's settings; explicit settings
    /// updates preserve the saved position.
    @MainActor
    func testResumePerSessionAndGlobalDefault() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("resume-sessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("reader-resume-state.json")
        let store = ReaderResumeStore(fileURL: file)

        func makeRecord(key: String, sentence: Int, voiceIndex: Int) -> ReaderResumeRecord {
            ReaderResumeRecord(
                sessionKey: key, clipID: nil, chapterIndex: nil, title: key,
                textHash: "hash-\(key)", sentenceCount: 10,
                sentenceIndex: sentence, offsetSeconds: 0, finished: false,
                settings: ReaderResumeSettings(
                    settings: resumeSettings(voiceIndex: voiceIndex),
                    playbackRate: 1))
        }
        XCTAssertTrue(store.save(makeRecord(key: "book-a", sentence: 3, voiceIndex: 2)))
        XCTAssertTrue(store.save(makeRecord(key: "book-b", sentence: 7, voiceIndex: 4)))
        XCTAssertEqual(store.record(for: "book-a")?.sentenceIndex, 3)
        XCTAssertEqual(store.record(for: "book-b")?.sentenceIndex, 7)
        XCTAssertEqual(store.globalDefaultSettings?.voiceKey,
                       PresetVoices.all[4].presetID)
        XCTAssertEqual(store.lastRecord?.sessionKey, "book-b")

        // Explicit settings intent preserves position.
        XCTAssertTrue(store.updateSettings(
            sessionKey: "book-a",
            settings: ReaderResumeSettings(
                settings: resumeSettings(voiceIndex: 5), playbackRate: 2)))
        XCTAssertEqual(store.record(for: "book-a")?.sentenceIndex, 3)
        XCTAssertEqual(store.record(for: "book-a")?.settings.voiceKey,
                       PresetVoices.all[5].presetID)
        XCTAssertEqual(store.globalDefaultSettings?.voiceKey,
                       PresetVoices.all[5].presetID)

        // Legacy PR #105 embedded-profile JSON still decodes
        // (identity-only shim onto canonical voice keys).
        let legacy = """
        {"sessionKey":"x","textHash":"h","settings":\
        {"voice":{"id":"11111111-1111-1111-1111-111111111111","name":"Alba",\
        "kind":"preset","presetID":"alba"}}}
        """
        let legacyRecord = try JSONDecoder().decode(
            ReaderResumeRecord.self, from: Data(legacy.utf8))
        XCTAssertEqual(legacyRecord.sentenceIndex, 0)
        XCTAssertEqual(legacyRecord.settings.secondVoiceKey, "alba")
        XCTAssertEqual(legacyRecord.settings.playbackRate, 1)
    }

    // MARK: - Matrix fixes (2027-01-01): transport/generation/sleep/share

    /// Pause keeps already-requested generation but never
    /// resurrects it after cancelGeneration; resume, seek and
    /// voice change are the re-request paths.
    @MainActor
    func testPauseDoesNotResurrectCancelledGeneration() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 0, readyIndices: [0, 1, 2])
        player.simulateBufferingForTesting()
        player.pause()
        XCTAssertTrue(player.isGenerationRequested,
                      "pause keeps already-requested generation")
        player.cancelGeneration()
        XCTAssertFalse(player.isGenerationRequested)

        player.resume()
        XCTAssertTrue(player.isGenerationRequested, "resume re-requests generation")
        player.cancelGeneration()
        XCTAssertFalse(player.isGenerationRequested)
        XCTAssertFalse(player.isPlaybackRequested,
                       "cancel while buffering converts to a real pause")

        player.seekPreservingPlayState(toSentence: 2)
        XCTAssertTrue(player.isGenerationRequested, "seek re-requests generation")
        XCTAssertFalse(player.isPlaybackRequested)
        player.cancelGeneration()
        XCTAssertFalse(player.isGenerationRequested)

        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertTrue(player.isGenerationRequested, "voice change re-requests generation")

        // Audible playback, generation cancelled, then pause:
        // pause alone must not restart generation.
        let audible = LiveReaderPlayer()
        audible.loadSentencesForTesting(["One.", "Two."])
        audible.cancelGeneration()
        XCTAssertTrue(audible.isPlaying, "cancel does not cut audible playback")
        audible.pause()
        XCTAssertFalse(audible.isPlaybackRequested)
        XCTAssertFalse(audible.isGenerationRequested,
                       "pause after cancel must not resurrect generation")
    }

    /// An explicit pause during an interruption wins over
    /// auto-resume; without it, interruption-end still resumes.
    @MainActor
    func testExplicitPauseDuringInterruptionClearsResumeFlag() {
        AudioOwnership.shared.resetForTesting()
        defer { AudioOwnership.shared.resetForTesting() }
        AudioOwnership.shared.claim(.liveReader)
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: area3Settings(), currentIndex: 0, readyIndices: [0, 1])
        player.simulateBufferingForTesting()
        player.handleAudioInterruptionBegan()
        XCTAssertTrue(player.wasPlayingBeforeInterruptionForTesting)
        XCTAssertFalse(player.isPlaybackRequested)

        player.pause()
        XCTAssertFalse(player.wasPlayingBeforeInterruptionForTesting,
                       "explicit pause clears interruption resume")
        player.handleAudioInterruptionEnded(shouldResume: true)
        XCTAssertFalse(player.isPlaybackRequested,
                       "no auto-resume after explicit pause")

        player.simulateBufferingForTesting()
        player.handleAudioInterruptionBegan()
        XCTAssertTrue(player.wasPlayingBeforeInterruptionForTesting)
        player.handleAudioInterruptionEnded(shouldResume: true)
        XCTAssertTrue(player.isPlaybackRequested,
                      "interruption-end resumes when user did not pause")
        player.pause()
    }

    /// Sleep time counts while buffering (play intent on), not
    /// only while audible; paused banking is covered by
    /// testSleepTimerPauseAware.
    @MainActor
    func testSleepTimerExpiresWhileBuffering() async {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: area3Settings(), currentIndex: 0)
        player.simulateBufferingForTesting()
        player.setSleepTimer(remainingSeconds: 0.2)
        let expired = expectation(description: "sleep expiry while buffering")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            expired.fulfill()
        }
        await fulfillment(of: [expired], timeout: 2)
        XCTAssertFalse(player.isPlaybackRequested,
                       "sleep timer expires while buffering")
        XCTAssertFalse(player.isBuffering)
        XCTAssertNil(player.sleepRemainingSeconds)
        XCTAssertFalse(player.isSleepTimerActive)
    }

    /// Remote rate above the offline cap clamps the stored rate.
    @MainActor
    func testRemoteRateClampsStoredRateOffline() {
        let player = LiveReaderPlayer()
        player.configureOfflineSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: area3Settings(), currentIndex: 0)
        XCTAssertTrue(player.handleRemoteCommand(.changeRate(3.5)))
        XCTAssertEqual(player.playbackRate, 2.0, accuracy: 0.001,
                       "offline stored rate clamps to 2x")
        XCTAssertTrue(player.handleRemoteCommand(.changeRate(1.25)))
        XCTAssertEqual(player.playbackRate, 1.25, accuracy: 0.001)
        XCTAssertTrue(player.handleRemoteCommand(.changeRate(.nan)))
        XCTAssertEqual(player.playbackRate, 1.0, accuracy: 0.001)
    }

    /// Empty-text saved audio: pause/resume/remote key off the
    /// offline player, not the (empty) sentence list.
    @MainActor
    func testEmptyTextOfflineTransportPauseResumeRemote() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["POCKETVOICE_HEADLESS_CODEC_SKIP"] == "1", "headless HAL hang on Codemagic (#39 restart); still runs on GitHub CI")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("empty-offline-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        func le32(_ value: UInt32) -> Data {
            var little = value.littleEndian
            return Data(bytes: &little, count: 4)
        }
        func le16(_ value: UInt16) -> Data {
            var little = value.littleEndian
            return Data(bytes: &little, count: 2)
        }
        let dataBytes = 8_000 * 2 * 2
        var wav = Data("RIFF".utf8)
        wav.append(le32(UInt32(36 + dataBytes)))
        wav.append(Data("WAVEfmt ".utf8))
        wav.append(le32(16))
        wav.append(le16(1))
        wav.append(le16(1))
        wav.append(le32(8_000))
        wav.append(le32(16_000))
        wav.append(le16(2))
        wav.append(le16(16))
        wav.append(Data("data".utf8))
        wav.append(le32(UInt32(dataBytes)))
        wav.append(Data(count: dataBytes))
        try wav.write(to: url)

        let player = LiveReaderPlayer()
        try player.configureEmptyOfflineSessionForTesting(
            url: url, settings: area3Settings())
        XCTAssertTrue(player.sentences.isEmpty)
        XCTAssertTrue(player.isPlaybackRequested)

        player.pause()
        XCTAssertFalse(player.isPlaybackRequested,
                       "pause works with no sentences")
        XCTAssertFalse(player.isPlaying)

        XCTAssertTrue(player.handleRemoteCommand(.play))
        XCTAssertTrue(player.isPlaybackRequested,
                      "remote play resumes empty-text offline")
        XCTAssertTrue(player.handleRemoteCommand(.pause))
        XCTAssertFalse(player.isPlaybackRequested)

        player.resume()
        XCTAssertTrue(player.isPlaybackRequested,
                      "resume works with no sentences")
        player.pause()
        player.stop()
    }

    /// Sentence gap: the current sentence has not started, so a
    /// voice or pronunciation change discards its mid-generated
    /// audio, and share never offers the stale file.
    @MainActor
    func testSentenceGapMidGeneratedCurrentDiscardedAndShareGuard() {
        let stale = FileManager.default.temporaryDirectory
            .appendingPathComponent("stale-sentence-\(UUID().uuidString).wav")
        // Share guard requires the ready file to exist on disk.
        try? Data([0]).write(to: stale)
        defer { try? FileManager.default.removeItem(at: stale) }

        let ready = LiveReaderPlayer()
        ready.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 1)
        ready.setSentenceFileForTesting(index: 1, url: stale)
        XCTAssertEqual(ready.currentSentenceAudioURL(), stale,
                       "ready current sentence is shareable")

        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 2])
        player.setSentenceFileForTesting(index: 1, url: stale)
        player.simulateGeneratingForTesting(index: 1)
        XCTAssertNil(player.currentSentenceAudioURL(),
                     "generating current sentence is not shareable")
        player.simulateSentenceGapForTesting()
        XCTAssertTrue(player.isPlaying, "gap keeps isPlaying true")
        var updated = area3Settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertEqual(player.states[1], .pending,
                       "gap mid-generated current discarded on voice change")
        XCTAssertEqual(player.states[2], .pending)
        XCTAssertEqual(player.appliesFromIndex, 1)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.playbackState, .buffering)
        XCTAssertNil(player.currentSentenceAudioURL(),
                     "discarded sentence file cleared from share")
        player.pause()

        let pron = LiveReaderPlayer()
        pron.configureLiveSessionForTesting(
            text: "First sentence. The zebra sleeps. Third sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 2])
        pron.setSentenceFileForTesting(index: 1, url: stale)
        pron.simulateGeneratingForTesting(index: 1)
        pron.simulateSentenceGapForTesting()
        let invalidated = pron.invalidateUnplayedSentences(containingWords: ["zebra"])
        XCTAssertEqual(invalidated, [1],
                       "gap mid-generated current discarded on pronunciation change")
        XCTAssertEqual(pron.states[1], .pending)
        XCTAssertFalse(pron.isPlaying)
        XCTAssertNil(pron.currentSentenceAudioURL())
        pron.pause()
    }

    // MARK: - Matrix exceptions B: chapter-gap/OCR pending advance

    /// Chapter finish parks a pending advance with intent preserved
    /// (buffering): explicit pause during gap/OCR cancels autoplay,
    /// toggle/resume re-arm it, and neither replays the last sentence.
    @MainActor
    func testChapterGapPendingAdvancePauseToggleResume() {
        let player = LiveReaderPlayer()
        let bookID = UUID()
        var advanced = false
        player.onChapterFinished = { advanced = true }
        player.loadSentencesForTesting(
            ["Only sentence in chapter 1."],
            chapterContext: .init(clipID: bookID, chapterIndex: 0, chapterCount: 3))
        player.advanceAfterSentence(0)
        XCTAssertTrue(advanced)
        XCTAssertFalse(player.isFinished)
        XCTAssertEqual(player.pendingChapterAdvance?.toChapterIndex, 1)
        XCTAssertEqual(player.pendingChapterAdvance?.autoplay, true)
        XCTAssertTrue(player.isPlaybackRequested, "intent preserved across gap/OCR")
        XCTAssertEqual(player.playbackState, .buffering)
        XCTAssertTrue(player.showsPauseAffordance)

        // Explicit pause during the wait wins over autoplay.
        player.pause()
        XCTAssertEqual(player.pendingChapterAdvance?.autoplay, false)
        XCTAssertFalse(player.isPlaybackRequested)
        XCTAssertEqual(player.playbackState, .paused)
        XCTAssertEqual(player.currentIndex, 0, "pause must not restart the chapter")

        // Toggle re-arms autoplay for the pending chapter.
        player.togglePlayPause()
        XCTAssertEqual(player.pendingChapterAdvance?.autoplay, true)
        XCTAssertTrue(player.isPlaybackRequested)
        XCTAssertEqual(player.playbackState, .buffering)

        // Toggle again pauses the pending advance (not replay).
        player.togglePlayPause()
        XCTAssertEqual(player.pendingChapterAdvance?.autoplay, false)
        XCTAssertFalse(player.isFinished)

        // Remote pause/play follow the same pending state.
        player.resume()
        XCTAssertEqual(player.pendingChapterAdvance?.autoplay, true)
        XCTAssertTrue(player.handleRemoteCommand(.pause))
        XCTAssertEqual(player.pendingChapterAdvance?.autoplay, false)
        XCTAssertTrue(player.handleRemoteCommand(.play))
        XCTAssertEqual(player.pendingChapterAdvance?.autoplay, true)
        XCTAssertEqual(player.currentIndex, 0)
    }

    /// Seeking back into the finished chapter supersedes the pending
    /// advance; sleep-at-chapter-end parks it paused.
    @MainActor
    func testChapterGapSeekSupersedesAndSleepParksPaused() {
        let player = LiveReaderPlayer()
        let bookID = UUID()
        player.onChapterFinished = {}
        // Single-sentence chapter: loadSentencesForTesting sets
        // currentIndex = 0, so advancing after index 1 would be a
        // stale-index no-op and never park a pending advance.
        player.loadSentencesForTesting(
            ["One."],
            chapterContext: .init(clipID: bookID, chapterIndex: 0, chapterCount: 2))
        player.advanceAfterSentence(0)
        XCTAssertNotNil(player.pendingChapterAdvance)
        player.seek(toSentence: 0, autoplay: false)
        XCTAssertNil(player.pendingChapterAdvance, "seek back wins over auto-advance")
        XCTAssertFalse(player.isPlaybackRequested)

        player.loadSentencesForTesting(
            ["Final sentence."],
            chapterContext: .init(clipID: bookID, chapterIndex: 0, chapterCount: 2))
        player.setSleepTimer(stopAtSentence: 1)
        player.advanceAfterSentence(0)
        XCTAssertEqual(player.pendingChapterAdvance?.toChapterIndex, 1)
        XCTAssertEqual(player.pendingChapterAdvance?.autoplay, false,
                       "sleep boundary parks the advance paused")
        XCTAssertFalse(player.isPlaybackRequested)
        player.resume()
        XCTAssertEqual(player.pendingChapterAdvance?.autoplay, true,
                       "resume continues into next chapter, not a replay")
    }

    // MARK: - Matrix exceptions B: pronunciation/language snapshot

    /// External pronunciation/language change mid-session reconciles
    /// at the next boundary: ready lookahead + mid-generated current
    /// regenerate, played/ready current finish under the old snapshot,
    /// and reconciliation is idempotent under the new snapshot.
    @MainActor
    func testExternalPronunciationLanguageChangeReconcilesUnplayedOnly() {
        let player = LiveReaderPlayer()
        player.generationInputSnapshotOverrideForTesting =
            .init(languageRaw: "en", spokenTextTag: "pron-v1")
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence. Fourth sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 1, 2, 3])
        XCTAssertEqual(player.generationInputSnapshotForTesting?.spokenTextTag, "pron-v1")
        XCTAssertFalse(player.reconcileExternalGenerationInputsIfNeeded(),
                       "unchanged inputs reconcile to nothing")

        // External edit (Settings/Voices) + language switch.
        player.generationInputSnapshotOverrideForTesting =
            .init(languageRaw: "hi", spokenTextTag: "pron-v2")
        XCTAssertTrue(player.reconcileExternalGenerationInputsIfNeeded())
        XCTAssertEqual(player.states[0], .ready(duration: 1.0), "played untouched")
        XCTAssertEqual(player.states[1], .ready(duration: 1.0),
                       "ready current finishes under old snapshot")
        XCTAssertEqual(player.states[2], .pending, "ready lookahead regenerates")
        XCTAssertEqual(player.states[3], .pending)
        XCTAssertEqual(player.generationInputSnapshotForTesting?.languageRaw, "hi")
        XCTAssertFalse(player.reconcileExternalGenerationInputsIfNeeded(),
                       "new snapshot is stable; no repeated invalidation")

        // Mid-generated (buffering, unplayed) current is discarded.
        let buffering = LiveReaderPlayer()
        buffering.generationInputSnapshotOverrideForTesting =
            .init(languageRaw: "en", spokenTextTag: "pron-v1")
        buffering.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: area3Settings(), currentIndex: 1, readyIndices: [0, 2])
        buffering.simulateGeneratingForTesting(index: 1)
        buffering.generationInputSnapshotOverrideForTesting =
            .init(languageRaw: "en", spokenTextTag: "pron-v2")
        XCTAssertTrue(buffering.reconcileExternalGenerationInputsIfNeeded())
        XCTAssertEqual(buffering.states[1], .pending,
                       "mid-generated current regenerates under new snapshot")
        XCTAssertEqual(buffering.states[2], .pending)
        XCTAssertTrue(buffering.isPlaybackRequested, "buffering intent preserved")
        buffering.pause()
    }
}

/// PR #116 matrix fixes (F1-F4, F18, M5): reader generation identity.
final class Matrix116ReaderTests: XCTestCase {
    private func settings(voiceIndex: Int = 0) -> LiveReaderSettings {
        LiveReaderSettings(
            voice: PresetVoices.all[voiceIndex],
            secondVoice: PresetVoices.all[1],
            controls: VoiceControls(speed: 1.0, pitchSemitones: 0),
            expressiveness: .natural,
            dialogue: false
        )
    }

    /// F4: ready-but-never-heard current sentence regenerates on
    /// voice change instead of playing in the old voice.
    @MainActor
    func testReadyNeverHeardCurrentRegeneratesOnVoiceChange() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence.",
            settings: settings(), currentIndex: 1, heardIndices: [0])
        var updated = settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertEqual(player.states[0], .ready(duration: 1.0), "heard sentence untouched")
        XCTAssertEqual(player.states[1], .pending, "never-heard current regenerates")
        XCTAssertEqual(player.states[2], .pending)
    }

    /// F1/F2: after a voice change, seeking back to an old-voice
    /// sentence invalidates it; mixed-version assembly is not
    /// "all generated with current settings".
    @MainActor
    func testSeekBackAfterVoiceChangeRegeneratesOldSentences() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence. Fourth sentence.",
            settings: settings(), currentIndex: 2)
        XCTAssertTrue(player.allGeneratedWithCurrentSettings)
        var updated = settings()
        updated.voice = PresetVoices.all[2]
        player.applySettings(updated)
        XCTAssertFalse(player.allGeneratedWithCurrentSettings,
                       "mixed old/new voice must not promote (F2)")
        player.seek(toSentence: 0, autoplay: false)
        XCTAssertEqual(player.states[0], .pending,
                       "seek-back target regenerates in current voice (F1)")
        XCTAssertEqual(player.states[1], .pending)
    }

    /// F3: announcement re-arms after invalidation/suppression lift.
    @MainActor
    func testAllGeneratedAnnouncementRefiresAfterReset() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: settings(), currentIndex: 0)
        var announcements = 0
        player.onAllGenerated = { announcements += 1 }
        player.resetAllGeneratedAnnouncement()
        XCTAssertEqual(announcements, 1)
        player.resetAllGeneratedAnnouncement()
        XCTAssertEqual(announcements, 2, "re-armed announcement fires again")
    }

    /// F18: sparse chapter identities advance by identity, not +1.
    func testSparseChapterAdvanceIdentity() {
        let indices = [0, 2, 5]
        XCTAssertEqual(LiveReaderPlayer.nextChapterIdentity(after: 0, in: indices), 2)
        XCTAssertEqual(LiveReaderPlayer.nextChapterIdentity(after: 2, in: indices), 5)
        XCTAssertNil(LiveReaderPlayer.nextChapterIdentity(after: 5, in: indices))
        XCTAssertEqual(LiveReaderPlayer.previousChapterIdentity(before: 5, in: indices), 2)
        XCTAssertNil(LiveReaderPlayer.previousChapterIdentity(before: 0, in: indices))
    }

    /// M5: seeking to/past the sleep stop parks paused immediately.
    @MainActor
    func testSeekPastSleepStopParksPaused() {
        let player = LiveReaderPlayer()
        player.configureLiveSessionForTesting(
            text: "First sentence. Second sentence. Third sentence. Fourth sentence.",
            settings: settings(), currentIndex: 0)
        player.setSleepTimer(stopAtSentence: 2)
        XCTAssertEqual(player.sleepStopAtSentence, 2)
        player.seek(toSentence: 3, autoplay: true)
        XCTAssertNil(player.sleepStopAtSentence)
        XCTAssertFalse(player.isPlaybackRequested,
                       "seek past sleep stop must not keep playing")
    }

    /// F14: preview pauses a buffering reader + playing stream;
    /// preview-end resumes the stream and defers the reader behind
    /// it. Natural stream end resumes the reader exactly once;
    /// explicit stream pause/stop parks it; a stream ending under
    /// a new preview stays pending for that preview's restore.
    @MainActor
    func testPreviewRestoreReaderBufferingAndStreamBoth() {
        AudioOwnership.shared.resetForTesting()
        defer { AudioOwnership.shared.resetForTesting() }
        var policy = DeferredReaderResumePolicy()
        // Nothing armed: stream events are inert.
        XCTAssertEqual(
            policy.streamEnded(reason: .natural, previewActive: false,
                               hasReaderSession: true, readerWantsPlayback: true),
            .none)
        // Explicit pause wins and parks; later natural end must
        // not resurrect the reader.
        policy.arm()
        XCTAssertEqual(policy.explicitStreamPause(), .parkReader)
        XCTAssertEqual(
            policy.streamEnded(reason: .natural, previewActive: false,
                               hasReaderSession: true, readerWantsPlayback: true),
            .none)
        // Stream ends under a new preview: keep pending, then the
        // natural-end resume fires exactly once (no double-resume).
        policy.arm()
        XCTAssertEqual(
            policy.streamEnded(reason: .natural, previewActive: true,
                               hasReaderSession: true, readerWantsPlayback: true),
            .keepPending)
        XCTAssertTrue(policy.isPending)
        XCTAssertEqual(
            policy.streamEnded(reason: .natural, previewActive: false,
                               hasReaderSession: true, readerWantsPlayback: true),
            .resumeReader)
        XCTAssertEqual(
            policy.streamEnded(reason: .natural, previewActive: false,
                               hasReaderSession: true, readerWantsPlayback: true),
            .none)
        // Explicit stop / supersede / system stop park, never resume.
        for reason in [LiveStreamPlayer.EndReason.explicitStop, .superseded, .systemStop] {
            policy.arm()
            XCTAssertEqual(
                policy.streamEnded(reason: reason, previewActive: false,
                                   hasReaderSession: true, readerWantsPlayback: true),
                .parkReader)
        }
        // Reader deleted or explicitly paused meanwhile: consume
        // silently instead of resuming/parking a dead session.
        policy.arm()
        XCTAssertEqual(
            policy.streamEnded(reason: .natural, previewActive: false,
                               hasReaderSession: false, readerWantsPlayback: false),
            .none)
        XCTAssertFalse(policy.isPending)
        // Preview supersede/cancel clears deferred intent.
        policy.arm()
        policy.clear()
        XCTAssertEqual(
            policy.streamEnded(reason: .natural, previewActive: false,
                               hasReaderSession: true, readerWantsPlayback: true),
            .none)

        // LiveStreamPlayer reports end/pause reasons faithfully.
        let stream = LiveStreamPlayer()
        var reasons: [LiveStreamPlayer.EndReason] = []
        stream.onPlaybackEnded = { reasons.append($0) }
        stream.configureBufferStateForTesting(
            isActive: true, isPaused: false, inFlightBuffers: 0, bufferedSamples: 0)
        stream.finishScheduling()
        XCTAssertEqual(reasons, [.natural], "played-out tail ends naturally, once")
        stream.configureBufferStateForTesting(
            isActive: true, isPaused: false, inFlightBuffers: 0, bufferedSamples: 0)
        stream.stop()
        XCTAssertEqual(reasons, [.natural, .explicitStop])
        stream.stop()
        XCTAssertEqual(reasons.count, 2, "inactive stop does not re-fire")
        var explicitPauses = 0
        stream.onExplicitlyPaused = { explicitPauses += 1 }
        stream.configureBufferStateForTesting(
            isActive: true, isPaused: false, inFlightBuffers: 0, bufferedSamples: 0)
        stream.pause(reason: .preview)
        stream.configureBufferStateForTesting(
            isActive: true, isPaused: false, inFlightBuffers: 0, bufferedSamples: 0)
        stream.pause(reason: .system)
        XCTAssertEqual(explicitPauses, 0, "preview/route pauses keep deferred intent")
        stream.configureBufferStateForTesting(
            isActive: true, isPaused: false, inFlightBuffers: 0, bufferedSamples: 0)
        stream.pause()
        XCTAssertEqual(explicitPauses, 1)

        // Reader side: deferred intent parks and resumes as
        // buffering intent without needing audible playback.
        let reader = LiveReaderPlayer()
        reader.configureLiveSessionForTesting(
            text: "First sentence. Second sentence.",
            settings: settings(), currentIndex: 0)
        reader.restoreBufferingIntentAfterPreview()
        XCTAssertTrue(reader.isPlaybackRequested)
        reader.parkDeferredIntentAfterStreamEnd()
        XCTAssertFalse(reader.isPlaybackRequested,
                       "parked reader cannot auto-play when generation lands")
        XCTAssertFalse(reader.isBuffering)
        _ = AudioOwnership.shared.release(
            .liveStream, deactivateSession: false, clearNowPlaying: false)
        _ = AudioOwnership.shared.release(
            .liveReader, deactivateSession: false, clearNowPlaying: false)
        reader.resumeDeferredAfterStreamEnd()
        XCTAssertTrue(reader.isPlaybackRequested)
        XCTAssertTrue(reader.isBuffering)
        XCTAssertEqual(AudioOwnership.shared.activeOwner, .liveReader,
                       "deferred resume claims ownership/Now Playing")
        reader.stop(deactivateSession: false)
        _ = AudioOwnership.shared.release(
            .liveReader, deactivateSession: false, clearNowPlaying: false)
    }
}
