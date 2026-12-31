import FluidAudio
import Foundation

/// Cleans and normalizes prose right before Pocket TTS tokenization so spoken
/// output sounds natural (Markdown removed, footnotes dropped, currency and
/// abbreviations expanded via FluidAudio's `PhononTextNormalizer`).
/// Original display text is never modified, keeping sentence highlighting exact.
enum SpeechTextNormalizer {
    static let skipBoilerplateDefaultsKey = "skipBoilerplateDuringReading"

    static var skipBoilerplatePreferred: Bool {
        get { UserDefaults.standard.object(forKey: skipBoilerplateDefaultsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: skipBoilerplateDefaultsKey) }
    }

    private static let linkRegex = try? NSRegularExpression(pattern: #"!?\[([^\]]*)\]\([^)]+\)"#)
    private static let footnoteRegex = try? NSRegularExpression(
        pattern: #"\[(?:\d{1,4}|citation needed|edit|verify|clarification needed)\]"#,
        options: [.caseInsensitive]
    )
    private static let parenURLRegex = try? NSRegularExpression(
        pattern: #"\(\s*(?:https?://|www\.)\S+\s*\)"#,
        options: [.caseInsensitive]
    )
    private static let bareURLRegex = try? NSRegularExpression(
        pattern: #"(?:https?://|www\.)\S+"#,
        options: [.caseInsensitive]
    )
    private static let pageNumberLineRegex = try? NSRegularExpression(
        pattern: #"^(?:[-–—·•]\s*)?(?:page\s+\d+(?:\s*(?:of|/)\s*\d+)?|\d{1,4})(?:\s*[-–—·•])?$"#,
        options: [.caseInsensitive]
    )
    private static let headingRegex = try? NSRegularExpression(pattern: #"(?m)^#{1,6}\s+"#)
    private static let blockquoteRegex = try? NSRegularExpression(pattern: #"(?m)^>\s?"#)
    private static let bulletRegex = try? NSRegularExpression(pattern: #"(?m)^[\-\*•·]\s+"#)
    private static let hrRegex = try? NSRegularExpression(pattern: #"(?m)^[-*_]{3,}\s*$"#)
    private static let emphasisRegex = try? NSRegularExpression(pattern: #"(\*\*|__|`)([^`\n]+?)\1"#)
    private static let singleStarRegex = try? NSRegularExpression(pattern: #"(?<!\*)\*([^*\n]+?)\*(?!\*)"#)
    private static let rupeeRegex = try? NSRegularExpression(pattern: #"(?:₹\s*|\bRs\.?\s*)(\d[\d,]*(?:\.\d{1,2})?)(?!\.\d)\b"#)
    private static let multiSpaceRegex = try? NSRegularExpression(pattern: #"[ \t]{2,}"#)
    private static let multiNewlineRegex = try? NSRegularExpression(pattern: #"\n{3,}"#)

    /// Normalizes full text into clean paragraphs ready for synthesis.
    static func normalize(
        _ raw: String,
        skipBoilerplate: Bool = SpeechTextNormalizer.skipBoilerplatePreferred
    ) -> String {
        let unified = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let normalizedNewlines = replacing(multiNewlineRegex, in: unified, with: "\n\n")
        let blocks = normalizedNewlines.components(separatedBy: "\n\n")
        let repeatedEdgeLines = skipBoilerplate ? detectRepeatedEdgeLines(in: blocks) : Set<String>()
        var output: [String] = []
        output.reserveCapacity(blocks.count)

        for block in blocks {
            var cleaned = block.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }

            cleaned = stripMarkdownAndNoise(cleaned, skipBoilerplate: skipBoilerplate)
            let lines = cleaned
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { line in
                    guard !line.isEmpty else { return false }
                    if skipBoilerplate {
                        if isStandalonePageNumber(line) { return false }
                        if repeatedEdgeLines.contains(line.lowercased()) { return false }
                    }
                    return true
                }
            guard !lines.isEmpty else { continue }

            var processedLines: [String] = []
            for (idx, line) in lines.enumerated() {
                var spoken = expandIndianCurrency(line)
                spoken = PhononTextNormalizer.normalize(spoken)
                spoken = replacing(multiSpaceRegex, in: spoken, with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !spoken.isEmpty else { continue }
                // Give standalone headings/lines a gentle terminal cadence when merging.
                if idx < lines.count - 1,
                   let last = spoken.last,
                   !"!.?:;,".contains(last) {
                    spoken += "."
                }
                processedLines.append(spoken)
            }
            let joined = processedLines.joined(separator: " ")
            guard !joined.isEmpty else { continue }
            output.append(joined)
        }
        return output.joined(separator: "\n\n")
    }

    /// Hard cap per synthesis paragraph. Without it, a document with no
    /// blank lines becomes one giant paragraph whose samples are held
    /// entirely in RAM (and one watchdog window covers the whole book).
    static let maxParagraphCharacters = 1_200

    /// Splits normalized text into non-empty paragraphs for session enqueuing.
    static func paragraphs(from normalized: String) -> [String] {
        normalized
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .flatMap { splitOversizedParagraph($0) }
    }

    private static func splitOversizedParagraph(_ paragraph: String) -> [String] {
        guard paragraph.count > maxParagraphCharacters else { return [paragraph] }
        var chunks: [String] = []
        var remaining = paragraph[...]
        while remaining.count > maxParagraphCharacters {
            let limitIndex = remaining.index(remaining.startIndex, offsetBy: maxParagraphCharacters)
            let window = remaining[..<limitIndex]
            // Prefer the last sentence boundary, then last whitespace.
            let cut: String.Index
            if let sentenceEnd = window.lastIndex(where: { ".!?".contains($0) }),
               remaining.distance(from: remaining.startIndex, to: sentenceEnd) > maxParagraphCharacters / 3 {
                cut = remaining.index(after: sentenceEnd)
            } else if let space = window.lastIndex(where: { $0.isWhitespace }) {
                cut = space
            } else {
                cut = limitIndex
            }
            let chunk = remaining[..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
            if !chunk.isEmpty { chunks.append(chunk) }
            remaining = remaining[cut...]
            while let first = remaining.first, first.isWhitespace {
                remaining = remaining.dropFirst()
            }
        }
        let tail = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { chunks.append(tail) }
        return chunks.isEmpty ? [paragraph] : chunks
    }

    private static func isStandalonePageNumber(_ line: String) -> Bool {
        guard let regex = pageNumberLineRegex else { return false }
        let range = NSRange(line.startIndex..., in: line)
        return regex.firstMatch(in: line, range: range) != nil
    }

    /// Detects short running headers/footers repeated at the start or end
    /// of at least 3 blocks across longer multi-block documents.
    private static func detectRepeatedEdgeLines(in blocks: [String]) -> Set<String> {
        let nonEmptyBlocks = blocks
            .map {
                $0.components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            }
            .filter { !$0.isEmpty }
        guard nonEmptyBlocks.count >= 4 else { return [] }
        var counts: [String: Int] = [:]
        for lines in nonEmptyBlocks {
            var seenInBlock = Set<String>()
            for candidate in [lines.first, lines.last].compactMap({ $0 }) {
                let lowered = candidate.lowercased()
                guard candidate.count <= 80,
                      !candidate.hasSuffix("."),
                      !candidate.hasSuffix("!"),
                      !candidate.hasSuffix("?"),
                      seenInBlock.insert(lowered).inserted else { continue }
                counts[lowered, default: 0] += 1
            }
        }
        return Set(counts.compactMap { key, count in
            count >= 3 ? key : nil
        })
    }

    private static func stripMarkdownAndNoise(_ text: String, skipBoilerplate: Bool) -> String {
        var result = text
        result = replacing(hrRegex, in: result, with: "")
        result = replacing(linkRegex, in: result, with: "$1")
        result = replacing(footnoteRegex, in: result, with: "")
        if skipBoilerplate {
            result = replacing(parenURLRegex, in: result, with: "")
            result = replacing(bareURLRegex, in: result, with: "")
        }
        result = replacing(headingRegex, in: result, with: "")
        result = replacing(blockquoteRegex, in: result, with: "")
        result = replacing(bulletRegex, in: result, with: "")
        result = replacing(emphasisRegex, in: result, with: "$2")
        result = replacing(singleStarRegex, in: result, with: "$1")
        // Fold em/en dashes with spaces into commas for smoother clause pacing.
        result = result
            .replacingOccurrences(of: " — ", with: ", ")
            .replacingOccurrences(of: " – ", with: ", ")
            .replacingOccurrences(of: "—", with: ", ")
        return result
    }

    private static func expandIndianCurrency(_ text: String) -> String {
        guard let regex = rupeeRegex else { return text }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var result = text
        for match in matches.reversed() {
            guard let fullRange = Range(match.range, in: result),
                  let amountRange = Range(match.range(at: 1), in: result) else { continue }
            let amount = String(result[amountRange])
            let unit = amount == "1" ? "rupee" : "rupees"
            result.replaceSubrange(fullRange, with: "\(amount) \(unit)")
        }
        return result
    }

    private static func replacing(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex else { return text }
        return regex.stringByReplacingMatches(
            in: text,
            range: NSRange(text.startIndex..., in: text),
            withTemplate: template
        )
    }
}
