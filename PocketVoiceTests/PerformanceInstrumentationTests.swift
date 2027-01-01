import XCTest
@testable import PocketVoice

/// Instrumentation + importer-budget parity tests (snappy plan
/// Phase 0/2, docs/PERFORMANCE.md).
///
/// These assert behaviour, not timing: signposts record counts and
/// durations only, the DOCX aggregate budget degrades exactly like
/// the old per-part cap, and compiled-regex reuse produces the
/// golden extraction output. Timing gates live in CI baselines,
/// never in unit-test assertions.
final class PerformanceInstrumentationTests: XCTestCase {

    override func setUp() {
        super.setUp()
        PerfSignpost.resetAggregation()
        PerfSignpost.setAggregationEnabled(true)
    }

    override func tearDown() {
        PerfSignpost.setAggregationEnabled(false)
        PerfSignpost.resetAggregation()
        super.tearDown()
    }

    // MARK: - PerfSignpost API

    func testMeasureReturnsValueAndRecordsInterval() {
        let value = PerfSignpost.measure(.docxParse, count: 123) { 42 }
        XCTAssertEqual(value, 42)
        let snapshot = PerfSignpost.aggregationSnapshot()
        XCTAssertEqual(snapshot["import.docxParse"]?.occurrences, 1)
        XCTAssertGreaterThanOrEqual(
            snapshot["import.docxParse"]?.totalNanoseconds ?? -1, 0)
    }

    func testMeasurePropagatesErrorAndStillRecords() {
        struct Boom: Error {}
        XCTAssertThrowsError(
            try PerfSignpost.measure(.importParse) { throw Boom() }
        ) { error in
            XCTAssertTrue(error is Boom)
        }
        XCTAssertEqual(
            PerfSignpost.aggregationSnapshot()["import.parse"]?.occurrences, 1)
    }

    func testAsyncMeasureReturnsValue() async throws {
        let value = try await PerfSignpost.measure(.importOCR) {
            await Task.yield()
            return "done"
        }
        XCTAssertEqual(value, "done")
        XCTAssertEqual(
            PerfSignpost.aggregationSnapshot()["import.ocr"]?.occurrences, 1)
    }

    func testBeginEndTokenRecordsInterval() {
        let token = PerfSignpost.begin(.sentenceGenToAudible, count: 3)
        PerfSignpost.end(token)
        XCTAssertEqual(
            PerfSignpost.aggregationSnapshot()["reader.sentenceGenToAudible"]?
                .occurrences,
            1)
    }

    func testEventAndCounterAggregateCountsOnly() {
        PerfSignpost.event(.cacheHit)
        PerfSignpost.event(.cacheHit, count: 2)
        PerfSignpost.counter(.bytesHashed, value: 1_000)
        PerfSignpost.counter(.bytesHashed, value: 24)
        let snapshot = PerfSignpost.aggregationSnapshot()
        XCTAssertEqual(snapshot["storage.cacheHit"]?.occurrences, 2)
        XCTAssertEqual(snapshot["storage.bytesHashed"]?.occurrences, 2)
        XCTAssertEqual(snapshot["storage.bytesHashed"]?.counterTotal, 1_024)
    }

    func testAggregationOffRecordsNothing() {
        PerfSignpost.setAggregationEnabled(false)
        PerfSignpost.measure(.tabSwitch) {}
        PerfSignpost.event(.rowBody)
        PerfSignpost.counter(.entriesScanned, value: 10)
        XCTAssertTrue(PerfSignpost.aggregationSnapshot().isEmpty)
    }

    func testCountBucketBoundaries() {
        XCTAssertEqual(PerfSignpost.CountBucket(count: -5), .zero)
        XCTAssertEqual(PerfSignpost.CountBucket(count: 0), .zero)
        XCTAssertEqual(PerfSignpost.CountBucket(count: 1), .one)
        XCTAssertEqual(PerfSignpost.CountBucket(count: 9), .underTen)
        XCTAssertEqual(PerfSignpost.CountBucket(count: 10), .underHundred)
        XCTAssertEqual(PerfSignpost.CountBucket(count: 999), .underThousand)
        XCTAssertEqual(
            PerfSignpost.CountBucket(count: 9_999), .underTenThousand)
        XCTAssertEqual(
            PerfSignpost.CountBucket(count: 10_000), .tenThousandPlus)
    }

    /// Privacy by construction: every recorded key is one of the
    /// fixed interval/event/counter names. There is no API that
    /// accepts text, a title, a file name or a URL, so nothing
    /// content-bearing can appear in a snapshot or a signpost.
    func testSnapshotKeysAreOnlyFixedNames() {
        PerfSignpost.measure(.storeLoad, count: 7) {}
        PerfSignpost.event(.bufferingBegin)
        PerfSignpost.counter(.manifestBytesWritten, value: 512)
        let fixedNames = Set(
            PerfSignpost.Interval.allCases.map(\.rawValue)
                + PerfSignpost.Event.allCases.map(\.rawValue)
                + PerfSignpost.Counter.allCases.map(\.rawValue))
        for key in PerfSignpost.aggregationSnapshot().keys {
            XCTAssertTrue(fixedNames.contains(key), "unexpected key \(key)")
        }
    }

    func testSignpostNamesAreUnique() {
        let names = PerfSignpost.Interval.allCases.map(\.rawValue)
            + PerfSignpost.Event.allCases.map(\.rawValue)
            + PerfSignpost.Counter.allCases.map(\.rawValue)
        XCTAssertEqual(names.count, Set(names).count)
    }

    // MARK: - DOCX aggregate budget parity

    private func documentXML(body: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        <w:body>\(body)</w:body></w:document>
        """
    }

    private func paragraph(_ text: String) -> String {
        "<w:p><w:r><w:t>\(text)</w:t></w:r></w:p>"
    }

    private func footnotesXML() -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:footnotes xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
        <w:footnote w:id="1">\(paragraph("A footnote worth keeping."))</w:footnote>
        </w:footnotes>
        """
    }

    /// Under the default budget the footnote is included, exactly
    /// as before the aggregate budget existed.
    func testDOCXUnderAggregateBudgetKeepsOptionalParts() throws {
        let docx = makeDOCX(entries: [
            (name: "word/document.xml",
             contents: documentXML(body: paragraph("Body text."))),
            (name: "word/footnotes.xml", contents: footnotesXML()),
        ])
        let imported = try AdvancedImporter.docxImportedText(
            from: docx, title: "Budget")
        XCTAssertTrue(imported.text.contains("Body text."))
        XCTAssertTrue(imported.text.contains("A footnote worth keeping."))
        XCTAssertEqual(imported.warnings.count, 1)
    }

    /// When optional parts no longer fit the aggregate budget they
    /// are skipped with no new warning and no new error — the same
    /// degradation a part over the old 25 MB per-part cap had.
    /// The main document text is byte-identical to importing the
    /// same DOCX without the optional part.
    func testDOCXOverAggregateBudgetSkipsOptionalPartsSilently() throws {
        let document = documentXML(body: paragraph("Body text."))
        let withFootnotes = makeDOCX(entries: [
            (name: "word/document.xml", contents: document),
            (name: "word/footnotes.xml", contents: footnotesXML()),
        ])
        let withoutFootnotes = makeDOCX(entries: [
            (name: "word/document.xml", contents: document),
        ])
        // Budget fits the document part and nothing else.
        let budget = document.utf8.count
        let squeezed = try AdvancedImporter.docxImportedText(
            from: withFootnotes, title: "Budget",
            aggregateXMLBudgetBytes: budget)
        let golden = try AdvancedImporter.docxImportedText(
            from: withoutFootnotes, title: "Budget")
        XCTAssertEqual(squeezed.text, golden.text)
        XCTAssertEqual(squeezed.warnings, golden.warnings)
        XCTAssertFalse(squeezed.text.contains("footnote"))
    }

    /// A document part that cannot fit the budget at all fails
    /// with the pre-existing invalid-DOCX error, not a new one.
    /// (With the default 50 MB budget this cannot happen: the
    /// document part is read first and capped at 25 MB.)
    func testDOCXDocumentOverBudgetUsesExistingError() {
        let docx = makeDOCX(entries: [
            (name: "word/document.xml",
             contents: documentXML(body: paragraph("Body text."))),
        ])
        XCTAssertThrowsError(
            try AdvancedImporter.docxImportedText(
                from: docx, title: "Budget", aggregateXMLBudgetBytes: 10)
        ) { error in
            XCTAssertEqual(
                (error as? AdvancedImporter.ImportError)?.errorDescription,
                "Couldn't read that document: not a valid .docx file")
        }
    }

    func testDOCXAggregateBudgetConstantIsTwicePerPartCap() {
        XCTAssertEqual(
            AdvancedImporter.maxDOCXAggregateXMLBytes,
            2 * AdvancedImporter.maxDocumentBytes)
    }

    // MARK: - Compiled-regex reuse golden output

    /// Composite golden: entities, AlternateContent fallback
    /// stripping and paragraph joining through the cached regexes
    /// must produce exactly the pre-cache output.
    func testDOCXGoldenOutputThroughCachedRegexes() throws {
        let body = """
        \(paragraph("Fish &amp; chips &lt;tag&gt; &#65;&#x42;"))
        <mc:AlternateContent xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">
          <mc:Choice Requires="wps">\(paragraph("Chosen text."))</mc:Choice>
          <mc:Fallback>\(paragraph("Fallback text."))</mc:Fallback>
        </mc:AlternateContent>
        \(paragraph("Last paragraph."))
        """
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: body)),
        ])
        let imported = try AdvancedImporter.docxImportedText(
            from: docx, title: "Golden")
        XCTAssertEqual(
            imported.text,
            "Fish & chips <tag> AB\n\nChosen text.\n\nLast paragraph.")
        XCTAssertTrue(imported.warnings.isEmpty)
    }

    // MARK: - DOCX fixture (stored ZIP entries, as in ImporterTests)

    private func makeDOCX(entries: [(name: String, contents: String)]) -> Data {
        var data = Data()
        var central = Data()
        func appendU16(_ value: UInt16, to target: inout Data) {
            target.append(UInt8(value & 0xFF))
            target.append(UInt8((value >> 8) & 0xFF))
        }
        func appendU32(_ value: UInt32, to target: inout Data) {
            for shift in [0, 8, 16, 24] {
                target.append(UInt8((value >> shift) & 0xFF))
            }
        }
        for entry in entries {
            let name = Data(entry.name.utf8)
            let contents = Data(entry.contents.utf8)
            let crc = crc32(contents)
            let localOffset = UInt32(data.count)
            appendU32(0x0403_4B50, to: &data)
            appendU16(20, to: &data)
            appendU16(0, to: &data)
            appendU16(0, to: &data) // method: stored
            appendU16(0, to: &data)
            appendU16(0, to: &data)
            appendU32(crc, to: &data)
            appendU32(UInt32(contents.count), to: &data)
            appendU32(UInt32(contents.count), to: &data)
            appendU16(UInt16(name.count), to: &data)
            appendU16(0, to: &data)
            data.append(name)
            data.append(contents)

            appendU32(0x0201_4B50, to: &central)
            appendU16(20, to: &central)
            appendU16(20, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU32(crc, to: &central)
            appendU32(UInt32(contents.count), to: &central)
            appendU32(UInt32(contents.count), to: &central)
            appendU16(UInt16(name.count), to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU32(0, to: &central)
            appendU32(localOffset, to: &central)
            central.append(name)
        }
        let centralOffset = UInt32(data.count)
        data.append(central)
        appendU32(0x0605_4B50, to: &data)
        appendU16(0, to: &data)
        appendU16(0, to: &data)
        appendU16(UInt16(entries.count), to: &data)
        appendU16(UInt16(entries.count), to: &data)
        appendU32(UInt32(central.count), to: &data)
        appendU32(centralOffset, to: &data)
        appendU16(0, to: &data)
        return data
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
