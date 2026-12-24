import Compression
import Foundation
import UIKit
import UniformTypeIdentifiers

/// On-device text extraction for imported documents: PDF (delegated
/// to `AdvancedImporter` for text-layer + OCR handling), images
/// (Vision OCR via `OCRService`), and EPUB (minimal ZIP reader +
/// XHTML stripping).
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

    static func extractImportedText(from url: URL) async throws -> ImportedText {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           size > maxBytes {
            throw ImportError.tooLarge
        }
        let imported: ImportedText
        switch url.pathExtension.lowercased() {
        case "pdf":
            // One PDF path for the whole app: embedded text plus
            // OCR for scanned/mixed pages, with page warnings.
            imported = try await AdvancedImporter.extractPDFImportedText(from: url)
        case "epub":
            imported = try extractEPUB(url)
        case "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff":
            imported = try await extractImageOCR(url)
        default:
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

    private static func readCapped(_ url: URL) throws -> Data {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           size > maxBytes {
            throw ImportError.tooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while let chunk = try handle.read(upToCount: 262_144), !chunk.isEmpty {
            if data.count + chunk.count > maxBytes {
                throw ImportError.tooLarge
            }
            data.append(chunk)
        }
        return data
    }

    // MARK: - OCR

    private static func extractImageOCR(_ url: URL) async throws -> ImportedText {
        let data = try readCapped(url)
        guard let image = UIImage(data: data) else {
            throw ImportError.unreadable("not a valid image")
        }
        let ocr: OCRProcessingResult
        do {
            ocr = try await OCRService.recognizeText(in: image)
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

    private static func extractEPUB(_ url: URL) throws -> ImportedText {
        let data = try readCapped(url)
        let entries = try EPUBZipReader.entries(in: data)
        let skipNames: Set<String> = ["nav", "cover", "toc", "titlepage"]
        // Spine order is approximated by sorted chapter filenames, which
        // matches most EPUB generators; skip nav/cover/front-matter files.
        var skippedFrontMatter = 0
        let chapters = entries
            .filter { entry in
                let name = entry.name.lowercased()
                guard name.hasSuffix(".xhtml") || name.hasSuffix(".html") || name.hasSuffix(".htm")
                else { return false }
                let base = (name as NSString).lastPathComponent
                let stem = (base as NSString).deletingPathExtension
                if skipNames.contains(stem) {
                    skippedFrontMatter += 1
                    return false
                }
                return true
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        guard !chapters.isEmpty else { throw ImportError.noTextFound }
        var warnings: [String] = []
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
        let maxDecompressed = maxBytes * 2
        for (index, chapter) in chapters.enumerated() {
            try Task.checkCancellation()
            let remainingBudget = maxDecompressed - totalDecompressed
            guard remainingBudget > 0 else {
                stoppedForBudget = true
                break
            }
            let chapterData: Data
            do {
                chapterData = try EPUBZipReader.extract(
                    chapter,
                    from: data,
                    maxOutputBytes: remainingBudget
                )
            } catch {
                // One corrupt chapter shouldn't lose the whole book.
                failedChapters.append((chapter.name as NSString).lastPathComponent)
                continue
            }
            totalDecompressed += chapterData.count
            guard let html = String(data: chapterData, encoding: .utf8)
                ?? String(data: chapterData, encoding: .isoLatin1) else {
                failedChapters.append((chapter.name as NSString).lastPathComponent)
                continue
            }
            let text = stripHTML(html)
            if text.isEmpty {
                emptyChapters += 1
            } else {
                parts.append(text)
                total += text.count
                if total >= maxCharacters {
                    stoppedAtCharacterLimit = index + 1 < chapters.count
                    break
                }
            }
        }
        if !failedChapters.isEmpty {
            let shown = failedChapters.prefix(3).joined(separator: ", ")
            let extra = failedChapters.count > 3
                ? " and \(failedChapters.count - 3) more"
                : ""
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
        return ImportedText(
            title: ImportedText.title(fromFileURL: url),
            text: parts.joined(separator: "\n\n"),
            warnings: warnings
        )
    }

    private static func stripHTML(_ html: String) -> String {
        var text = html.replacingOccurrences(
            of: "<!--[\\s\\S]*?-->",
            with: " ",
            options: .regularExpression
        )
        for tag in ["script", "style", "head", "svg"] {
            text = text.replacingOccurrences(
                of: "(?is)<\(tag)\\b[^>]*>.*?</\(tag)>",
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
        text = decodeEntities(text)
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    private static func decodeEntities(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"&(?:([a-zA-Z]+)|#(\d+)|#x([0-9a-fA-F]+));"#) else {
            return text
        }
        let named: [String: String] = [
            "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
            "mdash": "—", "ndash": "–", "hellip": "…",
            "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“",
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

    static func entries(in rawData: Data) throws -> [Entry] {
        let data = rawData.startIndex == 0 ? rawData : Data(rawData)
        // Find End Of Central Directory record (scan last 64 KB).
        guard data.count >= 22 else {
            throw DocumentImporter.ImportError.unreadable("not a valid EPUB/ZIP file")
        }
        let searchStart = max(0, data.count - 65_557)
        var eocdOffset: Int?
        var index = data.count - 22
        while index >= searchStart {
            if data.u32(at: index) == 0x0605_4B50,
               let commentLen = data.u16(at: index + 20).map(Int.init),
               index + 22 + commentLen == data.count {
                eocdOffset = index
                break
            }
            index -= 1
        }
        guard let eocd = eocdOffset,
              let centralOffsetRaw = data.u32(at: eocd + 16),
              let countRaw = data.u16(at: eocd + 10),
              centralOffsetRaw != 0xFFFF_FFFF, countRaw != 0xFFFF
        else {
            throw DocumentImporter.ImportError.unreadable("not a valid EPUB/ZIP file")
        }
        var entries: [Entry] = []
        var offset = Int(centralOffsetRaw)
        for _ in 0..<Int(countRaw) {
            guard data.u32(at: offset) == 0x0201_4B50,
                  let flags = data.u16(at: offset + 8),
                  let method = data.u16(at: offset + 10),
                  let compressedRaw = data.u32(at: offset + 20),
                  let uncompressedRaw = data.u32(at: offset + 24),
                  let nameLength = data.u16(at: offset + 28).map(Int.init),
                  let extraLength = data.u16(at: offset + 30).map(Int.init),
                  let commentLength = data.u16(at: offset + 32).map(Int.init),
                  let localOffsetRaw = data.u32(at: offset + 42),
                  offset + 46 + nameLength <= data.count
            else {
                throw DocumentImporter.ImportError.unreadable("corrupt EPUB directory")
            }
            guard (flags & 0x0001) == 0,
                  compressedRaw != 0xFFFF_FFFF,
                  uncompressedRaw != 0xFFFF_FFFF,
                  localOffsetRaw != 0xFFFF_FFFF
            else {
                throw DocumentImporter.ImportError.unreadable("encrypted or ZIP64 EPUB isn't supported")
            }
            let nameData = data.subdata(in: (offset + 46)..<(offset + 46 + nameLength))
            let name = String(decoding: nameData, as: UTF8.self)
            entries.append(Entry(
                name: name,
                method: method,
                compressedSize: Int(compressedRaw),
                uncompressedSize: Int(uncompressedRaw),
                localHeaderOffset: Int(localOffsetRaw)
            ))
            offset += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }

    static func extract(_ entry: Entry, from rawData: Data, maxOutputBytes: Int) throws -> Data {
        let data = rawData.startIndex == 0 ? rawData : Data(rawData)
        let offset = entry.localHeaderOffset
        guard data.u32(at: offset) == 0x0403_4B50,
              let nameLength = data.u16(at: offset + 26).map(Int.init),
              let extraLength = data.u16(at: offset + 28).map(Int.init)
        else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB entry \(entry.name)")
        }
        let start = offset + 30 + nameLength + extraLength
        let end = start + entry.compressedSize
        guard start >= 0, entry.compressedSize >= 0, end <= data.count else {
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB entry \(entry.name)")
        }
        if entry.compressedSize == 0 {
            if entry.method == 0 { return Data() }
            throw DocumentImporter.ImportError.unreadable("corrupt EPUB entry \(entry.name)")
        }
        let compressed = data.subdata(in: start..<end)
        switch entry.method {
        case 0:
            guard compressed.count <= maxOutputBytes else {
                throw DocumentImporter.ImportError.unreadable("EPUB entry too large")
            }
            return compressed
        case 8:
            return try inflate(compressed, maxOutputBytes: maxOutputBytes)
        default:
            throw DocumentImporter.ImportError.unreadable(
                "unsupported EPUB compression in \(entry.name)")
        }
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
                    if output.count + produced > maxOutputBytes {
                        failureReason = "EPUB entry too large"
                        return false
                    }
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
        guard ok else {
            throw DocumentImporter.ImportError.unreadable(failureReason ?? "couldn't decompress EPUB entry")
        }
        return output
    }
}

private extension Data {
    func u16(at offset: Int) -> UInt16? {
        guard startIndex == 0, offset >= 0, offset + 2 <= count else { return nil }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func u32(at offset: Int) -> UInt32? {
        guard startIndex == 0, offset >= 0, offset + 4 <= count else { return nil }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }
}
