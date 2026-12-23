import Compression
import Foundation
import ImageIO
import PDFKit
import UIKit
import UniformTypeIdentifiers
import Vision

/// On-device text extraction for imported documents: PDF (PDFKit),
/// images (Vision OCR), and EPUB (minimal ZIP reader + XHTML stripping).
enum DocumentImporter {
    enum ImportError: LocalizedError {
        case unsupported
        case tooLarge
        case noTextFound
        case unreadable(String)

        var errorDescription: String? {
            switch self {
            case .unsupported: return "That file type isn't supported for import."
            case .tooLarge: return "That file is too large to import (maximum 25 MB)."
            case .noTextFound: return "No readable text was found in that file."
            case .unreadable(let detail): return "Couldn't read that file: \(detail)"
            }
        }
    }

    static let maxBytes = 25_000_000
    static let maxCharacters = ArticleExtractor.maxCharacters

    static var epubType: UTType {
        UTType(filenameExtension: "epub") ?? .data
    }

    static func isDocument(_ url: URL) -> Bool {
        ["pdf", "epub", "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff"]
            .contains(url.pathExtension.lowercased())
    }

    static func extractText(from url: URL) async throws -> String {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           size > maxBytes {
            throw ImportError.tooLarge
        }
        let text: String
        switch url.pathExtension.lowercased() {
        case "pdf":
            text = try extractPDF(url)
        case "epub":
            text = try extractEPUB(url)
        case "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff":
            text = try await extractImageOCR(url)
        default:
            throw ImportError.unsupported
        }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { throw ImportError.noTextFound }
        return String(cleaned.prefix(maxCharacters))
    }

    // MARK: - PDF

    private static func extractPDF(_ url: URL) throws -> String {
        guard let document = PDFDocument(url: url) else {
            throw ImportError.unreadable("not a valid PDF")
        }
        var pages: [String] = []
        var total = 0
        for index in 0..<document.pageCount {
            guard let pageText = document.page(at: index)?.string,
                  !pageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { continue }
            pages.append(pageText)
            total += pageText.count
            if total >= maxCharacters { break }
        }
        return pages.joined(separator: "\n\n")
    }

    // MARK: - OCR

    private static func extractImageOCR(_ url: URL) async throws -> String {
        let data = try Data(contentsOf: url)
        guard data.count <= maxBytes else { throw ImportError.tooLarge }
        guard let image = UIImage(data: data), let cgImage = image.cgImage else {
            throw ImportError.unreadable("not a valid image")
        }
        let orientation = CGImagePropertyOrientation(image.imageOrientation)
        return try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    continuation.resume(throwing: ImportError.unreadable(error.localizedDescription))
                    return
                }
                let lines = (request.results as? [VNRecognizedTextObservation] ?? [])
                    .compactMap { $0.topCandidates(1).first?.string }
                continuation.resume(returning: lines.joined(separator: "\n"))
            }
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation)
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(throwing: ImportError.unreadable(error.localizedDescription))
                }
            }
        }
    }

    // MARK: - EPUB

    private static func extractEPUB(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        guard data.count <= maxBytes else { throw ImportError.tooLarge }
        let entries = try EPUBZipReader.entries(in: data)
        // Spine order is approximated by sorted chapter filenames, which
        // matches most EPUB generators; skip nav/cover/front-matter files.
        let chapters = entries
            .filter { entry in
                let name = entry.name.lowercased()
                guard name.hasSuffix(".xhtml") || name.hasSuffix(".html") || name.hasSuffix(".htm")
                else { return false }
                return !name.contains("nav") && !name.contains("cover")
                    && !name.contains("toc") && !name.contains("titlepage")
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !chapters.isEmpty else { throw ImportError.noTextFound }
        var parts: [String] = []
        var total = 0
        for chapter in chapters {
            let chapterData = try EPUBZipReader.extract(chapter, from: data)
            guard let html = String(data: chapterData, encoding: .utf8)
                ?? String(data: chapterData, encoding: .isoLatin1) else { continue }
            let text = stripHTML(html)
            if !text.isEmpty {
                parts.append(text)
                total += text.count
                if total >= maxCharacters { break }
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private static func stripHTML(_ html: String) -> String {
        var text = html
        for tag in ["script", "style", "head"] {
            text = text.replacingOccurrences(
                of: "(?is)<\(tag)[^>]*>.*?</\(tag)>",
                with: " ",
                options: .regularExpression
            )
        }
        text = text.replacingOccurrences(
            of: "(?i)</(p|div|h[1-6]|li|blockquote|section|article)>|<br[^>]*>",
            with: "\n",
            options: .regularExpression
        )
        text = text.replacingOccurrences(
            of: "<[^>]+>",
            with: " ",
            options: .regularExpression
        )
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"),
            ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&rdquo;", "”"), ("&ldquo;", "“"),
        ]
        for (entity, replacement) in entities {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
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

/// Minimal read-only ZIP parser (stored + deflate entries), enough for EPUB.
private enum EPUBZipReader {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    static func entries(in data: Data) throws -> [Entry] {
        // Find End Of Central Directory record (scan last 64 KB).
        let searchStart = max(0, data.count - 65_557)
        var eocdOffset: Int?
        var index = data.count - 22
        while index >= searchStart {
            if data.u32(at: index) == 0x0605_4B50 {
                eocdOffset = index
                break
            }
            index -= 1
        }
        guard let eocd = eocdOffset,
              let centralOffset = data.u32(at: eocd + 16).map(Int.init),
              let count = data.u16(at: eocd + 10).map(Int.init)
        else {
            throw DocumentImporter.ImportError.unreadable("not a valid EPUB/ZIP file")
        }
        var entries: [Entry] = []
        var offset = centralOffset
        for _ in 0..<count {
            guard data.u32(at: offset) == 0x0201_4B50,
                  let method = data.u16(at: offset + 10),
                  let compressed = data.u32(at: offset + 20).map(Int.init),
                  let uncompressed = data.u32(at: offset + 24).map(Int.init),
                  let nameLength = data.u16(at: offset + 28).map(Int.init),
                  let extraLength = data.u16(at: offset + 30).map(Int.init),
                  let commentLength = data.u16(at: offset + 32).map(Int.init),
                  let localOffset = data.u32(at: offset + 42).map(Int.init),
                  offset + 46 + nameLength <= data.count
            else { break }
            let nameData = data.subdata(in: (offset + 46)..<(offset + 46 + nameLength))
            let name = String(data: nameData, encoding: .utf8) ?? ""
            entries.append(Entry(
                name: name,
                method: method,
                compressedSize: compressed,
                uncompressedSize: uncompressed,
                localHeaderOffset: localOffset
            ))
            offset += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }

    static func extract(_ entry: Entry, from data: Data) throws -> Data {
        let offset = entry.localHeaderOffset
        guard data.u32(at: offset) == 0x0403_4B50,
              let nameLength = data.u16(at: offset + 26).map(Int.init),
              let extraLength = data.u16(at: offset + 28).map(Int.init)
        else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB entry \(entry.name)")
        }
        let start = offset + 30 + nameLength + extraLength
        let end = start + entry.compressedSize
        guard start >= 0, end <= data.count else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB entry \(entry.name)")
        }
        let compressed = data.subdata(in: start..<end)
        switch entry.method {
        case 0:
            return compressed
        case 8:
            return try inflate(compressed, expectedSize: entry.uncompressedSize)
        default:
            throw DocumentImporter.ImportError.unreadable(
                "unsupported EPUB compression in \(entry.name)")
        }
    }

    private static func inflate(_ data: Data, expectedSize: Int) throws -> Data {
        guard expectedSize > 0, expectedSize <= DocumentImporter.maxBytes * 4 else {
            throw DocumentImporter.ImportError.unreadable("EPUB entry too large")
        }
        var destination = Data(count: expectedSize)
        let written = destination.withUnsafeMutableBytes { dst -> Int in
            data.withUnsafeBytes { src -> Int in
                guard let dstBase = dst.baseAddress?.assumingMemoryBound(to: UInt8.self),
                      let srcBase = src.baseAddress?.assumingMemoryBound(to: UInt8.self)
                else { return 0 }
                // COMPRESSION_ZLIB in Apple's Compression framework is the
                // raw DEFLATE stream used by ZIP entries.
                return compression_decode_buffer(
                    dstBase, expectedSize, srcBase, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else {
            throw DocumentImporter.ImportError.unreadable("couldn't decompress EPUB entry")
        }
        destination.count = written
        return destination
    }
}

private extension Data {
    func u16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func u32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}
