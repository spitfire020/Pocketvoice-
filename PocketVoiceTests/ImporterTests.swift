import XCTest
@testable import PocketVoice

final class ImporterTests: XCTestCase {

    // MARK: - DOCX fixtures (built in code, stored ZIP entries)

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
            appendU16(20, to: &data) // version needed
            appendU16(0, to: &data) // flags
            appendU16(0, to: &data) // method: stored
            appendU16(0, to: &data) // mod time
            appendU16(0, to: &data) // mod date
            appendU32(crc, to: &data)
            appendU32(UInt32(contents.count), to: &data)
            appendU32(UInt32(contents.count), to: &data)
            appendU16(UInt16(name.count), to: &data)
            appendU16(0, to: &data) // extra length
            data.append(name)
            data.append(contents)

            appendU32(0x0201_4B50, to: &central)
            appendU16(20, to: &central) // version made by
            appendU16(20, to: &central) // version needed
            appendU16(0, to: &central) // flags
            appendU16(0, to: &central) // method
            appendU16(0, to: &central) // mod time
            appendU16(0, to: &central) // mod date
            appendU32(crc, to: &central)
            appendU32(UInt32(contents.count), to: &central)
            appendU32(UInt32(contents.count), to: &central)
            appendU16(UInt16(name.count), to: &central)
            appendU16(0, to: &central) // extra
            appendU16(0, to: &central) // comment
            appendU16(0, to: &central) // disk number
            appendU16(0, to: &central) // internal attrs
            appendU32(0, to: &central) // external attrs
            appendU32(localOffset, to: &central)
            central.append(name)
        }
        let centralOffset = UInt32(data.count)
        data.append(central)
        appendU32(0x0605_4B50, to: &data)
        appendU16(0, to: &data) // disk
        appendU16(0, to: &data) // central disk
        appendU16(UInt16(entries.count), to: &data)
        appendU16(UInt16(entries.count), to: &data)
        appendU32(UInt32(central.count), to: &data)
        appendU32(centralOffset, to: &data)
        appendU16(0, to: &data) // comment length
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

    private func documentXML(body: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" \
        xmlns:mc="http://schemas.openxmlformats.org/markup-compatibility/2006">
        <w:body>\(body)</w:body></w:document>
        """
    }

    private func paragraph(_ text: String) -> String {
        "<w:p><w:r><w:t>\(text)</w:t></w:r></w:p>"
    }

    // MARK: - DOCX AlternateContent

    func testDOCXAlternateContentFallbackIsNotDuplicated() throws {
        let body = """
        <mc:AlternateContent>
          <mc:Choice Requires="wps">\(paragraph("Chosen shape text"))</mc:Choice>
          <mc:Fallback>\(paragraph("Fallback shape text"))</mc:Fallback>
        </mc:AlternateContent>
        \(paragraph("After the shape"))
        """
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: body)),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: "Shape")
        XCTAssertTrue(imported.text.contains("Chosen shape text"))
        XCTAssertFalse(imported.text.contains("Fallback shape text"))
        XCTAssertTrue(imported.text.contains("After the shape"))
        XCTAssertEqual(imported.title, "Shape")
    }

    func testDOCXFallbackKeptWhenNoChoicePresent() throws {
        let body = """
        <mc:AlternateContent>
          <mc:Fallback>\(paragraph("Only fallback text"))</mc:Fallback>
        </mc:AlternateContent>
        """
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: body)),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: nil)
        XCTAssertTrue(imported.text.contains("Only fallback text"))
    }

    // MARK: - DOCX footnotes

    func testDOCXFootnotesAppendedAndSeparatorsSkipped() throws {
        let footnotes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:footnotes xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:footnote w:type="separator" w:id="0">\(paragraph("SEPARATOR NOISE"))</w:footnote>
          <w:footnote w:type="continuationSeparator" w:id="1">\(paragraph("CONTINUATION NOISE"))</w:footnote>
          <w:footnote w:id="2">\(paragraph("A real footnote."))</w:footnote>
          <w:footnote w:id="3">\(paragraph("Second footnote."))</w:footnote>
        </w:footnotes>
        """
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: paragraph("Body text."))),
            (name: "word/footnotes.xml", contents: footnotes),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: nil)
        XCTAssertTrue(imported.text.contains("Body text."))
        XCTAssertTrue(imported.text.contains("Footnotes:"))
        XCTAssertTrue(imported.text.contains("1. A real footnote."))
        XCTAssertTrue(imported.text.contains("2. Second footnote."))
        XCTAssertFalse(imported.text.contains("SEPARATOR NOISE"))
        XCTAssertFalse(imported.text.contains("CONTINUATION NOISE"))
        XCTAssertTrue(imported.warnings.contains { $0.contains("footnote") })
    }

    // MARK: - DOCX tables and lists

    func testDOCXTableCellsAndRowsKeepStructure() throws {
        func cell(_ text: String) -> String { "<w:tc>\(paragraph(text))</w:tc>" }
        let body = """
        \(paragraph("Before"))
        <w:tbl>
          <w:tr>\(cell("Name"))\(cell("Score"))</w:tr>
          <w:tr>\(cell("Ada"))\(cell("10"))</w:tr>
        </w:tbl>
        \(paragraph("After"))
        """
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: body)),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: nil)
        XCTAssertTrue(imported.text.contains("Name\tScore\nAda\t10"), imported.text)
        XCTAssertTrue(imported.text.contains("Before\n\nName"), imported.text)
        XCTAssertTrue(imported.text.contains("Ada\t10\n\nAfter"), imported.text)
    }

    func testDOCXListItemsGetBulletsAndLineBreaks() throws {
        func item(_ text: String, level: Int = 0) -> String {
            """
            <w:p><w:pPr><w:numPr><w:ilvl w:val="\(level)"/><w:numId w:val="1"/></w:numPr></w:pPr>\
            <w:r><w:t>\(text)</w:t></w:r></w:p>
            """
        }
        let body = paragraph("Shopping") + item("Apples") + item("Pears", level: 1) + item("Plums")
            + paragraph("Done")
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: body)),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: nil)
        XCTAssertTrue(
            imported.text.contains("• Apples\n  • Pears\n• Plums"),
            imported.text
        )
        XCTAssertTrue(imported.text.contains("Shopping\n\n• Apples"), imported.text)
        XCTAssertTrue(imported.text.contains("• Plums\n\nDone"), imported.text)
    }

    // MARK: - DOCX nested paragraphs (text boxes)

    func testDOCXNestedTextboxParagraphKeepsOuterParagraph() throws {
        // A text box inside a run carries its own <w:p> nested in the
        // outer paragraph. Scalar paragraph state would wipe the
        // outer text before the box and lose the text after it.
        let innerListItem = """
        <w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr>\
        <w:r><w:t>Textbox callout</w:t></w:r></w:p>
        """
        let body = """
        <w:p><w:r><w:t>Outer before</w:t></w:r>\
        <w:r><w:drawing><wp:anchor><a:graphic><a:graphicData>\
        <wps:wsp><wps:txbx><w:txbxContent>\(innerListItem)</w:txbxContent></wps:txbx></wps:wsp>\
        </a:graphicData></a:graphic></wp:anchor></w:drawing></w:r>\
        <w:r><w:t> and outer after</w:t></w:r></w:p>
        \(paragraph("Following paragraph"))
        """
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: body)),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: nil)
        // Inner list state applies to the textbox paragraph only;
        // the outer paragraph survives whole and unbulleted.
        XCTAssertTrue(imported.text.contains("• Textbox callout"), imported.text)
        XCTAssertTrue(
            imported.text.contains("Outer before and outer after"), imported.text)
        XCTAssertFalse(
            imported.text.contains("• Outer before"), imported.text)
        XCTAssertTrue(imported.text.contains("Following paragraph"), imported.text)
    }

    // MARK: - OCR ordering / de-hyphenation / confidence

    private func line(
        _ text: String,
        confidence: Float = 0.95,
        x: Double, y: Double, width: Double, height: Double = 0.03
    ) -> OCRLineObservation {
        OCRLineObservation(
            text: text,
            confidence: confidence,
            boundingBox: CGRect(x: x, y: y, width: width, height: height)
        )
    }

    func testOCRTwoColumnReadingOrderWithHeader() {
        // Vision coordinates: origin bottom-left, so larger y is higher.
        let lines = [
            line("Right one", x: 0.55, y: 0.80, width: 0.40),
            line("Left one", x: 0.05, y: 0.80, width: 0.40),
            line("Chapter title", x: 0.05, y: 0.92, width: 0.90),
            line("Right two", x: 0.55, y: 0.74, width: 0.40),
            line("Left two", x: 0.05, y: 0.74, width: 0.40),
            line("Left three", x: 0.05, y: 0.68, width: 0.40),
            line("Right three", x: 0.55, y: 0.68, width: 0.40),
        ]
        let result = OCRTextProcessor.process(lines: lines)
        XCTAssertEqual(
            result.text,
            "Chapter title\n\nLeft one\nLeft two\nLeft three\n\nRight one\nRight two\nRight three"
        )
    }

    func testOCRSingleColumnTopToBottom() {
        let lines = [
            line("Second line", x: 0.05, y: 0.80, width: 0.90),
            line("First line", x: 0.05, y: 0.86, width: 0.90),
            line("Third line", x: 0.05, y: 0.74, width: 0.90),
        ]
        let result = OCRTextProcessor.process(lines: lines)
        XCTAssertEqual(result.text, "First line\nSecond line\nThird line")
    }

    func testOCRDehyphenation() {
        let lines = [
            line("This is an exam-", x: 0.05, y: 0.86, width: 0.90),
            line("ple of OCR text", x: 0.05, y: 0.80, width: 0.90),
            line("A well-", x: 0.05, y: 0.74, width: 0.90),
            line("Known compound", x: 0.05, y: 0.68, width: 0.90),
        ]
        let result = OCRTextProcessor.process(lines: lines)
        XCTAssertTrue(result.text.contains("This is an example of OCR text"), result.text)
        XCTAssertTrue(result.text.contains("A well-Known compound"), result.text)
    }

    func testOCRConfidenceFilteringAndWarnings() {
        let lines = [
            line("Clear text", confidence: 0.95, x: 0.05, y: 0.86, width: 0.90),
            line("Blurry text", confidence: 0.40, x: 0.05, y: 0.80, width: 0.90),
            line("Noise speck", confidence: 0.10, x: 0.05, y: 0.74, width: 0.90),
        ]
        let result = OCRTextProcessor.process(lines: lines)
        XCTAssertTrue(result.text.contains("Clear text"))
        XCTAssertTrue(result.text.contains("Blurry text"))
        XCTAssertFalse(result.text.contains("Noise speck"))
        XCTAssertEqual(result.droppedLineCount, 1)
        XCTAssertEqual(result.lowConfidenceLineCount, 1)
        XCTAssertTrue(result.warnings.contains { $0.contains("Dropped 1") })
        XCTAssertTrue(result.warnings.contains { $0.contains("low confidence") })
    }

    // MARK: - Truncation

    func testImportedTextCappedAddsWarning() {
        let imported = ImportedText(title: "Long", text: String(repeating: "a", count: 100))
        let capped = imported.capped(at: 60)
        XCTAssertEqual(capped.text.count, 60)
        XCTAssertEqual(capped.title, "Long")
        XCTAssertTrue(capped.warnings.contains { $0.contains("shortened to 60") })
        // No truncation, no warning.
        XCTAssertTrue(imported.capped(at: 200).warnings.isEmpty)
        // An existing character-limit warning is not duplicated.
        let already = ImportedText(
            text: String(repeating: "b", count: 100),
            warnings: ["Import stopped at the 60-character limit."]
        )
        XCTAssertEqual(already.capped(at: 60).warnings.count, 1)
    }

    // MARK: - PDF mixed-page merge

    func testPDFMergeDropsOCRLinesAlreadyInTextLayer() {
        let embedded = "The quick brown fox jumps over the lazy dog near the river bank"
        let ocr = """
        The quick brown fox jumps over the lazy dog
        Figure 1: a fox by the river
        near the river bank
        """
        let merged = AdvancedImporter.mergedPDFPageText(embedded: embedded, ocr: ocr)
        XCTAssertTrue(merged.hasPrefix(embedded))
        XCTAssertTrue(merged.contains("Figure 1: a fox by the river"))
        XCTAssertEqual(
            merged.components(separatedBy: "quick brown fox").count - 1, 1,
            merged
        )
    }

    func testPDFMergeWithEmptySides() {
        XCTAssertEqual(
            AdvancedImporter.mergedPDFPageText(embedded: "", ocr: "Scanned only"),
            "Scanned only"
        )
        XCTAssertEqual(
            AdvancedImporter.mergedPDFPageText(embedded: "Embedded only", ocr: ""),
            "Embedded only"
        )
    }
}
