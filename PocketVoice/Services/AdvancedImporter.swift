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
        guard let xmlData = ZipReader.entry(named: "word/document.xml", in: data),
              let xml = String(data: xmlData, encoding: .utf8)
        else {
            throw ImportError.unreadable("not a valid .docx file")
        }
        let text = docxText(fromXML: xml)
        guard !text.isEmpty else { throw ImportError.noTextFound }
        return text
    }

    /// Paragraphs (`w:p`) become lines; runs (`w:t`) concatenate, tabs and
    /// breaks become spaces/newlines.
    static func docxText(fromXML xml: String) -> String {
        let runRegex = try? NSRegularExpression(pattern: #"<w:t(?:\s[^>]*)?>([\s\S]*?)</w:t>"#)
        var paragraphs: [String] = []
        for chunk in xml.components(separatedBy: "</w:p>") {
            let normalized = chunk
                .replacingOccurrences(of: "<w:tab/>", with: " ")
                .replacingOccurrences(of: "<w:br/>", with: "\n")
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
        var result = text
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
        if let regex = try? NSRegularExpression(pattern: #"&#(\d+);|&#x([0-9a-fA-F]+);"#) {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                let decimal = Range(match.range(at: 1), in: result).flatMap { UInt32(result[$0]) }
                let hex = Range(match.range(at: 2), in: result).flatMap { UInt32(result[$0], radix: 16) }
                if let value = decimal ?? hex, let scalar = UnicodeScalar(value),
                   let range = Range(match.range, in: result) {
                    result.replaceSubrange(range, with: String(scalar))
                }
            }
        }
        return result.replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: - PDF (text layer + scanned-page OCR)

    static func extractPDF(from url: URL) async throws -> String {
        guard let document = PDFDocument(url: url) else {
            throw ImportError.unreadable("not a valid PDF")
        }
        var pages: [String] = []
        var total = 0
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else { continue }
            let embedded = (page.string ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if embedded.count >= 40 {
                pages.append(embedded)
                total += embedded.count
            } else if let image = render(page: page),
                      let recognised = try? await ocrText(in: image),
                      !recognised.isEmpty {
                pages.append(recognised)
                total += recognised.count
            } else if !embedded.isEmpty {
                pages.append(embedded)
                total += embedded.count
            }
            if total >= ArticleExtractor.maxCharacters { break }
        }
        let text = pages.joined(separator: "\n\n")
        guard !text.isEmpty else { throw ImportError.noTextFound }
        return text
    }

    private static func render(page: PDFPage) -> UIImage? {
        let bounds = page.bounds(for: .mediaBox)
        let scale: CGFloat = 2
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        guard size.width > 0, size.height > 0 else { return nil }
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            context.cgContext.translateBy(x: 0, y: size.height)
            context.cgContext.scaleBy(x: scale, y: -scale)
            page.draw(with: .mediaBox, to: context.cgContext)
        }
    }

    // MARK: - OCR

    static func ocrText(in image: UIImage) async throws -> String {
        guard let cgImage = image.cgImage else { throw ImportError.noTextFound }
        return try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                let lines = (request.results as? [VNRecognizedTextObservation] ?? [])
                    .compactMap { $0.topCandidates(1).first?.string }
                continuation.resume(returning: lines.joined(separator: "\n"))
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.recognitionLanguages = ["en-US"]
            let handler = VNImageRequestHandler(
                cgImage: cgImage,
                orientation: CGImagePropertyOrientation(image.imageOrientation)
            )
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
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
        let data = try Data(contentsOf: url)
        guard data.count <= maxDocumentBytes else {
            throw ImportError.unreadable("file is larger than 25 MB")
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
    static func entry(named name: String, in data: Data) -> Data? {
        // Find End Of Central Directory.
        guard data.count > 22 else { return nil }
        var eocd: Int?
        let searchStart = max(0, data.count - 65_557)
        var index = data.count - 22
        while index >= searchStart {
            if readUInt32(data, at: index) == 0x0605_4B50 {
                eocd = index
                break
            }
            index -= 1
        }
        guard let eocd else { return nil }
        let entryCount = Int(readUInt16(data, at: eocd + 10))
        var offset = Int(readUInt32(data, at: eocd + 16))
        for _ in 0..<entryCount {
            guard offset + 46 <= data.count,
                  readUInt32(data, at: offset) == 0x0201_4B50
            else { return nil }
            let method = readUInt16(data, at: offset + 10)
            let compressedSize = Int(readUInt32(data, at: offset + 20))
            let nameLength = Int(readUInt16(data, at: offset + 28))
            let extraLength = Int(readUInt16(data, at: offset + 30))
            let commentLength = Int(readUInt16(data, at: offset + 32))
            let localOffset = Int(readUInt32(data, at: offset + 42))
            let nameStart = offset + 46
            guard nameStart + nameLength <= data.count else { return nil }
            let entryName = String(
                decoding: data[nameStart..<(nameStart + nameLength)],
                as: UTF8.self
            )
            if entryName == name {
                return extract(
                    data: data,
                    localOffset: localOffset,
                    method: method,
                    compressedSize: compressedSize
                )
            }
            offset = nameStart + nameLength + extraLength + commentLength
        }
        return nil
    }

    private static func extract(
        data: Data,
        localOffset: Int,
        method: UInt16,
        compressedSize: Int
    ) -> Data? {
        guard localOffset + 30 <= data.count,
              readUInt32(data, at: localOffset) == 0x0403_4B50
        else { return nil }
        let nameLength = Int(readUInt16(data, at: localOffset + 26))
        let extraLength = Int(readUInt16(data, at: localOffset + 28))
        let start = localOffset + 30 + nameLength + extraLength
        guard start + compressedSize <= data.count else { return nil }
        let compressed = data[start..<(start + compressedSize)]
        switch method {
        case 0:
            return Data(compressed)
        case 8:
            return inflate(Data(compressed))
        default:
            return nil
        }
    }

    private static func inflate(_ data: Data) -> Data? {
        // Raw deflate via Compression framework; grow buffer until it fits.
        var capacity = max(data.count * 4, 65_536)
        for _ in 0..<6 {
            var output = Data(count: capacity)
            let written = output.withUnsafeMutableBytes { destination -> Int in
                guard let destinationBase = destination.baseAddress else { return 0 }
                return data.withUnsafeBytes { source -> Int in
                    guard let sourceBase = source.baseAddress else { return 0 }
                    return compression_decode_buffer(
                        destinationBase.assumingMemoryBound(to: UInt8.self),
                        capacity,
                        sourceBase.assumingMemoryBound(to: UInt8.self),
                        data.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if written > 0, written < capacity {
                output.count = written
                return output
            }
            capacity *= 4
        }
        return nil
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
