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
}
