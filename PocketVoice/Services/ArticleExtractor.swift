import Foundation

/// Extracts readable article text from a web page, entirely on-device with
/// URLSession. No backend and no third-party reader service: the page is
/// fetched directly, boilerplate (scripts, nav, header/footer, forms) is
/// stripped, and the title plus paragraph/heading text is returned in order.
///
/// This is a lightweight hand-rolled extractor, not a full readability
/// engine. JavaScript-rendered, paywalled, or login-walled pages will
/// often yield little text; those cases surface a clear error and the user
/// can paste text manually instead.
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
    case tooLittleText
    case timedOut

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "That doesn't look like a valid URL. Check it and try again, or paste the text manually."
        case .insecureURL:
            return "Only https links are supported. Try the https version of the page, or paste the text manually."
        case .network(let message):
            return "Couldn't fetch the page: \(message) Check your connection, or paste the text manually."
        case .httpStatus(let code):
            return "The site returned an error (HTTP \(code)). It may block extraction or require login. You can paste the text manually instead."
        case .notHTML:
            return "That link isn't a web page PocketVoice can read. Paste the text manually instead."
        case .tooLittleText:
            return "Couldn't find readable article text on that page — it may need JavaScript, a login, or be behind a paywall. Paste the text manually instead."
        case .timedOut:
            return "The page took too long to load. Try again, or paste the text manually."
        }
    }
}

enum ArticleExtractor {
    static let maxCharacters = 20_000
    private static let minimumCharacters = 200

    /// Normalises user input into a fetchable https URL, or throws.
    static func validatedURL(from raw: String) throws -> URL {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty, !candidate.contains(" ") else {
            throw ArticleExtractionError.invalidURL
        }
        if !candidate.lowercased().hasPrefix("http://") && !candidate.lowercased().hasPrefix("https://") {
            candidate = "https://" + candidate
        }
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, host.contains(".") else {
            throw ArticleExtractionError.invalidURL
        }
        guard scheme == "https" else {
            throw ArticleExtractionError.insecureURL
        }
        return url
    }

    /// True when the whole string is a single URL (used to offer extraction
    /// when a link is pasted into the text editor).
    static func looksLikeSingleURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(" "), !trimmed.contains("\n") else { return false }
        return (try? validatedURL(from: trimmed)) != nil
    }

    static func extract(from rawURL: String) async throws -> ExtractedArticle {
        let url = try validatedURL(from: rawURL)

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw ArticleExtractionError.timedOut
        } catch {
            throw ArticleExtractionError.network(error.localizedDescription)
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ArticleExtractionError.httpStatus(http.statusCode)
        }
        if let mime = response.mimeType, !mime.contains("html") {
            throw ArticleExtractionError.notHTML
        }

        let html = String(decoding: data, as: UTF8.self)
        guard html.lowercased().contains("<html") || html.lowercased().contains("<body") else {
            throw ArticleExtractionError.notHTML
        }

        let article = parse(html: html, sourceURL: url)
        guard article.text.count >= minimumCharacters else {
            throw ArticleExtractionError.tooLittleText
        }
        return article
    }

    // MARK: - Parsing

    static func parse(html: String, sourceURL: URL) -> ExtractedArticle {
        var working = html

        // Drop non-content elements entirely.
        for tag in ["script", "style", "noscript", "svg", "nav", "header", "footer",
                    "aside", "form", "button", "iframe", "figure", "figcaption"] {
            working = removingBlocks(tag: tag, in: working)
        }
        working = removingComments(in: working)

        let title = firstMatch(in: html, pattern: "<title[^>]*>(.*?)</title>")
            .map(cleanText)
            .flatMap { $0.isEmpty ? nil : $0 }

        // Prefer <article>, then <main>, then the whole body.
        let scope = firstMatch(in: working, pattern: "<article[^>]*>(.*)</article>")
            ?? firstMatch(in: working, pattern: "<main[^>]*>(.*)</main>")
            ?? firstMatch(in: working, pattern: "<body[^>]*>(.*)</body>")
            ?? working

        // Collect headings and paragraphs in document order.
        var blocks: [String] = []
        let blockPattern = "<(h1|h2|h3|p|li|blockquote)[^>]*>(.*?)</\\1>"
        if let regex = try? NSRegularExpression(
            pattern: blockPattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) {
            let range = NSRange(scope.startIndex..., in: scope)
            for match in regex.matches(in: scope, range: range) {
                guard match.numberOfRanges > 2,
                      let innerRange = Range(match.range(at: 2), in: scope) else { continue }
                let text = cleanText(String(scope[innerRange]))
                // Skip boilerplate-y fragments: very short lines are usually
                // captions, bylines, or link lists.
                if text.count >= 40 {
                    blocks.append(text)
                }
            }
        }

        var text = blocks.joined(separator: "\n\n")
        if text.count > maxCharacters {
            text = String(text.prefix(maxCharacters))
            if let lastBreak = text.lastIndex(of: "\n") {
                text = String(text[..<lastBreak])
            }
        }

        // Prepend the title if it isn't already the first block.
        if let title, !text.hasPrefix(title) {
            text = title + "\n\n" + text
        }

        return ExtractedArticle(title: title, text: text, sourceURL: sourceURL)
    }

    // MARK: - Helpers

    private static func removingBlocks(tag: String, in html: String) -> String {
        let pattern = "<\(tag)\\b[^>]*>.*?</\(tag)>"
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return html }
        return regex.stringByReplacingMatches(
            in: html,
            range: NSRange(html.startIndex..., in: html),
            withTemplate: " "
        )
    }

    private static func removingComments(in html: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "<!--.*?-->",
            options: [.dotMatchesLineSeparators]
        ) else { return html }
        return regex.stringByReplacingMatches(
            in: html,
            range: NSRange(html.startIndex..., in: html),
            withTemplate: " "
        )
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ),
        let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
        match.numberOfRanges > 1,
        let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    /// Strips tags, decodes HTML entities, and normalises whitespace.
    static func cleanText(_ fragment: String) -> String {
        var text = fragment
        // Line breaks and paragraph ends become spaces before tag stripping.
        text = text.replacingOccurrences(
            of: "<br[^>]*>", with: " ", options: [.regularExpression, .caseInsensitive]
        )
        text = text.replacingOccurrences(
            of: "<[^>]+>", with: " ", options: .regularExpression
        )
        text = decodeEntities(text)
        text = text.replacingOccurrences(
            of: "\\s+", with: " ", options: .regularExpression
        )
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decodeEntities(_ text: String) -> String {
        var result = text
        let named: [String: String] = [
            "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"",
            "&apos;": "'", "&#39;": "'", "&nbsp;": " ",
            "&rsquo;": "’", "&lsquo;": "‘", "&rdquo;": "”", "&ldquo;": "“",
            "&mdash;": "—", "&ndash;": "–", "&hellip;": "…",
            "&copy;": "©", "&reg;": "®", "&trade;": "™",
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        // Numeric entities: &#123; and &#x1F600;
        if let regex = try? NSRegularExpression(pattern: "&#(x[0-9a-fA-F]+|\\d+);") {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range, in: result),
                      let codeRange = Range(match.range(at: 1), in: result) else { continue }
                let code = String(result[codeRange])
                let value: UInt32? = code.hasPrefix("x")
                    ? UInt32(code.dropFirst(), radix: 16)
                    : UInt32(code)
                if let value, let scalar = Unicode.Scalar(value) {
                    result.replaceSubrange(fullRange, with: String(scalar))
                }
            }
        }
        return result
    }
}
