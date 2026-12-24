import Compression
import Foundation
import ImageIO
import PDFKit
import UIKit
import Vision

/// DOCX, scanned-PDF and camera-scan text import.
///
/// Complements the basic txt/md (and PR #5 PDF/EPUB/OCR) importers:
/// - DOCX: minimal ZIP reader + `word/document.xml` paragraph extraction.
/// - Scanned PDF: pages without a text layer are rendered and OCR'd
///   with Vision; pages with text use the embedded text.
/// - Camera scans (VisionKit) are OCR'd page by page in DocumentScanView.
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

    /// Extracts text from a DOCX or PDF file URL (security-scoped access
    /// is the caller's responsibility).
    static func extractText(from url: URL) async throws -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "docx":
            return try extractDOCX(from: url)
        case "pdf":
            return try await extractPDF(from: url)
        default:
            throw ImportError.unsupported
        }
    }

    // MARK: - DOCX

    static func extractDOCX(from url: URL) throws -> String {
        let data = try readCapped(url)
        guard let xmlData = ZipReader.entry(named: "word/document.xml", in: data, maxOutputBytes: maxDocumentBytes),
              let xml = String(data: xmlData, encoding: .utf8)
        else {
            throw ImportError.unreadable("not a valid .docx file")
        }
        let text = String(docxText(fromXML: xml).prefix(ArticleExtractor.maxCharacters))
        guard !text.isEmpty else { throw ImportError.noTextFound }
        return text
    }

    /// Paragraphs (`w:p`) become lines; runs (`w:t`) concatenate, tabs and
    /// breaks become spaces/newlines.
    static func docxText(fromXML xml: String) -> String {
        let runRegex = try? NSRegularExpression(pattern: #"<w:t(?:\s[^>]*)?(?<!/)>([\s\S]*?)</w:t>"#)
        let tabRegex = try? NSRegularExpression(pattern: #"<w:tab\b[^>]*/?>"#, options: [.caseInsensitive])
        let breakRegex = try? NSRegularExpression(pattern: #"<w:(?:br|cr)\b[^>]*/?>"#, options: [.caseInsensitive])
        var paragraphs: [String] = []
        for chunk in xml.components(separatedBy: "</w:p>") {
            var normalized = chunk
            if let tabRegex {
                normalized = tabRegex.stringByReplacingMatches(
                    in: normalized,
                    range: NSRange(normalized.startIndex..., in: normalized),
                    withTemplate: "<w:t> </w:t>"
                )
            }
            if let breakRegex {
                normalized = breakRegex.stringByReplacingMatches(
                    in: normalized,
                    range: NSRange(normalized.startIndex..., in: normalized),
                    withTemplate: "<w:t>\n</w:t>"
                )
            }
            var paragraph = ""
            if let runRegex {
                let nsRange = NSRange(normalized.startIndex..., in: normalized)
                for match in runRegex.matches(in: normalized, range: nsRange) {
                    if let contentRange = Range(match.range(at: 1), in: normalized) {
                        paragraph += decodeEntities(String(normalized[contentRange]))
                    }
                }
            }
            let trimmed = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                paragraphs.append(trimmed)
            }
        }
        return paragraphs.joined(separator: "\n\n")
    }

    private static func decodeEntities(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"&(?:([a-zA-Z]+)|#(\d+)|#x([0-9a-fA-F]+));"#) else {
            return text
        }
        let named: [String: String] = [
            "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "amp": "&", "nbsp": " ",
        ]
        var result = text
        let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
        for match in matches.reversed() {
            guard let fullRange = Range(match.range, in: result) else { continue }
            var replacement: String?
            if let nameRange = Range(match.range(at: 1), in: result) {
                replacement = named[String(result[nameRange]).lowercased()]
            } else if let decRange = Range(match.range(at: 2), in: result),
                      let value = UInt32(result[decRange]),
                      let scalar = UnicodeScalar(value) {
                replacement = String(scalar)
            } else if let hexRange = Range(match.range(at: 3), in: result),
                      let value = UInt32(result[hexRange], radix: 16),
                      let scalar = UnicodeScalar(value) {
                replacement = String(scalar)
            }
            if let replacement {
                result.replaceSubrange(fullRange, with: replacement)
            }
        }
        return result
    }

    // MARK: - PDF (text layer + scanned-page OCR)

    static func extractPDF(from url: URL) async throws -> String {
        guard let document = PDFDocument(url: url) else {
            throw ImportError.unreadable("not a valid PDF")
        }
        let maxPages = 200
        var pages: [String] = []
        var total = 0
        var lastOCRError: Error?
        for index in 0..<min(document.pageCount, maxPages) {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { continue }
            let embedded = (page.string ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if embedded.count >= 40 {
                pages.append(embedded)
                total += embedded.count
            } else if let image = render(page: page) {
                do {
                    let recognised = try await ocrText(in: image)
                    if !recognised.isEmpty {
                        pages.append(recognised)
                        total += recognised.count
                    } else if !embedded.isEmpty {
                        pages.append(embedded)
                        total += embedded.count
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    lastOCRError = error
                    if !embedded.isEmpty {
                        pages.append(embedded)
                        total += embedded.count
                    }
                }
            } else if !embedded.isEmpty {
                pages.append(embedded)
                total += embedded.count
            }
            if total >= ArticleExtractor.maxCharacters { break }
        }
        let text = String(pages.joined(separator: "\n\n").prefix(ArticleExtractor.maxCharacters))
        if text.isEmpty {
            if let lastOCRError {
                throw ImportError.unreadable(lastOCRError.localizedDescription)
            }
            throw ImportError.noTextFound
        }
        return text
    }

    private static func render(page: PDFPage) -> UIImage? {
        let bounds = page.bounds(for: .cropBox)
        let maxDimension = max(bounds.width, bounds.height)
        guard bounds.width > 0, bounds.height > 0, maxDimension.isFinite else { return nil }
        let maxPixelEdge: CGFloat = 2400
        let scale = min(2.0, maxPixelEdge / maxDimension)
        let size = CGSize(width: max(1, (bounds.width * scale).rounded()), height: max(1, (bounds.height * scale).rounded()))
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.translateBy(x: 0, y: size.height)
            context.cgContext.scaleBy(x: scale, y: -scale)
            context.cgContext.translateBy(x: -bounds.origin.x, y: -bounds.origin.y)
            page.draw(with: .cropBox, to: context.cgContext)
        }
    }

    // MARK: - OCR

    static func ocrText(in image: UIImage) async throws -> String {
        guard let cgImage = image.cgImage else { throw ImportError.noTextFound }
        let orientation = CGImagePropertyOrientation(image.imageOrientation)
        return try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                    let lines = (request.results ?? [])
                        .compactMap { $0.topCandidates(1).first?.string }
                    continuation.resume(returning: lines.joined(separator: "\n"))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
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

private extension CGImagePropertyOrientation {
    init(_ orientation: UIImage.Orientation) {
        switch orientation {
        case .up: self = .up
        case .down: self = .down
        case .left: self = .left
        case .right: self = .right
        case .upMirrored: self = .upMirrored
        case .downMirrored: self = .downMirrored
        case .leftMirrored: self = .leftMirrored
        case .rightMirrored: self = .rightMirrored
        @unknown default: self = .up
        }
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
                return extract(
                    data: data,
                    localOffset: Int(localOffsetRaw),
                    method: method,
                    compressedSize: Int(compressedRaw),
                    maxOutputBytes: maxOutputBytes
                )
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
                src_size: rawSource.count,
                state: nil
            )
            let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
            guard initStatus != COMPRESSION_STATUS_ERROR else { return false }
            defer { compression_stream_destroy(&stream) }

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
