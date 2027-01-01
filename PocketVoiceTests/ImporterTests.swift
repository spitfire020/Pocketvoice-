import Compression
import UserNotifications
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

    func testDOCXDeflateEntryExtractsText() throws {
        func makeDeflatedDOCX(entries: [(name: String, contents: String)]) -> Data {
            var data = Data()
            var central = Data()
            func appendU16(_ value: UInt16, to target: inout Data) {
                target.append(UInt8(value & 0xFF))
                target.append(UInt8((value >> 8) & 0xFF))
            }
            func appendU32(_ value: UInt32, to target: inout Data) {
                for shift in [0, 8, 16, 24] { target.append(UInt8((value >> shift) & 0xFF)) }
            }
            for entry in entries {
                let name = Data(entry.name.utf8)
                let raw = Data(entry.contents.utf8)
                let compressed = deflateRaw(raw)
                let crc = crc32(raw)
                let localOffset = UInt32(data.count)
                appendU32(0x0403_4B50, to: &data)
                appendU16(20, to: &data)
                appendU16(0, to: &data)
                appendU16(8, to: &data)
                appendU16(0, to: &data)
                appendU16(0, to: &data)
                appendU32(crc, to: &data)
                appendU32(UInt32(compressed.count), to: &data)
                appendU32(UInt32(raw.count), to: &data)
                appendU16(UInt16(name.count), to: &data)
                appendU16(0, to: &data)
                data.append(name)
                data.append(compressed)

                appendU32(0x0201_4B50, to: &central)
                appendU16(20, to: &central)
                appendU16(20, to: &central)
                appendU16(0, to: &central)
                appendU16(8, to: &central)
                appendU16(0, to: &central)
                appendU16(0, to: &central)
                appendU32(crc, to: &central)
                appendU32(UInt32(compressed.count), to: &central)
                appendU32(UInt32(raw.count), to: &central)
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

        let xml = documentXML(body: paragraph("Compressed DOCX works properly with libcompression."))
        let docx = makeDeflatedDOCX(entries: [(name: "word/document.xml", contents: xml)])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: "Deflated")
        XCTAssertEqual(imported.text, "Compressed DOCX works properly with libcompression.")
    }

    func testOCRSortedTopToBottomHandlesTiltedCycleSafely() {
        var obs: [OCRLineObservation] = [
            line("C", x: 0.2, y: 0.4850, width: 0.1, height: 0.03),
            line("B", x: 0.5, y: 0.4858, width: 0.1, height: 0.03),
            line("A", x: 0.8, y: 0.4866, width: 0.1, height: 0.03),
        ]
        for i in 0..<24 {
            let y = 0.4850 + Double(i) * 0.0005
            let x = Double((i * 7) % 24) * 0.035
            obs.append(line("T\(i)", x: x, y: y, width: 0.02, height: 0.03))
        }
        let sorted = OCRTextProcessor.sortedTopToBottom(obs)
        XCTAssertEqual(sorted.count, obs.count)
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

    // MARK: - EPUB fixtures & tests

    private func deflateRaw(_ input: Data) -> Data {
        guard !input.isEmpty else { return Data() }
        let capacity = max(64, input.count + 128)
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { dst.deallocate() }
        let encodedCount = input.withUnsafeBytes { rawSrc -> Int in
            guard let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(dst, capacity, srcBase, rawSrc.count, nil, COMPRESSION_ZLIB)
        }
        return encodedCount > 0 ? Data(bytes: dst, count: encodedCount) : input
    }

    private func makeEPUB(entries: [(name: String, contents: String, deflate: Bool)]) -> Data {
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
            let raw = Data(entry.contents.utf8)
            let compressed = entry.deflate ? deflateRaw(raw) : raw
            let method: UInt16 = entry.deflate ? 8 : 0
            let crc = crc32(raw)
            let localOffset = UInt32(data.count)

            appendU32(0x0403_4B50, to: &data)
            appendU16(20, to: &data)
            appendU16(0, to: &data)
            appendU16(method, to: &data)
            appendU16(0, to: &data)
            appendU16(0, to: &data)
            appendU32(crc, to: &data)
            appendU32(UInt32(compressed.count), to: &data)
            appendU32(UInt32(raw.count), to: &data)
            appendU16(UInt16(name.count), to: &data)
            appendU16(0, to: &data)
            data.append(name)
            data.append(compressed)

            appendU32(0x0201_4B50, to: &central)
            appendU16(20, to: &central)
            appendU16(20, to: &central)
            appendU16(0, to: &central)
            appendU16(method, to: &central)
            appendU16(0, to: &central)
            appendU16(0, to: &central)
            appendU32(crc, to: &central)
            appendU32(UInt32(compressed.count), to: &central)
            appendU32(UInt32(raw.count), to: &central)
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

    func testEPUBFollowsOPFSpineOrderReadsTitleAndPreservesStructure() throws {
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
            <dc:title>Harbor Stories &amp; Notes</dc:title>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="ch1" href="Text/z%20opening.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="Text/a_closing.xml" media-type="application/xhtml+xml"/>
            <item id="notes" href="Text/backmatter.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="nav"/>
            <itemref idref="ch1"/>
            <itemref idref="ch2"/>
            <itemref idref="notes" linear="no"/>
          </spine>
        </package>
        """
        let ch1 = """
        <html><head><title>Ignored</title></head><body>
          <h1>Chapter One</h1>
          <p>First paragraph of the opening chapter.</p>
          <p>Second paragraph with &ldquo;smart quotes&rdquo;.</p>
          <ul><li>Item alpha</li><li>Item beta</li></ul>
          <blockquote>A remembered quote.</blockquote>
        </body></html>
        """
        let ch2 = "<html><body><h2>Chapter Two</h2><p>The closing chapter follows spine order.</p></body></html>"
        let nav = "<html><body><nav>Table of Contents noise</nav></body></html>"
        let back = "<html><body><p>Non-linear footnote appendix.</p></body></html>"

        let epub = makeEPUB(entries: [
            (name: "mimetype", contents: "application/epub+zip", deflate: false),
            (name: "META-INF/container.xml", contents: container, deflate: true),
            (name: "OEBPS/content.opf", contents: opf, deflate: true),
            (name: "OEBPS/nav.xhtml", contents: nav, deflate: true),
            (name: "OEBPS/Text/z opening.xhtml", contents: ch1, deflate: true),
            (name: "OEBPS/Text/a_closing.xml", contents: ch2, deflate: true),
            (name: "OEBPS/Text/backmatter.xhtml", contents: back, deflate: true),
        ])

        let imported = try DocumentImporter.epubImportedText(from: epub, title: "fallback-name")
        XCTAssertEqual(imported.title, "Harbor Stories & Notes")
        XCTAssertFalse(imported.text.contains("Table of Contents noise"))
        XCTAssertFalse(imported.text.contains("Non-linear footnote appendix"))
        XCTAssertFalse(imported.text.contains("Ignored"))
        XCTAssertTrue(imported.text.contains("# Chapter One"))
        XCTAssertTrue(imported.text.contains("## Chapter Two"))
        XCTAssertTrue(imported.text.contains("• Item alpha"))
        XCTAssertTrue(imported.text.contains("> A remembered quote."))
        XCTAssertTrue(imported.text.contains("First paragraph of the opening chapter.\n\nSecond paragraph"))
        let ch1Range = try XCTUnwrap(imported.text.range(of: "Chapter One"))
        let ch2Range = try XCTUnwrap(imported.text.range(of: "Chapter Two"))
        XCTAssertLessThan(ch1Range.lowerBound, ch2Range.lowerBound)
        XCTAssertFalse(imported.warnings.isEmpty)
    }

    func testEPUBFallbackKeepsSingleTitlepageAndSupportsDirectoryBundle() throws {
        let single = makeEPUB(entries: [
            (name: "titlepage.xhtml", contents: "<html><body><p>Sole readable page.</p></body></html>", deflate: true),
        ])
        let fromData = try DocumentImporter.epubImportedText(from: single, title: "Single Page")
        XCTAssertEqual(fromData.title, "Single Page")
        XCTAssertTrue(fromData.text.contains("Sole readable page."))

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TestBook-\(UUID().uuidString).epub", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir.appendingPathComponent("OEBPS", isDirectory: true),
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try "<html><body><p>Exploded EPUB text.</p></body></html>"
            .write(to: tempDir.appendingPathComponent("OEBPS/ch1.xhtml"), atomically: true, encoding: .utf8)

        let fromDir = try DocumentImporter.epubImportedText(fromDirectory: tempDir, title: "Exploded")
        XCTAssertEqual(fromDir.title, "Exploded")
        XCTAssertTrue(fromDir.text.contains("Exploded EPUB text."))
    }

    @MainActor
    func testLibraryStoreAddOrFindTextDeduplicatesAndBackfillsTitle() {
        // Temp root, never the real app container (Area 6 P1-1).
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(libraryRoot: root)
        let uniqueText = "Auto-add test entry \(UUID().uuidString)"
        let first = store.addOrFindText(text: uniqueText, voice: PresetVoices.defaultVoice, sourceURL: nil, sourceTitle: nil)
        XCTAssertNotNil(first)
        XCTAssertEqual(first?.isNew, true)
        XCTAssertEqual(first?.clip.isDownloaded, false)
        XCTAssertNil(first?.clip.durationSeconds)

        let second = store.addOrFindText(
            text: "  \(uniqueText)  ",
            voice: PresetVoices.defaultVoice,
            sourceURL: "https://example.com/post",
            sourceTitle: "Recovered Title"
        )
        XCTAssertEqual(second?.isNew, false)
        XCTAssertEqual(second?.clip.id, first?.clip.id)
        XCTAssertEqual(second?.clip.sourceTitle, "Recovered Title")
        XCTAssertEqual(second?.clip.sourceURL, "https://example.com/post")

        if let clip = first?.clip {
            store.delete(clip)
        }
    }

    @MainActor
    func testLibraryStoreUpdateTextPersistsChanges() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("library-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = LibraryStore(libraryRoot: root)
        let initial = "Original text \(UUID().uuidString)"
        let updated = "Edited text \(UUID().uuidString)"
        guard let added = store.addOrFindText(text: initial, voice: PresetVoices.defaultVoice) else {
            XCTFail("Expected clip to be added")
            return
        }
        defer { store.delete(added.clip) }

        XCTAssertTrue(store.updateText(clipID: added.clip.id, text: "  \(updated)  "))
        let refreshed = store.clips.first(where: { $0.id == added.clip.id })
        XCTAssertEqual(refreshed?.text, updated)
        XCTAssertFalse(store.updateText(clipID: added.clip.id, text: "   "))
        XCTAssertFalse(store.updateText(clipID: UUID(), text: "Missing clip"))
    }

    @MainActor
    func testImportCoordinatorPastedSubtitlesAndPlainTextSaveDirectlyToLibrary() async {
        // Save/restore: never leak onboarding state (Area 6 P1-1).
        let previousOnboarding = UserDefaults.standard.object(forKey: "hasSeenOnboarding")
        defer {
            if let previousOnboarding {
                UserDefaults.standard.set(previousOnboarding, forKey: "hasSeenOnboarding")
            } else {
                UserDefaults.standard.removeObject(forKey: "hasSeenOnboarding")
            }
        }
        UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
        let appState = AppState()
        let marker = UUID().uuidString
        let srt = """
        1
        00:00:01,000 --> 00:00:03,000
        Hello from subtitle \(marker)

        2
        00:00:03,500 --> 00:00:06,000
        Second subtitle line
        """
        appState.importCoordinator.importPastedString(srt)
        // accept() is async since the tombstone change; the direct save
        // lands on a later MainActor turn, so wait for the clip.
        var saved = appState.libraryStore.clips.first { $0.text.contains(marker) }
        var attempts = 0
        while saved == nil, attempts < 100 {
            await Task.yield()
            attempts += 1
            saved = appState.libraryStore.clips.first { $0.text.contains(marker) }
        }
        XCTAssertNotNil(saved)
        XCTAssertEqual(appState.selectedTab, .library)
        XCTAssertFalse(saved?.text.contains("00:00:01") ?? true)
        if let saved { appState.libraryStore.delete(saved) }
    }

    @MainActor
    func testImportCoordinatorRoutesYouTubeAndSpotifyLinks() {
        // Save/restore: never leak onboarding state (Area 6 P1-1).
        let previousOnboarding = UserDefaults.standard.object(forKey: "hasSeenOnboarding")
        defer {
            if let previousOnboarding {
                UserDefaults.standard.set(previousOnboarding, forKey: "hasSeenOnboarding")
            } else {
                UserDefaults.standard.removeObject(forKey: "hasSeenOnboarding")
            }
        }
        UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
        let appState = AppState()

        appState.importCoordinator.extractURL("https://www.youtube.com/watch?v=dQw4w9WgXcQ")
        XCTAssertTrue(appState.importCoordinator.showYouTubeHelp)
        XCTAssertEqual(appState.selectedTab, .library)

        appState.importCoordinator.dismissAllPresentations()
        appState.importCoordinator.extractURL("https://open.spotify.com/episode/12345")
        XCTAssertNotNil(appState.importCoordinator.errorMessage)
        XCTAssertTrue(appState.importCoordinator.errorMessage?.contains("Spotify") ?? false)
        XCTAssertEqual(appState.selectedTab, .library)
    }

    @MainActor
    func testDeepLinkTabCreateSelectsLibraryAndOpensComposer() {
        // Save/restore: never leak onboarding state (Area 6 P1-1).
        let previousOnboarding = UserDefaults.standard.object(forKey: "hasSeenOnboarding")
        defer {
            if let previousOnboarding {
                UserDefaults.standard.set(previousOnboarding, forKey: "hasSeenOnboarding")
            } else {
                UserDefaults.standard.removeObject(forKey: "hasSeenOnboarding")
            }
        }
        UserDefaults.standard.set(true, forKey: "hasSeenOnboarding")
        let appState = AppState()
        guard let url = URL(string: "pocketvoice://tab/create") else {
            XCTFail("Invalid URL")
            return
        }
        appState.handleIncomingURL(url)
        XCTAssertEqual(appState.selectedTab, .library)
        if case .composer = appState.importCoordinator.activeSheet {
            // expected
        } else {
            XCTFail("Expected composer sheet to open for pocketvoice://tab/create")
        }
    }

    // MARK: - Area 5 adversarial

    func testDOCXHiddenRunsDropped() {
        let xml = """
        <w:document><w:body>
        <w:p><w:r><w:t>Visible paragraph text.</w:t></w:r></w:p>
        <w:p><w:r><w:rPr><w:vanish/></w:rPr><w:t>Hidden secret text.</w:t></w:r></w:p>
        </w:body></w:document>
        """
        let text = AdvancedImporter.docxText(fromXML: xml)
        XCTAssertTrue(text.contains("Visible"))
        XCTAssertFalse(text.contains("Hidden secret"))
    }

    func testCoverPixelBombRejected() {
        // PNG header declaring 30000x30000 without a real bitmap.
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        png.append(contentsOf: [0, 0, 0, 13])
        png.append(contentsOf: Array("IHDR".utf8))
        png.append(contentsOf: [0, 0, 0x75, 0x30, 0, 0, 0x75, 0x30,
                                8, 2, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertFalse(CoverArt.isDecodableCoverImage(png))
        XCTAssertFalse(CoverArt.isDecodableCoverImage(Data("not an image".utf8)))
    }

    func testSniffingHelpers() {
        XCTAssertTrue(DocumentImporter.looksLikeZipContainer(
            Data([0x50, 0x4B, 0x03, 0x04, 0, 0])))
        XCTAssertFalse(DocumentImporter.looksLikeZipContainer(
            Data("plain text".utf8)))
        let utf16 = Data("Hello world, this is a test.".utf16.flatMap {
            [UInt8($0 & 0xFF), UInt8($0 >> 8)]
        })
        XCTAssertTrue(DocumentImporter.looksLikeUTF16WithoutBOM(utf16))
    }

    func testOCRNaNConfidenceDropped() {
        let result = OCRTextProcessor.process(lines: [
            OCRLineObservation(
                text: "Good line", confidence: 0.9,
                boundingBox: CGRect(x: 0, y: 0.8, width: 0.5, height: 0.05)),
            OCRLineObservation(
                text: "NaN line", confidence: .nan,
                boundingBox: CGRect(x: 0, y: 0.6, width: 0.5, height: 0.05)),
        ])
        XCTAssertTrue(result.text.contains("Good line"))
        XCTAssertFalse(result.text.contains("NaN line"))
    }

    @MainActor
    func testExternalImportStagedNotFetched() {
        let coordinator = ImportCoordinator()
        coordinator.pendingExternalImports = []
        var terminalFired = false
        coordinator.extractURL("https://example.com/story", shared: true) {
            terminalFired = true
        }
        XCTAssertEqual(coordinator.pendingExternalImports.count, 1)
        XCTAssertFalse(coordinator.isExtracting,
                       "external URL must not fetch before confirmation")
        XCTAssertFalse(terminalFired,
                       "inbox must not clear while merely staged")
        coordinator.cancelPendingExternalImport()
        XCTAssertTrue(coordinator.pendingExternalImports.isEmpty)
        XCTAssertTrue(terminalFired)
    }

    // I12 double-confirm reconcile: a payload already confirmed at
    // the app-level gate (PR #108) executes without staging again;
    // the gate is one-shot, so a repeat stages for confirmation.
    @MainActor
    func testAlreadyConfirmedExternalImportDoesNotRestage() {
        ExternalImportConfirmationGate.resetForTesting()
        let coordinator = ImportCoordinator()
        coordinator.pendingExternalImports = []
        var terminalCount = 0
        ExternalImportConfirmationGate.markConfirmed(
            url: nil, text: "Confirmed shared body")
        XCTAssertTrue(coordinator.acceptSharedText(
            "Confirmed shared body", title: nil, sourceURL: nil))
        XCTAssertTrue(coordinator.pendingExternalImports.isEmpty,
                      "already-confirmed payload was staged a second time")
        // Second identical arrival: gate consumed, must confirm.
        XCTAssertTrue(coordinator.stageExternalImport(
            url: nil, text: "Confirmed shared body",
            title: nil, sourceURL: nil) { terminalCount += 1 })
        XCTAssertEqual(coordinator.pendingExternalImports.count, 1)
        XCTAssertEqual(terminalCount, 0)
        coordinator.cancelPendingExternalImport()
        XCTAssertEqual(terminalCount, 1)
        ExternalImportConfirmationGate.resetForTesting()
    }

    // Matrix fix: the confirmation gate keys on title+sourceURL
    // too, so same-body/different-metadata does not inherit a
    // confirmation; and gate-consume removes a staged duplicate.
    @MainActor
    func testGateKeyIncludesTitleAndSourceAndConsumeRemovesStagedDuplicate() {
        ExternalImportConfirmationGate.resetForTesting()
        defer { ExternalImportConfirmationGate.resetForTesting() }
        // Title mismatch must not consume.
        ExternalImportConfirmationGate.markConfirmed(
            url: nil, text: "Gate body", title: "Real title",
            sourceURL: "https://example.com/story")
        XCTAssertFalse(ExternalImportConfirmationGate.consume(
            url: nil, text: "Gate body", title: "Forged title",
            sourceURL: "https://example.com/story"))
        // Source mismatch must not consume (re-mark: consume above
        // was a different key, so the original mark remains).
        XCTAssertFalse(ExternalImportConfirmationGate.consume(
            url: nil, text: "Gate body", title: "Real title",
            sourceURL: "https://evil.example/story"))
        XCTAssertTrue(ExternalImportConfirmationGate.consume(
            url: nil, text: "Gate body", title: "Real title",
            sourceURL: "https://example.com/story"))

        // Staged duplicate is removed when the gate executes.
        let coordinator = ImportCoordinator()
        coordinator.pendingExternalImports = []
        var stagedTerminal = 0
        XCTAssertTrue(coordinator.stageExternalImport(
            url: nil, text: "Duplicate body", title: "T",
            sourceURL: "https://example.com/a") { stagedTerminal += 1 })
        XCTAssertEqual(coordinator.pendingExternalImports.count, 1)
        ExternalImportConfirmationGate.markConfirmed(
            url: nil, text: "Duplicate body", title: "T",
            sourceURL: "https://example.com/a")
        XCTAssertTrue(coordinator.stageExternalImport(
            url: nil, text: "Duplicate body", title: "T",
            sourceURL: "https://example.com/a"))
        XCTAssertTrue(coordinator.pendingExternalImports.isEmpty,
                      "staged duplicate survived gate-consume")
        XCTAssertEqual(stagedTerminal, 1,
                       "staged duplicate terminal callback must fire once")
    }

    // Bounded staging queue drops oldest with a notice, never
    // silently, and fires the dropped item's terminal callback.
    @MainActor
    func testStagingCapDropsOldestWithNotice() {
        ExternalImportConfirmationGate.resetForTesting()
        let coordinator = ImportCoordinator()
        coordinator.pendingExternalImports = []
        var droppedTerminal = false
        for index in 0...10 {
            coordinator.stageExternalImport(
                url: nil, text: "Share number \(index)",
                title: nil, sourceURL: nil,
                onTerminal: index == 0 ? { droppedTerminal = true } : nil)
        }
        XCTAssertEqual(coordinator.pendingExternalImports.count, 10)
        XCTAssertTrue(droppedTerminal)
        XCTAssertNotNil(coordinator.notice)
        while !coordinator.pendingExternalImports.isEmpty {
            coordinator.cancelPendingExternalImport()
        }
    }

    // MARK: - DOCX comments / true numbering / multi-section parts

    func testDOCXCommentsIncludedWithAuthorAndAnchor() throws {
        let body = """
        <w:p><w:commentRangeStart w:id="7"/><w:r><w:t>Anchored phrase</w:t></w:r><w:commentRangeEnd w:id="7"/><w:r><w:commentReference w:id="7"/></w:r></w:p>
        \(paragraph("Body text."))
        """
        let comments = """
        <?xml version="1.0"?><w:comments xmlns:w="urn:x">
        <w:comment w:id="7" w:author="Ada"><w:p><w:r><w:t>Check this claim.</w:t></w:r></w:p></w:comment>
        </w:comments>
        """
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: body)),
            (name: "word/comments.xml", contents: comments),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: nil)
        XCTAssertTrue(imported.text.contains("Comments:"), imported.text)
        XCTAssertTrue(imported.text.contains("Ada:"), imported.text)
        XCTAssertTrue(imported.text.contains("Anchored phrase"), imported.text)
        XCTAssertTrue(imported.text.contains("Check this claim."), imported.text)
        XCTAssertTrue(imported.warnings.contains { $0.contains("comment") })
    }

    func testDOCXTrueNumberingDecimalRestartAndStartOverride() throws {
        func item(_ text: String, numID: Int, level: Int = 0) -> String {
            "<w:p><w:pPr><w:numPr><w:ilvl w:val=\"\(level)\"/><w:numId w:val=\"\(numID)\"/></w:numPr></w:pPr><w:r><w:t>\(text)</w:t></w:r></w:p>"
        }
        let numbering = """
        <?xml version="1.0"?><w:numbering xmlns:w="urn:x">
        <w:abstractNum w:abstractNumId="1">
          <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="decimal"/><w:lvlText w:val="%1."/></w:lvl>
          <w:lvl w:ilvl="1"><w:start w:val="1"/><w:numFmt w:val="lowerLetter"/><w:lvlText w:val="%2)"/></w:lvl>
        </w:abstractNum>
        <w:num w:numId="5"><w:abstractNumId w:val="1"/></w:num>
        <w:num w:numId="6"><w:abstractNumId w:val="1"/><w:lvlOverride w:ilvl="0"><w:startOverride w:val="10"/></w:lvlOverride></w:num>
        </w:numbering>
        """
        let body = item("First", numID: 5) + item("Sub one", numID: 5, level: 1)
            + item("Sub two", numID: 5, level: 1) + item("Second", numID: 5)
            + item("Sub again", numID: 5, level: 1)
            + item("Tenth", numID: 6) + item("Eleventh", numID: 6)
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: body)),
            (name: "word/numbering.xml", contents: numbering),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: nil)
        XCTAssertTrue(imported.text.contains("1. First"), imported.text)
        XCTAssertTrue(imported.text.contains("a) Sub one"), imported.text)
        XCTAssertTrue(imported.text.contains("b) Sub two"), imported.text)
        XCTAssertTrue(imported.text.contains("2. Second"), imported.text)
        // Sub-level restarts after the parent advances.
        XCTAssertTrue(imported.text.contains("a) Sub again"), imported.text)
        // Separate numbering instance with startOverride.
        XCTAssertTrue(imported.text.contains("10. Tenth"), imported.text)
        XCTAssertTrue(imported.text.contains("11. Eleventh"), imported.text)
        XCTAssertFalse(imported.text.contains("• First"), imported.text)
    }

    func testDOCXStyleLinkedNumberingAndNumIDZeroSuppression() throws {
        let numbering = """
        <?xml version="1.0"?><w:numbering xmlns:w="urn:x">
        <w:abstractNum w:abstractNumId="1">
          <w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="upperRoman"/><w:lvlText w:val="%1."/></w:lvl>
        </w:abstractNum>
        <w:num w:numId="3"><w:abstractNumId w:val="1"/></w:num>
        </w:numbering>
        """
        let styles = """
        <?xml version="1.0"?><w:styles xmlns:w="urn:x">
        <w:style w:styleId="ListNumber"><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="3"/></w:numPr></w:pPr></w:style>
        </w:styles>
        """
        let body = """
        <w:p><w:pPr><w:pStyle w:val="ListNumber"/></w:pPr><w:r><w:t>Alpha</w:t></w:r></w:p>
        <w:p><w:pPr><w:pStyle w:val="ListNumber"/></w:pPr><w:r><w:t>Beta</w:t></w:r></w:p>
        <w:p><w:pPr><w:pStyle w:val="ListNumber"/><w:numPr><w:numId w:val="0"/></w:numPr></w:pPr><w:r><w:t>Plain</w:t></w:r></w:p>
        """
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: body)),
            (name: "word/numbering.xml", contents: numbering),
            (name: "word/styles.xml", contents: styles),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: nil)
        XCTAssertTrue(imported.text.contains("I. Alpha"), imported.text)
        XCTAssertTrue(imported.text.contains("II. Beta"), imported.text)
        XCTAssertFalse(imported.text.contains("III. Plain"), imported.text)
    }

    func testDOCXMultipleHeadersDeduped() throws {
        let header = documentXML(body: paragraph("Running head"))
        let docx = makeDOCX(entries: [
            (name: "word/document.xml", contents: documentXML(body: paragraph("Body."))),
            (name: "word/header1.xml", contents: header),
            (name: "word/header2.xml", contents: header),
            (name: "word/footer1.xml", contents: documentXML(body: paragraph("Page footer"))),
        ])
        let imported = try AdvancedImporter.docxImportedText(from: docx, title: nil)
        XCTAssertEqual(
            imported.text.components(separatedBy: "Running head").count - 1, 1,
            imported.text)
        XCTAssertTrue(imported.text.contains("Page footer"), imported.text)
    }

    // MARK: - OCR reading order beyond two columns

    func testOCRThreeColumnReadingOrder() {
        var lines: [OCRLineObservation] = []
        for (column, x) in [(0, 0.03), (1, 0.36), (2, 0.69)] {
            for row in 0..<3 {
                lines.append(line(
                    "C\(column)R\(row)", x: x,
                    y: 0.80 - Double(row) * 0.06, width: 0.28))
            }
        }
        let result = OCRTextProcessor.process(lines: lines.shuffled())
        XCTAssertEqual(
            result.text,
            "C0R0\nC0R1\nC0R2\n\nC1R0\nC1R1\nC1R2\n\nC2R0\nC2R1\nC2R2")
    }

    func testOCRMidPageHeadingBetweenColumnBlocks() {
        let lines = [
            line("L1", x: 0.05, y: 0.88, width: 0.40),
            line("R1", x: 0.55, y: 0.88, width: 0.40),
            line("L2", x: 0.05, y: 0.82, width: 0.40),
            line("R2", x: 0.55, y: 0.82, width: 0.40),
            line("Section heading", x: 0.05, y: 0.74, width: 0.90),
            line("L3", x: 0.05, y: 0.66, width: 0.40),
            line("R3", x: 0.55, y: 0.66, width: 0.40),
            line("L4", x: 0.05, y: 0.60, width: 0.40),
            line("R4", x: 0.55, y: 0.60, width: 0.40),
        ]
        let result = OCRTextProcessor.process(lines: lines)
        XCTAssertEqual(
            result.text,
            "L1\nL2\n\nR1\nR2\n\nSection heading\n\nL3\nL4\n\nR3\nR4")
    }

    func testOCRRightToLeftColumnOrder() {
        let lines = [
            line("يمين واحد", x: 0.55, y: 0.80, width: 0.40),
            line("يسار واحد", x: 0.05, y: 0.80, width: 0.40),
            line("يمين اثنان", x: 0.55, y: 0.74, width: 0.40),
            line("يسار اثنان", x: 0.05, y: 0.74, width: 0.40),
        ]
        let result = OCRTextProcessor.process(lines: lines)
        XCTAssertTrue(
            result.text.hasPrefix("يمين واحد\nيمين اثنان"),
            result.text)
    }

    // MARK: - Notifications state + external-import FIFO

    func testNotificationPermissionStateMapping() {
        XCTAssertEqual(NotificationPermissionState(.authorized), .enabled)
        XCTAssertEqual(NotificationPermissionState(.provisional), .enabled)
        XCTAssertEqual(NotificationPermissionState(.ephemeral), .enabled)
        XCTAssertEqual(NotificationPermissionState(.denied), .denied)
        XCTAssertEqual(NotificationPermissionState(.notDetermined), .notDetermined)
        XCTAssertEqual(NotificationPermissionState.denied.settingsValue, "Off")
    }

    @MainActor
    func testExternalImportFIFOOrderAndTitleDistinctDedupe() {
        ExternalImportConfirmationGate.resetForTesting()
        defer { ExternalImportConfirmationGate.resetForTesting() }
        let coordinator = ImportCoordinator()
        coordinator.pendingExternalImports = []
        coordinator.stageExternalImport(
            url: nil, text: "Same body", title: "First",
            sourceURL: "https://example.com/a")
        coordinator.stageExternalImport(
            url: "https://example.com/b", text: nil, title: nil, sourceURL: nil)
        // Same body, different title/source: a distinct queued
        // import, not a duplicate to drop.
        coordinator.stageExternalImport(
            url: nil, text: "Same body", title: "Second",
            sourceURL: "https://example.com/c")
        XCTAssertEqual(coordinator.pendingExternalImports.count, 3)
        XCTAssertEqual(coordinator.pendingExternalImports[0].title, "First")
        XCTAssertEqual(
            coordinator.pendingExternalImports[1].url, "https://example.com/b")
        XCTAssertEqual(coordinator.pendingExternalImports[2].title, "Second")
        // Exact duplicate still dedupes.
        coordinator.stageExternalImport(
            url: nil, text: "Same body", title: "First",
            sourceURL: "https://example.com/a")
        XCTAssertEqual(coordinator.pendingExternalImports.count, 3)
        while !coordinator.pendingExternalImports.isEmpty {
            coordinator.cancelPendingExternalImport()
        }
    }
}
