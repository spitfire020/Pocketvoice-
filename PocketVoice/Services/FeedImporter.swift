import Darwin
import Foundation

// MARK: - Subtitles / transcripts

enum SubtitleFormat: String, Equatable {
    case srt
    case vtt
    case plain

    var displayName: String {
        switch self {
        case .srt: return "SRT subtitles"
        case .vtt: return "WebVTT subtitles"
        case .plain: return "plain-text transcript"
        }
    }
}

struct SubtitleParseResult: Equatable {
    var text: String
    var warnings: [String]
    var cueCount: Int
    var format: SubtitleFormat
}

/// Pure SRT / WebVTT / timestamped-plain-text parsing. No network, no
/// file access, so it is fully unit-testable.
///
/// Captions are not prose: cue numbers, timestamps, positioning tags and
/// (for auto-captions) rolling duplicate lines must all come out, and
/// pauses longer than two seconds become paragraph breaks so the speech
/// pipeline gets natural chunks.
enum SubtitleParser {

    private struct Cue {
        var start: Double?
        var end: Double?
        var text: String
        var paragraphBreakBefore: Bool = false
    }

    private struct Segment {
        var text: String
        var end: Double?
        var paragraphBreakBefore: Bool
    }

    private static let leadingTimestampRegex = try? NSRegularExpression(
        pattern: #"^\s*[\[\(]?\s*(\d{1,4}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?)\s*[\]\)]?\s*[-–—:]?\s+"#
    )
    private static let firstTimestampRegex = try? NSRegularExpression(
        pattern: #"\d{1,4}:\d{2}(?::\d{2})?(?:[.,]\d{1,3})?"#
    )
    private static let assOverrideRegex = try? NSRegularExpression(
        pattern: #"\{\\[^}]*\}"#, options: [.caseInsensitive]
    )
    private static let htmlTagRegex = try? NSRegularExpression(
        pattern: #"<[^>]+>"#, options: [.caseInsensitive]
    )

    /// The format `raw` appears to be, or `nil` when it does not look
    /// like subtitles at all (ordinary prose must never be mangled).
    static func detectFormat(in raw: String) -> SubtitleFormat? {
        let normalized = normalize(raw)
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("WEBVTT") { return .vtt }
        let cueLines = normalized.components(separatedBy: "\n")
            .filter { $0.contains("-->") && parseTimestampRange($0) != nil }
            .count
        if cueLines >= 1 { return .srt }
        // Timestamped plain transcript: several lines that start with a
        // bracketed or bare timestamp.
        let stampedLines = normalized.components(separatedBy: "\n")
            .filter { leadingTimestamp(in: $0) != nil }
            .count
        if stampedLines >= 3 { return .plain }
        return nil
    }

    static func looksLikeSubtitles(_ raw: String) -> Bool {
        detectFormat(in: raw) != nil
    }

    /// Parses `raw`. `format` may be forced (e.g. from a file extension);
    /// otherwise it is detected, defaulting to plain text so a `.txt`
    /// transcript still has timestamps/tags stripped.
    static func parse(_ raw: String, format forcedFormat: SubtitleFormat? = nil) -> SubtitleParseResult {
        let format = forcedFormat ?? detectFormat(in: raw) ?? .plain
        let normalized = normalize(raw)
        let cues: [Cue]
        switch format {
        case .srt, .vtt:
            cues = parseCueBlocks(normalized, isVTT: format == .vtt)
        case .plain:
            cues = parsePlainLines(normalized)
        }

        var segments: [Segment] = []
        var removedDuplicates = 0
        var previousCueEnd: Double?

        for cue in cues {
            let cleaned = cleanCueText(cue.text)
            guard !cleaned.isEmpty else { continue }
            let gap = cue.start.flatMap { start in previousCueEnd.map { start - $0 } }
            let paragraphBreak = cue.paragraphBreakBefore || ((gap ?? 0) > 2.0 && !segments.isEmpty)
            if let end = cue.end ?? cue.start {
                previousCueEnd = max(previousCueEnd ?? end, end)
            }

            guard var last = segments.last else {
                segments.append(Segment(text: cleaned, end: cue.end, paragraphBreakBefore: false))
                continue
            }
            // Rolling auto-captions repeat the previous line, grow it word
            // by word, then shrink it. Keep only the fullest form.
            if cleaned == last.text || last.text.hasPrefix(cleaned + " ") {
                removedDuplicates += 1
                last.end = cue.end ?? last.end
                segments[segments.count - 1] = last
                continue
            }
            if cleaned.hasPrefix(last.text + " ") || cleaned.hasPrefix(last.text + ",")
                || cleaned.hasPrefix(last.text + ".") {
                removedDuplicates += 1
                last.text = cleaned
                last.end = cue.end ?? last.end
                segments[segments.count - 1] = last
                continue
            }
            if let remainder = nonOverlappingRemainder(of: cleaned, after: last.text) {
                if remainder.isEmpty {
                    removedDuplicates += 1
                    continue
                }
                segments.append(Segment(text: remainder, end: cue.end, paragraphBreakBefore: paragraphBreak))
                continue
            }
            segments.append(Segment(text: cleaned, end: cue.end, paragraphBreakBefore: paragraphBreak))
        }

        var paragraphParts: [[String]] = []
        for segment in segments {
            if segment.paragraphBreakBefore || paragraphParts.isEmpty {
                paragraphParts.append([segment.text])
            } else {
                paragraphParts[paragraphParts.count - 1].append(segment.text)
            }
        }
        let paragraphs = paragraphParts.map { $0.joined(separator: " ") }
        let text = paragraphs
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        var warnings: [String] = []
        if removedDuplicates > 0 {
            warnings.append(
                "Removed \(removedDuplicates) duplicate or rolling caption "
                    + (removedDuplicates == 1 ? "line." : "lines.")
            )
        }
        if text.isEmpty {
            warnings.append("No readable text was found in those subtitles.")
        }
        return SubtitleParseResult(
            text: text,
            warnings: warnings,
            cueCount: cues.count,
            format: format
        )
    }

    // MARK: Cue extraction

    private static func normalize(_ raw: String) -> String {
        var text = raw
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func parseCueBlocks(_ raw: String, isVTT: Bool) -> [Cue] {
        var blocks: [[String]] = []
        var currentBlock: [String] = []
        for rawLine in raw.components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if !currentBlock.isEmpty {
                    blocks.append(currentBlock)
                    currentBlock = []
                }
            } else {
                currentBlock.append(trimmed)
            }
        }
        if !currentBlock.isEmpty {
            blocks.append(currentBlock)
        }

        var cues: [Cue] = []
        for lines in blocks {
            guard let first = lines.first else { continue }
            if isVTT {
                let upper = first.uppercased()
                if upper.hasPrefix("WEBVTT") || upper.hasPrefix("NOTE")
                    || upper.hasPrefix("STYLE") || upper.hasPrefix("REGION") {
                    // A WEBVTT header block may still contain the first cue
                    // when the blank line after the header is missing.
                    if !upper.hasPrefix("WEBVTT") { continue }
                }
            }
            guard let timingIndex = lines.firstIndex(where: { parseTimestampRange($0) != nil }),
                  let range = parseTimestampRange(lines[timingIndex]) else {
                continue
            }
            let body = lines[(timingIndex + 1)...].joined(separator: " ")
            cues.append(Cue(start: range.start, end: range.end, text: body))
        }
        return cues
    }

    private static func parsePlainLines(_ raw: String) -> [Cue] {
        var cues: [Cue] = []
        var paragraphBreakPending = false
        for line in raw.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                paragraphBreakPending = true
                continue
            }
            // A line that is only a timestamp (or a cue number) carries
            // no speech.
            if parseTimestampRange(trimmed) != nil { continue }
            if trimmed.allSatisfy({ $0.isNumber }) { continue }
            var text = trimmed
            var start: Double?
            if let stamp = leadingTimestamp(in: trimmed) {
                start = stamp.seconds
                text = String(trimmed[stamp.restStart...])
                    .trimmingCharacters(in: .whitespaces)
            }
            guard !text.isEmpty else { continue }
            // Encode an explicit blank line as a >2s gap when timestamps
            // exist, and also preserve it directly for untimestamped lines.
            let syntheticStart: Double?
            if let start {
                syntheticStart = start
            } else if paragraphBreakPending, let lastEnd = cues.last?.end {
                syntheticStart = lastEnd + 3
            } else {
                syntheticStart = nil
            }
            // Estimate spoken duration (~2.5 words/sec) so the >2s
            // paragraph-gap logic measures pauses, not line spacing.
            let wordCount = text.split(whereSeparator: { $0.isWhitespace }).count
            let estimatedEnd = syntheticStart.map { $0 + max(1.0, Double(wordCount) / 2.5) }
            cues.append(Cue(
                start: syntheticStart,
                end: estimatedEnd,
                text: text,
                paragraphBreakBefore: paragraphBreakPending && !cues.isEmpty
            ))
            paragraphBreakPending = false
        }
        return cues
    }

    /// `[00:12:34]`, `(00:12)`, `00:12:34` or `12:34` at the start of a line.
    private static func leadingTimestamp(in line: String) -> (seconds: Double, restStart: String.Index)? {
        guard let match = leadingTimestampRegex?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let stampRange = Range(match.range(at: 1), in: line),
              let fullRange = Range(match.range, in: line),
              let seconds = parseTimestamp(String(line[stampRange])) else {
            return nil
        }
        return (seconds, fullRange.upperBound)
    }

    private static func parseTimestampRange(_ line: String) -> (start: Double, end: Double)? {
        guard line.contains("-->") else { return nil }
        let parts = line.components(separatedBy: "-->")
        guard parts.count >= 2,
              let start = firstTimestamp(in: parts[0]),
              let end = firstTimestamp(in: parts[1]) else { return nil }
        return (start, end)
    }

    private static func firstTimestamp(in text: String) -> Double? {
        guard let match = firstTimestampRegex?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        return parseTimestamp(String(text[range]))
    }

    static func parseTimestamp(_ stamp: String) -> Double? {
        let cleaned = stamp.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":").map(String.init)
        guard (2...3).contains(parts.count) else { return nil }
        var seconds = 0.0
        for (index, part) in parts.enumerated() {
            guard let value = Double(part), value >= 0 else { return nil }
            // Minutes/seconds components must be < 60 (hours may exceed
            // 99 in long transcripts); fractional part only on seconds.
            if index > 0 || parts.count == 2 {
                guard value < 60 else { return nil }
            }
            let power = parts.count - 1 - index
            seconds += value * pow(60.0, Double(power))
        }
        return seconds.isFinite ? seconds : nil
    }

    private static func cleanCueText(_ raw: String) -> String {
        var text = raw
        // ASS/SSA override blocks and HTML/VTT tags (<c>, <v Speaker>, <b>…).
        text = assOverrideRegex?.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ") ?? text
        text = htmlTagRegex?.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ") ?? text
        text = FeedTextCleaner.decodeEntities(text)
        // Leading dialogue dash and music markers carry no speech.
        text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("- ") { text = String(text.dropFirst(2)) }
        text = text.replacingOccurrences(of: "♪", with: " ")
        return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// When `cue` repeats the tail of `previous` (rolling captions that
    /// scroll by a few words), returns only the new words. `nil` when
    /// there is no meaningful overlap.
    private static func nonOverlappingRemainder(of cue: String, after previous: String) -> String? {
        let previousWords = previous.split(separator: " ").map(String.init)
        let cueWords = cue.split(separator: " ").map(String.init)
        guard previousWords.count >= 2, cueWords.count >= 2 else { return nil }
        let maxOverlap = min(40, min(previousWords.count, cueWords.count))
        let prevNorm = previousWords.suffix(maxOverlap).map(normalizedWord)
        let cueNorm = cueWords.prefix(maxOverlap).map(normalizedWord)
        // Require at least two overlapping words so ordinary repeated
        // phrases ("thank you. Thank you for…") are not eaten.
        for overlap in stride(from: maxOverlap, through: 2, by: -1) {
            let tailStart = prevNorm.count - overlap
            var matches = true
            for i in 0..<overlap {
                if prevNorm[tailStart + i] != cueNorm[i] {
                    matches = false
                    break
                }
            }
            if matches {
                return cueWords.dropFirst(overlap).joined(separator: " ")
            }
        }
        return nil
    }

    private static func normalizedWord(_ word: String) -> String {
        word.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }
}

// MARK: - Shared text cleaning

enum FeedTextCleaner {
    private static let scriptStyleRegex = try? NSRegularExpression(
        pattern: #"(?is)<(script|style|noscript)[^>]*>.*?</\1\s*>"#
    )
    private static let brTagRegex = try? NSRegularExpression(pattern: #"(?i)<br\s*/?>"#)
    private static let blockCloseRegex = try? NSRegularExpression(pattern: #"(?i)</(p|div|li|h[1-6]|blockquote|tr)\s*>"#)
    private static let liOpenRegex = try? NSRegularExpression(pattern: #"(?i)<li[^>]*>"#)
    private static let htmlTagRegex = try? NSRegularExpression(pattern: #"<[^>]+>"#)
    private static let entityRegex = try? NSRegularExpression(pattern: #"&(?:([a-zA-Z]+)|#(\d+)|#x([0-9a-fA-F]+));"#)

    /// HTML fragment (show notes, HTML transcripts) to readable plain
    /// text with paragraph breaks preserved.
    static func plainText(fromHTML html: String) -> String {
        var working = String(html.prefix(2_000_000))
        working = replacing(scriptStyleRegex, in: working, with: " ")
        for _ in 0..<4 {
            let next = working.replacingOccurrences(
                of: #"<(div|section|article|span|p|li|ul|ol|table|aside|figure|blockquote|h[1-6])\b[^>]*(?:\bhidden\b(?!\s*=\s*["']false)|aria-hidden\s*=\s*["']true["']|style\s*=\s*["'][^"']*(?:display\s*:\s*none|visibility\s*:\s*hidden)[^"']*["'])[^>]*>[\s\S]*?</\1\s*>"#,
                with: " ",
                options: [.regularExpression, .caseInsensitive]
            )
            if next == working { break }
            working = next
        }
        working = replacing(brTagRegex, in: working, with: "\n")
        working = replacing(blockCloseRegex, in: working, with: "\n\n")
        working = replacing(liOpenRegex, in: working, with: "\n• ")
        working = replacing(htmlTagRegex, in: working, with: " ")
        working = decodeEntities(working)
        let lines = working.components(separatedBy: "\n").map {
            $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces)
        }
        var paragraphs: [String] = []
        for line in lines {
            if line.isEmpty {
                if let last = paragraphs.last, !last.isEmpty { paragraphs.append("") }
            } else if let last = paragraphs.last, !last.isEmpty, !line.hasPrefix("•") {
                paragraphs[paragraphs.count - 1] = last + " " + line
            } else {
                paragraphs.append(line)
            }
        }
        return paragraphs.filter { !$0.isEmpty }
            .joined(separator: "\n\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ string: String) -> String {
        guard string.contains("&") else { return string }
        let named: [String: String] = [
            "nbsp": " ", "amp": "&", "lt": "<", "gt": ">",
            "quot": "\"", "apos": "'", "rsquo": "'", "lsquo": "'",
            "rdquo": "\"", "ldquo": "\"", "mdash": "—", "ndash": "–",
            "hellip": "…", "copy": "©", "reg": "®", "trade": "™",
        ]
        var result = ""
        result.reserveCapacity(string.count)
        var cursor = string.startIndex
        for match in entityRegex?.matches(
            in: string, range: NSRange(string.startIndex..., in: string)) ?? [] {
            guard let fullRange = Range(match.range, in: string) else { continue }
            var replacement: String?
            if let nameRange = Range(match.range(at: 1), in: string) {
                replacement = named[String(string[nameRange]).lowercased()]
            } else if let decRange = Range(match.range(at: 2), in: string),
                      let value = UInt32(string[decRange]),
                      let scalar = UnicodeScalar(value) {
                replacement = String(scalar)
            } else if let hexRange = Range(match.range(at: 3), in: string),
                      let value = UInt32(string[hexRange], radix: 16),
                      let scalar = UnicodeScalar(value) {
                replacement = String(scalar)
            }
            guard let replacement else { continue }
            result += string[cursor..<fullRange.lowerBound]
            result += replacement
            cursor = fullRange.upperBound
        }
        result += string[cursor...]
        return result
    }

    private static func replacing(_ regex: NSRegularExpression?, in string: String, with template: String) -> String {
        guard let regex else { return string }
        return regex.stringByReplacingMatches(
            in: string, range: NSRange(string.startIndex..., in: string), withTemplate: template)
    }
}

// MARK: - Feed models

struct FeedTranscriptLink: Equatable, Identifiable {
    var url: URL
    /// MIME type from `podcast:transcript type="…"`, when present.
    var type: String?
    var language: String?
    var rel: String?

    var id: String { url.absoluteString + "|" + (type ?? "") + "|" + (language ?? "") }

    /// The subtitle format this link can be parsed as, if any. JSON
    /// transcripts (Podcasting 2.0 `application/json`) are not supported
    /// yet and return `nil` so selection skips them.
    var format: SubtitleFormat? {
        let mime = (type ?? "").lowercased()
        let ext = url.pathExtension.lowercased()
        if mime.contains("vtt") || ext == "vtt" { return .vtt }
        if mime.contains("subrip") || mime.contains("srt") || ext == "srt" { return .srt }
        if mime.contains("text/plain") || ext == "txt" { return .plain }
        if mime.contains("text/html") || ext == "html" || ext == "htm" { return .plain }
        if mime.isEmpty && ext.isEmpty { return .plain }
        return nil
    }

    var isHTML: Bool {
        (type ?? "").lowercased().contains("text/html")
            || ["html", "htm"].contains(url.pathExtension.lowercased())
    }

    var isEnglish: Bool {
        guard let language else { return false }
        let normalized = language.lowercased().replacingOccurrences(of: "_", with: "-")
        return normalized == "en" || normalized.hasPrefix("en-")
    }
}

struct FeedEpisode: Equatable, Identifiable {
    var id: String
    var title: String
    var publishedAt: Date?
    /// Show notes as plain text (HTML already stripped).
    var showNotes: String
    var link: URL?
    var enclosureURL: URL?
    var duration: String?
    var transcripts: [FeedTranscriptLink]
    var chaptersURL: URL?

    var hasUsableTranscript: Bool {
        transcripts.contains { $0.format != nil }
    }

    var hasShowNotes: Bool {
        !showNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Short badge for the episode picker.
    var availabilityBadge: String {
        if hasUsableTranscript { return "Transcript" }
        if hasShowNotes { return "Show notes only" }
        return "No text"
    }
}

struct PodcastFeed: Equatable {
    var title: String
    var author: String?
    var description: String?
    var siteURL: URL?
    var feedURL: URL
    var episodes: [FeedEpisode]
    var warnings: [String] = []
}

enum FeedImportError: LocalizedError, Equatable {
    case invalidURL
    case insecureURL
    case notFeed
    case noEpisodes
    case httpStatus(Int)
    case tooLarge
    case network(String)
    case noTextAvailable
    case appleLookupFailed

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "That doesn't look like a valid feed or podcast link."
        case .insecureURL:
            return "Only https:// feed links can be imported. If the podcast site offers an https version of the feed, use that."
        case .notFeed:
            return "That link isn't an RSS or Atom feed Pocket Reader can read. Paste the podcast's RSS feed URL, or an Apple Podcasts link."
        case .noEpisodes:
            return "That feed doesn't list any episodes."
        case .httpStatus(let code):
            return "That feed returned HTTP \(code)."
        case .tooLarge:
            return "That feed or transcript is too large to import."
        case .network(let message):
            return "Couldn't fetch that feed: \(message)"
        case .noTextAvailable:
            return "That episode has neither a transcript nor show notes to read."
        case .appleLookupFailed:
            return "Couldn't find that podcast's RSS feed from the Apple Podcasts link. Paste the podcast's RSS feed URL instead."
        }
    }
}

// MARK: - URL classification

enum FeedURLClassification: Equatable {
    case feed(URL)
    case applePodcasts(URL, podcastID: String?)
    case spotify(URL)
    case youtube(URL, videoID: String?)
    case article(URL)
    case invalid
}

// MARK: - Importer

/// Fetches and parses podcast/blog feeds, resolves Apple Podcasts links
/// to their RSS feed via the iTunes lookup API, and imports an episode
/// as `ImportedText` — transcript when the feed offers one
/// (`podcast:transcript`), show notes with an explicit warning
/// otherwise. YouTube and Spotify expose no transcript/RSS route
/// PocketVoice may use, so they are classified for honest dead-end UI
/// rather than scraped.
struct FeedImporter {
    typealias DataFetcher = @Sendable (URL) async throws -> Data

    static let maxResponseBytes = 5_000_000
    static let maxEpisodes = 200

    var fetcher: DataFetcher

    init(fetcher: @escaping DataFetcher = FeedImporter.liveFetch) {
        self.fetcher = fetcher
    }

    // MARK: Classification

    static func classify(_ raw: String) -> FeedURLClassification {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace }) else {
            return .invalid
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("spotify:") {
            // spotify:episode:<id> / spotify:show:<id>
            let parts = trimmed.split(separator: ":").map(String.init)
            if parts.count >= 3,
               let url = URL(string: "https://open.spotify.com/\(parts[1])/\(parts[2])") {
                return .spotify(url)
            }
            return .invalid
        }
        if lower.hasPrefix("feed://") {
            trimmed = "https://" + String(trimmed.dropFirst("feed://".count))
        } else if lower.hasPrefix("podcasts://") {
            trimmed = "https://" + String(trimmed.dropFirst("podcasts://".count))
        } else if !lower.hasPrefix("http://") && !lower.hasPrefix("https://") {
            trimmed = "https://" + trimmed
        }
        guard let url = URL(string: trimmed), let host = url.host?.lowercased(), !host.isEmpty else {
            return .invalid
        }
        return classify(url)
    }

    static func classify(_ url: URL) -> FeedURLClassification {
        guard let host = url.host?.lowercased() else { return .invalid }
        let path = url.path.lowercased()

        // A YouTube channel RSS feed is a feed, not a video page.
        if isFeedPath(path) || path.hasSuffix("/videos.xml") {
            return .feed(url)
        }
        if host == "youtu.be" {
            let videoID = url.pathComponents.dropFirst().first
            return .youtube(url, videoID: videoID)
        }
        if host == "youtube.com" || host.hasSuffix(".youtube.com")
            || host == "youtube-nocookie.com" || host.hasSuffix(".youtube-nocookie.com") {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let videoID = components?.queryItems?.first(where: { $0.name == "v" })?.value
                ?? ["shorts", "live", "embed", "v"].first(where: { path.hasPrefix("/\($0)/") })
                    .map { String(path.dropFirst($0.count + 2).split(separator: "/").first ?? "") }
            return .youtube(url, videoID: videoID)
        }
        if host == "open.spotify.com" || host == "spotify.com" || host.hasSuffix(".spotify.com") {
            return .spotify(url)
        }
        if host == "podcasts.apple.com" || host == "itunes.apple.com" {
            return .applePodcasts(url, podcastID: applePodcastID(from: url))
        }
        if host.hasPrefix("feeds.") || host.contains(".feedburner.") || host == "feeds.feedburner.com" {
            return .feed(url)
        }
        let query = url.query?.lowercased() ?? ""
        if query.contains("format=rss") || query.contains("feed=rss")
            || query.contains("feed=atom") || query.contains("output=1") && path.contains("feed") {
            return .feed(url)
        }
        return .article(url)
    }

    private static func isFeedPath(_ path: String) -> Bool {
        let feedExtensions = [".xml", ".rss", ".atom", ".rdf"]
        if feedExtensions.contains(where: { path.hasSuffix($0) }) { return true }
        let components = path.split(separator: "/").map(String.init)
        if let last = components.last, ["feed", "rss", "atom", "podcast.rss", "feed.xml"].contains(last) {
            return true
        }
        return path.contains("/feed/") || path.hasSuffix("/podcast/rss")
    }

    /// `…/id123456789` in the path (the show), not `?i=` (the episode).
    static func applePodcastID(from url: URL) -> String? {
        for component in url.pathComponents {
            if component.hasPrefix("id"), component.count > 2,
               component.dropFirst(2).allSatisfy({ $0.isNumber }) {
                return String(component.dropFirst(2))
            }
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        // An explicit non-podcast entity (album, song, ...) is not a show ID.
        if let entity = components?.queryItems?.first(where: { $0.name == "entity" })?.value,
           entity.lowercased() != "podcast" {
            return nil
        }
        guard let raw = components?.queryItems?.first(where: { $0.name == "id" })?.value,
              !raw.isEmpty, raw.count <= 20,
              raw.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return nil
        }
        return raw
    }

    // MARK: Loading feeds

    func loadFeed(from raw: String) async throws -> PodcastFeed {
        switch Self.classify(raw) {
        case .feed(let url), .article(let url):
            // An unrecognised URL may still be a feed without a tell-tale
            // path (many podcast hosts use opaque URLs), so try parsing.
            return try await loadFeed(from: url)
        case .applePodcasts(let url, _):
            let feedURL = try await resolveApplePodcastsFeedURL(url)
            return try await loadFeed(from: feedURL)
        case .youtube, .spotify, .invalid:
            throw FeedImportError.invalidURL
        }
    }

    func loadFeed(from url: URL) async throws -> PodcastFeed {
        let data = try await fetcher(url)
        return try Self.parseFeed(data: data, feedURL: url)
    }

    static func parseFeed(data: Data, feedURL: URL) throws -> PodcastFeed {
        if let head = String(data: data.prefix(512), encoding: .utf8)?.lowercased(),
           head.contains("<!doctype html") || head.contains("<html") {
            throw FeedImportError.notFeed
        }
        let delegate = FeedXMLDelegate(baseURL: feedURL)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        let parsed = parser.parse()
        guard delegate.sawFeedRoot, delegate.channelTitle != nil || !delegate.episodes.isEmpty else {
            throw FeedImportError.notFeed
        }
        if !parsed && delegate.episodes.isEmpty {
            throw FeedImportError.notFeed
        }
        var warnings: [String] = []
        var episodes = delegate.episodes
        if delegate.didTruncateEpisodes || episodes.count > maxEpisodes {
            episodes = Array(episodes.prefix(maxEpisodes))
            warnings.append("Only the latest \(maxEpisodes) episodes are shown.")
        }
        guard !episodes.isEmpty else { throw FeedImportError.noEpisodes }
        return PodcastFeed(
            title: delegate.channelTitle ?? "Podcast feed",
            author: delegate.channelAuthor,
            description: delegate.channelDescription,
            siteURL: delegate.channelLink,
            feedURL: NetworkSecurity.strippingCredentials(from: feedURL),
            episodes: episodes,
            warnings: warnings
        )
    }

    // MARK: Apple Podcasts → RSS

    func resolveApplePodcastsFeedURL(_ url: URL) async throws -> URL {
        guard let podcastID = Self.applePodcastID(from: url) else {
            throw FeedImportError.appleLookupFailed
        }
        var lookupComponents = URLComponents()
        lookupComponents.scheme = "https"
        lookupComponents.host = "itunes.apple.com"
        lookupComponents.path = "/lookup"
        lookupComponents.queryItems = [
            URLQueryItem(name: "id", value: podcastID),
            URLQueryItem(name: "entity", value: "podcast"),
        ]
        guard let lookupURL = lookupComponents.url else {
            throw FeedImportError.appleLookupFailed
        }
        let data: Data
        do {
            data = try await fetcher(lookupURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw FeedImportError.appleLookupFailed
        }
        guard let feedURL = Self.feedURL(fromITunesLookupData: data) else {
            throw FeedImportError.appleLookupFailed
        }
        return feedURL
    }

    static func feedURL(fromITunesLookupData data: Data) -> URL? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = object["results"] as? [[String: Any]] else { return nil }
        for result in results {
            if let feed = result["feedUrl"] as? String, let url = URL(string: feed),
               let safe = NetworkSecurity.sanitizedHTTPSURL(url) {
                return safe
            }
        }
        return nil
    }

    // MARK: Episode import

    /// Best transcript link: English first, then VTT > SRT > plain.
    /// Unsupported formats (JSON) are never selected.
    static func selectTranscript(from links: [FeedTranscriptLink]) -> FeedTranscriptLink? {
        links.filter { $0.format != nil }.max { score($0) < score($1) }
    }

    private static func score(_ link: FeedTranscriptLink) -> Int {
        var value = 0
        if link.isEnglish {
            value += 100
        } else if link.language == nil || link.language?.isEmpty == true {
            value += 40
        }
        switch link.format {
        case .vtt: value += 30
        case .srt: value += 20
        case .plain: value += link.isHTML ? 5 : 10
        case nil: break
        }
        if link.rel?.lowercased() == "captions" { value += 2 }
        return value
    }

    static func rankedTranscripts(
        from links: [FeedTranscriptLink]
    ) -> [FeedTranscriptLink] {
        links.filter { $0.format != nil }
            .sorted { score($0) > score($1) }
    }

    func importEpisode(_ episode: FeedEpisode, from feed: PodcastFeed) async throws -> ImportedText {
        var lastTranscriptError: Error?
        for link in Self.rankedTranscripts(from: episode.transcripts) {
            guard let format = link.format else { continue }
            do {
                let data = try await fetcher(link.url)
                guard let raw = Self.decodeText(data) else {
                    throw FeedImportError.network("The transcript couldn't be decoded as text.")
                }
                let parsed: SubtitleParseResult
                if link.isHTML {
                    let text = FeedTextCleaner.plainText(fromHTML: raw)
                    parsed = SubtitleParseResult(text: text, warnings: [], cueCount: 0, format: .plain)
                } else {
                    parsed = SubtitleParser.parse(raw, format: format)
                }
                if !parsed.text.isEmpty {
                    return Self.makeImportedText(
                        episode: episode, feed: feed, transcript: parsed, transcriptLink: link)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch let error as FeedImportError where error == .tooLarge {
                lastTranscriptError = error
                continue
            } catch {
                // Try the next transcript link before show notes.
                lastTranscriptError = error
                continue
            }
        }
        if lastTranscriptError != nil, episode.hasShowNotes {
            return Self.makeImportedText(
                episode: episode, feed: feed, transcript: nil, transcriptLink: nil,
                extraWarnings: ["The episode transcript couldn't be downloaded, so Pocket Reader imported the show notes instead."])
        }
        if let lastTranscriptError, !episode.hasShowNotes {
            throw lastTranscriptError
        }
        guard episode.hasShowNotes else { throw FeedImportError.noTextAvailable }
        return Self.makeImportedText(episode: episode, feed: feed, transcript: nil, transcriptLink: nil)
    }

    /// Pure assembly of the import result, including the show-notes
    /// fallback warning. Testable without network.
    static func makeImportedText(
        episode: FeedEpisode,
        feed: PodcastFeed,
        transcript: SubtitleParseResult?,
        transcriptLink: FeedTranscriptLink?,
        extraWarnings: [String] = []
    ) -> ImportedText {
        var warnings = extraWarnings
        let text: String
        if let transcript, !transcript.text.isEmpty {
            text = transcript.text
            warnings.append(contentsOf: transcript.warnings)
            if let language = transcriptLink?.language, !(transcriptLink?.isEnglish ?? true) {
                warnings.append("The available transcript is in \(language), not English.")
            }
        } else {
            text = episode.showNotes
            if extraWarnings.isEmpty {
                warnings.append(
                    "No transcript was available for this episode, so Pocket Reader imported "
                        + "the show notes instead — they are usually much shorter than the episode itself."
                )
            }
        }
        if episode.chaptersURL != nil, transcript != nil {
            warnings.append("This episode also publishes chapter markers, which aren't included in the text.")
        }
        return ImportedText(
            title: String(episode.title.prefix(500)),
            text: text,
            sourceURL: (episode.link ?? episode.enclosureURL ?? feed.feedURL)
                .flatMap { NetworkSecurity.sanitizedStoredURL($0) }
                ?? NetworkSecurity.sanitizedStoredURL(feed.feedURL),
            warnings: warnings
        )
    }

    static func decodeText(_ data: Data) -> String? {
        if data.count >= 2,
           (data[0] == 0xFF && data[1] == 0xFE) || (data[0] == 0xFE && data[1] == 0xFF) {
            return String(data: data, encoding: .utf16)
        }
        if let utf8 = String(data: data, encoding: .utf8) { return utf8 }
        if data.contains(0) { return nil }
        return String(data: data, encoding: .isoLatin1)
    }

    // MARK: Live fetching (HTTPS only, capped, timed out)

    static func liveFetch(_ url: URL) async throws -> Data {
        // Shared bounded loader: chunked (not per-byte), redirect
        // re-validation, SSRF fail-closed, cancellation-safe.
        do {
            let (data, _) = try await NetworkSecurity.fetchBoundedHTTPS(
                from: url,
                maxBytes: maxResponseBytes,
                requestTimeout: 20,
                resourceTimeout: 45,
                headers: [
                    "User-Agent": "PocketVoice/1.0 (iOS; podcast feed import)",
                    "Accept": "application/rss+xml, application/atom+xml, application/xml, text/xml, "
                        + "text/vtt, application/x-subrip, text/plain, application/json",
                ]
            )
            return data
        } catch let error as NetworkSecurity.BoundedFetchError {
            switch error {
            case .invalidURL: throw FeedImportError.invalidURL
            case .insecureURL: throw FeedImportError.insecureURL
            case .httpStatus(let code): throw FeedImportError.httpStatus(code)
            case .disallowedMIME: throw FeedImportError.notFeed
            case .tooLarge: throw FeedImportError.tooLarge
            case .cancelled: throw CancellationError()
            case .network(let message): throw FeedImportError.network(message)
            }
        }
    }

    /// Localhost / private-range hosts are never fetched, mirroring the
    /// article extractor's guard (feeds are user-pasted URLs too).
    static func isBlockedHost(_ rawHost: String) -> Bool {
        NetworkSecurity.isBlockedHost(rawHost)
    }

    // MARK: Dates

    static func parseFeedDate(_ raw: String) -> Date? {
        FeedDateParser().parse(raw)
    }
}

private final class FeedDateParser {
    private let iso = ISO8601DateFormatter()
    private let formatters: [DateFormatter] = [
        "EEE, dd MMM yyyy HH:mm:ss Z",
        "EEE, dd MMM yyyy HH:mm:ss zzz",
        "EEE, dd MMM yy HH:mm:ss Z",
        "dd MMM yy HH:mm:ss Z",
        "EEE, dd MMM yyyy HH:mm Z",
        "dd MMM yyyy HH:mm:ss Z",
        "yyyy-MM-dd'T'HH:mm:ssZ",
        "yyyy-MM-dd HH:mm:ss Z",
        "yyyy-MM-dd",
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = format
        return formatter
    }

    func parse(_ raw: String) -> Date? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Named zones DateFormatter handles unreliably.
        let namedZones = [
            " GMT": " +0000", " UTC": " +0000", " UT": " +0000",
            " EST": " -0500", " EDT": " -0400", " CST": " -0600",
            " CDT": " -0500", " MST": " -0700", " MDT": " -0600",
            " PST": " -0800", " PDT": " -0700",
        ]
        for (suffix, replacement) in namedZones where trimmed.hasSuffix(suffix) {
            trimmed = String(trimmed.dropLast(suffix.count)) + replacement
            break
        }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) { return date }
        for formatter in formatters {
            if let date = formatter.date(from: trimmed) { return date }
        }
        return nil
    }
}

private typealias FeedRedirectGuard = NetworkSecurity.HTTPSRedirectGuard

// MARK: - RSS / Atom XML parsing

/// `shouldProcessNamespaces` stays off so Podcasting 2.0 elements arrive
/// with their prefixes (`podcast:transcript`, `itunes:author`,
/// `content:encoded`) and can be matched literally.
private final class FeedXMLDelegate: NSObject, XMLParserDelegate {
    private static let xhtmlStructuralTags: Set<String> = [
        "p", "div", "br", "li", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "tr"
    ]

    private let baseURL: URL
    private let dateParser = FeedDateParser()

    var sawFeedRoot = false
    var channelTitle: String?
    var channelAuthor: String?
    var channelDescription: String?
    var channelLink: URL?
    var episodes: [FeedEpisode] = []
    var didTruncateEpisodes = false

    private var elementStack: [String] = []
    private var textStack: [String] = []
    private var inItem = false
    private var current: [String: String] = [:]
    private var currentTranscripts: [FeedTranscriptLink] = []
    private var currentChaptersURL: URL?
    private var currentEnclosureURL: URL?
    private var currentLink: URL?
    private var channelFields: [String: String] = [:]
    private var xhtmlTargetElement: String?
    private var xhtmlDepth = 0
    private var xhtmlBuffer = ""

    init(baseURL: URL) {
        self.baseURL = NetworkSecurity.strippingCredentials(from: baseURL)
    }

    private func resolveURL(_ raw: String?) -> URL? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL else { return nil }
        return ClipboardSharePayload.sanitizedStoredURL(resolved)
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = elementName.lowercased()
        let parent = elementStack.last
        if elementStack.count >= 64 {
            parser.abortParsing()
            return
        }
        elementStack.append(name)
        textStack.append("")

        if xhtmlDepth > 0 {
            xhtmlDepth += 1
            if Self.xhtmlStructuralTags.contains(name) {
                xhtmlBuffer += "<\(name)>"
            }
            return
        }

        if inItem,
           (parent == "item" || parent == "entry"),
           (name == "content" || name == "summary"),
           attributeDict["type"]?.lowercased() == "xhtml" {
            xhtmlTargetElement = name
            xhtmlDepth = 1
            xhtmlBuffer = ""
            return
        }

        switch name {
        case "rss", "feed", "rdf:rdf", "channel":
            sawFeedRoot = true
        case "item", "entry":
            sawFeedRoot = true
            inItem = true
            current = [:]
            currentTranscripts = []
            currentChaptersURL = nil
            currentEnclosureURL = nil
            currentLink = nil
            xhtmlTargetElement = nil
            xhtmlDepth = 0
            xhtmlBuffer = ""
        case "enclosure":
            if inItem, let url = resolveURL(attributeDict["url"]) {
                currentEnclosureURL = url
            }
        case "podcast:transcript":
            if inItem, currentTranscripts.count < 20,
               let url = resolveURL(attributeDict["url"]) {
                currentTranscripts.append(FeedTranscriptLink(
                    url: url,
                    type: attributeDict["type"],
                    language: attributeDict["language"],
                    rel: attributeDict["rel"]
                ))
            }
        case "podcast:chapters":
            if inItem, let url = resolveURL(attributeDict["url"]) {
                currentChaptersURL = url
            }
        case "link":
            // Atom carries the URL in href; RSS uses element text.
            if let href = resolveURL(attributeDict["href"]) {
                let rel = (attributeDict["rel"] ?? "alternate").lowercased()
                if rel == "enclosure" {
                    if inItem { currentEnclosureURL = href }
                } else if rel == "alternate" {
                    if inItem {
                        if currentLink == nil { currentLink = href }
                    } else if channelLink == nil {
                        channelLink = href
                    }
                }
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if xhtmlDepth > 0 {
            if xhtmlBuffer.count < 2_000_000 {
                xhtmlBuffer += String(string.prefix(2_000_000))
            }
            return
        }
        guard !textStack.isEmpty else { return }
        if textStack[textStack.count - 1].count < 2_000_000 {
            textStack[textStack.count - 1] += String(string.prefix(2_000_000))
        }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let string = String(data: CDATABlock, encoding: .utf8) else { return }
        if xhtmlDepth > 0 {
            xhtmlBuffer += string
            return
        }
        guard !textStack.isEmpty else { return }
        if textStack[textStack.count - 1].count < 2_000_000 {
            textStack[textStack.count - 1] += String(string.prefix(2_000_000))
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = elementName.lowercased()
        let text = (textStack.popLast() ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = elementStack.dropLast().last
        elementStack.removeLast()

        if xhtmlDepth > 0 {
            xhtmlDepth -= 1
            if xhtmlDepth == 0 {
                if let target = xhtmlTargetElement,
                   current[target] == nil,
                   !xhtmlBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    current[target] = xhtmlBuffer
                }
                xhtmlTargetElement = nil
                xhtmlBuffer = ""
            } else if Self.xhtmlStructuralTags.contains(name), name != "br" {
                xhtmlBuffer += "</\(name)>"
            }
            return
        }

        if name == "item" || name == "entry" {
            finishEpisode()
            inItem = false
            if episodes.count >= FeedImporter.maxEpisodes {
                didTruncateEpisodes = true
                parser.abortParsing()
            }
            return
        }
        guard !text.isEmpty else { return }

        if inItem {
            guard parent == "item" || parent == "entry" else { return }
            // First value wins for repeated elements, except show notes
            // where the richest field is chosen at finish time.
            if current[name] == nil { current[name] = text }
            if name == "link", currentLink == nil {
                currentLink = resolveURL(text)
            }
        } else if parent == "channel" || parent == "feed" || parent == "rss" {
            if channelFields[name] == nil { channelFields[name] = text }
            switch name {
            case "title":
                if channelTitle == nil {
                    channelTitle = String(FeedTextCleaner.decodeEntities(text).prefix(500))
                }
            case "itunes:author", "author", "managingeditor":
                if channelAuthor == nil { channelAuthor = FeedTextCleaner.decodeEntities(text) }
            case "description", "subtitle", "itunes:summary":
                if channelDescription == nil {
                    channelDescription = FeedTextCleaner.plainText(fromHTML: text)
                }
            case "link":
                if channelLink == nil { channelLink = resolveURL(text) }
            default:
                break
            }
        } else if name == "name", parent == "author", channelAuthor == nil {
            channelAuthor = FeedTextCleaner.decodeEntities(text)
        }
    }

    private func finishEpisode() {
        if episodes.count >= FeedImporter.maxEpisodes {
            didTruncateEpisodes = true
            return
        }
        let title = String(
            (current["title"].map(FeedTextCleaner.decodeEntities)
                ?? "Untitled episode").prefix(500))
        let notesHTML = current["content:encoded"] ?? current["content"]
            ?? current["description"] ?? current["summary"]
            ?? current["itunes:summary"] ?? current["itunes:subtitle"] ?? ""
        let dateRaw = current["pubdate"] ?? current["published"]
            ?? current["updated"] ?? current["dc:date"] ?? current["date"]
        let guid = current["guid"] ?? current["id"]
            ?? currentLink?.absoluteString ?? title
        var episodeID = guid + "|" + (dateRaw ?? "")
        if episodes.contains(where: { $0.id == episodeID }) {
            episodeID += "|\(episodes.count)"
        }
        episodes.append(FeedEpisode(
            id: episodeID,
            title: title,
            publishedAt: dateRaw.flatMap(dateParser.parse),
            showNotes: String(FeedTextCleaner.plainText(
                fromHTML: String(notesHTML.prefix(2_000_000)))
                .prefix(2_000_000)),
            link: currentLink,
            enclosureURL: currentEnclosureURL,
            duration: current["itunes:duration"],
            transcripts: currentTranscripts,
            chaptersURL: currentChaptersURL
        ))
    }
}
