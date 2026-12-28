import XCTest
@testable import PocketVoice

final class DesignAuditTests: XCTestCase {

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

    func testPreCodeBlocksBecomeCodeKind() {
        let text = "Intro sentence.\n\n```\nlet harbour = true\n```\n\nAfter the sample."
        let spans = SentenceTiming.spans(for: text)
        XCTAssertTrue(spans.contains(where: { $0.blockKind == .code }))
        XCTAssertFalse(spans.contains(where: { $0.text.contains("```") }))
    }

    func testQuoteAndHeadingKindsStillPreserved() {
        let text = "First para.\n\n## A Heading\n\n> A quote here."
        let spans = SentenceTiming.spans(for: text)
        XCTAssertEqual(spans.first(where: { $0.blockKind == .heading })?.text, "A Heading")
        XCTAssertEqual(spans.first(where: { $0.blockKind == .quote })?.blockKind, .quote)
    }

    @MainActor
    func testHighlightsPersistNotesAndJumpTargets() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("design-hl-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = ReaderHighlightStore(fileURL: url)
        let saved = store.upsert(
            documentID: "harbour",
            sentenceIndex: 2,
            snippet: "On calm mornings, the water turns the colour of tarnished silver.",
            note: "Opening image",
            chapterIndex: 2
        )
        XCTAssertEqual(saved.note, "Opening image")
        let reloaded = ReaderHighlightStore(fileURL: url)
        XCTAssertEqual(
            reloaded.highlight(documentID: "harbour", sentenceIndex: 2, chapterIndex: 2)?.note,
            "Opening image"
        )
        XCTAssertEqual(
            reloaded.highlights(for: "harbour").first?.sentenceIndex,
            2
        )
    }

    func testContinueShelfPrefersInProgressTitles() {
        let finished = LibraryClip(
            id: UUID(),
            text: "Done",
            voiceName: "Alba",
            filename: "a.wav",
            createdAt: Date(),
            isCompleted: true
        )
        let reading = LibraryClip(
            id: UUID(),
            text: "Still reading this essay about harbours.",
            voiceName: "Alba",
            filename: "b.wav",
            createdAt: Date(),
            lastPosition: 12,
            durationSeconds: 80
        )
        let shelf = CoverArt.continueClips(from: [finished, reading])
        XCTAssertEqual(shelf.first?.id, reading.id)
        XCTAssertTrue(CoverArt.remainingTimeLabel(for: reading).contains("left")
                      || CoverArt.remainingTimeLabel(for: reading).contains("minute"))
    }

    @MainActor
    func testOnboardingSampleHasMultipleSentences() {
        let sentences = LiveReaderPlayer.sentences(for: AppState.onboardingSampleText)
        XCTAssertGreaterThanOrEqual(sentences.count, 3)
    }
}
