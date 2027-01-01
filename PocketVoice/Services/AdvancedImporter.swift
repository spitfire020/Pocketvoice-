import Compression
import Foundation
import PDFKit
import UIKit

/// Compiled DOCX regexes, built once and reused.
///
/// Every pattern string below is byte-identical to the pattern the
/// previous code compiled at each call site, with the same (empty)
/// options, so match results — and therefore extracted text,
/// warnings and chapter splits — are unchanged; only compilation
/// cost is removed. `NSRegularExpression` matching is thread-safe,
/// so sharing instances across concurrent imports is safe. The two
/// name-parameterised families (attribute lookup, `<w:name>` tag
/// lookup) are cached by name behind a lock; the pattern is built
/// only on a cache miss, from the same interpolation as before.
private enum DOCXRegex {
    static let comment = try? NSRegularExpression(
        pattern: #"<w:comment\b([^>]*)>([\s\S]*?)</w:comment>"#)
    static let commentAnchor = try? NSRegularExpression(
        pattern: #"<w:commentRangeStart\b[^>]*w:id="([^"]*)"[^>]*/>([\s\S]*?)<w:commentRangeEnd\b[^>]*w:id="\1"[^>]*/>"#)
    static let abstractNum = try? NSRegularExpression(
        pattern: #"<w:abstractNum\b([^>]*)>([\s\S]*?)</w:abstractNum>"#)
    static let lvl = try? NSRegularExpression(
        pattern: #"<w:lvl\b([^>]*)>([\s\S]*?)</w:lvl>"#)
    static let num = try? NSRegularExpression(
        pattern: #"<w:num\b([^>]*)>([\s\S]*?)</w:num>"#)
    static let lvlOverride = try? NSRegularExpression(
        pattern: #"<w:lvlOverride\b([^>]*)>([\s\S]*?)</w:lvlOverride>"#)
    static let style = try? NSRegularExpression(
        pattern: #"<w:style\b([^>]*)>([\s\S]*?)</w:style>"#)
    static let basedOn = try? NSRegularExpression(
        pattern: #"<w:basedOn\b[^>]*>"#)
    static let numPr = try? NSRegularExpression(
        pattern: #"<w:numPr>([\s\S]*?)</w:numPr>"#)
    static let footnote = try? NSRegularExpression(
        pattern: #"<w:footnote\b([^>]*)>([\s\S]*?)</w:footnote>"#)
    static let alternateContentFallback = try? NSRegularExpression(
        pattern: #"<mc:Fallback\b[^>]*>[\s\S]*?</mc:Fallback>"#)
    static let tag = try? NSRegularExpression(
        pattern: #"<!\[CDATA\[[\s\S]*?\]\]>|<(?:"[^"]*"|'[^']*'|[^>"'])*>"#)
    static let entity = try? NSRegularExpression(
        pattern: #"&(?:([a-zA-Z]+)|#(\d+)|#x([0-9a-fA-F]+));"#)

    private final class NameCache: @unchecked Sendable {
        private let lock = NSLock()
        private var attributeRegexes: [String: NSRegularExpression?] = [:]
        private var tagRegexes: [String: NSRegularExpression?] = [:]

        func attribute(named name: String) -> NSRegularExpression? {
            lock.lock()
            defer { lock.unlock() }
            if let cached = attributeRegexes[name] { return cached }
            let pattern = "\(NSRegularExpression.escapedPattern(for: name))\\s*=\\s*\"([^\"]*)\""
            let regex = try? NSRegularExpression(pattern: pattern)
            attributeRegexes[name] = regex
            return regex
        }

        func tag(named name: String) -> NSRegularExpression? {
            lock.lock()
            defer { lock.unlock() }
            if let cached = tagRegexes[name] { return cached }
            let regex = try? NSRegularExpression(
                pattern: "<w:\(name)\\b[^>]*>")
            tagRegexes[name] = regex
            return regex
        }
    }

    private static let nameCache = NameCache()

    static func attribute(named name: String) -> NSRegularExpression? {
        nameCache.attribute(named: name)
    }

    static func tag(named name: String) -> NSRegularExpression? {
        nameCache.tag(named: name)
    }
}

/// DOCX, scanned-PDF and camera-scan text import.
///
/// Complements the basic txt/md importers:
/// - DOCX: minimal ZIP reader + `word/document.xml` extraction that
///   understands AlternateContent, footnotes, tables, and lists.
/// - PDF: embedded text per page, with rendered-page OCR merged in
///   for scanned and mixed pages (see `extractPDFImportedText`).
/// - Camera scans (VisionKit) are OCR'd page by page in DocumentScanView.
///
/// All entry points return `ImportedText` so truncation, skipped
/// pages, and OCR problems are reported instead of silent; the
/// `extractText` variants are compatibility wrappers.
enum AdvancedImporter {
    enum ImportError: LocalizedError {
        case unsupported
        case unreadable(String)
        case noTextFound

        var errorDescription: String? {
            switch self {
            case .unsupported:
                return "That file type isn't supported for import yet."
            case .unreadable(let detail):
                return "Couldn't read that document: \(detail)"
            case .noTextFound:
                return "No readable text was found in that document."
            }
        }
    }

    static let maxDocumentBytes = 25_000_000
    /// Aggregate decompressed-XML budget across every DOCX part
    /// (document, numbering, styles, footnotes, comments, endnotes,
    /// headers/footers). Each part was already capped at
    /// `maxDocumentBytes`, but 24 parts at 25 MB each allowed
    /// ~600 MB of decompression + regex work from a 25 MB file.
    /// 50 MB is twice the single-part cap: `word/document.xml` is
    /// read first and can never be newly rejected by this budget
    /// (25 MB <= 50 MB), and an optional part that no longer fits
    /// is skipped exactly as a part over the old per-part cap was
    /// skipped (same output shape, same warnings, no new error).
    static let maxDOCXAggregateXMLBytes = 50_000_000
    /// PDFs are read lazily via PDFKit, so allow up to 150 MB (matching EPUBs).
    static let maxBookPDFBytes = 150_000_000
    static let maxPDFPages = 200
    static let maxBookPDFPages = 5_000
    static let maxBookPDFCharacters = 20_000_000
    static let maxOCRPagesPerChapter = 40
    static let pdfChunkMaxPages = 20
    static let pdfChunkMaxCharacters = 40_000
    /// Embedded text shorter than this is treated as a scanned page
    /// (or a page whose text layer is only a header/footer) and the
    /// rendered page is OCR'd instead.
    static let scannedPageTextThreshold = 40
    /// Pages with a modest text layer may still be mixed (a scanned
    /// figure or sidebar next to real text), so they are OCR'd too
    /// and the OCR is merged by word overlap. Pages with more
    /// embedded text than this are trusted as born-digital.
    static let mixedPageTextThreshold = 600

    /// Extracts text from a DOCX or PDF file URL (security-scoped
    /// access is the caller's responsibility).
    static func extractImportedText(from url: URL) async throws -> ImportedText {
        switch url.pathExtension.lowercased() {
        case "docx":
            return try await extractDOCXImportedTextDetached(from: url)
        case "pdf":
            return try await extractPDFImportedText(from: url)
        default:
            throw ImportError.unsupported
        }
    }

    static func extractText(from url: URL) async throws -> String {
        try await extractImportedText(from: url).text
    }

    // MARK: - DOCX

    static func extractDOCXImportedText(from url: URL) throws -> ImportedText {
        let data = try readCapped(url)
        return try docxImportedText(from: data, title: ImportedText.title(fromFileURL: url))
    }

    static func extractDOCX(from url: URL) throws -> String {
        try extractDOCXImportedText(from: url).text
    }

    /// DOCX read + parse off the caller's actor. The synchronous
    /// entry points above stay for tests and existing callers;
    /// async callers (which may be on the main actor) must not run
    /// up to 25 MB of file IO plus XML regex work inline.
    ///
    /// Security scope: access remains the caller's responsibility,
    /// exactly as documented on `extractImportedText`. The caller
    /// awaits this function, so a scope it opened stays open for
    /// the whole detached read — the same arrangement the EPUB and
    /// sniffing routes in `DocumentImporter` already rely on.
    /// Cancellation of the awaiting task cancels the detached work;
    /// checkpoints between DOCX parts turn that into
    /// `CancellationError` instead of a late result.
    static func extractDOCXImportedTextDetached(
        from url: URL
    ) async throws -> ImportedText {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try extractDOCXImportedText(from: url)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// DOCX extraction from raw container bytes. Split from the URL
    /// entry point so tests can build fixtures in code.
    static func docxImportedText(
        from data: Data,
        title: String?,
        aggregateXMLBudgetBytes: Int = maxDOCXAggregateXMLBytes
    ) throws -> ImportedText {
        try PerfSignpost.measure(.docxParse, count: data.count) {
            try docxImportedTextMeasured(
                from: data, title: title,
                aggregateXMLBudgetBytes: aggregateXMLBudgetBytes)
        }
    }

    private static func docxImportedTextMeasured(
        from data: Data,
        title: String?,
        aggregateXMLBudgetBytes: Int
    ) throws -> ImportedText {
        // Remaining aggregate decompressed-XML budget. Each part is
        // extracted with the smaller of the per-part cap and the
        // remaining budget, and its decompressed size is charged
        // whether or not it decodes. `ZipReader.entry` returns nil
        // over its cap, so an over-budget optional part degrades
        // exactly like an absent/corrupt/over-cap part did before.
        var remainingXMLBytes = max(0, aggregateXMLBudgetBytes)
        func budgetedEntry(named name: String) -> Data? {
            let cap = min(maxDocumentBytes, remainingXMLBytes)
            guard cap > 0,
                  let part = ZipReader.entry(
                    named: name, in: data, maxOutputBytes: cap)
            else { return nil }
            remainingXMLBytes -= part.count
            return part
        }
        guard let xmlData = budgetedEntry(named: "word/document.xml"),
              let xml = String(data: xmlData, encoding: .utf8)
        else {
            throw ImportError.unreadable("not a valid .docx file")
        }
        var warnings: [String] = []
        // True list numbering (word/numbering.xml) and style-linked
        // numbering (word/styles.xml): without these every list was
        // flattened to bullets and numbered steps lost their order.
        let numbering = budgetedEntry(named: "word/numbering.xml")
            .flatMap { String(data: $0, encoding: .utf8) }
            .map { docxNumbering(fromXML: $0) } ?? DOCXNumbering()
        let styles = budgetedEntry(named: "word/styles.xml")
            .flatMap { String(data: $0, encoding: .utf8) }
            .map { docxStyles(fromXML: $0) } ?? [:]
        var text = String(docxText(fromXML: xml, numbering: numbering, styles: styles)
            .prefix(ArticleExtractor.maxArticleCharacters))
        try Task.checkCancellation()
        if let footnotesData = budgetedEntry(named: "word/footnotes.xml"),
           let footnotesXML = String(data: footnotesData, encoding: .utf8) {
            let footnotes = docxFootnotes(fromXML: footnotesXML)
            if !footnotes.isEmpty {
                let section = footnotes.enumerated()
                    .map { "\($0.offset + 1). \($0.element)" }
                    .joined(separator: "\n")
                text = text.isEmpty ? section : text + "\n\nFootnotes:\n" + section
                warnings.append(
                    "Included \(footnotes.count) footnote\(footnotes.count == 1 ? "" : "s") at the end of the imported text."
                )
            }
        }
        // Comments (word/comments.xml) were silently dropped.
        // Include them labelled, with author and the anchored text
        // they refer to, like footnotes.
        try Task.checkCancellation()
        if let commentsData = budgetedEntry(named: "word/comments.xml"),
           let commentsXML = String(data: commentsData, encoding: .utf8) {
            let comments = docxComments(
                fromXML: commentsXML, documentXML: xml,
                numbering: numbering, styles: styles)
            if !comments.isEmpty,
               text.count < ArticleExtractor.maxArticleCharacters {
                let section = comments.enumerated().map { index, comment in
                    var line = "\(index + 1). "
                    if let author = comment.author, !author.isEmpty {
                        line += "\(author): "
                    }
                    if let anchor = comment.anchor, !anchor.isEmpty {
                        line += "on \u{201C}\(anchor)\u{201D} — "
                    }
                    return line + comment.body
                }.joined(separator: "\n")
                text = text.isEmpty ? section : text + "\n\nComments:\n" + section
                warnings.append(
                    "Included \(comments.count) comment\(comments.count == 1 ? "" : "s") at the end of the imported text."
                )
            }
        }
        // Headers/footers/endnotes were silently dropped; include
        // them labelled (bounded, same total cap). Multi-section
        // documents carry header1...headerN / footer1...footerN
        // (first/even/default variants); identical repeats across
        // sections are included once.
        var seenPartTexts = Set<String>()
        var partLabels: [(part: String, label: String)] = [
            ("word/endnotes.xml", "Endnotes"),
        ]
        for index in 1...9 {
            partLabels.append(("word/header\(index).xml",
                               index == 1 ? "Header" : "Header \(index)"))
            partLabels.append(("word/footer\(index).xml",
                               index == 1 ? "Footer" : "Footer \(index)"))
        }
        for (part, label) in partLabels {
            try Task.checkCancellation()
            if let partData = budgetedEntry(named: part),
               let partXML = String(data: partData, encoding: .utf8) {
                let partText = docxText(
                    fromXML: partXML, numbering: numbering, styles: styles)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !partText.isEmpty,
                   seenPartTexts.insert(partText).inserted,
                   text.count < ArticleExtractor.maxArticleCharacters {
                    text += "\n\n\(label):\n" + partText
                    warnings.append("Included the document \(label.lowercased()) at the end.")
                }
            }
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportError.noTextFound }
        return ImportedText(title: title, text: trimmed, warnings: warnings)
            .capped(at: ArticleExtractor.maxArticleCharacters)
    }

    /// Paragraphs become blocks separated by a blank line; list items
    /// and table rows keep single line breaks (bullets for lists,
    /// tabs between table cells) so their structure survives into
    /// the spoken text.
    static func docxText(
        fromXML xml: String,
        numbering: DOCXNumbering = DOCXNumbering(),
        styles: [String: DOCXStyle] = [:]
    ) -> String {
        joinBlocks(docxBlocks(fromXML: xml, numbering: numbering, styles: styles))
    }

    struct DOCXComment: Equatable {
        var author: String?
        var body: String
        var anchor: String?
    }

    /// Comments in document order with author and anchored text
    /// (`w:commentRangeStart`...`w:commentRangeEnd` in the body).
    static func docxComments(
        fromXML xml: String, documentXML: String,
        numbering: DOCXNumbering = DOCXNumbering(),
        styles: [String: DOCXStyle] = [:]
    ) -> [DOCXComment] {
        let cleaned = strippingAlternateContentFallback(xml)
        guard let regex = DOCXRegex.comment else { return [] }
        var anchors: [String: String] = [:]
        if let anchorRegex = DOCXRegex.commentAnchor {
            let nsRange = NSRange(documentXML.startIndex..., in: documentXML)
            for match in anchorRegex.matches(in: documentXML, range: nsRange) {
                guard let idRange = Range(match.range(at: 1), in: documentXML),
                      let bodyRange = Range(match.range(at: 2), in: documentXML)
                else { continue }
                let anchored = docxText(
                    fromXML: String(documentXML[bodyRange]),
                    numbering: numbering, styles: styles)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !anchored.isEmpty {
                    anchors[String(documentXML[idRange])] =
                        String(anchored.prefix(200))
                }
            }
        }
        var comments: [DOCXComment] = []
        let nsRange = NSRange(cleaned.startIndex..., in: cleaned)
        for match in regex.matches(in: cleaned, range: nsRange) {
            guard let attrsRange = Range(match.range(at: 1), in: cleaned),
                  let bodyRange = Range(match.range(at: 2), in: cleaned)
            else { continue }
            let attrs = String(cleaned[attrsRange])
            let body = joinBlocks(docxBlocks(
                fromXML: String(cleaned[bodyRange]),
                numbering: numbering, styles: styles))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            let id = attributeValue(named: "w:id", in: attrs)
            comments.append(DOCXComment(
                author: attributeValue(named: "w:author", in: attrs),
                body: body.replacingOccurrences(of: "\n\n", with: "\n"),
                anchor: id.flatMap { anchors[$0] }
            ))
        }
        return comments
    }

    // MARK: - DOCX numbering & styles

    struct DOCXNumberingLevel: Equatable {
        var format: String = "bullet"
        var start: Int = 1
        var text: String = ""
        /// Level after which this level restarts; nil = default
        /// (any higher level), 0 = never restart.
        var restart: Int? = nil
    }

    struct DOCXNumbering: Equatable {
        var abstractLevels: [Int: [Int: DOCXNumberingLevel]] = [:]
        var abstractIDByNumID: [Int: Int] = [:]
        var startOverrides: [Int: [Int: Int]] = [:]

        func level(numID: Int, level: Int) -> DOCXNumberingLevel? {
            guard let abstractID = abstractIDByNumID[numID] else { return nil }
            return abstractLevels[abstractID]?[level]
        }
        func start(numID: Int, level: Int) -> Int {
            startOverrides[numID]?[level]
                ?? self.level(numID: numID, level: level)?.start ?? 1
        }
    }

    struct DOCXStyle: Equatable {
        var basedOn: String? = nil
        var numID: Int? = nil
        var level: Int? = nil
    }

    static func docxNumbering(fromXML xml: String) -> DOCXNumbering {
        var numbering = DOCXNumbering()
        func blocks(
            _ regex: NSRegularExpression?, in text: String
        ) -> [(attrs: String, body: String)] {
            guard let regex else { return [] }
            let range = NSRange(text.startIndex..., in: text)
            return regex.matches(in: text, range: range).compactMap { match in
                guard let a = Range(match.range(at: 1), in: text),
                      let b = Range(match.range(at: 2), in: text) else { return nil }
                return (String(text[a]), String(text[b]))
            }
        }
        func childValue(_ name: String, in body: String) -> String? {
            guard let regex = DOCXRegex.tag(named: name) else { return nil }
            let range = NSRange(body.startIndex..., in: body)
            guard let match = regex.firstMatch(in: body, range: range),
                  let tagRange = Range(match.range, in: body) else { return nil }
            return attributeValue(named: "w:val", in: String(body[tagRange]))
        }
        for abstract in blocks(DOCXRegex.abstractNum, in: xml) {
            guard let idText = attributeValue(named: "w:abstractNumId", in: abstract.attrs),
                  let abstractID = Int(idText) else { continue }
            var levels: [Int: DOCXNumberingLevel] = [:]
            for lvl in blocks(DOCXRegex.lvl, in: abstract.body) {
                guard let ilvlText = attributeValue(named: "w:ilvl", in: lvl.attrs),
                      let ilvl = Int(ilvlText), (0...8).contains(ilvl) else { continue }
                levels[ilvl] = DOCXNumberingLevel(
                    format: childValue("numFmt", in: lvl.body) ?? "bullet",
                    start: childValue("start", in: lvl.body).flatMap(Int.init) ?? 1,
                    text: childValue("lvlText", in: lvl.body) ?? "",
                    restart: childValue("lvlRestart", in: lvl.body).flatMap(Int.init)
                )
            }
            numbering.abstractLevels[abstractID] = levels
        }
        // <w:num> after abstractNum definitions; lvlOverride inside.
        for num in blocks(DOCXRegex.num, in: xml) {
            guard let idText = attributeValue(named: "w:numId", in: num.attrs),
                  let numID = Int(idText),
                  let abstractText = childValue("abstractNumId", in: num.body),
                  let abstractID = Int(abstractText) else { continue }
            numbering.abstractIDByNumID[numID] = abstractID
            var overrides: [Int: Int] = [:]
            for override in blocks(DOCXRegex.lvlOverride, in: num.body) {
                guard let ilvlText = attributeValue(named: "w:ilvl", in: override.attrs),
                      let ilvl = Int(ilvlText),
                      let startText = childValue("startOverride", in: override.body),
                      let start = Int(startText) else { continue }
                overrides[ilvl] = start
            }
            if !overrides.isEmpty { numbering.startOverrides[numID] = overrides }
        }
        return numbering
    }

    static func docxStyles(fromXML xml: String) -> [String: DOCXStyle] {
        var styles: [String: DOCXStyle] = [:]
        guard let regex = DOCXRegex.style else { return styles }
        let range = NSRange(xml.startIndex..., in: xml)
        for match in regex.matches(in: xml, range: range) {
            guard let attrsRange = Range(match.range(at: 1), in: xml),
                  let bodyRange = Range(match.range(at: 2), in: xml),
                  let styleID = attributeValue(
                    named: "w:styleId", in: String(xml[attrsRange]))
            else { continue }
            let body = String(xml[bodyRange])
            var style = DOCXStyle()
            if let basedOn = DOCXRegex.basedOn,
               let m = basedOn.firstMatch(
                in: body, range: NSRange(body.startIndex..., in: body)),
               let r = Range(m.range, in: body) {
                style.basedOn = attributeValue(named: "w:val", in: String(body[r]))
            }
            if let numPr = DOCXRegex.numPr,
               let m = numPr.firstMatch(
                in: body, range: NSRange(body.startIndex..., in: body)),
               let r = Range(m.range(at: 1), in: body) {
                let inner = String(body[r])
                for (name, assign) in [("ilvl", 0), ("numId", 1)] {
                    if let tag = DOCXRegex.tag(named: name),
                       let tm = tag.firstMatch(
                        in: inner, range: NSRange(inner.startIndex..., in: inner)),
                       let tr = Range(tm.range, in: inner),
                       let value = attributeValue(
                        named: "w:val", in: String(inner[tr])).flatMap(Int.init) {
                        if assign == 0 { style.level = value } else { style.numID = value }
                    }
                }
            }
            styles[styleID] = style
        }
        return styles
    }

    /// Formats one counter value in a Word number format.
    static func docxNumber(_ value: Int, format: String) -> String {
        switch format {
        case "decimalZero":
            return value >= 0 && value < 10 ? "0\(value)" : "\(value)"
        case "lowerLetter", "upperLetter":
            var result = ""
            var remaining = max(1, value)
            while remaining > 0 {
                remaining -= 1
                let scalar = UnicodeScalar(
                    (format == "lowerLetter" ? 97 : 65) + remaining % 26)!
                result = String(scalar) + result
                remaining /= 26
            }
            return result
        case "lowerRoman", "upperRoman":
            let table: [(Int, String)] = [
                (1000, "m"), (900, "cm"), (500, "d"), (400, "cd"),
                (100, "c"), (90, "xc"), (50, "l"), (40, "xl"),
                (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i"),
            ]
            var result = ""
            var remaining = max(1, value)
            for (amount, glyph) in table {
                while remaining >= amount {
                    result += glyph
                    remaining -= amount
                }
            }
            return format == "upperRoman" ? result.uppercased() : result
        case "ordinal":
            let suffix: String
            switch (value % 100, value % 10) {
            case (11, _), (12, _), (13, _): suffix = "th"
            case (_, 1): suffix = "st"
            case (_, 2): suffix = "nd"
            case (_, 3): suffix = "rd"
            default: suffix = "th"
            }
            return "\(value)\(suffix)"
        default:
            return "\(value)"
        }
    }

    /// Footnote bodies in document order, skipping the separator /
    /// continuation entries Word writes into `word/footnotes.xml`.
    static func docxFootnotes(fromXML xml: String) -> [String] {
        let cleaned = strippingAlternateContentFallback(xml)
        guard let regex = DOCXRegex.footnote else { return [] }
        let skippedTypes: Set<String> = [
            "separator", "continuationSeparator", "continuationNotice",
        ]
        var footnotes: [String] = []
        let nsRange = NSRange(cleaned.startIndex..., in: cleaned)
        for match in regex.matches(in: cleaned, range: nsRange) {
            guard let attrsRange = Range(match.range(at: 1), in: cleaned),
                  let bodyRange = Range(match.range(at: 2), in: cleaned)
            else { continue }
            let attrs = String(cleaned[attrsRange])
            if let type = attributeValue(named: "w:type", in: attrs),
               skippedTypes.contains(type) {
                continue
            }
            let body = joinBlocks(docxBlocks(fromXML: String(cleaned[bodyRange])))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                footnotes.append(body.replacingOccurrences(of: "\n\n", with: "\n"))
            }
        }
        return footnotes
    }

    /// When a document carries `mc:AlternateContent`, the
    /// `mc:Fallback` branch duplicates the `mc:Choice` content for
    /// older readers; keeping both doubles the text. The fallback is
    /// only stripped when a Choice is present — otherwise it may be
    /// the only copy of the content.
    static func strippingAlternateContentFallback(_ xml: String) -> String {
        guard xml.contains("<mc:Choice") else { return xml }
        guard let regex = DOCXRegex.alternateContentFallback else {
            return xml
        }
        return regex.stringByReplacingMatches(
            in: xml,
            range: NSRange(xml.startIndex..., in: xml),
            withTemplate: ""
        )
    }

    private enum DOCXBlockKind {
        case paragraph
        case listItem
        case tableRow
    }

    private struct DOCXBlock {
        var kind: DOCXBlockKind
        var text: String
    }

    private struct DOCXTableContext {
        var rows: [String] = []
        var currentRowCells: [String]?
        var currentCellParagraphs: [String]?
    }

    /// One open `<w:p>`. Paragraphs nest in practice — a text box
    /// (`<w:txbxContent>`) inside a run carries its own `<w:p>` — so
    /// paragraph state is a stack, not scalars: a nested paragraph
    /// must not wipe the outer paragraph's text or list state.
    private struct DOCXParagraphContext {
        var text = ""
        var isListItem = false
        var listLevel = 0
        var hasExplicitLevel = false
        var numID: Int? = nil
        var styleID: String? = nil
        var inProperties = false
        var inNumberingProperties = false
        var isHidden = false
    }

    /// Small token scanner over WordprocessingML. A regex over
    /// `</w:p>` chunks (the previous approach) cannot represent
    /// tables or lists, so tags are walked in document order with
    /// explicit paragraph / table state.
    private static func docxBlocks(
        fromXML xml: String,
        numbering: DOCXNumbering = DOCXNumbering(),
        styles: [String: DOCXStyle] = [:]
    ) -> [DOCXBlock] {
        let cleaned = strippingAlternateContentFallback(xml)
        // Quote-aware tag scan: `>` inside an attribute value or a
        // CDATA section must not end the tag early.
        guard let tagRegex = DOCXRegex.tag else {
            return []
        }
        var blocks: [DOCXBlock] = []
        var tables: [DOCXTableContext] = []

        var paragraphStack: [DOCXParagraphContext] = []
        var inTextRun = false
        var runHidden = false
        var inRunProperties = false
        var totalCharacters = 0

        var listCounters: [Int: [Int: Int]] = [:]

        /// Resolves the list marker for a paragraph, advancing the
        /// counter for its numbering instance. Direct numPr wins,
        /// then the paragraph style (and its basedOn chain).
        /// numId 0 in OOXML means "no numbering" and suppresses a
        /// style-inherited list.
        func listMarker(for paragraph: DOCXParagraphContext) -> String? {
            var numID = paragraph.numID
            var level = paragraph.listLevel
            if numID == nil, var styleID = paragraph.styleID {
                var seen = Set<String>()
                while let style = styles[styleID], seen.insert(styleID).inserted {
                    if let styleNumID = style.numID {
                        numID = styleNumID
                        if !paragraph.hasExplicitLevel, let styleLevel = style.level {
                            level = styleLevel
                        }
                        break
                    }
                    guard let basedOn = style.basedOn else { break }
                    styleID = basedOn
                }
            }
            guard paragraph.isListItem || numID != nil else { return nil }
            level = min(8, max(0, level))
            guard let numID, numID != 0,
                  let definition = numbering.level(numID: numID, level: level)
            else {
                // No numbering definition (legacy/hand-written
                // numPr): keep the previous bullet rendering, unless
                // numId 0 explicitly removed numbering.
                return numID == 0 ? nil : "•"
            }
            if definition.format == "bullet" {
                let glyph = definition.text.trimmingCharacters(
                    in: .whitespacesAndNewlines)
                return glyph.isEmpty || glyph.contains("%") ? "•" : glyph
            }
            if definition.format == "none" { return nil }
            var counters = listCounters[numID] ?? [:]
            let current = counters[level].map { $0 + 1 }
                ?? numbering.start(numID: numID, level: level)
            counters[level] = current
            // Deeper levels restart after this level advances,
            // unless their lvlRestart says never (0) or only after
            // a level deeper than this one.
            for deeper in (level + 1)...8 where counters[deeper] != nil {
                let restart = numbering.level(numID: numID, level: deeper)?.restart
                if restart == nil || (restart ?? 0) > 0 && (restart ?? 0) <= level + 1 {
                    counters.removeValue(forKey: deeper)
                }
            }
            listCounters[numID] = counters
            let template = definition.text.isEmpty ? "%\(level + 1)." : definition.text
            var marker = template
            for ancestor in 0...level {
                let value = counters[ancestor]
                    ?? numbering.start(numID: numID, level: ancestor)
                let format = numbering.level(numID: numID, level: ancestor)?.format
                    ?? definition.format
                marker = marker.replacingOccurrences(
                    of: "%\(ancestor + 1)",
                    with: docxNumber(value, format: format))
            }
            return marker
        }

        func finishParagraph() {
            guard let paragraph = paragraphStack.popLast() else { return }
            if paragraph.isHidden { return }
            let text = paragraph.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let level = paragraph.listLevel
            guard !text.isEmpty else { return }
            let marker = listMarker(for: paragraph)
            if !tables.isEmpty, tables[tables.count - 1].currentCellParagraphs != nil {
                let cellText = marker.map { "\($0) \(text)" } ?? text
                tables[tables.count - 1].currentCellParagraphs =
                    (tables[tables.count - 1].currentCellParagraphs ?? []) + [cellText]
            } else if let marker {
                let indent = String(repeating: "  ", count: min(level, 4))
                blocks.append(DOCXBlock(kind: .listItem, text: "\(indent)\(marker) \(text)"))
            } else {
                blocks.append(DOCXBlock(kind: .paragraph, text: text))
            }
        }

        func finishTable() {
            guard let table = tables.popLast() else { return }
            let rows = table.rows.filter {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            guard !rows.isEmpty else { return }
            if !tables.isEmpty, tables[tables.count - 1].currentCellParagraphs != nil {
                // Nested table: flatten its rows into the outer cell.
                tables[tables.count - 1].currentCellParagraphs =
                    (tables[tables.count - 1].currentCellParagraphs ?? [])
                    + [rows.joined(separator: "\n")]
            } else {
                for row in rows {
                    blocks.append(DOCXBlock(kind: .tableRow, text: row))
                }
            }
        }

        let ns = cleaned as NSString
        var cursor = 0
        let tagMatches = tagRegex.matches(
            in: cleaned,
            range: NSRange(location: 0, length: ns.length)
        )
        for match in tagMatches {
            if inTextRun, !runHidden, match.range.location > cursor,
               !paragraphStack.isEmpty,
               totalCharacters < ArticleExtractor.maxArticleCharacters {
                let raw = ns.substring(
                    with: NSRange(location: cursor, length: match.range.location - cursor)
                )
                let decoded = decodeEntities(raw)
                totalCharacters += decoded.count
                paragraphStack[paragraphStack.count - 1].text += decoded
            }
            cursor = match.range.location + match.range.length
            let tag = ns.substring(with: match.range)
            let isClosing = tag.hasPrefix("</")
            let isSelfClosing = tag.hasSuffix("/>")
            let name = tagName(tag)

            switch name {
            case "w:tbl":
                if isClosing {
                    finishTable()
                } else if !isSelfClosing {
                    tables.append(DOCXTableContext())
                }
            case "w:tr":
                guard !tables.isEmpty else { break }
                if isClosing {
                    if let cells = tables[tables.count - 1].currentRowCells {
                        var trimmedCells = cells
                        while let last = trimmedCells.last,
                              last.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            trimmedCells.removeLast()
                        }
                        if !trimmedCells.isEmpty {
                            tables[tables.count - 1].rows
                                .append(trimmedCells.joined(separator: "\t"))
                        }
                    }
                    tables[tables.count - 1].currentRowCells = nil
                } else if !isSelfClosing {
                    tables[tables.count - 1].currentRowCells = []
                }
            case "w:tc":
                guard !tables.isEmpty else { break }
                if isClosing {
                    if let paragraphs = tables[tables.count - 1].currentCellParagraphs {
                        let cell = paragraphs.joined(separator: " ")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if tables[tables.count - 1].currentRowCells == nil {
                            tables[tables.count - 1].currentRowCells = []
                        }
                        tables[tables.count - 1].currentRowCells =
                            (tables[tables.count - 1].currentRowCells ?? []) + [cell]
                    }
                    tables[tables.count - 1].currentCellParagraphs = nil
                } else if !isSelfClosing {
                    tables[tables.count - 1].currentCellParagraphs = []
                }
            case "w:p":
                if isClosing {
                    finishParagraph()
                } else if isSelfClosing {
                    // Empty paragraph: nothing to emit.
                } else {
                    paragraphStack.append(DOCXParagraphContext())
                }
            case "w:pPr":
                if !paragraphStack.isEmpty {
                    paragraphStack[paragraphStack.count - 1].inProperties =
                        !isClosing && !isSelfClosing
                }
            case "w:numPr":
                if paragraphStack.last?.inProperties == true, !paragraphStack.isEmpty {
                    paragraphStack[paragraphStack.count - 1]
                        .inNumberingProperties = !isClosing && !isSelfClosing
                    if !isClosing {
                        paragraphStack[paragraphStack.count - 1].isListItem = true
                    }
                }
            case "w:ilvl":
                if !isClosing, paragraphStack.last?.inNumberingProperties == true,
                   let value = attributeValue(named: "w:val", in: tag),
                   let level = Int(value) {
                    paragraphStack[paragraphStack.count - 1].listLevel = max(0, level)
                    paragraphStack[paragraphStack.count - 1].hasExplicitLevel = true
                }
            case "w:numId":
                if !isClosing, paragraphStack.last?.inNumberingProperties == true,
                   let value = attributeValue(named: "w:val", in: tag),
                   let numID = Int(value) {
                    paragraphStack[paragraphStack.count - 1].numID = numID
                }
            case "w:pStyle":
                if !isClosing, paragraphStack.last?.inProperties == true,
                   let value = attributeValue(named: "w:val", in: tag) {
                    paragraphStack[paragraphStack.count - 1].styleID = value
                }
            case "w:r":
                if isClosing || !isSelfClosing {
                    runHidden = false
                    inRunProperties = false
                }
            case "w:rPr":
                inRunProperties = !isClosing && !isSelfClosing
            case "w:vanish", "w:hidden", "w:webHidden":
                // Hidden runs are not visible text (paywall pattern).
                if inRunProperties || paragraphStack.last?.inProperties == true {
                    runHidden = true
                    if paragraphStack.last?.inProperties == true,
                       !paragraphStack.isEmpty {
                        paragraphStack[paragraphStack.count - 1].isHidden = true
                    }
                }
            case "w:t":
                inTextRun = !isClosing && !isSelfClosing
            case "w:tab":
                if !paragraphStack.isEmpty {
                    paragraphStack[paragraphStack.count - 1].text += " "
                }
            case "w:br", "w:cr":
                if !paragraphStack.isEmpty {
                    paragraphStack[paragraphStack.count - 1].text += "\n"
                }
            default:
                break
            }
        }
        while !paragraphStack.isEmpty { finishParagraph() }
        while !tables.isEmpty { finishTable() }
        return blocks
    }

    private static func joinBlocks(_ blocks: [DOCXBlock]) -> String {
        var parts: [String] = []
        parts.reserveCapacity(blocks.count * 2)
        var previousKind: DOCXBlockKind?
        var total = 0
        for block in blocks {
            if total >= ArticleExtractor.maxArticleCharacters { break }
            if previousKind != nil {
                let tight = (previousKind == .listItem && block.kind == .listItem)
                    || (previousKind == .tableRow && block.kind == .tableRow)
                parts.append(tight ? "\n" : "\n\n")
            }
            parts.append(block.text)
            total += block.text.count + 2
            previousKind = block.kind
        }
        return parts.joined()
    }

    private static func tagName(_ tag: String) -> String {
        var name = tag.dropFirst()
        if name.hasPrefix("/") { name = name.dropFirst() }
        if name.hasPrefix("?") || name.hasPrefix("!") { return "" }
        let end = name.firstIndex(where: { $0 == " " || $0 == ">" || $0 == "/" || $0 == "\t" })
            ?? name.endIndex
        return String(name[..<end])
    }

    private static func attributeValue(named name: String, in tag: String) -> String? {
        guard let regex = DOCXRegex.attribute(named: name),
              let match = regex.firstMatch(
                in: tag,
                range: NSRange(tag.startIndex..., in: tag)
              ),
              let range = Range(match.range(at: 1), in: tag)
        else { return nil }
        return String(tag[range])
    }

    private static let namedEntities: [String: String] = [
        "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "amp": "&", "nbsp": " ",
    ]

    private static func decodeEntities(_ text: String) -> String {
        guard let regex = DOCXRegex.entity else {
            return text
        }
        let named = namedEntities
        var result = ""
        result.reserveCapacity(text.count)
        var cursor = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let fullRange = Range(match.range, in: text) else { continue }
            var replacement: String?
            if let nameRange = Range(match.range(at: 1), in: text) {
                replacement = named[String(text[nameRange]).lowercased()]
            } else if let decRange = Range(match.range(at: 2), in: text),
                      let value = UInt32(text[decRange]),
                      let scalar = UnicodeScalar(value) {
                replacement = String(scalar)
            } else if let hexRange = Range(match.range(at: 3), in: text),
                      let value = UInt32(text[hexRange], radix: 16),
                      let scalar = UnicodeScalar(value) {
                replacement = String(scalar)
            }
            guard let replacement else { continue }
            result += text[cursor..<fullRange.lowerBound]
            result += replacement
            cursor = fullRange.upperBound
        }
        result += text[cursor...]
        return result
    }

    // MARK: - PDF (text layer + scanned/mixed-page OCR)

    static func extractPDFImportedText(from url: URL) async throws -> ImportedText {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           size > maxBookPDFBytes {
            throw ImportError.unreadable("file is larger than 150 MB")
        }
        guard let document = PDFDocument(url: url) else {
            throw ImportError.unreadable("not a valid PDF")
        }
        if document.isLocked {
            throw ImportError.unreadable("this PDF is password-protected")
        }
        var warnings: [String] = []
        if document.pageCount > maxPDFPages {
            warnings.append(
                "Only the first \(maxPDFPages) of \(document.pageCount) pages were imported."
            )
        }
        var pages: [String] = []
        var total = 0
        var skippedPages: [Int] = []
        var failedPages: [Int] = []
        var lowConfidencePages = 0
        var droppedOCRLines = 0
        var stoppedAtCharacterLimit = false
        let pageLimit = min(document.pageCount, maxPDFPages)
        var ocrPagesUsed = 0
        var ocrBudgetExhausted = false
        for index in 0..<pageLimit {
            try Task.checkCancellation()
            let pageNumber = index + 1
            guard let page = document.page(at: index) else {
                skippedPages.append(pageNumber)
                continue
            }
            let embedded = (page.string ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var pageText = embedded
            if embedded.count < mixedPageTextThreshold,
               ocrPagesUsed >= maxOCRPagesPerChapter {
                ocrBudgetExhausted = true
            }
            if embedded.count < mixedPageTextThreshold,
               ocrPagesUsed < maxOCRPagesPerChapter {
                // Scanned page, or a mixed page whose text layer may
                // miss scanned figures/sidebars: OCR the rendered
                // page and merge by word overlap so text already in
                // the layer is not duplicated.
                if let image = render(page: page) {
                    ocrPagesUsed += 1
                    do {
                        let ocr = try await OCRService.recognizeText(in: image)
                        if ocr.lowConfidenceLineCount > 0 { lowConfidencePages += 1 }
                        droppedOCRLines += ocr.droppedLineCount
                        pageText = mergedPDFPageText(embedded: embedded, ocr: ocr.text)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        failedPages.append(pageNumber)
                    }
                } else if embedded.count < scannedPageTextThreshold {
                    failedPages.append(pageNumber)
                }
            }
            let trimmed = pageText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if !failedPages.contains(pageNumber) {
                    skippedPages.append(pageNumber)
                }
                continue
            }
            pages.append(trimmed)
            total += trimmed.count
            if total >= ArticleExtractor.maxCharacters {
                stoppedAtCharacterLimit = index + 1 < pageLimit
                break
            }
        }
        if !skippedPages.isEmpty {
            warnings.append(
                "Page\(skippedPages.count == 1 ? "" : "s") \(pageList(skippedPages)) had no readable text and \(skippedPages.count == 1 ? "was" : "were") skipped."
            )
        }
        if !failedPages.isEmpty {
            warnings.append(
                "Text recognition failed on page\(failedPages.count == 1 ? "" : "s") \(pageList(failedPages)); any embedded text from \(failedPages.count == 1 ? "that page" : "those pages") was still imported."
            )
        }
        if lowConfidencePages > 0 {
            warnings.append(
                "OCR text on \(lowConfidencePages) page\(lowConfidencePages == 1 ? "" : "s") had low confidence — please review it."
            )
        }
        if droppedOCRLines > 0 {
            warnings.append(
                "Dropped \(droppedOCRLines) very low-confidence OCR line\(droppedOCRLines == 1 ? "" : "s")."
            )
        }
        if stoppedAtCharacterLimit {
            warnings.append(
                "Import stopped at the \(ArticleExtractor.maxCharacters.formatted())-character limit; the remaining pages were not imported."
            )
        }
        if ocrBudgetExhausted {
            warnings.append(
                "Text recognition was limited to the first \(maxOCRPagesPerChapter) scanned pages.")
        }
        let text = pages.joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw ImportError.noTextFound }
        return ImportedText(
            title: ImportedText.title(fromFileURL: url),
            text: text,
            warnings: warnings
        ).capped(at: ArticleExtractor.maxCharacters)
    }

    static func extractPDF(from url: URL) async throws -> String {
        try await extractPDFImportedText(from: url).text
    }

    /// Extracts a PDF as a structured multi-chapter `ImportedBook` up to
    /// `maxBookPDFPages` (5,000 pages). Uses `PDFOutline` chapters when
    /// available, or chunks by fixed page ranges (up to 20 pages / ~40k chars).
    /// Pages with thin embedded text (< `mixedPageTextThreshold`) are flagged
    /// with `needsOCR = true` for lazy OCR when the reader opens that chapter.
    static func extractPDFBook(
        from url: URL,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> ImportedBook {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           size > maxBookPDFBytes {
            throw ImportError.unreadable("file is larger than 150 MB")
        }
        guard let document = PDFDocument(url: url) else {
            throw ImportError.unreadable("not a valid PDF")
        }
        if document.isLocked {
            throw ImportError.unreadable("this PDF is password-protected")
        }
        let totalPages = document.pageCount
        guard totalPages > 0 else { throw ImportError.noTextFound }

        var warnings: [String] = []
        if totalPages > maxBookPDFPages {
            warnings.append(
                "Only the first \(maxBookPDFPages.formatted()) of \(totalPages.formatted()) pages were imported."
            )
        }
        let pageLimit = min(totalPages, maxBookPDFPages)

        var embeddedTexts: [String] = []
        embeddedTexts.reserveCapacity(pageLimit)
        var pageNeedsOCR: [Bool] = []
        pageNeedsOCR.reserveCapacity(pageLimit)

        // Stream with the character budget enforced during extraction:
        // retaining 5,000 pages then checking the cap held GBs in RAM.
        var retainedCharacters = 0
        var effectivePageLimit = pageLimit
        for index in 0..<pageLimit {
            try Task.checkCancellation()
            var embedded = (document.page(at: index)?.string ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            pageNeedsOCR.append(embedded.count < mixedPageTextThreshold)
            if retainedCharacters + embedded.count > maxBookPDFCharacters {
                let remaining = max(0, maxBookPDFCharacters - retainedCharacters)
                embedded = String(embedded.prefix(remaining))
                embeddedTexts.append(embedded)
                retainedCharacters += embedded.count
                effectivePageLimit = index + 1
                warnings.append(
                    "PDF import stopped at the \(maxBookPDFCharacters.formatted())-character limit; the remaining pages were not imported.")
                break
            }
            retainedCharacters += embedded.count
            embeddedTexts.append(embedded)
            progress?(index + 1, pageLimit)
        }
        _ = effectivePageLimit

        let ranges = (outlineChapterRanges(
                for: document, pageLimit: embeddedTexts.count)
            ?? fixedPDFChapterRanges(embeddedTexts: embeddedTexts))
            .filter { $0.start < embeddedTexts.count }
            .map {
                PDFChapterRange(
                    title: String($0.title.prefix(500)),
                    start: $0.start,
                    end: min($0.end, embeddedTexts.count - 1))
            }

        var chapters: [ImportedChapter] = []
        var anyNeedsOCR = false
        var totalChars = 0
        var stoppedAtCharLimit = false

        for range in ranges {
            let sliceTexts = (range.start...range.end)
                .map { embeddedTexts[$0] }
                .filter { !$0.isEmpty }
            let needsOCR = (range.start...range.end).contains { pageNeedsOCR[$0] }
            let joined = sliceTexts.joined(separator: "\n\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !joined.isEmpty || needsOCR else { continue }
            if totalChars + joined.count > maxBookPDFCharacters {
                let remaining = max(0, maxBookPDFCharacters - totalChars)
                if remaining > 0 {
                    let prefix = String(joined.prefix(remaining))
                    let ref = "pdf:\(range.start + 1)-\(range.end + 1)"
                    let split = DocumentImporter.splitOversizedChapter(
                        title: range.title,
                        text: prefix,
                        sourceRef: ref,
                        needsOCR: needsOCR
                    )
                    chapters.append(contentsOf: split)
                    if needsOCR { anyNeedsOCR = true }
                }
                stoppedAtCharLimit = true
                break
            }
            if needsOCR { anyNeedsOCR = true }
            let ref = "pdf:\(range.start + 1)-\(range.end + 1)"
            let split = DocumentImporter.splitOversizedChapter(
                title: range.title,
                text: joined,
                sourceRef: ref,
                needsOCR: needsOCR
            )
            chapters.append(contentsOf: split)
            totalChars += joined.count
        }

        if stoppedAtCharLimit {
            warnings.append(
                "PDF import stopped at the \(maxBookPDFCharacters.formatted())-character limit; the remaining chapters were not imported."
            )
        }

        guard !chapters.isEmpty else { throw ImportError.noTextFound }

        if anyNeedsOCR {
            warnings.append(
                "Some pages have thin or scanned text and will be recognised automatically when you open their chapters."
            )
        }

        return ImportedBook(
            title: ImportedText.title(fromFileURL: url),
            chapters: chapters,
            warnings: warnings,
            sourceKind: .pdf,
            sourcePDFURL: anyNeedsOCR ? url : nil
        )
    }

    private struct PDFChapterRange {
        let title: String
        let start: Int // 0-based inclusive
        let end: Int   // 0-based inclusive
    }

    private static func outlineChapterRanges(for document: PDFDocument, pageLimit: Int) -> [PDFChapterRange]? {
        guard let root = document.outlineRoot, root.numberOfChildren > 0 else { return nil }
        var entries: [(title: String, pageIndex: Int)] = []
        for i in 0..<root.numberOfChildren {
            guard let child = root.child(at: i) else { continue }
            let destPage = child.destination?.page
                ?? (child.action as? PDFActionGoTo)?.destination.page
            guard let page = destPage else { continue }
            let pageIndex = document.index(for: page)
            guard pageIndex != NSNotFound, pageIndex >= 0, pageIndex < pageLimit else { continue }
            let rawTitle = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let title = rawTitle.isEmpty ? "Chapter \(entries.count + 1)" : rawTitle
            entries.append((title, pageIndex))
        }
        guard !entries.isEmpty else { return nil }

        // Sort ascending by pageIndex and drop duplicate start pages.
        entries.sort { $0.pageIndex < $1.pageIndex }
        var deduped: [(title: String, pageIndex: Int)] = []
        for entry in entries {
            if let last = deduped.last, last.pageIndex == entry.pageIndex {
                continue
            }
            deduped.append(entry)
        }
        guard !deduped.isEmpty else { return nil }

        var ranges: [PDFChapterRange] = []
        if deduped[0].pageIndex > 0 {
            let end = deduped[0].pageIndex - 1
            let introTitle = end == 0 ? "Page 1" : "Pages 1–\(end + 1)"
            ranges.append(PDFChapterRange(title: introTitle, start: 0, end: end))
        }
        for (idx, entry) in deduped.enumerated() {
            let end = idx + 1 < deduped.count ? deduped[idx + 1].pageIndex - 1 : pageLimit - 1
            guard entry.pageIndex <= end else { continue }
            ranges.append(PDFChapterRange(title: entry.title, start: entry.pageIndex, end: end))
        }
        return ranges.isEmpty ? nil : ranges
    }

    private static func fixedPDFChapterRanges(embeddedTexts: [String]) -> [PDFChapterRange] {
        guard !embeddedTexts.isEmpty else { return [] }
        var ranges: [PDFChapterRange] = []
        var chunkStart = 0
        var chunkChars = 0

        for idx in embeddedTexts.indices {
            let pageChars = embeddedTexts[idx].count
            let pageCountInChunk = idx - chunkStart
            let wouldExceedPages = pageCountInChunk >= pdfChunkMaxPages
            let wouldExceedChars = pageCountInChunk > 0 && (chunkChars + pageChars > pdfChunkMaxCharacters)
            if wouldExceedPages || wouldExceedChars {
                let end = idx - 1
                let title = chunkStart == end ? "Page \(chunkStart + 1)" : "Pages \(chunkStart + 1)–\(end + 1)"
                ranges.append(PDFChapterRange(title: title, start: chunkStart, end: end))
                chunkStart = idx
                chunkChars = pageChars
            } else {
                chunkChars += pageChars
            }
        }
        let lastEnd = embeddedTexts.count - 1
        let lastTitle = chunkStart == lastEnd ? "Page \(chunkStart + 1)" : "Pages \(chunkStart + 1)–\(lastEnd + 1)"
        ranges.append(PDFChapterRange(title: lastTitle, start: chunkStart, end: lastEnd))
        return ranges
    }

    /// Runs lazy OCR for one PDF book chapter identified by `sourceRef`
    /// (format `"pdf:<1-based-start>-<1-based-end>"`).
    private static let ocrChapterCacheLock = NSLock()
    private static var ocrChapterCache: [String: String] = [:]

    static func ocrPDFChapter(sourcePDFURL: URL, sourceRef: String) async throws -> String {
        // Split chapters share one sourceRef; cache so the same pages
        // are not re-OCR'd per split part.
        let cacheKey = sourcePDFURL.path + "|" + sourceRef
        ocrChapterCacheLock.lock()
        let cached = ocrChapterCache[cacheKey]
        ocrChapterCacheLock.unlock()
        if let cached { return cached }
        let result = try await ocrPDFChapterUncached(
            sourcePDFURL: sourcePDFURL, sourceRef: sourceRef)
        ocrChapterCacheLock.lock()
        if ocrChapterCache.count >= 8 { ocrChapterCache.removeAll() }
        ocrChapterCache[cacheKey] = result
        ocrChapterCacheLock.unlock()
        return result
    }

    private static func ocrPDFChapterUncached(
        sourcePDFURL: URL, sourceRef: String
    ) async throws -> String {
        guard sourceRef.hasPrefix("pdf:") else {
            throw ImportError.unreadable("invalid PDF chapter reference")
        }
        let parts = sourceRef.dropFirst(4).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 2, parts[0] >= 1, parts[1] >= parts[0] else {
            throw ImportError.unreadable("invalid PDF page range")
        }
        guard let document = PDFDocument(url: sourcePDFURL) else {
            throw ImportError.unreadable("could not open source PDF for OCR")
        }
        let startIndex = max(0, parts[0] - 1)
        // Cap the range: an outline chapter can span 5,000 pages.
        let endIndex = min(
            document.pageCount - 1, parts[1] - 1,
            startIndex + maxBookPDFPages - 1)
        guard startIndex <= endIndex else { throw ImportError.noTextFound }

        var pageTexts: [String] = []
        var totalCharacters = 0
        var ocrPagesProcessed = 0
        for index in startIndex...endIndex {
            if totalCharacters >= ArticleExtractor.maxArticleCharacters { break }
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { continue }
            let embedded = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var pageText = embedded
            if embedded.count < mixedPageTextThreshold,
               ocrPagesProcessed < maxOCRPagesPerChapter,
               let image = render(page: page) {
                ocrPagesProcessed += 1
                if let ocr = try? await OCRService.recognizeText(in: image) {
                    if embedded.count < scannedPageTextThreshold {
                        pageText = ocr.text.isEmpty ? embedded : ocr.text
                    } else {
                        pageText = mergedPDFPageText(embedded: embedded, ocr: ocr.text)
                    }
                }
            }
            if !pageText.isEmpty {
                let remaining = ArticleExtractor.maxArticleCharacters - totalCharacters
                let capped = String(pageText.prefix(max(0, remaining)))
                totalCharacters += capped.count
                pageTexts.append(capped)
            }
        }
        let joined = pageTexts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty else { throw ImportError.noTextFound }
        return joined
    }

    /// Merges OCR output into a page's embedded text. OCR lines whose
    /// words are already (mostly) present in the embedded layer are
    /// duplicates of it and are dropped; genuinely new lines — text
    /// that only exists in the scanned image — are appended.
    static func mergedPDFPageText(embedded: String, ocr: String) -> String {
        let embeddedTrimmed = embedded.trimmingCharacters(in: .whitespacesAndNewlines)
        let ocrTrimmed = ocr.trimmingCharacters(in: .whitespacesAndNewlines)
        if embeddedTrimmed.isEmpty { return ocrTrimmed }
        if ocrTrimmed.isEmpty { return embeddedTrimmed }
        let embeddedWords = Set(normalisedWords(embeddedTrimmed))
        let embeddedNormalised = normalisedWords(embeddedTrimmed).joined(separator: " ")
        var additions: [String] = []
        for line in ocrTrimmed.components(separatedBy: .newlines) {
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty else { continue }
            let words = normalisedWords(trimmedLine)
            guard !words.isEmpty else { continue }
            if words.count < 3 {
                if embeddedNormalised.contains(words.joined(separator: " ")) {
                    continue
                }
            } else {
                let overlap = words.filter { embeddedWords.contains($0) }.count
                if Double(overlap) / Double(words.count) >= 0.7 {
                    continue
                }
            }
            additions.append(trimmedLine)
        }
        guard !additions.isEmpty else { return embeddedTrimmed }
        return embeddedTrimmed + "\n" + additions.joined(separator: "\n")
    }

    private static func normalisedWords(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    private static func pageList(_ pages: [Int]) -> String {
        if pages.count <= 6 {
            return pages.map(String.init).joined(separator: ", ")
        }
        return pages.prefix(6).map(String.init).joined(separator: ", ")
            + " and \(pages.count - 6) more"
    }

    /// Renders a page at ~300 dpi (PDF points are 1/72 inch), with
    /// the long edge capped so oversized pages stay within a sane
    /// memory budget for OCR.
    private static func render(page: PDFPage) -> UIImage? {
        // Per-page pool: rendering temporaries are drained before the
        // next page instead of accumulating across a long document.
        return autoreleasepool {
            let bounds = page.bounds(for: .cropBox)
            let rotated = (abs(page.rotation) % 180) != 0
            let boxWidth = rotated ? bounds.height : bounds.width
            let boxHeight = rotated ? bounds.width : bounds.height
            let maxDimension = max(boxWidth, boxHeight)
            guard boxWidth > 0, boxHeight > 0, maxDimension.isFinite else { return nil }
            let targetScale: CGFloat = 300.0 / 72.0
            let maxPixelEdge: CGFloat = 3508
            let scale = min(targetScale, maxPixelEdge / maxDimension)
            let size = CGSize(
                width: max(1, (boxWidth * scale).rounded()),
                height: max(1, (boxHeight * scale).rounded())
            )
            // `size` is already in pixels (300 DPI, capped). Without
            // scale = 1 the renderer multiplies it by the screen
            // scale (2×/3×), allocating up to ~313 MB for one page.
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: size, format: format)
            return renderer.image { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                context.cgContext.translateBy(x: 0, y: size.height)
                context.cgContext.scaleBy(x: scale, y: -scale)
                // PDFPage.draw(with:to:) already applies transform(for: .cropBox)
                // (rotation and non-zero cropBox origin).
                page.draw(with: .cropBox, to: context.cgContext)
            }
        }
    }

    // MARK: - OCR (compatibility)

    static func ocrText(in image: UIImage) async throws -> String {
        try await OCRService.recognizeText(in: image).text
    }

    private static func readCapped(_ url: URL) throws -> Data {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           size > maxDocumentBytes {
            throw ImportError.unreadable("file is larger than 25 MB")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: 262_144), !chunk.isEmpty {
            if data.count + chunk.count > maxDocumentBytes {
                throw ImportError.unreadable("file is larger than 25 MB")
            }
            data.append(chunk)
        }
        return data
    }
}

/// Minimal read-only ZIP access (stored + deflate) for DOCX containers.
enum ZipReader {
    static func entry(named name: String, in rawData: Data, maxOutputBytes: Int = AdvancedImporter.maxDocumentBytes) -> Data? {
        let data = rawData.startIndex == 0 ? rawData : Data(rawData)
        // Find End Of Central Directory.
        guard data.count >= 22 else { return nil }
        var eocd: Int?
        let searchStart = max(0, data.count - 65_557)
        var index = data.count - 22
        while index >= searchStart {
            if readUInt32(data, at: index) == 0x0605_4B50 {
                let commentLen = Int(readUInt16(data, at: index + 20))
                if index + 22 + commentLen == data.count {
                    eocd = index
                    break
                }
            }
            index -= 1
        }
        guard let eocd else { return nil }
        let entryCountRaw = readUInt16(data, at: eocd + 10)
        let cdOffsetRaw = readUInt32(data, at: eocd + 16)
        guard entryCountRaw != 0xFFFF, cdOffsetRaw != 0xFFFF_FFFF else { return nil }
        let entryCount = Int(entryCountRaw)
        var offset = Int(cdOffsetRaw)
        for _ in 0..<entryCount {
            guard offset + 46 <= data.count,
                  readUInt32(data, at: offset) == 0x0201_4B50
            else { return nil }
            let flags = readUInt16(data, at: offset + 8)
            let method = readUInt16(data, at: offset + 10)
            let crc = readUInt32(data, at: offset + 16)
            let compressedRaw = readUInt32(data, at: offset + 20)
            let nameLength = Int(readUInt16(data, at: offset + 28))
            let extraLength = Int(readUInt16(data, at: offset + 30))
            let commentLength = Int(readUInt16(data, at: offset + 32))
            let localOffsetRaw = readUInt32(data, at: offset + 42)
            let nameStart = offset + 46
            guard nameStart + nameLength <= data.count else { return nil }
            let entryName = String(
                decoding: data[nameStart..<(nameStart + nameLength)],
                as: UTF8.self
            )
            if entryName == name {
                guard (flags & 0x0001) == 0,
                      compressedRaw != 0xFFFF_FFFF,
                      localOffsetRaw != 0xFFFF_FFFF else { return nil }
                guard let extracted = extract(
                    data: data,
                    localOffset: Int(localOffsetRaw),
                    method: method,
                    compressedSize: Int(compressedRaw),
                    maxOutputBytes: maxOutputBytes
                ), crc32(extracted) == crc else { return nil }
                return extracted
            }
            let nextOffset = nameStart + nameLength + extraLength + commentLength
            guard nextOffset > offset else { return nil }
            offset = nextOffset
        }
        return nil
    }

    private static func extract(
        data: Data,
        localOffset: Int,
        method: UInt16,
        compressedSize: Int,
        maxOutputBytes: Int
    ) -> Data? {
        guard localOffset + 30 <= data.count,
              readUInt32(data, at: localOffset) == 0x0403_4B50
        else { return nil }
        let nameLength = Int(readUInt16(data, at: localOffset + 26))
        let extraLength = Int(readUInt16(data, at: localOffset + 28))
        let start = localOffset + 30 + nameLength + extraLength
        guard start >= 0, compressedSize >= 0, start + compressedSize <= data.count else { return nil }
        if compressedSize == 0 { return method == 0 ? Data() : nil }
        let compressed = data.subdata(in: start..<(start + compressedSize))
        switch method {
        case 0:
            guard compressed.count <= maxOutputBytes else { return nil }
            return compressed
        case 8:
            return inflate(compressed, maxOutputBytes: maxOutputBytes)
        default:
            return nil
        }
    }

    private static func inflate(_ data: Data, maxOutputBytes: Int) -> Data? {
        guard !data.isEmpty else { return nil }
        let chunkSize = 65_536
        var output = Data()
        let ok: Bool = data.withUnsafeBytes { rawSource in
            guard let sourceBase = rawSource.bindMemory(to: UInt8.self).baseAddress else { return false }
            let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
            defer { dummy.deallocate() }
            var stream = compression_stream(
                dst_ptr: dummy,
                dst_size: 0,
                src_ptr: sourceBase,
                src_size: 0,
                state: nil
            )
            let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            guard initStatus != COMPRESSION_STATUS_ERROR else { return false }
            defer { compression_stream_destroy(&stream) }

            // compression_stream_init zeroes src_ptr/src_size, so assign input after init.
            stream.src_ptr = sourceBase
            stream.src_size = rawSource.count

            let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
            defer { dstBuffer.deallocate() }

            while true {
                let prevSrcSize = stream.src_size
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    guard output.count + produced <= maxOutputBytes else { return false }
                    output.append(dstBuffer, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && stream.src_size == prevSrcSize { return false }
                case COMPRESSION_STATUS_END:
                    return true
                default:
                    return false
                }
            }
        }
        return ok ? output : nil
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ (0xEDB8_8320 & (0 &- (crc & 1)))
            }
        }
        return crc ^ 0xFFFF_FFFF
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
