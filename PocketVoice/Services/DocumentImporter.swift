import Compression
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// On-device text extraction for imported documents: PDF (delegated
/// to `AdvancedImporter` for text-layer + OCR handling), images
/// (Vision OCR via `OCRService`), and EPUB (random-access ZIP / ZIP64
/// + directory-bundle reader, OPF spine ordering, and structured XHTML
/// extraction).
///
/// Returns `ImportedText` so skipped chapters, budget limits, and
/// OCR confidence are reported instead of silent; `extractText` is a
/// compatibility wrapper.
enum DocumentImporter {
    enum ImportError: LocalizedError {
        case unsupported
        case tooLarge
        case noTextFound
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .unsupported: return "That file type isn't supported for import."
            case .tooLarge: return "That file is too large to import."
            case .noTextFound: return "No readable text was found in that file."
            case .unreadable(let detail): return "Couldn't read that file: \(detail)"
            }
        }
    }

    static let maxBytes = 25_000_000
    /// EPUBs frequently carry large embedded cover art and fonts even
    /// when the chapter text is tiny; reading via random-access
    /// `FileHandle` keeps memory low while supporting illustrated books.
    static let maxEPUBBytes = 150_000_000
    static let maxCharacters = ArticleExtractor.maxCharacters

    static var epubType: UTType {
        .epub
    }

    /// All UTTypes Files.app / third-party cloud providers may assign
    /// to `.epub` books (standard container, legacy iBooks, extension).
    static var epubContentTypes: [UTType] {
        var result: [UTType] = [.epub]
        for candidate in [
            UTType("org.idpf.epub-container"),
            UTType("com.apple.ibooks.epub"),
            UTType(filenameExtension: "epub"),
        ].compactMap({ $0 }) where !result.contains(candidate) {
            result.append(candidate)
        }
        return result
    }

    static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff", "tif",
        "gif", "bmp", "avif",
    ]

    static func isImageFile(_ url: URL) -> Bool {
        imageExtensions.contains(url.pathExtension.lowercased())
    }

    static func isDocument(_ url: URL) -> Bool {
        if isEPUB(url) { return true }
        return url.pathExtension.lowercased() == "pdf" || isImageFile(url)
    }

    static func looksLikeZipContainer(_ data: Data) -> Bool {
        data.starts(with: [0x50, 0x4B, 0x03, 0x04])
            || data.starts(with: [0x50, 0x4B, 0x05, 0x06])
            || data.starts(with: [0x50, 0x4B, 0x07, 0x08])
    }

    /// UTF-16 without BOM heuristic: NULs predominantly on one side.
    static func looksLikeUTF16WithoutBOM(_ data: Data) -> Bool {
        let sample = data.prefix(2_000)
        guard sample.count >= 20 else { return false }
        var evenNul = 0
        var oddNul = 0
        for (index, byte) in sample.enumerated() where byte == 0 {
            if index % 2 == 0 { evenNul += 1 } else { oddNul += 1 }
        }
        let pairs = sample.count / 2
        return max(evenNul, oddNul) > pairs / 2
            && min(evenNul, oddNul) == 0
    }

    enum SniffedKind: Equatable {
        case pdf, docx, epub, image, other
    }

    /// Magic-byte routing so a misnamed file is handled by content,
    /// not extension. Reads only a bounded head (+ ZIP directory via
    /// the EPUB reader for container checks).
    static func sniffedKind(at url: URL) -> SniffedKind {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return .other
        }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 16)) ?? Data()
        if head.starts(with: Array("%PDF-".utf8)) { return .pdf }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47])
            || head.starts(with: [0xFF, 0xD8, 0xFF])
            || head.starts(with: Array("GIF8".utf8))
            || head.starts(with: Array("BM".utf8))
            || (head.count >= 12
                && head[4..<8].elementsEqual(Array("ftyp".utf8))) {
            return .image
        }
        if looksLikeZipContainer(head) {
            if looksLikeEPUBContainer(at: url) { return .epub }
            // DOCX: word/document.xml appears in the central directory.
            if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
               size <= maxBytes,
               let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
               data.range(of: Data("word/document.xml".utf8)) != nil {
                return .docx
            }
            return .other
        }
        return .other
    }

    static func isEPUB(_ url: URL) -> Bool {
        if url.pathExtension.lowercased() == "epub" { return true }
        if let contentType = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType {
            if epubContentTypes.contains(where: { contentType.conforms(to: $0) }) {
                return true
            }
        }
        return false
    }

    /// Checks whether a file without an `.epub` extension is actually an
    /// EPUB archive (ZIP containing `mimetype` = `application/epub+zip`
    /// or `META-INF/container.xml`).
    static func looksLikeEPUBContainer(at url: URL) -> Bool {
        if isEPUB(url) { return true }
        guard let archive = try? EPUBFileReader.open(url: url, maxBytes: maxEPUBBytes) else {
            return false
        }
        defer { archive.close() }
        if archive.entry(matching: "META-INF/container.xml") != nil {
            return true
        }
        if let mimeEntry = archive.entry(matching: "mimetype"),
           let mimeData = try? archive.extract(mimeEntry, maxOutputBytes: 256),
           let mime = String(data: mimeData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            return mime.lowercased() == "application/epub+zip"
        }
        return false
    }

    static func extractImportedText(from url: URL) async throws -> ImportedText {
        let ext = url.pathExtension.lowercased()
        let sniffed = await Task.detached(priority: .userInitiated) {
            sniffedKind(at: url)
        }.value
        let imported: ImportedText
        if sniffed == .pdf {
            imported = try await AdvancedImporter.extractPDFImportedText(from: url)
        } else if sniffed == .docx {
            // Detached: DOCX read + XML parse must not run on the
            // caller's (possibly main) actor. Security scope stays
            // the caller's, held open across the await — same
            // arrangement as the EPUB/sniff routes below/above.
            imported = try await AdvancedImporter
                .extractDOCXImportedTextDetached(from: url)
        } else if sniffed == .image {
            imported = try await extractImageOCR(url)
        } else if isEPUB(url) || sniffed == .epub {
            imported = try await Task.detached(priority: .userInitiated) {
                try withCoordinatedAccess(to: url) { coordinatedURL in
                    try extractEPUB(from: coordinatedURL)
                }
            }.value
        } else if ext == "pdf" {
            // One PDF path for the whole app: embedded text plus
            // OCR for scanned/mixed pages, with page warnings.
            imported = try await AdvancedImporter.extractPDFImportedText(from: url)
        } else if imageExtensions.contains(ext) {
            imported = try await extractImageOCR(url)
        } else if ext.isEmpty || ext == "zip" {
            // Last-resort check for extensionless / mis-typed EPUBs.
            imported = try await Task.detached(priority: .userInitiated) {
                try withCoordinatedAccess(to: url) { coordinatedURL in
                    guard looksLikeEPUBContainer(at: coordinatedURL) else {
                        throw ImportError.unsupported
                    }
                    return try extractEPUB(from: coordinatedURL)
                }
            }.value
        } else {
            throw ImportError.unsupported
        }
        let cleaned = imported.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw ImportError.noTextFound }
        var result = imported
        result.text = cleaned
        return result.capped(at: maxCharacters)
    }

    static func extractText(from url: URL) async throws -> String {
        try await extractImportedText(from: url).text
    }

    /// Coordinates reads so iCloud Drive and FileProvider documents are
    /// materialized locally before `FileHandle` / `PDFDocument` opens them.
    static func withCoordinatedAccess<T>(to url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var bodyResult: Result<T, Error>?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { coordinatedURL in
            bodyResult = Result { try body(coordinatedURL) }
        }
        if let coordinationError {
            throw ImportError.unreadable(coordinationError.localizedDescription)
        }
        guard let bodyResult else {
            throw ImportError.unreadable("file provider did not return the document")
        }
        return try bodyResult.get()
    }

    private static func readCapped(_ url: URL, limit: Int = maxBytes) throws -> Data {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           size > limit {
            throw ImportError.tooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: 262_144), !chunk.isEmpty {
            if data.count + chunk.count > limit {
                throw ImportError.tooLarge
            }
            data.append(chunk)
        }
        return data
    }

    // MARK: - OCR

    static let maxOCRImagePixels: Int = 40_000_000
    static let maxOCRThumbnailDimension: Int = 4_096

    /// Validates an image's encoded pixel dimensions without allocating its full
    /// bitmap, then decodes a downsampled CGImage suitable for Vision OCR.
    static func decodeBoundedImageForOCR(data: Data) throws -> UIImage {
        UIImage(cgImage: try decodeBoundedCGImageForOCR(data: data))
    }

    /// `CGImage` core of `decodeBoundedImageForOCR`, split out so
    /// the read+decode can run detached and hand back an immutable
    /// image (see `SendableCGImage`) instead of a `UIImage`.
    /// Validation, pixel cap, thumbnail size and errors are
    /// identical to the previous single function.
    static func decodeBoundedCGImageForOCR(data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else {
            throw ImportError.unreadable("not a valid image")
        }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixels <= maxOCRImagePixels else {
            throw ImportError.unreadable("image resolution exceeds the 40 megapixel safety limit")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxOCRThumbnailDimension,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ImportError.unreadable("not a valid image")
        }
        return cgImage
    }

    /// Immutable `CGImage` crossing from the detached decode back
    /// to the caller. `CGImage` is thread-safe for reading; the
    /// `@unchecked` is confined to this box.
    private struct SendableCGImage: @unchecked Sendable {
        let image: CGImage
    }

    private static func extractImageOCR(_ url: URL) async throws -> ImportedText {
        // Read + bounded decode detached: both were synchronous on
        // the caller's (possibly main) actor before OCR started.
        // Coordinated access runs inside the detached task, and
        // the caller's security scope stays open across the await,
        // exactly as on the EPUB route. OCR itself is unchanged
        // (same image, same accuracy settings, same errors).
        let decodeTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let data = try withCoordinatedAccess(to: url) {
                try readCapped($0, limit: maxBytes)
            }
            let cgImage = try PerfSignpost.measure(
                .imageDecode, count: data.count
            ) {
                try decodeBoundedCGImageForOCR(data: data)
            }
            return SendableCGImage(image: cgImage)
        }
        let decoded = try await withTaskCancellationHandler {
            try await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
        let image = UIImage(cgImage: decoded.image)
        let ocr: OCRProcessingResult
        do {
            ocr = try await PerfSignpost.measure(.importOCR) {
                try await OCRService.recognizeText(in: image)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ImportError.unreadable(error.localizedDescription)
        }
        return ImportedText(
            title: ImportedText.title(fromFileURL: url),
            text: ocr.text,
            warnings: ocr.warnings
        )
    }

    // MARK: - EPUB

    static let maxChapterCharacters = 60_000
    static let maxEPUBDecompressedBytes = 50_000_000
    static let maxEPUBChapters = 2_000
    static let maxCentralDirectoryBytes = 16_000_000

    /// Extracts an EPUB as a structured multi-chapter `ImportedBook` without
    /// the 60k whole-book character cap. Keeps DRM, file-size, and 50 MB
    /// decompression budget guards intact, and splits oversized spine items
    /// (> 60,000 chars) at paragraph boundaries.
    static func extractEPUBBook(from url: URL) async throws -> ImportedBook {
        try await Task.detached(priority: .userInitiated) {
            try withCoordinatedAccess(to: url) { coordinatedURL in
                try extractEPUBBookSync(from: coordinatedURL)
            }
        }.value
    }

    static func epubBook(from data: Data, title fallbackTitle: String? = nil) throws -> ImportedBook {
        let reader = try EPUBDataReader(data: data)
        return try extractEPUBBook(using: reader, fallbackTitle: fallbackTitle)
    }

    static func epubBook(fromDirectory url: URL, title fallbackTitle: String? = nil) throws -> ImportedBook {
        let reader = try EPUBDirectoryReader(rootURL: url)
        return try extractEPUBBook(using: reader, fallbackTitle: fallbackTitle)
    }

    private static func extractEPUBBookSync(from url: URL) throws -> ImportedBook {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        guard exists else {
            throw ImportError.unreadable("EPUB file could not be found")
        }
        let fallbackTitle = ImportedText.title(fromFileURL: url)
        if isDir.boolValue {
            return try epubBook(fromDirectory: url, title: fallbackTitle)
        }
        let reader = try EPUBFileReader.open(url: url, maxBytes: maxEPUBBytes)
        defer { reader.close() }
        return try extractEPUBBook(using: reader, fallbackTitle: fallbackTitle)
    }

    /// Splits a chapter exceeding `limit` characters on paragraph/line/word
    /// boundaries into `"Title (1/N)"` parts.
    static func splitOversizedChapter(
        title: String,
        text: String,
        sourceRef: String?,
        needsOCR: Bool = false,
        limit: Int = maxChapterCharacters
    ) -> [ImportedChapter] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // A non-positive limit made the slicing loop below spin
        // forever (tentativeEnd == start); never split then.
        guard limit > 0, trimmed.count > limit else {
            return [ImportedChapter(title: title, text: trimmed, sourceRef: sourceRef, needsOCR: needsOCR)]
        }

        let paragraphs = trimmed.components(separatedBy: "\n\n")
        var chunks: [String] = []
        var current = ""

        func flushCurrent() {
            let clean = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { chunks.append(clean) }
            current = ""
        }

        for para in paragraphs {
            let p = para.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { continue }
            if p.count > limit {
                flushCurrent()
                var start = p.startIndex
                while start < p.endIndex {
                    let remaining = p.distance(from: start, to: p.endIndex)
                    if remaining <= limit {
                        let tail = String(p[start...]).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !tail.isEmpty { chunks.append(tail) }
                        break
                    }
                    let tentativeEnd = p.index(start, offsetBy: limit)
                    let slice = p[start..<tentativeEnd]
                    let splitAt = slice.lastIndex(where: { $0.isWhitespace }) ?? tentativeEnd
                    let actualEnd = splitAt > start ? splitAt : tentativeEnd
                    let piece = String(p[start..<actualEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !piece.isEmpty { chunks.append(piece) }
                    start = actualEnd
                    while start < p.endIndex && p[start].isWhitespace {
                        start = p.index(after: start)
                    }
                }
                continue
            }
            if current.isEmpty {
                current = p
            } else if current.count + 2 + p.count <= limit {
                current += "\n\n" + p
            } else {
                flushCurrent()
                current = p
            }
        }
        flushCurrent()

        guard chunks.count > 1 else {
            return [ImportedChapter(title: title, text: trimmed, sourceRef: sourceRef, needsOCR: needsOCR)]
        }
        return chunks.enumerated().map { idx, piece in
            ImportedChapter(
                title: "\(title) (\(idx + 1)/\(chunks.count))",
                text: piece,
                sourceRef: sourceRef,
                needsOCR: needsOCR
            )
        }
    }

    private static func extractHTMLChapterTitle(from html: String, fallback: String) -> String {
        for tag in ["h1", "h2", "title"] {
            if let range = html.range(
                of: "<\\s*\(tag)\\b[^>]*>([\\s\\S]*?)<\\s*/\\s*\(tag)\\s*>",
                options: [.regularExpression, .caseInsensitive]
            ) {
                let raw = String(html[range])
                // Chapter titles are plain picker labels. `stripHTML` is the
                // wrong cleaner here: it prefixes headings with markdown
                // markers (`# `, `## `), which would surface as "# Arrival".
                let withoutTags = raw.replacingOccurrences(
                    of: "<[^>]+>",
                    with: " ",
                    options: .regularExpression
                )
                let cleaned = decodeEntities(withoutTags)
                    .split(whereSeparator: { $0.isNewline || $0.isWhitespace })
                    .joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty && cleaned.count <= 120 {
                    return cleaned
                }
            }
        }
        return fallback
    }

    private static func extractEPUBBook(using reader: EPUBReadable, fallbackTitle: String?) throws -> ImportedBook {
        let allEntries = reader.allEntryNames
        guard !allEntries.isEmpty else {
            throw ImportError.unreadable("not a valid EPUB archive")
        }
        let lowerLookup = Dictionary(
            allEntries.map { (normalizeArchivePath($0).lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        func readTextEntry(_ path: String, maxBytes: Int) -> String? {
            let normalized = normalizeArchivePath(path)
            guard let actualName = lowerLookup[normalized.lowercased()],
                  let data = try? reader.readEntry(named: actualName, maxOutputBytes: maxBytes)
            else { return nil }
            return decodeText(data)
        }

        var resolvedTitle: String?
        var chapterNames: [String] = []
        var skippedFrontMatter = 0

        if let containerXML = readTextEntry("META-INF/container.xml", maxBytes: 1_000_000),
           let opfPath = parseOPFPath(fromContainerXML: containerXML),
           let opfXML = readTextEntry(opfPath, maxBytes: 5_000_000) {
            let opf = parseOPF(opfXML, opfPath: opfPath)
            resolvedTitle = opf.title

            let spineEntries = resolveSpineEntries(
                opf: opf,
                lowerLookup: lowerLookup
            )
            chapterNames = spineEntries.chapters
            skippedFrontMatter = spineEntries.skipped
        }

        if chapterNames.isEmpty {
            let skipNames: Set<String> = ["nav", "cover", "toc", "titlepage"]
            let htmlEntries = allEntries
                .filter { name in
                    let lower = name.lowercased()
                    return lower.hasSuffix(".xhtml") || lower.hasSuffix(".html") || lower.hasSuffix(".htm")
                }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let filtered = htmlEntries.filter { name in
                let base = (name.lowercased() as NSString).lastPathComponent
                let stem = (base as NSString).deletingPathExtension
                return !skipNames.contains(stem)
            }
            if !filtered.isEmpty {
                chapterNames = filtered
                skippedFrontMatter = htmlEntries.count - filtered.count
            } else {
                chapterNames = htmlEntries
                skippedFrontMatter = 0
            }
        }

        guard !chapterNames.isEmpty else { throw ImportError.noTextFound }
        // Duplicate spine refs re-inflated the same entry repeatedly;
        // cap total chapters so tiny/empty entries are not free.
        var seenChapterNames = Set<String>()
        chapterNames = chapterNames.filter {
            seenChapterNames.insert($0.lowercased()).inserted
        }
        let chapterCapExceeded = chapterNames.count > maxEPUBChapters
        if chapterCapExceeded {
            chapterNames = Array(chapterNames.prefix(maxEPUBChapters))
        }

        var warnings: [String] = []
        if chapterCapExceeded {
            warnings.append(
                "EPUB import stopped at \(maxEPUBChapters) chapters; the remaining chapters were not imported.")
        }
        if skippedFrontMatter > 0 {
            warnings.append(
                "Skipped \(skippedFrontMatter) cover/navigation file\(skippedFrontMatter == 1 ? "" : "s") in the EPUB."
            )
        }

        var chapters: [ImportedChapter] = []
        var totalDecompressed = 0
        var failedChapters: [String] = []
        var emptyChapters = 0
        var stoppedForBudget = false

        for chapterName in chapterNames {
            try Task.checkCancellation()
            let remainingBudget = maxEPUBDecompressedBytes - totalDecompressed
            guard remainingBudget > 0 else {
                stoppedForBudget = true
                break
            }
            let chapterData: Data
            do {
                chapterData = try reader.readEntry(named: chapterName, maxOutputBytes: remainingBudget)
            } catch {
                // Charge failed inflate/read attempts so repeated failing entries cannot
                // burn CPU and RAM bypassing the cumulative decompression budget.
                if let entry = reader.entry(matching: chapterName) {
                    let declared = min(Int64(remainingBudget), Int64(clamping: max(entry.uncompressedSize, entry.compressedSize)))
                    totalDecompressed += max(Int(declared), min(remainingBudget, 1_048_576))
                } else {
                    totalDecompressed += min(remainingBudget, 1_048_576)
                }
                failedChapters.append((chapterName as NSString).lastPathComponent)
                continue
            }
            totalDecompressed += max(chapterData.count, 4_096)
            guard let html = decodeText(chapterData) else {
                failedChapters.append((chapterName as NSString).lastPathComponent)
                continue
            }
            let text = stripHTML(html).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty {
                emptyChapters += 1
                continue
            }
            let fallbackChapterTitle = "Chapter \(chapters.count + 1)"
            let chapterTitle = extractHTMLChapterTitle(from: html, fallback: fallbackChapterTitle)
            let split = splitOversizedChapter(
                title: chapterTitle,
                text: text,
                sourceRef: chapterName
            )
            chapters.append(contentsOf: split)
        }

        if !failedChapters.isEmpty {
            let shown = failedChapters.prefix(3).joined(separator: ", ")
            let extra = failedChapters.count > 3 ? " and \(failedChapters.count - 3) more" : ""
            warnings.append(
                "Skipped \(failedChapters.count) unreadable EPUB chapter\(failedChapters.count == 1 ? "" : "s") (\(shown)\(extra))."
            )
        }
        if emptyChapters > 0 {
            warnings.append(
                "Skipped \(emptyChapters) empty EPUB chapter\(emptyChapters == 1 ? "" : "s")."
            )
        }
        if stoppedForBudget {
            warnings.append(
                "EPUB import stopped early at the decompression budget; the remaining chapters were not imported."
            )
        }

        guard !chapters.isEmpty else { throw ImportError.noTextFound }

        let finalTitle = (resolvedTitle?.isEmpty == false ? resolvedTitle : nil) ?? fallbackTitle
        return ImportedBook(
            title: finalTitle,
            chapters: chapters,
            warnings: warnings,
            sourceKind: .epub
        )
    }

    static func epubImportedText(from data: Data, title fallbackTitle: String? = nil) throws -> ImportedText {
        let reader = try EPUBDataReader(data: data)
        return try extractEPUB(using: reader, fallbackTitle: fallbackTitle)
    }

    static func epubImportedText(fromDirectory url: URL, title fallbackTitle: String? = nil) throws -> ImportedText {
        let reader = try EPUBDirectoryReader(rootURL: url)
        return try extractEPUB(using: reader, fallbackTitle: fallbackTitle)
    }

    private static func extractEPUB(from url: URL) throws -> ImportedText {
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        guard exists else {
            throw ImportError.unreadable("EPUB file could not be found")
        }
        let fallbackTitle = ImportedText.title(fromFileURL: url)
        if isDir.boolValue {
            return try epubImportedText(fromDirectory: url, title: fallbackTitle)
        }
        let reader = try EPUBFileReader.open(url: url, maxBytes: maxEPUBBytes)
        defer { reader.close() }
        return try extractEPUB(using: reader, fallbackTitle: fallbackTitle)
    }

    private static func extractEPUB(using reader: EPUBReadable, fallbackTitle: String?) throws -> ImportedText {
        let allEntries = reader.allEntryNames
        guard !allEntries.isEmpty else {
            throw ImportError.unreadable("not a valid EPUB archive")
        }
        let lowerLookup = Dictionary(
            allEntries.map { (normalizeArchivePath($0).lowercased(), $0) },
            uniquingKeysWith: { first, _ in first }
        )

        func readTextEntry(_ path: String, maxBytes: Int) -> String? {
            let normalized = normalizeArchivePath(path)
            guard let actualName = lowerLookup[normalized.lowercased()],
                  let data = try? reader.readEntry(named: actualName, maxOutputBytes: maxBytes)
            else { return nil }
            return decodeText(data)
        }

        // 1. Parse META-INF/container.xml -> OPF package -> <dc:title>, <manifest>, <spine>.
        var resolvedTitle: String?
        var chapterNames: [String] = []
        var skippedFrontMatter = 0

        if let containerXML = readTextEntry("META-INF/container.xml", maxBytes: 1_000_000),
           let opfPath = parseOPFPath(fromContainerXML: containerXML),
           let opfXML = readTextEntry(opfPath, maxBytes: 5_000_000) {
            let opf = parseOPF(opfXML, opfPath: opfPath)
            resolvedTitle = opf.title

            let spineEntries = resolveSpineEntries(
                opf: opf,
                lowerLookup: lowerLookup
            )
            chapterNames = spineEntries.chapters
            skippedFrontMatter = spineEntries.skipped
        }

        // 2. Fallback: sorted HTML/XHTML files when container.xml / OPF is absent or empty.
        if chapterNames.isEmpty {
            let skipNames: Set<String> = ["nav", "cover", "toc", "titlepage"]
            let htmlEntries = allEntries
                .filter { name in
                    let lower = name.lowercased()
                    return lower.hasSuffix(".xhtml") || lower.hasSuffix(".html") || lower.hasSuffix(".htm")
                }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            let filtered = htmlEntries.filter { name in
                let base = (name.lowercased() as NSString).lastPathComponent
                let stem = (base as NSString).deletingPathExtension
                return !skipNames.contains(stem)
            }
            if !filtered.isEmpty {
                chapterNames = filtered
                skippedFrontMatter = htmlEntries.count - filtered.count
            } else {
                // Single-file books sometimes name their sole file titlepage.xhtml or cover.xhtml.
                chapterNames = htmlEntries
                skippedFrontMatter = 0
            }
        }

        guard !chapterNames.isEmpty else { throw ImportError.noTextFound }
        // Duplicate spine refs re-inflated the same entry repeatedly;
        // cap total chapters so tiny/empty entries are not free.
        var seenChapterNames = Set<String>()
        chapterNames = chapterNames.filter {
            seenChapterNames.insert($0.lowercased()).inserted
        }
        let chapterCapExceeded = chapterNames.count > maxEPUBChapters
        if chapterCapExceeded {
            chapterNames = Array(chapterNames.prefix(maxEPUBChapters))
        }

        var warnings: [String] = []
        if chapterCapExceeded {
            warnings.append(
                "EPUB import stopped at \(maxEPUBChapters) chapters; the remaining chapters were not imported.")
        }
        if skippedFrontMatter > 0 {
            warnings.append(
                "Skipped \(skippedFrontMatter) cover/navigation file\(skippedFrontMatter == 1 ? "" : "s") in the EPUB."
            )
        }

        var parts: [String] = []
        var total = 0
        var totalDecompressed = 0
        var failedChapters: [String] = []
        var emptyChapters = 0
        var stoppedForBudget = false
        var stoppedAtCharacterLimit = false
        let maxDecompressed = 50_000_000

        for (index, chapterName) in chapterNames.enumerated() {
            try Task.checkCancellation()
            let remainingBudget = maxDecompressed - totalDecompressed
            guard remainingBudget > 0 else {
                stoppedForBudget = true
                break
            }
            let chapterData: Data
            do {
                chapterData = try reader.readEntry(named: chapterName, maxOutputBytes: remainingBudget)
            } catch {
                if let entry = reader.entry(matching: chapterName) {
                    let declared = min(Int64(remainingBudget), Int64(clamping: max(entry.uncompressedSize, entry.compressedSize)))
                    totalDecompressed += max(Int(declared), min(remainingBudget, 1_048_576))
                } else {
                    totalDecompressed += min(remainingBudget, 1_048_576)
                }
                failedChapters.append((chapterName as NSString).lastPathComponent)
                continue
            }
            totalDecompressed += max(chapterData.count, 4_096)
            guard let html = decodeText(chapterData) else {
                failedChapters.append((chapterName as NSString).lastPathComponent)
                continue
            }
            let text = stripHTML(html)
            if text.isEmpty {
                emptyChapters += 1
            } else {
                parts.append(text)
                total += text.count
                if total >= maxCharacters {
                    stoppedAtCharacterLimit = index + 1 < chapterNames.count
                    break
                }
            }
        }

        if !failedChapters.isEmpty {
            let shown = failedChapters.prefix(3).joined(separator: ", ")
            let extra = failedChapters.count > 3 ? " and \(failedChapters.count - 3) more" : ""
            warnings.append(
                "Skipped \(failedChapters.count) unreadable EPUB chapter\(failedChapters.count == 1 ? "" : "s") (\(shown)\(extra))."
            )
        }
        if emptyChapters > 0 {
            warnings.append(
                "Skipped \(emptyChapters) empty EPUB chapter\(emptyChapters == 1 ? "" : "s")."
            )
        }
        if stoppedForBudget {
            warnings.append(
                "EPUB import stopped early at the decompression budget; the remaining chapters were not imported."
            )
        }
        if stoppedAtCharacterLimit {
            warnings.append(
                "Import stopped at the \(maxCharacters.formatted())-character limit; the remaining chapters were not imported."
            )
        }

        let combined = parts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !combined.isEmpty else { throw ImportError.noTextFound }

        let finalTitle = (resolvedTitle?.isEmpty == false ? resolvedTitle : nil) ?? fallbackTitle
        return ImportedText(title: finalTitle, text: combined, warnings: warnings)
    }

    // MARK: - OPF Parsing

    private struct OPFDocument {
        struct ManifestItem {
            let id: String
            let resolvedPath: String
            let mediaType: String
            let properties: Set<String>
        }
        struct SpineRef {
            let idref: String
            let linear: Bool
        }
        var title: String?
        var manifestByID: [String: ManifestItem] = [:]
        var spine: [SpineRef] = []
    }

    private static func parseOPFPath(fromContainerXML xml: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"(?is)<rootfile\b[^>]*>"#) else {
            return nil
        }
        let ns = xml as NSString
        for match in regex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
            let tag = ns.substring(with: match.range)
            if let path = xmlAttribute("full-path", in: tag) {
                let decoded = path.removingPercentEncoding ?? path
                let normalized = normalizeArchivePath(decoded)
                if !normalized.isEmpty { return normalized }
            }
        }
        return nil
    }

    private static func parseOPF(_ xml: String, opfPath: String) -> OPFDocument {
        var doc = OPFDocument()
        let opfDir: String
        if let slash = opfPath.lastIndex(of: "/") {
            opfDir = String(opfPath[..<slash])
        } else {
            opfDir = ""
        }

        // Extract <dc:title> (handles optional namespace prefix).
        if let titleRegex = try? NSRegularExpression(pattern: #"(?is)<(?:[a-z0-9_-]+:)?title\b[^>]*>(.*?)</(?:[a-z0-9_-]+:)?title>"#),
           let match = titleRegex.firstMatch(in: xml, range: NSRange(xml.startIndex..., in: xml)),
           let innerRange = Range(match.range(at: 1), in: xml) {
            let raw = String(xml[innerRange]).replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            let cleaned = decodeEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { doc.title = String(cleaned.prefix(500)) }
        }

        // Extract <manifest><item .../></manifest>
        if let itemRegex = try? NSRegularExpression(pattern: #"(?is)<(?:[a-z0-9_-]+:)?item\b[^>]*>"#) {
            let ns = xml as NSString
            for match in itemRegex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
                let tag = ns.substring(with: match.range)
                guard let id = xmlAttribute("id", in: tag),
                      let rawHref = xmlAttribute("href", in: tag) else { continue }
                let hrefNoFrag = rawHref.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawHref
                let decodedHref = hrefNoFrag.removingPercentEncoding ?? hrefNoFrag
                let resolved = resolveRelativePath(decodedHref, baseDirectory: opfDir)
                let mediaType = (xmlAttribute("media-type", in: tag) ?? "").lowercased()
                let propsRaw = (xmlAttribute("properties", in: tag) ?? "").lowercased()
                let props = Set(propsRaw.split(whereSeparator: { $0.isWhitespace }).map(String.init))
                guard doc.manifestByID.count < 20_000 else { continue }
                doc.manifestByID[id] = OPFDocument.ManifestItem(
                    id: id,
                    resolvedPath: resolved,
                    mediaType: mediaType,
                    properties: props
                )
            }
        }

        // Extract <spine><itemref .../></spine>
        if let refRegex = try? NSRegularExpression(pattern: #"(?is)<(?:[a-z0-9_-]+:)?itemref\b[^>]*>"#) {
            let ns = xml as NSString
            for match in refRegex.matches(in: xml, range: NSRange(location: 0, length: ns.length)) {
                let tag = ns.substring(with: match.range)
                guard let idref = xmlAttribute("idref", in: tag) else { continue }
                let linearAttr = xmlAttribute("linear", in: tag)?.lowercased()
                guard doc.spine.count < maxEPUBChapters * 2 else { continue }
                doc.spine.append(OPFDocument.SpineRef(idref: idref, linear: linearAttr != "no"))
            }
        }
        return doc
    }

    private static func resolveSpineEntries(
        opf: OPFDocument,
        lowerLookup: [String: String]
    ) -> (chapters: [String], skipped: Int) {
        let readableItems: [(actualName: String, item: OPFDocument.ManifestItem, linear: Bool)] = opf.spine.compactMap { ref in
            guard let item = opf.manifestByID[ref.idref] else { return nil }
            let lowerPath = item.resolvedPath.lowercased()
            let isHTML = item.mediaType.contains("xhtml")
                || item.mediaType.contains("html")
                || lowerPath.hasSuffix(".xhtml")
                || lowerPath.hasSuffix(".html")
                || lowerPath.hasSuffix(".htm")
                || (item.mediaType.contains("xml") && lowerPath.hasSuffix(".xml"))
            guard isHTML, let actual = lowerLookup[lowerPath] else { return nil }
            return (actualName: actual, item: item, linear: ref.linear)
        }
        guard !readableItems.isEmpty else { return ([], 0) }

        let primary = readableItems.filter { $0.linear && !$0.item.properties.contains("nav") }
        if !primary.isEmpty {
            return (primary.map(\.actualName), readableItems.count - primary.count)
        }
        let nonNav = readableItems.filter { !$0.item.properties.contains("nav") }
        if !nonNav.isEmpty {
            return (nonNav.map(\.actualName), readableItems.count - nonNav.count)
        }
        return (readableItems.map(\.actualName), 0)
    }

    private static func xmlAttribute(_ name: String, in tag: String) -> String? {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let pattern = "(?is)\\b\(escaped)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)')"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag))
        else { return nil }
        if let doubleRange = Range(match.range(at: 1), in: tag) {
            return decodeEntities(String(tag[doubleRange]))
        }
        if let singleRange = Range(match.range(at: 2), in: tag) {
            return decodeEntities(String(tag[singleRange]))
        }
        return nil
    }

    private static func normalizeArchivePath(_ raw: String) -> String {
        let forward = raw.replacingOccurrences(of: "\\", with: "/")
        var parts: [String] = []
        for component in forward.split(separator: "/") {
            let token = String(component)
            if token.isEmpty || token == "." { continue }
            if token == ".." {
                if !parts.isEmpty { parts.removeLast() }
            } else {
                parts.append(token)
            }
        }
        return parts.joined(separator: "/")
    }

    private static func resolveRelativePath(_ href: String, baseDirectory: String) -> String {
        if href.hasPrefix("/") || baseDirectory.isEmpty {
            return normalizeArchivePath(href)
        }
        return normalizeArchivePath("\(baseDirectory)/\(href)")
    }

    private static func decodeText(_ data: Data) -> String? {
        if data.count >= 2 && ((data[0] == 0xFF && data[1] == 0xFE) || (data[0] == 0xFE && data[1] == 0xFF)) {
            return String(data: data, encoding: .utf16)
        }
        var slice = data
        // Strip UTF-8 BOM if present.
        if slice.count >= 3 && slice[slice.startIndex] == 0xEF
            && slice[slice.index(slice.startIndex, offsetBy: 1)] == 0xBB
            && slice[slice.index(slice.startIndex, offsetBy: 2)] == 0xBF {
            slice = slice.dropFirst(3)
        }
        if looksLikeUTF16WithoutBOM(slice),
           let decoded = String(data: slice, encoding: .utf16LittleEndian)
            ?? String(data: slice, encoding: .utf16BigEndian) {
            return decoded
        }
        return String(data: slice, encoding: .utf8)
            ?? String(data: slice, encoding: .windowsCP1252)
    }

    // MARK: - Structured HTML -> Markdown-style Reader Text

    private static func stripHTML(_ html: String) -> String {
        var text = html.replacingOccurrences(
            of: "<!--[\\s\\S]*?-->",
            with: " ",
            options: .regularExpression
        )
        for tag in ["script", "style", "head", "svg", "title", "noscript", "template"] {
            text = text.replacingOccurrences(
                of: "(?is)<\(tag)\\b[^>]*>.*?</\(tag)>",
                with: " ",
                options: .regularExpression
            )
        }
        // Drop hidden subtrees (paywall full-text-in-source pattern).
        for _ in 0..<4 {
            let next = text.replacingOccurrences(
                of: #"<(div|section|article|span|p|li|ul|ol|table|aside|figure|blockquote|h[1-6])\b[^>]*(?:\bhidden\b(?!\s*=\s*["']false)|aria-hidden\s*=\s*["']true["']|style\s*=\s*["'][^"']*(?:display\s*:\s*none|visibility\s*:\s*hidden)[^"']*["'])[^>]*>[\s\S]*?</\1\s*>"#,
                with: " ",
                options: [.regularExpression, .caseInsensitive]
            )
            if next == text { break }
            text = next
        }
        // Preserve heading, list, and quote structure matching ArticleExtractor / LiveReaderView.
        text = text.replacingOccurrences(of: "(?is)<h1\\b[^>]*>", with: "\n\n# ", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?is)<h2\\b[^>]*>", with: "\n\n## ", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?is)<h[3-6]\\b[^>]*>", with: "\n\n### ", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?is)</h[1-6]\\s*>", with: "\n\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?is)<li\\b[^>]*>", with: "\n• ", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?is)</li\\s*>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?is)<blockquote\\b[^>]*>", with: "\n\n> ", options: .regularExpression)
        text = text.replacingOccurrences(of: "(?is)</blockquote\\s*>", with: "\n\n", options: .regularExpression)
        text = text.replacingOccurrences(
            of: "(?is)</?(p|div|section|article|tr)\\b[^>]*>",
            with: "\n\n",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: "(?i)<br\\s*/?>",
            with: "\n",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: "<[^>]+>",
            with: " ",
            options: .regularExpression
        )
        text = decodeEntities(text)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // Normalize whitespace within lines and keep blank-line paragraph separators
        // (while keeping consecutive bullet list items tight on single newlines).
        let rawParagraphs = text.components(separatedBy: "\n\n")
        var blocks: [String] = []
        for rawBlock in rawParagraphs {
            let lines = rawBlock
                .components(separatedBy: .newlines)
                .map {
                    $0.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespaces)
                }
                .filter { line in
                    !line.isEmpty && !["#", "##", "###", "•", ">"].contains(line)
                }
            guard !lines.isEmpty else { continue }
            blocks.append(lines.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func decodeEntities(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"&(?:([a-zA-Z]+)|#(\d+)|#x([0-9a-fA-F]+));"#) else {
            return text
        }
        let named: [String: String] = [
            "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
            "mdash": "—", "ndash": "–", "hellip": "…",
            "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“",
            "copy": "©", "reg": "®", "trade": "™",
            "euro": "€", "pound": "£", "yen": "¥",
            "sect": "§", "para": "¶", "middot": "·", "bull": "•",
            "eacute": "é", "egrave": "è", "ecirc": "ê", "euml": "ë",
            "aacute": "á", "agrave": "à", "acirc": "â", "auml": "ä",
            "iacute": "í", "igrave": "ì", "oacute": "ó", "ograve": "ò",
            "uacute": "ú", "ugrave": "ù", "uuml": "ü", "ouml": "ö",
            "ntilde": "ñ", "ccedil": "ç", "szlig": "ß", "aelig": "æ",
            "oelig": "œ", "aring": "å", "oslash": "ø", "atilde": "ã",
            "otilde": "õ", "iuml": "ï", "yuml": "ÿ", "thorn": "þ",
            "eth": "ð", "dagger": "†", "permil": "‰", "prime": "′",
            "lsaquo": "‹", "rsaquo": "›", "laquo": "«", "raquo": "»",
            "iexcl": "¡", "iquest": "¿", "cent": "¢", "curren": "¤",
            "brvbar": "¦", "uml": "¨", "ordf": "ª", "ordm": "º",
            "macr": "¯", "acute": "´", "cedil": "¸", "sup1": "¹",
            "sup2": "²", "sup3": "³", "frac12": "½", "frac14": "¼",
            "frac34": "¾", "times": "×", "divide": "÷", "plusmn": "±",
            "deg": "°", "micro": "µ", "alpha": "α", "beta": "β",
            "gamma": "γ", "delta": "δ", "pi": "π", "sigma": "σ",
            "omega": "ω", "infin": "∞", "ne": "≠", "le": "≤",
            "ge": "≥", "minus": "−", "lowast": "∗", "radic": "√",
            "prop": "∝", "part": "∂", "exist": "∃", "forall": "∀",
            "isin": "∈", "notin": "∉", "ni": "∋", "prod": "∏",
            "sum": "∑", "asymp": "≈", "equiv": "≡", "oplus": "⊕",
            "otimes": "⊗", "perp": "⊥", "sdot": "⋅", "larr": "←",
            "uarr": "↑", "rarr": "→", "darr": "↓", "harr": "↔",
            "spades": "♠", "clubs": "♣", "hearts": "♥", "diams": "♦",
        ]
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
}

// MARK: - EPUB Container Readers (random-access FileHandle ZIP/ZIP64, Data ZIP/ZIP64, Directory)

private protocol EPUBReadable {
    var allEntryNames: [String] { get }
    func entry(matching path: String) -> EPUBZipEntry?
    func readEntry(named name: String, maxOutputBytes: Int) throws -> Data
}

private extension EPUBReadable {
    func entry(matching path: String) -> EPUBZipEntry? { nil }
}

private struct EPUBZipEntry {
    let name: String
    let method: UInt16
    let compressedSize: UInt64
    let uncompressedSize: UInt64
    let localHeaderOffset: UInt64
    var crc32: UInt32 = 0
}

/// Byte source abstraction so `FileHandle` (low-RAM disk reading) and
/// in-memory `Data` (unit tests) share one ZIP/ZIP64 implementation.
private protocol EPUBByteSource {
    var length: UInt64 { get }
    func read(at offset: UInt64, count: Int) throws -> Data
}

private final class EPUBFileByteSource: EPUBByteSource {
    private let handle: FileHandle
    let length: UInt64

    init(url: URL, maxBytes: Int) throws {
        let sizeAttr = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(UInt64.init)
        let handle = try FileHandle(forReadingFrom: url)
        do {
            let eof = try handle.seekToEnd()
            let total = sizeAttr ?? eof
            guard total <= UInt64(maxBytes) else {
                throw DocumentImporter.ImportError.tooLarge
            }
            self.handle = handle
            self.length = eof
        } catch {
            try? handle.close()
            throw error
        }
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        guard count > 0, offset <= length else { return Data() }
        let available = Int(min(UInt64(count), length - offset))
        try handle.seek(toOffset: offset)
        var data = Data()
        data.reserveCapacity(available)
        while data.count < available,
              let chunk = try handle.read(upToCount: available - data.count),
              !chunk.isEmpty {
            data.append(chunk)
        }
        return data
    }

    func close() {
        try? handle.close()
    }
}

private struct EPUBDataByteSource: EPUBByteSource {
    private let data: Data
    var length: UInt64 { UInt64(data.count) }

    init(_ rawData: Data) {
        self.data = rawData.startIndex == 0 ? rawData : Data(rawData)
    }

    func read(at offset: UInt64, count: Int) throws -> Data {
        guard count > 0, offset <= length else { return Data() }
        let start = Int(offset)
        let end = min(data.count, start + count)
        return data.subdata(in: start..<end)
    }
}

private final class EPUBFileReader: EPUBReadable {
    private let byteSource: EPUBFileByteSource
    private let entries: [EPUBZipEntry]
    private let entryByName: [String: EPUBZipEntry]

    static func open(url: URL, maxBytes: Int) throws -> EPUBFileReader {
        let source = try EPUBFileByteSource(url: url, maxBytes: maxBytes)
        do {
            let entries = try EPUBZipParser.entries(in: source)
            return EPUBFileReader(byteSource: source, entries: entries)
        } catch {
            source.close()
            throw error
        }
    }

    private init(byteSource: EPUBFileByteSource, entries: [EPUBZipEntry]) {
        self.byteSource = byteSource
        self.entries = entries
        self.entryByName = Dictionary(entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var allEntryNames: [String] { entries.map(\.name) }

    func entry(matching path: String) -> EPUBZipEntry? {
        let target = path.lowercased()
        return entries.first { $0.name.lowercased() == target }
    }

    func extract(_ entry: EPUBZipEntry, maxOutputBytes: Int) throws -> Data {
        try EPUBZipParser.extract(entry, from: byteSource, maxOutputBytes: maxOutputBytes)
    }

    func readEntry(named name: String, maxOutputBytes: Int) throws -> Data {
        guard let entry = entryByName[name] else {
            throw DocumentImporter.ImportError.unreadable("missing EPUB entry \(name)")
        }
        return try EPUBZipParser.extract(entry, from: byteSource, maxOutputBytes: maxOutputBytes)
    }

    func close() {
        byteSource.close()
    }
}

private struct EPUBDataReader: EPUBReadable {
    private let byteSource: EPUBDataByteSource
    private let entries: [EPUBZipEntry]
    private let entryByName: [String: EPUBZipEntry]

    init(data: Data) throws {
        let source = EPUBDataByteSource(data)
        let entries = try EPUBZipParser.entries(in: source)
        self.byteSource = source
        self.entries = entries
        self.entryByName = Dictionary(entries.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var allEntryNames: [String] { entries.map(\.name) }

    func readEntry(named name: String, maxOutputBytes: Int) throws -> Data {
        guard let entry = entryByName[name] else {
            throw DocumentImporter.ImportError.unreadable("missing EPUB entry \(name)")
        }
        return try EPUBZipParser.extract(entry, from: byteSource, maxOutputBytes: maxOutputBytes)
    }
}

/// Supports exploded directory-bundle `.epub` packages exported by
/// Apple Books / macOS tools.
private struct EPUBDirectoryReader: EPUBReadable {
    private let rootURL: URL
    private let fileMap: [String: URL]
    let allEntryNames: [String]

    init(rootURL: URL) throws {
        let fm = FileManager.default
        let standardizedRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL.path
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw DocumentImporter.ImportError.unreadable("couldn't open EPUB folder")
        }
        var map: [String: URL] = [:]
        var names: [String] = []
        for case let fileURL as URL in enumerator {
            guard names.count < 50_000 else { break }
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
            let path = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            guard path.hasPrefix(standardizedRoot + "/") else { continue }
            let rel = String(path.dropFirst(standardizedRoot.count + 1))
            map[rel] = fileURL
            names.append(rel)
        }
        self.rootURL = rootURL
        self.fileMap = map
        self.allEntryNames = names
    }

    func readEntry(named name: String, maxOutputBytes: Int) throws -> Data {
        guard let url = fileMap[name] else {
            throw DocumentImporter.ImportError.unreadable("missing EPUB file \(name)")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            if data.count + chunk.count > maxOutputBytes {
                throw DocumentImporter.ImportError.unreadable("EPUB entry too large")
            }
            data.append(chunk)
        }
        return data
    }
}

private enum EPUBZipParser {
    static func entries(in source: EPUBByteSource) throws -> [EPUBZipEntry] {
        let totalLength = source.length
        guard totalLength >= 22 else {
            throw DocumentImporter.ImportError.unreadable("not a valid EPUB/ZIP file")
        }
        let tailLen = Int(min(totalLength, 65_557))
        let tailStart = totalLength - UInt64(tailLen)
        let tail = try source.read(at: tailStart, count: tailLen)

        // Prefer exact EOCD match (`index + 22 + commentLen == tail.count`), then allow trailing padding.
        var exactEOCD: Int?
        var paddedEOCD: Int?
        var idx = tail.count - 22
        while idx >= 0 {
            if tail.u32(at: idx) == 0x0605_4B50,
               let commentLen = tail.u16(at: idx + 20).map(Int.init) {
                if idx + 22 + commentLen == tail.count {
                    exactEOCD = idx
                    break
                } else if paddedEOCD == nil, idx + 22 + commentLen <= tail.count {
                    paddedEOCD = idx
                }
            }
            idx -= 1
        }
        guard let eocdInTail = exactEOCD ?? paddedEOCD else {
            throw DocumentImporter.ImportError.unreadable("not a valid EPUB/ZIP file")
        }
        let eocdFileOffset = tailStart + UInt64(eocdInTail)
        guard let countRaw = tail.u16(at: eocdInTail + 10),
              let cdSizeRaw = tail.u32(at: eocdInTail + 12),
              let cdOffsetRaw = tail.u32(at: eocdInTail + 16)
        else {
            throw DocumentImporter.ImportError.unreadable("not a valid EPUB/ZIP file")
        }

        var entryCount = UInt64(countRaw)
        var cdSize = UInt64(cdSizeRaw)
        var cdOffset = UInt64(cdOffsetRaw)

        // ZIP64 EOCD locator (20 bytes immediately preceding classic EOCD).
        if entryCount == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            guard eocdFileOffset >= 20 else {
                throw DocumentImporter.ImportError.unreadable("corrupt ZIP64 EPUB directory")
            }
            let locator = try source.read(at: eocdFileOffset - 20, count: 20)
            guard locator.u32(at: 0) == 0x0706_4B50,
                  let zip64Offset = locator.u64(at: 8)
            else {
                throw DocumentImporter.ImportError.unreadable("corrupt ZIP64 EPUB directory")
            }
            let (zip64End, zip64Overflow) = zip64Offset.addingReportingOverflow(56)
            guard !zip64Overflow, zip64End <= totalLength else {
                throw DocumentImporter.ImportError.unreadable("corrupt ZIP64 EPUB directory")
            }
            let z64 = try source.read(at: zip64Offset, count: 56)
            guard z64.u32(at: 0) == 0x0606_4B50,
                  let zCount = z64.u64(at: 32),
                  let zSize = z64.u64(at: 40),
                  let zOffset = z64.u64(at: 48)
            else {
                throw DocumentImporter.ImportError.unreadable("corrupt ZIP64 EPUB directory")
            }
            entryCount = zCount
            cdSize = zSize
            cdOffset = zOffset
        }

        guard entryCount <= 50_000,
              cdSize <= UInt64(DocumentImporter.maxCentralDirectoryBytes),
              cdOffset <= totalLength,
              cdSize <= totalLength - cdOffset,
              let cdLengthInt = Int(exactly: cdSize)
        else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB directory")
        }

        let cdData = try source.read(at: cdOffset, count: cdLengthInt)
        var entries: [EPUBZipEntry] = []
        entries.reserveCapacity(Int(min(entryCount, 2048)))
        var offset = 0
        for _ in 0..<entryCount {
            guard cdData.u32(at: offset) == 0x0201_4B50,
                  let flags = cdData.u16(at: offset + 8),
                  let method = cdData.u16(at: offset + 10),
                  let crc = cdData.u32(at: offset + 16),
                  let compressedRaw = cdData.u32(at: offset + 20),
                  let uncompressedRaw = cdData.u32(at: offset + 24),
                  let nameLength = cdData.u16(at: offset + 28).map(Int.init),
                  let extraLength = cdData.u16(at: offset + 30).map(Int.init),
                  let commentLength = cdData.u16(at: offset + 32).map(Int.init),
                  let localOffsetRaw = cdData.u32(at: offset + 42),
                  offset + 46 + nameLength + extraLength + commentLength <= cdData.count
            else {
                throw DocumentImporter.ImportError.unreadable("corrupt EPUB directory")
            }
            // Skip encrypted entries gracefully (DRM books often still expose metadata or fail clearly).
            guard (flags & 0x0001) == 0 else {
                throw DocumentImporter.ImportError.unreadable("DRM-encrypted EPUB files aren't supported")
            }
            let nameStart = offset + 46
            let nameData = cdData.subdata(in: nameStart..<(nameStart + nameLength))
            let name = String(decoding: nameData, as: UTF8.self)

            var compressed = UInt64(compressedRaw)
            var uncompressed = UInt64(uncompressedRaw)
            var localOffset = UInt64(localOffsetRaw)

            if compressedRaw == 0xFFFF_FFFF || uncompressedRaw == 0xFFFF_FFFF || localOffsetRaw == 0xFFFF_FFFF {
                let extraStart = nameStart + nameLength
                let extraEnd = extraStart + extraLength
                parseZIP64Extra(
                    cdData,
                    start: extraStart,
                    end: extraEnd,
                    uncompressed: &uncompressed,
                    compressed: &compressed,
                    localOffset: &localOffset,
                    needUncompressed: uncompressedRaw == 0xFFFF_FFFF,
                    needCompressed: compressedRaw == 0xFFFF_FFFF,
                    needLocalOffset: localOffsetRaw == 0xFFFF_FFFF
                )
            }

            entries.append(EPUBZipEntry(
                name: name,
                method: method,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: localOffset,
                crc32: crc
            ))
            let nextOffset = nameStart + nameLength + extraLength + commentLength
            guard nextOffset > offset else {
                throw DocumentImporter.ImportError.unreadable("corrupt EPUB directory")
            }
            offset = nextOffset
        }
        return entries
    }

    private static func parseZIP64Extra(
        _ data: Data,
        start: Int,
        end: Int,
        uncompressed: inout UInt64,
        compressed: inout UInt64,
        localOffset: inout UInt64,
        needUncompressed: Bool,
        needCompressed: Bool,
        needLocalOffset: Bool
    ) {
        var pos = start
        while pos + 4 <= end {
            guard let headerID = data.u16(at: pos),
                  let fieldSize = data.u16(at: pos + 2).map(Int.init),
                  pos + 4 + fieldSize <= end
            else { return }
            if headerID == 0x0001 {
                var cursor = pos + 4
                let fieldEnd = cursor + fieldSize
                if needUncompressed, cursor + 8 <= fieldEnd, let value = data.u64(at: cursor) {
                    uncompressed = value
                    cursor += 8
                }
                if needCompressed, cursor + 8 <= fieldEnd, let value = data.u64(at: cursor) {
                    compressed = value
                    cursor += 8
                }
                if needLocalOffset, cursor + 8 <= fieldEnd, let value = data.u64(at: cursor) {
                    localOffset = value
                }
                return
            }
            pos += 4 + fieldSize
        }
    }

    static func extract(_ entry: EPUBZipEntry, from source: EPUBByteSource, maxOutputBytes: Int) throws -> Data {
        let (localHeaderEnd, headerOverflow) = entry.localHeaderOffset.addingReportingOverflow(30)
        guard !headerOverflow, localHeaderEnd <= source.length else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB entry \(entry.name)")
        }
        let header = try source.read(at: entry.localHeaderOffset, count: 30)
        guard header.u32(at: 0) == 0x0403_4B50,
              let localMethod = header.u16(at: 8),
              localMethod == entry.method,
              let nameLength = header.u16(at: 26).map(UInt64.init),
              let extraLength = header.u16(at: 28).map(UInt64.init)
        else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB entry \(entry.name)")
        }
        // Local name must match the central directory name.
        if nameLength > 0, nameLength <= 4_096 {
            let localNameData = try source.read(
                at: entry.localHeaderOffset + 30, count: Int(nameLength))
            let localName = String(decoding: localNameData, as: UTF8.self)
            guard localName == entry.name else {
                throw DocumentImporter.ImportError.unreadable(
                    "corrupt EPUB entry \(entry.name)")
            }
        }
        let (withName, nameOverflow) = localHeaderEnd.addingReportingOverflow(nameLength)
        let (dataStart, extraOverflow) = withName.addingReportingOverflow(extraLength)
        guard !nameOverflow, !extraOverflow,
              dataStart <= source.length,
              entry.compressedSize <= source.length - dataStart,
              let compressedCount = Int(exactly: entry.compressedSize)
        else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB entry \(entry.name)")
        }
        if compressedCount == 0 {
            guard entry.crc32 == 0 else {
                throw DocumentImporter.ImportError.unreadable(
                    "corrupt EPUB entry \(entry.name)")
            }
            return Data()
        }
        let maxCompressedBytes = min(max(maxOutputBytes, 1_048_576) + 1_048_576, DocumentImporter.maxEPUBDecompressedBytes)
        guard compressedCount <= maxCompressedBytes else {
            throw DocumentImporter.ImportError.unreadable("EPUB entry too large")
        }
        let compressed = try source.read(at: dataStart, count: compressedCount)
        let output: Data
        switch entry.method {
        case 0:
            guard compressed.count <= maxOutputBytes else {
                throw DocumentImporter.ImportError.unreadable("EPUB entry too large")
            }
            output = compressed
        case 8:
            output = try inflate(compressed, maxOutputBytes: maxOutputBytes)
        default:
            throw DocumentImporter.ImportError.unreadable(
                "unsupported EPUB compression in \(entry.name)")
        }
        guard crc32(output) == entry.crc32 else {
            throw DocumentImporter.ImportError.unreadable(
                "corrupt EPUB entry \(entry.name) (checksum mismatch)")
        }
        return output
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

    private static func inflate(_ data: Data, maxOutputBytes: Int) throws -> Data {
        let chunkSize = 65_536
        var output = Data()
        var failureReason: String?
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
                    if output.count + produced > maxOutputBytes {
                        failureReason = "EPUB entry too large"
                        return false
                    }
                    output.append(dstBuffer, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    if produced == 0 && stream.src_size == prevSrcSize {
                        return false
                    }
                case COMPRESSION_STATUS_END:
                    return true
                default:
                    return false
                }
            }
        }
        guard ok else {
            throw DocumentImporter.ImportError.unreadable(failureReason ?? "couldn't decompress EPUB entry")
        }
        return output
    }
}

private extension Data {
    func u16(at offset: Int) -> UInt16? {
        let base = startIndex
        guard offset >= 0, offset + 2 <= count else { return nil }
        return UInt16(self[base + offset])
            | (UInt16(self[base + offset + 1]) << 8)
    }

    func u32(at offset: Int) -> UInt32? {
        let base = startIndex
        guard offset >= 0, offset + 4 <= count else { return nil }
        return UInt32(self[base + offset])
            | (UInt32(self[base + offset + 1]) << 8)
            | (UInt32(self[base + offset + 2]) << 16)
            | (UInt32(self[base + offset + 3]) << 24)
    }

    func u64(at offset: Int) -> UInt64? {
        guard let low = u32(at: offset), let high = u32(at: offset + 4) else { return nil }
        return UInt64(low) | (UInt64(high) << 32)
    }
}