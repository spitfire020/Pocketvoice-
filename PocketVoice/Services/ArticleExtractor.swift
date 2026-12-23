import Foundation

/// Extracts readable article text from a web page, entirely on-device with
/// URLSession. No backend and no third-party reader service: the page is
/// fetched directly, boilerplate is stripped, and the title plus scored
/// content blocks are returned.
///
/// Extraction is readability-like rather than a full DOM readability engine:
/// semantic chrome (nav/header/footer/aside/forms), ad / cookie / promo /
/// share / related-content containers are removed, `<article>` / `<main>`
/// candidates are scored against the body, and paragraphs, headings, list
/// items and quotes are kept by length and link density. Boilerplate lines
/// are dropped, duplicates removed, and paragraph breaks preserved.
/// JavaScript-rendered, paywalled, or bot-walled pages may still yield
/// little text; those cases surface as `tooLittleText` so the UI can offer
/// manual paste instead.
struct ExtractedArticle {
    var title: String?
    var text: String
    var sourceURL: URL
    var domain: String { sourceURL.host ?? sourceURL.absoluteString }
}

enum ArticleExtractionError: LocalizedError {
    case invalidURL
    case insecureURL
    case network(String)
    case httpStatus(Int)
    case notHTML
    case tooLarge
    case tooLittleText

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "That doesn't look like a valid web address."
        case .insecureURL: return "Only https:// links can be extracted."
        case .network(let message): return "Couldn't fetch that page: \(message)"
        case .httpStatus(let code): return "That page returned HTTP \(code)."
        case .notHTML: return "That link isn't a web page PocketVoice can read."
        case .tooLarge: return "That page is too large to extract."
        case .tooLittleText:
            return "Couldn't find readable article text on that page. It may need JavaScript or a subscription — try pasting the text instead."
        }
    }
}

enum ArticleExtractor {
    /// Hard cap on extracted characters handed to the speech pipeline.
    static let maxCharacters = 60_000
    private static let maxResponseBytes = 5_000_000
    private static let minimumTextCharacters = 200

    /// Returns the URL when `text` is a single http(s) URL and nothing else.
    static func looksLikeSingleURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: { $0.isWhitespace }),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil else { return nil }
        return url
    }

    static func extract(from url: URL) async throws -> ExtractedArticle {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw ArticleExtractionError.invalidURL
        }
        guard scheme == "https" else { throw ArticleExtractionError.insecureURL }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ArticleExtractionError.network(error.localizedDescription)
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ArticleExtractionError.httpStatus(http.statusCode)
        }
        guard data.count <= maxResponseBytes else { throw ArticleExtractionError.tooLarge }
        if let mime = response.mimeType?.lowercased(),
           mime != "text/html", mime != "application/xhtml+xml" {
            throw ArticleExtractionError.notHTML
        }
        let html = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? String(data: data, encoding: .utf16)
        guard let html else { throw ArticleExtractionError.notHTML }
        return try parse(html: html, sourceURL: response.url ?? url)
    }

    // MARK: - Parsing (internal so it stays unit-testable without network)

    static func parse(html: String, sourceURL: URL) throws -> ExtractedArticle {
        let title = extractTitle(from: html)
        var cleaned = replacing(#"<!--[\s\S]*?-->"#, in: html, with: " ")
        cleaned = removingBlocks(tags: ["script", "style", "noscript", "svg", "iframe",
                                        "nav", "footer", "aside", "form", "button",
                                        "select", "textarea", "dialog", "figure"],
                                 from: cleaned)

        // Prefer the best-scoring <article>/<main>/[role=main] candidate;
        // fall back to <body> when none holds enough real content (listing
        // pages, docs, blogs without semantic markup).
        let body = innerHTML(tag: "body", in: cleaned).first ?? cleaned
        var scope = body
        var bestScore = 0.0
        for candidate in contentCandidates(in: cleaned) {
            let prepared = prepare(candidate)
            let score = extractBlocks(from: prepared, title: title)
                .reduce(0.0) { $0 + $1.score }
            if score > bestScore {
                bestScore = score
                scope = prepared
            }
        }
        if bestScore < 400 {
            scope = prepare(body)
        }

        var blocks = extractBlocks(from: scope, title: title).map(\.text)
        if blocks.joined(separator: "\n\n").count < minimumTextCharacters {
            blocks = fallbackLines(from: scope, title: title)
        }
        let text = String(blocks.joined(separator: "\n\n").prefix(maxCharacters))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= minimumTextCharacters else {
            throw ArticleExtractionError.tooLittleText
        }
        return ExtractedArticle(title: title, text: text, sourceURL: sourceURL)
    }

    /// Strip in-scope chrome: headers (title/byline/share bars) and
    /// ad/cookie/promo/related containers identified by class/id/role.
    private static func prepare(_ html: String) -> String {
        var result = removingBlocks(tags: ["header", "nav", "footer", "aside", "form"], from: html)
        result = removingBoilerplateContainers(from: result)
        return result
    }

    private static func contentCandidates(in html: String) -> [String] {
        var candidates = innerHTML(tag: "article", in: html)
        candidates += innerHTML(tag: "main", in: html)
        if let regex = try? NSRegularExpression(
            pattern: #"<\w+[^>]+role\s*=\s*[\"']main[\"'][^>]*>([\s\S]*?)</\w+\s*>"#,
            options: [.caseInsensitive]) {
            for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                if let range = Range(match.range(at: 1), in: html) {
                    candidates.append(String(html[range]))
                }
            }
        }
        return candidates
    }

    // MARK: - Block scoring

    private struct Block {
        var text: String
        var score: Double
    }

    private static func extractBlocks(from html: String, title: String?) -> [Block] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<(p|h[1-6]|li|blockquote|pre)\b[^>]*>([\s\S]*?)</\1\s*>"#,
            options: [.caseInsensitive]) else { return [] }
        var blocks: [Block] = []
        var seen = Set<String>()
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let tagRange = Range(match.range(at: 1), in: html),
                  let innerRange = Range(match.range(at: 2), in: html) else { continue }
            let tag = html[tagRange].lowercased()
            let inner = String(html[innerRange])
            // A blockquote wrapping paragraphs is captured via its <p>s.
            if tag == "blockquote", inner.lowercased().contains("<p") { continue }
            let text = plainText(fromHTMLFragment: inner)
            guard !text.isEmpty, !isBoilerplateLine(text) else { continue }
            if let title, text.caseInsensitiveCompare(title) == .orderedSame { continue }

            let density = linkDensity(of: inner, totalText: text)
            let length = text.count
            let keep: Bool
            switch tag {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                keep = (3...200).contains(length) && density < 0.6
            case "li":
                keep = length >= 20 && density < 0.6
            case "blockquote", "pre":
                keep = length >= 30 && density < 0.5
            default: // p
                let sentenceLike = text.contains(where: { ".!?…".contains($0) })
                keep = density < 0.5 && (length >= 50 || (length >= 30 && sentenceLike))
            }
            guard keep else { continue }

            let key = text.lowercased().filter { $0.isLetter || $0.isNumber }
            guard seen.insert(key).inserted else { continue }
            if let last = blocks.last,
               last.text.lowercased().contains(text.lowercased())
                || text.lowercased().contains(last.text.lowercased()) {
                continue
            }
            // Longer, link-light prose scores highest; headings are a bonus
            // signal of structure, not content mass.
            let score = Double(length) * (1.0 - density)
                + (tag.hasPrefix("h") ? 25.0 : 0.0)
                + Double(text.filter { ",.;:!?…".contains($0) }.count) * 2.0
            blocks.append(Block(text: text, score: score))
        }
        return blocks
    }

    private static func linkDensity(of innerHTML: String, totalText: String) -> Double {
        guard !totalText.isEmpty,
              let regex = try? NSRegularExpression(
                pattern: #"<a\b[^>]*>([\s\S]*?)</a\s*>"#, options: [.caseInsensitive])
        else { return 0 }
        var linkCharacters = 0
        for match in regex.matches(in: innerHTML,
                                   range: NSRange(innerHTML.startIndex..., in: innerHTML)) {
            if let range = Range(match.range(at: 1), in: innerHTML) {
                linkCharacters += plainText(fromHTMLFragment: String(innerHTML[range])).count
            }
        }
        return min(1.0, Double(linkCharacters) / Double(totalText.count))
    }

    private static func fallbackLines(from html: String, title: String?) -> [String] {
        var working = replacing(#"(?i)<br\s*/?>"#, in: html, with: "\n")
        working = replacing(#"(?i)</(p|h[1-6]|li|blockquote|pre|tr|div|section|article)>"#,
                            in: working, with: "\n\n")
        working = plainText(fromHTMLFragment: working, preservingNewlines: true)
        var seen = Set<String>()
        var lines: [String] = []
        for raw in working.components(separatedBy: .newlines) {
            let line = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard line.count >= 40, !isBoilerplateLine(line) else { continue }
            if let title, line.caseInsensitiveCompare(title) == .orderedSame { continue }
            guard seen.insert(line.lowercased()).inserted else { continue }
            lines.append(line)
        }
        return lines
    }

    private static func isBoilerplateLine(_ line: String) -> Bool {
        guard line.count < 160 else { return false }
        let lower = line.lowercased()
        let markers = ["cookie", "accept all", "we use cookies", "privacy policy",
                       "terms of use", "terms and conditions", "all rights reserved",
                       "advertisement", "sponsored content", "subscribe", "sign up",
                       "newsletter", "follow us", "share this", "share on",
                       "read more", "related articles", "recommended for you",
                       "skip to content", "copyright ©", "min read",
                       "click here", "watch:", "listen:", "photo:", "image:",
                       "getty images", "sign in", "log in", "create account"]
        if markers.contains(where: { lower.contains($0) }) { return true }
        // Byline / dateline fragments.
        if line.count < 80,
           lower.hasPrefix("by ") || lower.hasPrefix("updated")
            || lower.hasPrefix("published") || lower.hasPrefix("last modified") {
            return true
        }
        return false
    }

    // MARK: - HTML helpers

    private static func removingBlocks(tags: [String], from html: String) -> String {
        var result = html
        for tag in tags {
            result = replacing(#"<\s*"# + tag + #"\b[^>]*>[\s\S]*?</\s*"# + tag + #"\s*>"#,
                               in: result, with: "\n\n")
        }
        return result
    }

    /// Remove div/section/span/list/table containers whose class, id, role
    /// or aria-label marks them as ads, cookie banners, promos, share or
    /// related-content widgets. A container holding a lot of prose is kept:
    /// wrappers like `article-share` around the story must not nuke it.
    private static func removingBoilerplateContainers(from html: String) -> String {
        let keywords = "cookie|consent|gdpr|advert|adsbygoogle|promo|newsletter"
            + "|subscribe|paywall|social|share|related|recommend|sidebar"
            + "|breadcrumb|pagination|comment|popup|modal|toolbar|menu"
            + "|signup|sign-up|follow|trending|most-read|outbrain|taboola"
        let pattern = #"<(div|section|span|ul|ol|table)\b[^>]*(?:class|id|role|aria-label)\s*=\s*[\"'][^\"']*(?:"#
            + keywords + #")[^\"']*[\"'][^>]*>([\s\S]*?)</\1\s*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return html }
        var result = html
        // Iterate: non-greedy matching stops at the first close tag, so
        // nested containers need a few passes to fully disappear.
        for _ in 0..<3 {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            guard !matches.isEmpty else { break }
            var rebuilt = ""
            var cursor = result.startIndex
            var removedAny = false
            for match in matches {
                guard let matchRange = Range(match.range, in: result),
                      matchRange.lowerBound >= cursor else { continue }
                let inner = Range(match.range(at: 2), in: result).map { String(result[$0]) } ?? ""
                let innerText = plainText(fromHTMLFragment: inner)
                rebuilt += result[cursor..<matchRange.lowerBound]
                if innerText.count > 2_000 {
                    rebuilt += result[matchRange]
                } else {
                    rebuilt += "\n\n"
                    removedAny = true
                }
                cursor = matchRange.upperBound
            }
            rebuilt += result[cursor...]
            result = rebuilt
            if !removedAny { break }
        }
        return result
    }

    private static func innerHTML(tag: String, in html: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"<\s*"# + tag + #"\b[^>]*>([\s\S]*?)</\s*"# + tag + #"\s*>"#,
            options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html))
            .compactMap { match in
                Range(match.range(at: 1), in: html).map { String(html[$0]) }
            }
    }

    private static func plainText(fromHTMLFragment fragment: String,
                                  preservingNewlines: Bool = false) -> String {
        var working = replacing(#"(?i)<br\s*/?>"#, in: fragment, with: "\n")
        working = replacing(#"<[^>]+>"#, in: working, with: " ")
        working = decodeEntities(working)
        if preservingNewlines { return working }
        return working.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static func extractTitle(from html: String) -> String? {
        let patterns = [
            #"<meta[^>]+property\s*=\s*[\"']og:title[\"'][^>]+content\s*=\s*[\"']([^\"']+)[\"']"#,
            #"<meta[^>]+content\s*=\s*[\"']([^\"']+)[\"'][^>]+property\s*=\s*[\"']og:title[\"']"#,
            #"<title[^>]*>([\s\S]*?)</title\s*>"#,
            #"<h1\b[^>]*>([\s\S]*?)</h1\s*>"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range(at: 1), in: html) else { continue }
            let title = cleanTitle(plainText(fromHTMLFragment: String(html[range])))
            if !title.isEmpty { return title }
        }
        return nil
    }

    /// Drop trailing site-name suffixes: "Headline | Site", "Headline - Site".
    private static func cleanTitle(_ title: String) -> String {
        var cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
        for separator in [" | ", " — ", " – ", " - "] {
            if let range = cleaned.range(of: separator, options: .backwards) {
                let head = String(cleaned[..<range.lowerBound])
                let tail = String(cleaned[range.upperBound...])
                if head.count >= 15, tail.count <= 40 { cleaned = head; break }
            }
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replacing(_ pattern: String, in string: String,
                                  with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return string }
        return regex.stringByReplacingMatches(
            in: string, range: NSRange(string.startIndex..., in: string), withTemplate: template)
    }

    private static func decodeEntities(_ string: String) -> String {
        var result = string
        let named = ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">",
                     "&quot;": "\"", "&#39;": "'", "&apos;": "'", "&rsquo;": "'",
                     "&lsquo;": "'", "&rdquo;": "\"", "&ldquo;": "\"",
                     "&mdash;": "—", "&ndash;": "–", "&hellip;": "…",
                     "&copy;": "©", "&reg;": "®", "&trade;": "™"]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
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
        return result
    }
}

extension ArticleExtractor {
    /// Call-site compatible form: true when `text` is a single URL.
    static func looksLikeSingleURL(_ text: String) -> Bool {
        validatedURL(from: text) != nil
    }

    /// Call-site compatible form taking the raw user-entered string.
    static func extract(from raw: String) async throws -> ExtractedArticle {
        guard let url = validatedURL(from: raw) else {
            throw ArticleExtractionError.invalidURL
        }
        return try await extract(from: url)
    }

    static func validatedURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace }) else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, host.contains(".") else { return nil }
        return url
    }
}
