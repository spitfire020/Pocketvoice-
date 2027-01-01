import Foundation
import ImageIO
import UIKit
@preconcurrency import Vision

/// Text produced by a document, image, or scan import, together with the
/// metadata and non-fatal warnings the UI should surface to the user.
///
/// Importers used to return a bare `String`, which meant truncation,
/// skipped pages/chapters, and low-confidence OCR were all silent. Every
/// importer now returns an `ImportedText`; the old `extractText` entry
/// points remain as thin compatibility wrappers over `.text`.
struct ImportedText: Equatable {
    var title: String?
    var text: String
    var sourceURL: URL?
    var warnings: [String]
    var author: String? = nil
    var coverImageURL: URL? = nil
    var coverImageData: Data? = nil

    init(
        title: String? = nil,
        text: String,
        sourceURL: URL? = nil,
        warnings: [String] = [],
        author: String? = nil,
        coverImageURL: URL? = nil,
        coverImageData: Data? = nil
    ) {
        self.title = title
        self.text = text
        self.sourceURL = sourceURL
        self.warnings = warnings
        self.author = author
        self.coverImageURL = coverImageURL
        self.coverImageData = coverImageData
    }

    /// A display title derived from a picked file's name, without its
    /// extension. Returns `nil` for names that carry no information.
    static func title(fromFileURL url: URL) -> String? {
        let stem = url.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return stem.isEmpty ? nil : String(stem.prefix(500))
    }

    /// Returns a copy truncated to `limit` characters. Truncation is
    /// never silent: a warning is appended unless an existing warning
    /// already reports the character limit (importers that stop early
    /// at the cap add their own, more specific message).
    func capped(at limit: Int) -> ImportedText {
        guard limit > 0, text.count > limit else { return self }
        var copy = self
        copy.text = String(text.prefix(limit))
        let alreadyReported = warnings.contains {
            $0.localizedCaseInsensitiveContains("shortened")
                || $0.localizedCaseInsensitiveContains("character limit")
        }
        if !alreadyReported {
            copy.warnings.append(
                "Imported text was shortened to \(limit.formatted()) characters."
            )
        }
        return copy
    }
}

/// One chapter produced by an EPUB or PDF book import.
struct ImportedChapter: Equatable, Sendable {
    var title: String
    var text: String
    var sourceRef: String? = nil
    var needsOCR: Bool = false
}

/// Multi-chapter book produced by `DocumentImporter.extractEPUBBook` or
/// `AdvancedImporter.extractPDFBook`.
struct ImportedBook: Equatable, Sendable {
    var title: String?
    var chapters: [ImportedChapter]
    var warnings: [String] = []
    var sourceKind: BookSourceKind
    /// Original source URL when an article or web page was auto-chaptered.
    var sourceURL: URL? = nil
    /// Original PDF file URL when any chapter has `needsOCR == true`,
    /// so `LibraryStore.addBook` can copy it into the book folder for lazy OCR.
    var sourcePDFURL: URL? = nil
    var author: String? = nil
    var coverImageData: Data? = nil
}

/// One recognised OCR line, decoupled from Vision so the ordering and
/// cleanup logic can be unit-tested without an image.
///
/// `boundingBox` uses Vision's normalised coordinates: origin at the
/// bottom-left of the image, values in `0...1`.
struct OCRLineObservation: Equatable {
    var text: String
    var confidence: Float
    var boundingBox: CGRect
}

struct OCRProcessingResult: Equatable {
    var text: String
    var warnings: [String]
    var droppedLineCount: Int
    var lowConfidenceLineCount: Int
}

/// Pure post-processing for OCR lines: confidence filtering, reading
/// order (including two-column layouts), and de-hyphenation.
enum OCRTextProcessor {
    /// Lines below this confidence are almost always noise (page
    /// furniture, speckles, image artefacts) and are dropped.
    static let dropConfidenceThreshold: Float = 0.25
    /// Kept lines below this confidence are flagged for review.
    static let lowConfidenceThreshold: Float = 0.55

    static func process(lines: [OCRLineObservation]) -> OCRProcessingResult {
        var warnings: [String] = []
        var dropped = 0
        var kept: [OCRLineObservation] = []
        for line in lines {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !line.confidence.isFinite
                || line.confidence < dropConfidenceThreshold {
                dropped += 1
                continue
            }
            var normalised = line
            normalised.text = trimmed
            kept.append(normalised)
        }
        if dropped > 0 {
            warnings.append(
                "Dropped \(dropped) very low-confidence OCR line\(dropped == 1 ? "" : "s")."
            )
        }
        let lowConfidence = kept.filter { $0.confidence < lowConfidenceThreshold }.count
        if lowConfidence > 0 {
            warnings.append(
                "Some OCR text had low confidence — please review it before listening."
            )
        }
        return OCRProcessingResult(
            text: join(sections: orderedSections(kept)),
            warnings: warnings,
            droppedLineCount: dropped,
            lowConfidenceLineCount: lowConfidence
        )
    }

    // MARK: - Reading order

    /// Splits lines into reading-order sections via recursive
    /// XY-cut. A clear vertical gutter splits columns (recursing,
    /// so three-or-more-column pages order column by column, not
    /// row-interleaved); full-width header/footer lines around the
    /// columns come first/last. A full-width line crossing the
    /// gutter mid-page (section heading between column blocks)
    /// previously defeated the column split for the whole page;
    /// now it partitions the page into bands that are each
    /// column-split independently. Majority-RTL pages read columns
    /// and rows right-to-left. Without a gutter everything is a
    /// single top-to-bottom section.
    static func orderedSections(_ lines: [OCRLineObservation]) -> [[OCRLineObservation]] {
        orderedSections(lines, rightToLeft: isMajorityRightToLeft(lines), depth: 0)
    }

    private static func orderedSections(
        _ lines: [OCRLineObservation], rightToLeft: Bool, depth: Int
    ) -> [[OCRLineObservation]] {
        guard lines.count >= 4, depth < 8 else {
            return lines.isEmpty
                ? [] : [sortedTopToBottom(lines, rightToLeft: rightToLeft)]
        }
        if let split = columnSplit(lines) {
            var sections: [[OCRLineObservation]] = []
            if !split.header.isEmpty {
                sections.append(sortedTopToBottom(split.header, rightToLeft: rightToLeft))
            }
            let first = rightToLeft ? split.right : split.left
            let second = rightToLeft ? split.left : split.right
            sections += orderedSections(first, rightToLeft: rightToLeft, depth: depth + 1)
            sections += orderedSections(second, rightToLeft: rightToLeft, depth: depth + 1)
            if !split.footer.isEmpty {
                sections.append(sortedTopToBottom(split.footer, rightToLeft: rightToLeft))
            }
            return sections
        }
        if let band = horizontalBandSplit(lines) {
            return orderedSections(band.above, rightToLeft: rightToLeft, depth: depth + 1)
                + [[band.separator]]
                + orderedSections(band.below, rightToLeft: rightToLeft, depth: depth + 1)
        }
        return [sortedTopToBottom(lines, rightToLeft: rightToLeft)]
    }

    /// A full-width line with text strictly above and below it and
    /// no other line overlapping its vertical span: a band
    /// separator (heading/rule between column blocks).
    private static func horizontalBandSplit(
        _ lines: [OCRLineObservation]
    ) -> (above: [OCRLineObservation], separator: OCRLineObservation, below: [OCRLineObservation])? {
        let candidates = lines
            .filter { $0.boundingBox.width >= 0.55 }
            .sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        for separator in candidates {
            var above: [OCRLineObservation] = []
            var below: [OCRLineObservation] = []
            var overlaps = false
            for line in lines where line != separator {
                if line.boundingBox.minY >= separator.boundingBox.maxY - 0.005 {
                    above.append(line)
                } else if line.boundingBox.maxY <= separator.boundingBox.minY + 0.005 {
                    below.append(line)
                } else {
                    overlaps = true
                    break
                }
            }
            // Only partition when it rescues a column layout in
            // at least one band; otherwise this is ordinary
            // single-column text and splitting would insert
            // spurious section breaks between its lines.
            if !overlaps, above.count >= 2, below.count >= 2,
               columnSplit(above) != nil || columnSplit(below) != nil {
                return (above, separator, below)
            }
        }
        return nil
    }

    static func isMajorityRightToLeft(_ lines: [OCRLineObservation]) -> Bool {
        var rtl = 0
        var ltr = 0
        for line in lines {
            for scalar in line.text.unicodeScalars {
                switch scalar.value {
                case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF:
                    rtl += 1
                default:
                    if CharacterSet.letters.contains(scalar) { ltr += 1 }
                }
            }
        }
        return rtl > 0 && rtl > ltr
    }

    private struct ColumnSplit {
        var header: [OCRLineObservation]
        var left: [OCRLineObservation]
        var right: [OCRLineObservation]
        var footer: [OCRLineObservation]
    }

    private static func columnSplit(_ lines: [OCRLineObservation]) -> ColumnSplit? {
        // Candidate gutter positions come from line edges in the
        // middle band of the page.
        var candidates = Set<Double>()
        for line in lines {
            for edge in [line.boundingBox.minX, line.boundingBox.maxX]
            where edge > 0.08 && edge < 0.92 {
                candidates.insert((edge * 200).rounded() / 200)
            }
        }
        var best: (split: ColumnSplit, gutterWidth: Double)?
        for x in candidates {
            let epsilon = 0.01
            var left: [OCRLineObservation] = []
            var right: [OCRLineObservation] = []
            var crossing: [OCRLineObservation] = []
            for line in lines {
                if line.boundingBox.maxX <= x + epsilon {
                    left.append(line)
                } else if line.boundingBox.minX >= x - epsilon {
                    right.append(line)
                } else {
                    crossing.append(line)
                }
            }
            guard left.count >= 2, right.count >= 2 else { continue }
            // The columns must overlap vertically; otherwise this is
            // just indented single-column text.
            let leftRange = yRange(left)
            let rightRange = yRange(right)
            let overlap = min(leftRange.upperBound, rightRange.upperBound)
                - max(leftRange.lowerBound, rightRange.lowerBound)
            let smallerHeight = min(
                leftRange.upperBound - leftRange.lowerBound,
                rightRange.upperBound - rightRange.lowerBound
            )
            guard smallerHeight > 0, overlap > 0.3 * smallerHeight else { continue }
            // Crossing lines are only acceptable as a header above the
            // columns or a footer below them.
            let columnTop = max(leftRange.upperBound, rightRange.upperBound)
            let columnBottom = min(leftRange.lowerBound, rightRange.lowerBound)
            var header: [OCRLineObservation] = []
            var footer: [OCRLineObservation] = []
            var acceptable = true
            for line in crossing {
                if line.boundingBox.minY >= columnTop - 0.02 {
                    header.append(line)
                } else if line.boundingBox.maxY <= columnBottom + 0.02 {
                    footer.append(line)
                } else {
                    acceptable = false
                    break
                }
            }
            guard acceptable else { continue }
            let gutterWidth = Double(
                (right.map(\.boundingBox.minX).min() ?? CGFloat(x))
                    - (left.map(\.boundingBox.maxX).max() ?? CGFloat(x))
            )
            guard gutterWidth > 0.01 else { continue }
            let split = ColumnSplit(header: header, left: left, right: right, footer: footer)
            if best.map({ gutterWidth > $0.gutterWidth }) ?? true {
                best = (split, gutterWidth)
            }
        }
        return best?.split
    }

    private static func yRange(_ lines: [OCRLineObservation]) -> ClosedRange<Double> {
        let low = lines.map(\.boundingBox.minY).min() ?? 0
        let high = lines.map(\.boundingBox.maxY).max() ?? 0
        return low...max(low, high)
    }

    /// Top-to-bottom, grouping lines that share a row (overlapping
    /// vertical centres) left-to-right.
    static func sortedTopToBottom(
        _ lines: [OCRLineObservation], rightToLeft: Bool = false
    ) -> [OCRLineObservation] {
        let byTop = lines.sorted {
            if $0.boundingBox.midY != $1.boundingBox.midY {
                return $0.boundingBox.midY > $1.boundingBox.midY
            }
            return rightToLeft
                ? $0.boundingBox.minX > $1.boundingBox.minX
                : $0.boundingBox.minX < $1.boundingBox.minX
        }
        var rows: [[OCRLineObservation]] = []
        for line in byTop {
            if var row = rows.last,
               let anchor = row.first,
               abs(anchor.boundingBox.midY - line.boundingBox.midY)
                   < max(0.008, min(anchor.boundingBox.height, line.boundingBox.height) * 0.5) {
                row.append(line)
                rows[rows.count - 1] = row
            } else {
                rows.append([line])
            }
        }
        return rows.flatMap {
            $0.sorted {
                rightToLeft
                    ? $0.boundingBox.minX > $1.boundingBox.minX
                    : $0.boundingBox.minX < $1.boundingBox.minX
            }
        }
    }

    // MARK: - Joining / de-hyphenation

    /// Joins ordered sections into text. Lines keep their line breaks,
    /// sections are separated by a blank line, and words hyphenated
    /// across a line (or column) break are rejoined.
    static func join(sections: [[OCRLineObservation]]) -> String {
        var result = ""
        for (sectionIndex, section) in sections.enumerated() {
            for (lineIndex, line) in section.enumerated() {
                if result.isEmpty {
                    result = line.text
                    continue
                }
                let isSectionBreak = lineIndex == 0 && sectionIndex > 0
                result = appendLine(line.text, to: result, sectionBreak: isSectionBreak)
            }
        }
        return result
    }

    private static func appendLine(_ line: String, to text: String, sectionBreak: Bool) -> String {
        if let last = text.last, last == "-" || last == "\u{00AD}",
           let first = line.first, first.isLetter || first.isNumber {
            // Hyphenated word split across lines: "exam-" + "ple" is
            // one word. Keep the hyphen for capitalised/digit
            // continuations, which are usually real compounds
            // ("well-" + "Known", "2024-" + "25").
            if first.isLowercase {
                return String(text.dropLast()) + line
            }
            return text + line
        }
        return text + (sectionBreak ? "\n\n" : "\n") + line
    }
}

/// The single Vision OCR entry point shared by image import, scanned
/// PDF pages, and camera scans. Previously each importer carried its
/// own copy of this code and discarded confidence and geometry.
enum OCRService {
    static let maxImagePixels: Int = 40_000_000

    static func recognizeText(in image: UIImage) async throws -> OCRProcessingResult {
        guard let cgImage = image.cgImage else {
            throw OCRServiceError.unreadableImage
        }
        let (pixels, overflow) = cgImage.width.multipliedReportingOverflow(by: cgImage.height)
        guard !overflow, pixels > 0, pixels <= maxImagePixels else {
            throw OCRServiceError.unreadableImage
        }
        return try await recognizeText(
            in: cgImage,
            orientation: CGImagePropertyOrientation(image.imageOrientation)
        )
    }

    private final class OCRCancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        var isCancelled: Bool {
            lock.lock()
            let value = cancelled
            lock.unlock()
            return value
        }
    }

    static func recognizeText(
        in cgImage: CGImage,
        orientation: CGImagePropertyOrientation = .up
    ) async throws -> OCRProcessingResult {
        let (pixels, overflow) = cgImage.width.multipliedReportingOverflow(by: cgImage.height)
        guard !overflow, pixels > 0, pixels <= maxImagePixels else {
            throw OCRServiceError.unreadableImage
        }
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: orientation)
        let cancellation = OCRCancellationFlag()
        let observations: [OCRLineObservation] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        try handler.perform([request])
                        let lines = (request.results ?? []).compactMap { observation -> OCRLineObservation? in
                            guard let candidate = observation.topCandidates(1).first else {
                                return nil
                            }
                            return OCRLineObservation(
                                text: candidate.string,
                                confidence: candidate.confidence,
                                boundingBox: observation.boundingBox
                            )
                        }
                        continuation.resume(returning: lines)
                    } catch {
                        let nsError = error as NSError
                        let isVisionCancelled = nsError.domain == VNErrorDomain
                            && nsError.code == VNErrorCode.requestCancelled.rawValue
                        if cancellation.isCancelled || isVisionCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
            request.cancel()
        }
        try Task.checkCancellation()
        return OCRTextProcessor.process(lines: observations)
    }
}

enum OCRServiceError: LocalizedError {
    case unreadableImage

    var errorDescription: String? {
        "That image couldn't be read for text recognition."
    }
}

extension CGImagePropertyOrientation {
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
