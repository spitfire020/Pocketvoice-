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
    case tooLarge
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
        case .tooLarge:
            return "That page is too large to extract safely. Paste the article text manually instead."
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
    private static let maxResponseBytes = 5_000_000

    /// Normalises user input into a fetchable https URL, or throws.
    static func validatedURL(from raw: String) throws -> URL {
        var candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !candidate.isEmpty,
              candidate.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw ArticleExtractionError.invalidURL
        }
        if !candidate.contains("://") {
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

    /// True when the whole string looks like a single URL (used to offer
    /// extraction when a link is pasted into the text editor).
    static func looksLikeSingleURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = try? validatedURL(from: trimmed),
              let host = url.host else {
            return false
        }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("www.") {
            return true
        }
        if trimmed.contains("/") {
            return true
        }
        guard let tld = host.split(separator: ".").last else { return false }
        return (2...10).contains(tld.count) && tld.allSatisfy { $0.isASCII && $0.isLowercase }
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
            let (bytes, urlResponse) = try await URLSession.shared.bytes(for: request)
            response = urlResponse
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw ArticleExtractionError.httpStatus(http.statusCode)
            }
            if let mime = response.mimeType, !mime.lowercased().contains("html") {
                throw ArticleExtractionError.notHTML
            }
            if response.expectedContentLength > Int64(maxResponseBytes) {
                throw ArticleExtractionError.tooLarge
            }
            var buffer = Data()
            if response.expectedContentLength > 0 {
                buffer.reserveCapacity(Int(response.expectedContentLength))
            }
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count > maxResponseBytes {
                    throw ArticleExtractionError.tooLarge
                }
            }
            data = buffer
        } catch let extractionError as ArticleExtractionError {
            throw extractionError
        } catch let error as URLError where error.code == .timedOut {
            throw ArticleExtractionError.timedOut
        } catch {
            throw ArticleExtractionError.network(error.localizedDescription)
        }

        let encoding = textEncoding(from: response.textEncodingName)
        let html = String(data: data, encoding: encoding) ?? String(decoding: data, as: UTF8.self)
        let lowerHTML = html.lowercased()
        guard lowerHTML.contains("<html") || lowerHTML.contains("<body") else {
            throw ArticleExtractionError.notHTML
        }

        let finalURL = (response.url?.scheme?.lowercased() == "https") ? (response.url ?? url) : url
        let article = parse(html: html, sourceURL: finalURL)
        guard article.text.count >= minimumCharacters else {
            throw ArticleExtractionError.tooLittleText
        }
        return article
    }

    // MARK: - Parsing

    static func parse(html: String, sourceURL: URL) -> ExtractedArticle {
        // Strip comments FIRST so commented-out tags (e.g. `<!-- <script> -->`)
        // cannot swallow real content.
        var working = removingComments(in: html)

        // Drop non-content elements (preserving <header> inside <article>/<main>
        // so headlines aren't accidentally removed).
        for tag in ["script", "style", "noscript", "svg", "nav", "footer",
                    "aside", "form", "button", "iframe", "figure", "figcaption"] {
            working = removingBlocks(tag: tag, in: working)
        }

        let title = firstMatch(in: working, pattern: "<title\\b[^>]*>(.*?)</title>")
            .map(cleanText)
            .flatMap { $0.isEmpty ? nil : $0 }

        // Prefer the longest <article>, then <main>, then <body>.
        let articleScope = largestElement(tag: "article", in: working)
        let mainScope = largestElement(tag: "main", in: working)
        let scope: String
        if let articleScope {
            scope = articleScope
        } else if let mainScope {
            scope = mainScope
        } else {
            let body = largestElement(tag: "body", in: working) ?? working
            scope = removingBlocks(tag: "header", in: body)
        }

        // Collect headings and paragraphs in document order.
        var blocks: [String] = []
        let blockPattern = "<(h1|h2|h3|p|li|blockquote)\\b[^>]*>(.*?)</\\1>"
        if let regex = try? NSRegularExpression(
            pattern: blockPattern,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) {
            let range = NSRange(scope.startIndex..., in: scope)
            for match in regex.matches(in: scope, range: range) {
                guard match.numberOfRanges > 2,
                      let tagRange = Range(match.range(at: 1), in: scope),
                      let innerRange = Range(match.range(at: 2), in: scope) else { continue }
                let tagName = scope[tagRange].lowercased()
                let text = cleanText(String(scope[innerRange]))
                let isHeading = tagName == "h1" || tagName == "h2" || tagName == "h3"
                let minLen = isHeading ? 4 : 40
                if text.count >= minLen {
                    blocks.append(text)
                }
            }
        }

        var text = blocks.joined(separator: "\n\n")
        let willPrependTitle: Bool
        if let title {
            willPrependTitle = !text.hasPrefix(title)
        } else {
            willPrependTitle = false
        }
        let titleOverhead = willPrependTitle ? (title!.count + 2) : 0
        let bodyLimit = max(0, maxCharacters - titleOverhead)

        if text.count > bodyLimit {
            text = String(text.prefix(bodyLimit))
            if let lastBreak = text.lastIndex(of: "\n") {
                text = String(text[..<lastBreak])
            }
        }

        if let title, willPrependTitle {
            text = text.isEmpty ? String(title.prefix(maxCharacters)) : title + "\n\n" + text
        }
        if text.count > maxCharacters {
            text = String(text.prefix(maxCharacters))
        }

        return ExtractedArticle(title: title, text: text, sourceURL: sourceURL)
    }

    // MARK: - Helpers

    private static func textEncoding(from ianaName: String?) -> String.Encoding {
        guard let ianaName else { return .utf8 }
        let cfEncoding = CFStringConvertIANACharSetNameToEncoding(ianaName as CFString)
        guard cfEncoding != kCFStringEncodingInvalidId else { return .utf8 }
        let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
        return String.Encoding(rawValue: nsEncoding)
    }

    private static func removingComments(in html: String) -> String {
        var result = ""
        result.reserveCapacity(html.count)
        var cursor = html.startIndex
        while let start = html[cursor...].range(of: "<!--") {
            result.append(contentsOf: html[cursor..<start.lowerBound])
            if let end = html[start.upperBound...].range(of: "-->") {
                result.append(" ")
                cursor = end.upperBound
            } else {
                cursor = html.endIndex
                break
            }
        }
        if cursor < html.endIndex {
            result.append(contentsOf: html[cursor...])
        }
        return result
    }

    /// Removes `<tag ...>...</tag>` blocks using an O(n) nesting-aware scanner
    /// (avoiding regex backtracking and broken nested-tag matching).
    private static func removingBlocks(tag: String, in html: String) -> String {
        let openToken = "<\(tag)"
        let closeToken = "</\(tag)"
        var result = ""
        result.reserveCapacity(html.count)

        var cursor = html.startIndex
        while let openRange = html[cursor...].range(of: openToken, options: .caseInsensitive) {
            guard isTagBoundary(in: html, after: openRange.upperBound),
                  let openEnd = html[openRange.upperBound...].firstIndex(of: ">") else {
                result.append(contentsOf: html[cursor..<openRange.upperBound])
                cursor = openRange.upperBound
                continue
            }
            // Self-closing tag: drop just the tag itself.
            if html[html.index(before: openEnd)] == "/" {
                result.append(contentsOf: html[cursor..<openRange.lowerBound])
                result.append(" ")
                cursor = html.index(after: openEnd)
                continue
            }
            result.append(contentsOf: html[cursor..<openRange.lowerBound])
            var scan = html.index(after: openEnd)
            var depth = 1
            while depth > 0 && scan < html.endIndex {
                let nextOpen = html[scan...].range(of: openToken, options: .caseInsensitive)
                let nextClose = html[scan...].range(of: closeToken, options: .caseInsensitive)
                if let close = nextClose, nextOpen == nil || close.lowerBound < nextOpen!.lowerBound {
                    if isTagBoundary(in: html, after: close.upperBound),
                       let closeEnd = html[close.upperBound...].firstIndex(of: ">") {
                        depth -= 1
                        scan = html.index(after: closeEnd)
                    } else {
                        scan = close.upperBound
                    }
                } else if let nestedOpen = nextOpen {
                    if isTagBoundary(in: html, after: nestedOpen.upperBound),
                       let nestedEnd = html[nestedOpen.upperBound...].firstIndex(of: ">") {
                        if html[html.index(before: nestedEnd)] != "/" {
                            depth += 1
                        }
                        scan = html.index(after: nestedEnd)
                    } else {
                        scan = nestedOpen.upperBound
                    }
                } else {
                    scan = html.endIndex
                    break
                }
            }
            result.append(" ")
            cursor = scan
        }
        if cursor < html.endIndex {
            result.append(contentsOf: html[cursor...])
        }
        return result
    }

    /// Finds the largest matching `<tag>...</tag>` inner HTML, respecting nesting.
    private static func largestElement(tag: String, in html: String) -> String? {
        let openToken = "<\(tag)"
        let closeToken = "</\(tag)"
        var best: String?
        var cursor = html.startIndex

        while let openRange = html[cursor...].range(of: openToken, options: .caseInsensitive) {
            guard isTagBoundary(in: html, after: openRange.upperBound),
                  let openEnd = html[openRange.upperBound...].firstIndex(of: ">") else {
                cursor = openRange.upperBound
                continue
            }
            if html[html.index(before: openEnd)] == "/" {
                cursor = html.index(after: openEnd)
                continue
            }
            let contentStart = html.index(after: openEnd)
            var scan = contentStart
            var depth = 1
            var contentEnd: String.Index?

            while depth > 0 && scan < html.endIndex {
                let nextOpen = html[scan...].range(of: openToken, options: .caseInsensitive)
                let nextClose = html[scan...].range(of: closeToken, options: .caseInsensitive)
                if let close = nextClose, nextOpen == nil || close.lowerBound < nextOpen!.lowerBound {
                    if isTagBoundary(in: html, after: close.upperBound),
                       let closeEnd = html[close.upperBound...].firstIndex(of: ">") {
                        depth -= 1
                        if depth == 0 {
                            contentEnd = close.lowerBound
                        }
                        scan = html.index(after: closeEnd)
                    } else {
                        scan = close.upperBound
                    }
                } else if let nestedOpen = nextOpen {
                    if isTagBoundary(in: html, after: nestedOpen.upperBound),
                       let nestedEnd = html[nestedOpen.upperBound...].firstIndex(of: ">") {
                        if html[html.index(before: nestedEnd)] != "/" {
                            depth += 1
                        }
                        scan = html.index(after: nestedEnd)
                    } else {
                        scan = nestedOpen.upperBound
                    }
                } else {
                    scan = html.endIndex
                    break
                }
            }

            if let contentEnd {
                let candidate = String(html[contentStart..<contentEnd])
                if best == nil || candidate.count > best!.count {
                    best = candidate
                }
            }
            cursor = scan
        }
        return best
    }

    private static func isTagBoundary(in text: String, after index: String.Index) -> Bool {
        guard index < text.endIndex else { return false }
        let ch = text[index]
        return ch == ">" || ch == "/" || ch.isWhitespace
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
        text = text.replacingOccurrences(
            of: "<br\\b[^>]*>", with: " ", options: [.regularExpression, .caseInsensitive]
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
        // Numeric entities first (supports both &#x...; and &#X...;).
        if let regex = try? NSRegularExpression(pattern: "&#([xX][0-9a-fA-F]+|\\d+);") {
            let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result))
            for match in matches.reversed() {
                guard let fullRange = Range(match.range, in: result),
                      let codeRange = Range(match.range(at: 1), in: result) else { continue }
                let code = String(result[codeRange])
                let lower = code.lowercased()
                let value: UInt32? = lower.hasPrefix("x")
                    ? UInt32(lower.dropFirst(), radix: 16)
                    : UInt32(lower)
                if let value, let scalar = Unicode.Scalar(value) {
                    result.replaceSubrange(fullRange, with: String(scalar))
                }
            }
        }
        // Decode named entities in deterministic order with `&amp;` LAST
        // so `&amp;lt;` becomes `&lt;` rather than double-decoding to `<`.
        let named: [(String, String)] = [
            ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&apos;", "'"), ("&nbsp;", " "),
            ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&rdquo;", "”"), ("&ldquo;", "“"),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"),
            ("&copy;", "©"), ("&reg;", "®"), ("&trade;", "™"),
            ("&amp;", "&"),
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement)
        }
        return result
    }
}
