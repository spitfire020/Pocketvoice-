import SwiftUI
import XCTest
@testable import PocketVoice

final class SentenceTimingTests: XCTestCase {
    func testEmptyAndWhitespaceTextReturnNoSpans() {
        XCTAssertTrue(SentenceTiming.spans(for: "").isEmpty)
        XCTAssertTrue(SentenceTiming.spans(for: "   \n\n\t ").isEmpty)
    }

    func testAbbreviationsStayInsideSentence() {
        let text = "Dr. Patel met Mr. Rao e.g. at 9 a.m. They reviewed the i.e. final plan! Ready?"
        let spans = SentenceTiming.spans(for: text)
        // Exact texts, subscript-safe (Area 6 P3: a count regression must
        // fail cleanly, not crash the whole test bundle).
        XCTAssertEqual(spans.map(\.text), [
            "Dr. Patel met Mr. Rao e.g. at 9 a.m.",
            "They reviewed the i.e. final plan!",
            "Ready?",
        ])
        XCTAssertEqual(spans.first?.start ?? -1, 0, accuracy: 0.0001)
        XCTAssertEqual(spans.last?.end ?? -1, 1, accuracy: 0.0001)
    }

    func testPauseTagAddsExtraWeight() {
        let plain = SentenceTiming.spans(for: "Hello world. Goodbye world.")
        let paused = SentenceTiming.spans(for: "Hello world. [pause 2s] Goodbye world.")
        XCTAssertEqual(plain.count, 2)
        XCTAssertEqual(paused.count, 2)
        XCTAssertGreaterThan(paused[1].end - paused[1].start, plain[1].end - plain[1].start)
    }

    func testParagraphTimingsAnchorSentenceBounds() {
        let text = "Short.\n\nA much longer second paragraph with two sentences. Here is the second."
        let timings = [
            ParagraphTiming(paragraphIndex: 0, startFraction: 0.0, endFraction: 0.35),
            ParagraphTiming(paragraphIndex: 1, startFraction: 0.35, endFraction: 1.0),
        ]
        let spans = SentenceTiming.spans(for: text, paragraphTimings: timings)
        XCTAssertEqual(spans.count, 3)
        XCTAssertEqual(spans[0].start, 0.0, accuracy: 0.0001)
        XCTAssertEqual(spans[0].end, 0.35, accuracy: 0.0001)
        XCTAssertEqual(spans[1].start, 0.35, accuracy: 0.0001)
        XCTAssertEqual(spans[2].end, 1.0, accuracy: 0.0001)
    }

    func testParagraphTimingsMismatchFallsBackGracefully() {
        let text = "First paragraph.\n\nSecond paragraph."
        let mismatched = [ParagraphTiming(paragraphIndex: 0, startFraction: 0.0, endFraction: 1.0)]
        let anchored = SentenceTiming.spans(for: text, paragraphTimings: mismatched)
        let plain = SentenceTiming.spans(for: text, paragraphTimings: nil)
        XCTAssertEqual(anchored, plain)
    }

    func testStartTimesHandlesInvalidDurations() {
        XCTAssertTrue(SentenceTiming.startTimes(text: nil, duration: 10).isEmpty)
        XCTAssertTrue(SentenceTiming.startTimes(text: "Hello.", duration: 0).isEmpty)
        XCTAssertTrue(SentenceTiming.startTimes(text: "Hello.", duration: .nan).isEmpty)
        XCTAssertTrue(SentenceTiming.startTimes(text: "Hello.", duration: .infinity).isEmpty)
        let times = SentenceTiming.startTimes(text: "One. Two.", duration: 10)
        XCTAssertEqual(times.count, 2)
        XCTAssertEqual(times[0], 0, accuracy: 0.0001)
        XCTAssertGreaterThan(times[1], 0)
        XCTAssertLessThan(times[1], 10)
    }

    func testActiveIDBinarySearchBoundaries() {
        let spans = [
            SentenceSpan(id: 0, text: "First.", start: 0.0, end: 0.25),
            SentenceSpan(id: 1, text: "Second.", start: 0.25, end: 0.7),
            SentenceSpan(id: 2, text: "Third.", start: 0.7, end: 1.0),
        ]
        XCTAssertNil(SentenceTiming.activeID(for: nil, in: spans))
        XCTAssertNil(SentenceTiming.activeID(for: .nan, in: spans))
        XCTAssertNil(SentenceTiming.activeID(for: 0.5, in: []))
        XCTAssertEqual(SentenceTiming.activeID(for: -0.2, in: spans), 0)
        XCTAssertEqual(SentenceTiming.activeID(for: 0.0, in: spans), 0)
        XCTAssertEqual(SentenceTiming.activeID(for: 0.249, in: spans), 0)
        XCTAssertEqual(SentenceTiming.activeID(for: 0.25, in: spans), 1)
        XCTAssertEqual(SentenceTiming.activeID(for: 0.7, in: spans), 2)
        XCTAssertEqual(SentenceTiming.activeID(for: 1.0, in: spans), 2)
        XCTAssertEqual(SentenceTiming.activeID(for: 1.4, in: spans), 2)
    }

    func testWordTimingFlagsMarkupAndEndsAtOne() {
        let span = SentenceSpan(id: 7, text: "Wait [pause] now!", start: 0, end: 1)
        let cached = SentenceTiming.wordTiming(for: span)
        XCTAssertEqual(cached.sentenceID, 7)
        XCTAssertEqual(cached.ranges.count, 3)
        XCTAssertEqual(cached.isMarkup, [false, true, false])
        XCTAssertEqual(cached.endFractions.last ?? -1, 1.0, accuracy: 0.0001)
        for idx in 1..<cached.endFractions.count {
            XCTAssertGreaterThan(cached.endFractions[idx], cached.endFractions[idx - 1])
        }
    }

    func testHighlightedSentenceMatchesWithOrWithoutCache() {
        let span = SentenceSpan(id: 2, text: "Listen carefully to every word.", start: 0.2, end: 0.8)
        let cached = SentenceTiming.wordTiming(for: span)
        let withCache = SentenceTiming.highlightedSentence(
            span,
            progress: 0.5,
            fontSize: 18,
            accent: .blue,
            colorScheme: .light,
            cachedTiming: cached
        )
        let withoutCache = SentenceTiming.highlightedSentence(
            span,
            progress: 0.5,
            fontSize: 18,
            accent: .blue,
            colorScheme: .light,
            cachedTiming: nil
        )
        XCTAssertEqual(String(withCache.characters), span.text)
        XCTAssertEqual(withCache, withoutCache)
    }

    func testParagraphBreaksAndBlockKindsPreserved() {
        let text = "First para one. First para two.\n\n## A Heading\n\nSecond para here.\n\n• List item one.\n\n• List item two.\n\n> A quote here."
        let spans = SentenceTiming.spans(for: text)
        XCTAssertEqual(spans.map(\.paragraphIndex), [0, 0, 1, 2, 3, 4, 5])
        XCTAssertEqual(spans[2].blockKind, .heading)
        XCTAssertEqual(spans[2].text, "A Heading")
        XCTAssertEqual(spans[4].blockKind, .listItem)
        XCTAssertEqual(spans[6].blockKind, .quote)
    }
}
