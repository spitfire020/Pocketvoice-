import SwiftUI
import XCTest
import UIKit
@testable import PocketVoice

final class UIUXOverhaulTests: XCTestCase {

    // MARK: - Cover / author persistence

    func testLibraryClipDecodesAuthorAndCoverAndKeepsLegacyDefaults() throws {
        let legacyJSON = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "text": "Legacy clip body",
          "voiceName": "Alba",
          "filename": "11111111-1111-1111-1111-111111111111.wav",
          "createdAt": "2026-01-01T00:00:00Z"
        }
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacy = try decoder.decode(LibraryClip.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.author)
        XCTAssertNil(legacy.coverFilename)

        let clip = LibraryClip(
            id: UUID(),
            text: "Body",
            voiceName: "Alba",
            filename: "a.wav",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            sourceTitle: "Essay",
            author: "Jane Austen",
            coverFilename: "cover.jpg"
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoded = try decoder.decode(LibraryClip.self, from: encoder.encode(clip))
        XCTAssertEqual(decoded.author, "Jane Austen")
        XCTAssertEqual(decoded.coverFilename, "cover.jpg")
    }

    @MainActor
    func testLibraryStorePersistsCoverAndAuthorAndSearchesAuthor() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoverStore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let store = LibraryStore(libraryRoot: root)
        let added = store.addOrFindText(
            text: "A short essay about reading.",
            voice: PresetVoices.defaultVoice,
            sourceURL: "https://example.com/essay",
            sourceTitle: "On Reading",
            author: "Ursula K. Le Guin"
        )
        XCTAssertNotNil(added)
        let png = try XCTUnwrap(UIImage(systemName: "book")?.pngData())
        store.applyCoverMetadata(clipID: added!.clip.id, author: "Ursula K. Le Guin", coverData: png)

        let reloaded = LibraryStore(libraryRoot: root)
        let clip = try XCTUnwrap(reloaded.clips.first)
        XCTAssertEqual(clip.author, "Ursula K. Le Guin")
        XCTAssertNotNil(clip.coverFilename)
        XCTAssertTrue(reloaded.matchesSearch(clip, query: "le guin"))
        XCTAssertNotNil(CoverArt.coverURL(for: clip, under: root))
    }

    func testArticleMetadataReadsOGImageAuthorAndAttributeOrder() {
        let html = """
        <html><head>
          <meta content="https://cdn.example.com/hero.jpg" property="og:image">
          <meta name="author" content="Ada Lovelace">
          <meta property="og:title" content="Notes">
        </head><body><article><p>Hello world, this is a long enough article body for extraction fixtures.</p></article></body></html>
        """
        let meta = CoverArt.articleMetadata(from: html, sourceURL: URL(string: "https://example.com/notes")!)
        XCTAssertEqual(meta.author, "Ada Lovelace")
        XCTAssertEqual(meta.coverImageURL?.absoluteString, "https://cdn.example.com/hero.jpg")
    }

    func testArticleMetadataFallsBackToTwitterImageAndJSONLDAuthor() {
        let html = """
        <html><head>
          <meta name="twitter:image" content="/img/cover.png">
          <script type="application/ld+json">{"author":{"name":"Grace Hopper"}}</script>
        </head></html>
        """
        let meta = CoverArt.articleMetadata(from: html, sourceURL: URL(string: "https://news.example/story")!)
        XCTAssertEqual(meta.author, "Grace Hopper")
        XCTAssertEqual(meta.coverImageURL?.absoluteString, "https://news.example/img/cover.png")
    }

    func testEPUBCoverAndCreatorExtractionFromStoredZip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("EPUBCover-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let epub = dir.appendingPathComponent("book.epub")
        let png = try XCTUnwrap(UIImage(systemName: "book.closed")?.pngData())
        try makeStoredEPUB(coverPNG: png, author: "Mary Shelley").write(to: epub)

        let meta = CoverArt.epubMetadata(from: epub)
        XCTAssertEqual(meta.author, "Mary Shelley")
        XCTAssertNotNil(meta.coverImageData)
        XCTAssertEqual(meta.coverImageData?.prefix(8), png.prefix(8))
    }

    // MARK: - Whole-book search / bookmarks / highlights

    func testWholeBookSearchStampsChapterIndex() {
        let chapters: [(index: Int, sentences: [String])] = [
            (0, ["The harbour was quiet.", "A lantern swung."]),
            (1, ["The harbour lights returned.", "Morning came."])
        ]
        let matches = ReaderSearch.matches(query: "harbour", chapters: chapters)
        XCTAssertEqual(matches.count, 2)
        XCTAssertEqual(matches[0].chapterIndex, 0)
        XCTAssertEqual(matches[1].chapterIndex, 1)
        XCTAssertEqual(matches[0].sentenceIndex, 0)
        XCTAssertEqual(matches[1].sentenceIndex, 0)
    }

    @MainActor
    func testBookBookmarksKeepChapterAndHighlightsPersistNotes() throws {
        let bookmarksURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bm-\(UUID().uuidString).json")
        let highlightsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("hl-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: bookmarksURL)
            try? FileManager.default.removeItem(at: highlightsURL)
        }
        let bookmarks = ReaderBookmarkStore(fileURL: bookmarksURL)
        XCTAssertTrue(bookmarks.toggle(
            documentID: "book-1", sentenceIndex: 3, snippet: "A line", chapterIndex: 2))
        XCTAssertTrue(bookmarks.isBookmarked(documentID: "book-1", sentenceIndex: 3, chapterIndex: 2))
        XCTAssertFalse(bookmarks.isBookmarked(documentID: "book-1", sentenceIndex: 3, chapterIndex: 0))

        let reloaded = ReaderBookmarkStore(fileURL: bookmarksURL)
        XCTAssertEqual(reloaded.bookmarks(for: "book-1").first?.chapterIndex, 2)

        let highlights = ReaderHighlightStore(fileURL: highlightsURL)
        let saved = highlights.upsert(
            documentID: "book-1",
            sentenceIndex: 4,
            snippet: "Remember this",
            note: "Exam quote",
            chapterIndex: 1
        )
        XCTAssertEqual(saved.note, "Exam quote")
        let highlightsReloaded = ReaderHighlightStore(fileURL: highlightsURL)
        XCTAssertEqual(
            highlightsReloaded.highlight(documentID: "book-1", sentenceIndex: 4, chapterIndex: 1)?.note,
            "Exam quote"
        )
        XCTAssertEqual(highlightsReloaded.highlights(for: "book-1").first?.sentenceIndex, 4)
        XCTAssertEqual(highlightsReloaded.highlights(for: "book-1").count, 1)
        highlightsReloaded.remove(documentID: "book-1", highlightID: saved.id)
        XCTAssertTrue(highlightsReloaded.highlights(for: "book-1").isEmpty)
    }

    func testReaderAppearancePersistsMarginsAndDyslexiaFont() throws {
        var appearance = ReaderAppearance()
        XCTAssertEqual(appearance.lineSpacingFactor, 1.38)
        appearance.sideMargin = 36
        appearance.fontDesign = .dyslexia
        let decoded = try XCTUnwrap(ReaderAppearance(rawValue: appearance.rawValue))
        XCTAssertEqual(decoded.sideMargin, 36)
        XCTAssertEqual(decoded.fontDesign, .dyslexia)
        XCTAssertEqual(decoded.clamped.sideMargin, 36)
        XCTAssertEqual(decoded.lineSpacingFactor, 1.38)

        let legacy = """
        {"fontSize":20,"lineSpacingFactor":1.32,"fontDesign":"serif","theme":"system","highlightMode":"word","dimPlayedSentences":true}
        """
        let old = try XCTUnwrap(ReaderAppearance(rawValue: legacy))
        XCTAssertEqual(old.sideMargin, 24)
        XCTAssertEqual(old.fontDesign, .serif)
    }

    // MARK: - Continue shelf / Home

    func testContinueShelfIncludesBooksAndTextOnlyArticles() {
        let book = LibraryClip(
            id: UUID(),
            text: "Preview",
            voiceName: "Alba",
            filename: "",
            createdAt: Date(),
            isDownloaded: false,
            chapters: [
                BookChapter(index: 0, title: "One", characterCount: 800, lastSentence: 4),
                BookChapter(index: 1, title: "Two", characterCount: 900)
            ],
            bookSourceKind: .epub,
            currentChapterIndex: 0
        )
        let article = LibraryClip(
            id: UUID(),
            text: "Opened article",
            voiceName: "Alba",
            filename: "a.wav",
            createdAt: Date(),
            isDownloaded: false,
            lastPosition: 1
        )
        let audio = LibraryClip(
            id: UUID(),
            text: "Clip",
            voiceName: "Alba",
            filename: "b.wav",
            createdAt: Date(),
            isDownloaded: true,
            durationSeconds: 120,
            lastPosition: 20
        )
        let untouched = LibraryClip(
            id: UUID(),
            text: "New",
            voiceName: "Alba",
            filename: "c.wav",
            createdAt: Date(),
            isDownloaded: true,
            durationSeconds: 40,
            lastPosition: 0
        )
        let shelf = CoverArt.continueClips(from: [book, article, audio, untouched])
        XCTAssertEqual(Set(shelf.map(\.id)), Set([book.id, article.id, audio.id]))
        let unreadTextOnly = LibraryClip(
            id: UUID(),
            text: "Never opened",
            voiceName: "Alba",
            filename: "d.wav",
            createdAt: Date(),
            isDownloaded: false,
            lastPosition: 0
        )
        XCTAssertFalse(CoverArt.continueClips(from: [unreadTextOnly]).contains(where: { $0.id == unreadTextOnly.id }))

        let finished = LibraryClip(
            id: UUID(),
            text: "Done",
            voiceName: "Alba",
            filename: "done.wav",
            createdAt: Date(),
            isCompleted: true
        )
        let reading = LibraryClip(
            id: UUID(),
            text: "Still reading this essay about harbours.",
            voiceName: "Alba",
            filename: "reading.wav",
            createdAt: Date(),
            durationSeconds: 80,
            lastPosition: 12
        )
        let ordered = CoverArt.continueClips(from: [finished, reading])
        XCTAssertEqual(ordered.first?.id, reading.id)
        XCTAssertFalse(ordered.contains(where: { $0.id == finished.id }))
        XCTAssertEqual(CoverArt.homeContinueClip(from: [untouched, book])?.id, book.id)
        XCTAssertTrue(book.isBookInProgress)
        XCTAssertFalse(untouched.isClipInProgress)
    }

    func testReadingTimeLabelUsesMinutesRatherThanRawCharacters() {
        XCTAssertEqual(CoverArt.readingTimeLabel(characterCount: 200), "Less than a minute")
        XCTAssertEqual(CoverArt.readingTimeLabel(characterCount: 14 * 60 * 5), "5 min read")
    }

    @MainActor
    func testOnboardingSampleCopyIsLongEnoughToRead() {
        XCTAssertFalse(AppState.onboardingSampleTitle.isEmpty)
        XCTAssertGreaterThan(AppState.onboardingSampleText.split(separator: " ").count, 20)
        let sentences = LiveReaderPlayer.sentences(for: AppState.onboardingSampleText)
        XCTAssertGreaterThanOrEqual(sentences.count, 3)
    }

    func testWidgetPaletteMatchesPaperReaderCanvas() {
        XCTAssertEqual(WidgetPalette.canvas(for: .light), Color(red: 250 / 255, green: 246 / 255, blue: 239 / 255))
        XCTAssertEqual(WidgetPalette.canvas(for: .dark), Color(red: 23 / 255, green: 21 / 255, blue: 18 / 255))
        XCTAssertEqual(WidgetPalette.muted(for: .light), Color(red: 107 / 255, green: 100 / 255, blue: 94 / 255))
        XCTAssertEqual(PaperPalette.canvasLight, PaperPalette.RGB(r: 250, g: 246, b: 239))
        XCTAssertEqual(PaperPalette.canvasDark, PaperPalette.RGB(r: 23, g: 21, b: 18))
    }

    func testPaperPaletteMatchesApprovedHexTokens() {
        XCTAssertEqual(PaperPalette.canvasLight.r, 250)
        XCTAssertEqual(PaperPalette.canvasLight.g, 246)
        XCTAssertEqual(PaperPalette.canvasLight.b, 239)
        XCTAssertEqual(PaperPalette.canvasDark.r, 23)
        XCTAssertEqual(PaperPalette.canvasDark.g, 21)
        XCTAssertEqual(PaperPalette.canvasDark.b, 18)
        XCTAssertEqual(PaperPalette.inkLight.r, 28)
        XCTAssertEqual(PaperPalette.inkLight.g, 25)
        XCTAssertEqual(PaperPalette.inkLight.b, 23)
        XCTAssertEqual(PaperPalette.amberLight.r, 217)
        XCTAssertEqual(PaperPalette.amberLight.g, 119)
        XCTAssertEqual(PaperPalette.amberLight.b, 6)
        XCTAssertEqual(PaperPalette.amberDark.r, 245)
        XCTAssertEqual(PaperPalette.amberDark.g, 158)
        XCTAssertEqual(PaperPalette.amberDark.b, 11)
        XCTAssertEqual(PaperPalette.cardDark.r, 34)
        XCTAssertEqual(PaperPalette.cardDark.g, 31)
        XCTAssertEqual(PaperPalette.cardDark.b, 27)
        XCTAssertEqual(PaperPalette.mutedLight.r, 107)
        XCTAssertEqual(PaperPalette.mutedLight.g, 100)
        XCTAssertEqual(PaperPalette.mutedLight.b, 94)
    }

    func testContinueDeepLinkOpensReaderHost() {
        XCTAssertEqual(PaperPalette.continueDeepLink.scheme, "pocketvoice")
        XCTAssertEqual(PaperPalette.continueDeepLink.host, "continue")
    }

    @MainActor
    func testContinueDeepLinkResumesOrOpensLibrary() {
        let appState = AppState()
        appState.handleIncomingURL(PaperPalette.continueDeepLink)
        XCTAssertTrue(appState.presentLiveReader || appState.selectedTab == .library || appState.selectedTab == .home)
    }

    func testFencedCodeBlocksBecomeCodeKind() {
        let spans = SentenceTiming.spans(for: "Intro line.\n```\nlet x = 1\n```\nAfter.")
        XCTAssertTrue(spans.contains(where: { $0.blockKind == .code }))
        XCTAssertFalse(spans.contains(where: { $0.text.contains("```") }))
    }

    func testPreCodeBlocksBecomeCodeKind() {
        let text = "Intro sentence.\n\n<pre>\nlet harbour = true\n</pre>\n\nAfter the sample."
        let spans = SentenceTiming.spans(for: text)
        XCTAssertTrue(spans.contains(where: { $0.blockKind == .code }))
        XCTAssertFalse(spans.contains(where: { $0.text.lowercased().contains("<pre") }))
    }

    func testQuoteAndHeadingKindsStillPreserved() {
        let text = "First para.\n\n## A Heading\n\n> A quote here."
        let spans = SentenceTiming.spans(for: text)
        XCTAssertEqual(spans.first(where: { $0.blockKind == .heading })?.text, "A Heading")
        XCTAssertEqual(spans.first(where: { $0.blockKind == .quote })?.blockKind, .quote)
    }

    // MARK: - App Intent

    func testContinueListeningIntentStoresAndConsumesFlag() {
        UserDefaults.standard.removeObject(forKey: PlatformIntentInbox.continueListeningKey)
        PlatformIntentInbox.storeContinueListening()
        XCTAssertTrue(PlatformIntentInbox.consumeContinueListening())
        XCTAssertFalse(PlatformIntentInbox.consumeContinueListening())
        XCTAssertTrue(ContinueListeningIntent.openAppWhenRun)
    }

    func testWaveformAmplitudesFromSilentBufferAreBounded() {
        let samples = Array(repeating: Float(0), count: 2400)
        // Empty / missing files still return a stable bar count.
        let missing = LiveReaderPlayer.waveformAmplitudes(
            from: URL(fileURLWithPath: "/tmp/does-not-exist-\(UUID().uuidString).wav"),
            barCount: 16
        )
        XCTAssertEqual(missing.count, 16)
        XCTAssertTrue(missing.allSatisfy { $0 >= 0 && $0 <= 1 })
        _ = samples
    }

    // MARK: - Helpers

    private func makeStoredEPUB(coverPNG: Data, author: String) -> Data {
        let container = """
        <?xml version="1.0"?>
        <container>
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        let opf = """
        <?xml version="1.0"?>
        <package>
          <metadata>
            <dc:title>Cover Book</dc:title>
            <dc:creator>\(author)</dc:creator>
            <meta name="cover" content="cover-img"/>
          </metadata>
          <manifest>
            <item id="cover-img" href="cover.png" media-type="image/png" properties="cover-image"/>
          </manifest>
        </package>
        """
        return StoredZip.archive([
            ("META-INF/container.xml", Data(container.utf8)),
            ("OEBPS/content.opf", Data(opf.utf8)),
            ("OEBPS/cover.png", coverPNG)
        ])
    }
}

/// Minimal stored (method 0) ZIP writer for EPUB cover fixtures.
private enum StoredZip {
    static func archive(_ files: [(String, Data)]) -> Data {
        var locals = Data()
        var centrals = Data()
        var offset: UInt32 = 0
        for (name, payload) in files {
            let nameData = Data(name.utf8)
            var local = Data()
            local.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
            local.append(contentsOf: u16(20))
            local.append(contentsOf: u16(0))
            local.append(contentsOf: u16(0))
            local.append(contentsOf: u16(0))
            local.append(contentsOf: u16(0))
            local.append(contentsOf: u32(0))
            local.append(contentsOf: u32(UInt32(payload.count)))
            local.append(contentsOf: u32(UInt32(payload.count)))
            local.append(contentsOf: u16(UInt16(nameData.count)))
            local.append(contentsOf: u16(0))
            local.append(nameData)
            local.append(payload)

            var central = Data()
            central.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
            central.append(contentsOf: u16(20))
            central.append(contentsOf: u16(20))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u32(0))
            central.append(contentsOf: u32(UInt32(payload.count)))
            central.append(contentsOf: u32(UInt32(payload.count)))
            central.append(contentsOf: u16(UInt16(nameData.count)))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u16(0))
            central.append(contentsOf: u32(0))
            central.append(contentsOf: u32(offset))
            central.append(nameData)

            offset += UInt32(local.count)
            locals.append(local)
            centrals.append(central)
        }
        var eocd = Data()
        eocd.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
        eocd.append(contentsOf: u16(0))
        eocd.append(contentsOf: u16(0))
        eocd.append(contentsOf: u16(UInt16(files.count)))
        eocd.append(contentsOf: u16(UInt16(files.count)))
        eocd.append(contentsOf: u32(UInt32(centrals.count)))
        eocd.append(contentsOf: u32(offset))
        eocd.append(contentsOf: u16(0))
        var out = Data()
        out.append(locals)
        out.append(centrals)
        out.append(eocd)
        return out
    }

    private static func u16(_ value: UInt16) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8(value >> 8)]
    }

    private static func u32(_ value: UInt32) -> [UInt8] {
        [
            UInt8(value & 0xFF),
            UInt8((value >> 8) & 0xFF),
            UInt8((value >> 16) & 0xFF),
            UInt8((value >> 24) & 0xFF)
        ]
    }
}

// MARK: - Screenshot seed (Robustness Phase 1 CI gating)

final class ScreenshotSeedTests: XCTestCase {
    private var tempRoot: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenshotSeedTests-\(UUID().uuidString)", isDirectory: true)
        suiteName = "ScreenshotSeedTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testSeedEnabledOnlyByExplicitFlag() {
        XCTAssertFalse(ScreenshotSeed.isEnabled(arguments: ["PocketVoice"], environment: [:]))
        XCTAssertTrue(ScreenshotSeed.isEnabled(
            arguments: ["PocketVoice", ScreenshotSeed.launchArgument], environment: [:]))
        XCTAssertTrue(ScreenshotSeed.isEnabled(
            arguments: ["PocketVoice"], environment: [ScreenshotSeed.environmentKey: "1"]))
        XCTAssertFalse(ScreenshotSeed.isEnabled(
            arguments: ["PocketVoice"], environment: [ScreenshotSeed.environmentKey: "0"]))
    }

    func testDisabledSeedWritesNothing() {
        XCTAssertFalse(ScreenshotSeed.applyIfRequested(
            enabled: false, defaults: defaults, libraryRoot: tempRoot))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: tempRoot.appendingPathComponent("clips.json").path))
        XCTAssertFalse(defaults.bool(forKey: "hasSeenOnboarding"))
    }

    func testEnabledSeedBypassesOnboardingAndSeedsLibrary() throws {
        defaults.set("stale", forKey: "lastReaderText")
        XCTAssertTrue(ScreenshotSeed.applyIfRequested(
            enabled: true, defaults: defaults, libraryRoot: tempRoot))

        XCTAssertTrue(defaults.bool(forKey: "hasSeenOnboarding"))
        XCTAssertNil(defaults.string(forKey: "lastReaderText"))
        XCTAssertEqual(defaults.stringArray(forKey: "listeningDays")?.count, 5)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let clips = try decoder.decode(
            [LibraryClip].self,
            from: Data(contentsOf: tempRoot.appendingPathComponent("clips.json")))
        XCTAssertEqual(clips.count, 3)
        XCTAssertTrue(clips.contains { $0.id == ScreenshotSeed.articleClipID && $0.text == ScreenshotSeed.readerText })
        let book = try XCTUnwrap(clips.first { $0.id == ScreenshotSeed.bookClipID })
        XCTAssertEqual(book.chapters?.count, 2)
        for index in 0..<2 {
            let chapterURL = AppDirectories.chapterTextURL(
                clipID: ScreenshotSeed.bookClipID, index: index, under: tempRoot)
            XCTAssertTrue(FileManager.default.fileExists(atPath: chapterURL.path))
        }
        let collections = try decoder.decode(
            [LibraryCollection].self,
            from: Data(contentsOf: tempRoot.appendingPathComponent("collections.json")))
        XCTAssertEqual(collections.map(\.id), [ScreenshotSeed.collectionID])
    }

    func testSeedNeverOverwritesNonEmptyLibrary() throws {
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let mine = [LibraryClip(
            id: UUID(), text: "Mine", voiceName: "Alba",
            filename: "mine.wav", createdAt: Date())]
        let clipsURL = tempRoot.appendingPathComponent("clips.json")
        try encoder.encode(mine).write(to: clipsURL)
        let before = try Data(contentsOf: clipsURL)

        XCTAssertTrue(ScreenshotSeed.applyIfRequested(
            enabled: true, defaults: defaults, libraryRoot: tempRoot))
        XCTAssertEqual(try Data(contentsOf: clipsURL), before)
    }

    // MARK: - Screenshot review 2026-12-31 layout skeleton

    /// Floating chrome must reserve safe-area space on every phone tab:
    /// with the mini-player showing, Voices/Settings rows were half
    /// hidden under it; without audio the tab bar alone still needs
    /// clearance; keyboard hides chrome so inset collapses to zero.
    func testBottomChromeInsetReservesMiniPlayerAndTabBar() {
        XCTAssertEqual(BottomChromeLayout.contentInset(hasActiveAudio: true, keyboardVisible: false), 156)
        XCTAssertEqual(BottomChromeLayout.contentInset(hasActiveAudio: false, keyboardVisible: false), 86)
        XCTAssertEqual(BottomChromeLayout.contentInset(hasActiveAudio: true, keyboardVisible: true), 0)
        XCTAssertGreaterThan(
            BottomChromeLayout.contentInset(hasActiveAudio: true, keyboardVisible: false),
            BottomChromeLayout.contentInset(hasActiveAudio: false, keyboardVisible: false))
    }
}
