import XCTest
@testable import PocketVoice

final class SpeechTextNormalizerTests: XCTestCase {
    func testStripsMarkdownLinksHeadingsBlockquotesAndBullets() {
        let raw = """
        # Welcome

        > Quoted line with [a link](https://example.com) and [1] footnote.

        - First bullet
        • Second Unicode bullet
        * Third asterisk bullet
        """
        let normalized = SpeechTextNormalizer.normalize(raw)
        XCTAssertFalse(normalized.contains("#"))
        XCTAssertFalse(normalized.contains(">"))
        XCTAssertFalse(normalized.contains("https://example.com"))
        XCTAssertFalse(normalized.contains("[1]"))
        XCTAssertFalse(normalized.contains("•"))
        XCTAssertTrue(normalized.contains("Welcome"))
        XCTAssertTrue(normalized.contains("a link"))
        XCTAssertTrue(normalized.contains("First bullet"))
        XCTAssertTrue(normalized.contains("Second Unicode bullet"))
        XCTAssertTrue(normalized.contains("Third asterisk bullet"))
    }

    func testStripsEmphasisAndHorizontalRules() {
        let raw = "This is **bold** and *italic* text.\n\n---\n\nNext section."
        let normalized = SpeechTextNormalizer.normalize(raw)
        XCTAssertFalse(normalized.contains("**"))
        XCTAssertFalse(normalized.contains("---"))
        XCTAssertTrue(normalized.contains("bold"))
        XCTAssertTrue(normalized.contains("italic"))
        XCTAssertTrue(normalized.contains("Next section"))
    }

    func testExpandsIndianCurrency() {
        let normalized = SpeechTextNormalizer.normalize("It costs ₹1 or Rs. 250 today.")
        XCTAssertTrue(normalized.lowercased().contains("rupee"))
        XCTAssertTrue(normalized.lowercased().contains("rupees"))
        XCTAssertFalse(normalized.contains("₹"))
    }

    func testParagraphsSplitStrictlyOnDoubleNewline() {
        let text = "Line one.\nLine two.\n\nSecond paragraph.\n\n\n\nThird paragraph."
        let normalized = SpeechTextNormalizer.normalize(text)
        let paragraphs = SpeechTextNormalizer.paragraphs(from: normalized)
        XCTAssertEqual(paragraphs.count, 3)
        XCTAssertTrue(paragraphs[0].contains("Line one.") && paragraphs[0].contains("Line two."))
        XCTAssertTrue(paragraphs[1].contains("Second paragraph."))
        XCTAssertTrue(paragraphs[2].contains("Third paragraph."))
    }

    func testEmDashConvertsToNaturalPause() {
        let normalized = SpeechTextNormalizer.normalize("Slow down — breathe deeply.")
        XCTAssertFalse(normalized.contains("—"))
        XCTAssertTrue(normalized.contains(","))
    }

    func testExclamationLineDoesNotAppendPeriod() {
        let normalized = SpeechTextNormalizer.normalize("Hello!\nWorld")
        XCTAssertFalse(normalized.contains("!."), normalized)
        XCTAssertTrue(normalized.contains("Hello! World"), normalized)
    }

    func testRupeeSpacingAndThreeDecimals() {
        let spaced = SpeechTextNormalizer.normalize("Price is ₹ 500 only.")
        XCTAssertTrue(spaced.lowercased().contains("500 rupees"), spaced)
        XCTAssertFalse(spaced.contains("₹"), spaced)

        let threeDecimals = SpeechTextNormalizer.normalize("Rate is ₹100.500 per unit.")
        XCTAssertFalse(threeDecimals.lowercased().contains("100 rupees.500"), threeDecimals)
    }

    func testSkipBoilerplateStripsURLsAndPageNumbers() {
        let raw = "Read more at (https://example.com/article) or visit https://openai.com today.\nPage 12 of 240\n42\nIn 2026, Chapter 3 begins."
        let cleaned = SpeechTextNormalizer.normalize(raw, skipBoilerplate: true)
        let cleanedLower = cleaned.lowercased()
        XCTAssertFalse(cleanedLower.contains("https"), cleaned)
        XCTAssertFalse(cleanedLower.contains("example"), cleaned)
        XCTAssertFalse(cleanedLower.contains("openai"), cleaned)
        XCTAssertFalse(cleanedLower.contains("page"), cleaned)
        XCTAssertFalse(cleaned.contains("42") || cleanedLower.contains("forty-two") || cleanedLower.contains("forty two"), cleaned)
        XCTAssertTrue(cleanedLower.contains("chapter"), cleaned)
        XCTAssertTrue(cleanedLower.contains("begins"), cleaned)

        let rawKept = SpeechTextNormalizer.normalize("Visit https://example.com now.", skipBoilerplate: false)
        XCTAssertTrue(rawKept.lowercased().contains("example"), rawKept)
    }

    func testSkipBoilerplateDropsRepeatedRunningHeaders() {
        let blocks = [
            "Acme Annual Report\nFirst section prose sentence.",
            "Acme Annual Report\nSecond section prose sentence.",
            "Acme Annual Report\nThird section prose sentence.",
            "Acme Annual Report\nFourth section prose sentence.",
        ].joined(separator: "\n\n")
        let cleaned = SpeechTextNormalizer.normalize(blocks, skipBoilerplate: true)
        XCTAssertFalse(cleaned.contains("Acme Annual Report"), cleaned)
        XCTAssertTrue(cleaned.contains("First section prose sentence."), cleaned)
        XCTAssertTrue(cleaned.contains("Fourth section prose sentence."), cleaned)
    }

    func testMarkdownExporterSingleAndMultiChapter() {
        let single = ReaderMarkdownExporter.export(
            title: "Focus Notes",
            author: "Jane Doe",
            sourceURL: "https://example.com/post",
            bookmarks: [ReaderBookmark(sentenceIndex: 4, snippet: "Keep things simple.")],
            highlights: [ReaderHighlight(sentenceIndex: 1, snippet: "Clarity wins.", note: "Great opener")]
        )
        XCTAssertTrue(single.contains("# Focus Notes"))
        XCTAssertTrue(single.contains("Author: Jane Doe"))
        XCTAssertTrue(single.contains("## Highlights"))
        XCTAssertTrue(single.contains("> Clarity wins."))
        XCTAssertTrue(single.contains("_Note:_ Great opener"))
        XCTAssertTrue(single.contains("## Bookmarks"))

        let book = ReaderMarkdownExporter.export(
            title: "My Book",
            chapters: [BookChapter(index: 0, title: "Intro", characterCount: 100)],
            bookmarks: [],
            highlights: [ReaderHighlight(sentenceIndex: 2, snippet: "Line one.", note: "", chapterIndex: 0)]
        )
        XCTAssertTrue(book.contains("## Intro"))
        XCTAssertTrue(book.contains("> Line one."))
    }
}
