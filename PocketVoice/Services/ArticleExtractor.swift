import Darwin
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
    /// Non-fatal problems the UI must surface (truncation, suspected
    /// partial/paywalled content, very little text found).
    var warnings: [String] = []
    var author: String? = nil
    var coverImageURL: URL? = nil
    var domain: String { sourceURL.host ?? sourceURL.absoluteString }

    /// The shared importer result type, so URL extraction surfaces
    /// warnings exactly like document/scan imports do.
    var importedText: ImportedText {
        ImportedText(
            title: title,
            text: text,
            sourceURL: sourceURL,
            warnings: warnings,
            author: author,
            coverImageURL: coverImageURL
        )
    }
}

/// Signals that a page is paywalled / registration-walled, detected from
/// the raw HTML (including JSON-LD in `<script>` tags) before any
/// stripping. Detection only ever routes the user to Safari Share or
/// manual paste — PocketVoice never tries to circumvent a paywall.
enum PaywallSignal: Hashable {
    /// Schema.org `isAccessibleForFree: false` in JSON-LD.
    case jsonLDNotFree
    /// Visible copy such as "Subscribe to continue reading".
    case markerPhrase
    /// A paywall/meter/regwall container by class or id.
    case container
}

enum PaywallDecision: Equatable {
    case none
    /// Some text was extracted, but it is probably only a preview.
    case partialWarning
    /// Only a preview (or nothing) is visible: refuse and explain.
    case blocked
}

enum ArticleExtractionError: LocalizedError {
    case invalidURL
    case insecureURL
    case network(String)
    case httpStatus(Int)
    case notHTML
    case tooLarge
    case tooLittleText
    /// The page is paywalled and only a preview is visible.
    case paywall
    /// HTTP 401/402/403: sign-in required, payment required, or the
    /// site blocked the request (paywall or bot protection).
    case accessBlocked(Int)

    /// True when the right next step is Safari Share / paste, not retry.
    var isPaywallRelated: Bool {
        switch self {
        case .paywall, .accessBlocked: return true
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "That doesn't look like a valid web address."
        case .insecureURL: return "Only https:// links can be extracted."
        case .network(let message): return "Couldn't fetch that page: \(message)"
        case .httpStatus(let code): return "That page returned HTTP \(code)."
        case .notHTML: return "That link isn't a web page Pocket Reader can read."
        case .tooLarge: return "That page is too large to extract."
        case .tooLittleText:
            return "Couldn't find readable article text on that page. It may need JavaScript — try opening it in Safari and using Share → Read with Pocket Reader, or paste the text instead."
        case .paywall:
            return "This article appears to be behind a paywall, so Pocket Reader could only see a preview. "
                + "Open it in Safari, sign in if you have a subscription, then use Share → Read with Pocket Reader — "
                + "or paste the article text here. Pocket Reader doesn't bypass paywalls."
        case .accessBlocked(let code):
            let reason = code == 401
                ? "requires sign-in"
                : (code == 402 ? "requires payment" : "blocked Pocket Reader's request — it may be paywalled or bot-protected")
            return "That site \(reason) (HTTP \(code)). "
                + "Open it in Safari, sign in if needed, then use Share → Read with Pocket Reader — "
                + "or paste the article text here."
        }
    }
}

/// Shared SSRF and transport guards for all user-triggered network fetches
/// (articles, feeds, and remote cover artwork).
enum NetworkSecurity {
    enum BoundedFetchError: Error {
        case invalidURL
        case insecureURL
        case httpStatus(Int)
        case disallowedMIME
        case tooLarge
        case cancelled
        case network(String)
    }

    static func strippingCredentials(from url: URL) -> URL {
        guard url.user != nil || url.password != nil,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }
        components.user = nil
        components.password = nil
        return components.url ?? url
    }

    static func sanitizedHTTPSURL(_ url: URL) -> URL? {
        let stripped = strippingCredentials(from: url)
        guard stripped.scheme?.lowercased() == "https",
              let host = stripped.host,
              !host.isEmpty,
              !isBlockedHost(host),
              stripped.port == nil || stripped.port == 443 else {
            return nil
        }
        return stripped
    }

    /// Form safe to persist/display: no userinfo, sensitive query
    /// items, or fragment (signed-URL tokens must not be stored).
    static func sanitizedStoredURL(_ url: URL) -> URL? {
        ClipboardSharePayload.sanitizedStoredURL(url)
    }

    private static func normalizeHost(_ rawHost: String) -> String {
        var host = rawHost
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if let zoneIndex = host.firstIndex(of: "%") {
            host = String(host[..<zoneIndex])
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        return host
    }

    final class HTTPSRedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let url = request.url,
                  url.scheme?.lowercased() == "https",
                  url.port == nil || url.port == 443,
                  let host = url.host,
                  !NetworkSecurity.isBlockedHost(host) else {
                completionHandler(nil)
                return
            }
            var sanitized = request
            if url.user != nil || url.password != nil {
                sanitized.url = NetworkSecurity.strippingCredentials(from: url)
                sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            DispatchQueue.global(qos: .utility).async {
                if NetworkSecurity.resolvesToBlockedAddress(host) {
                    completionHandler(nil)
                } else {
                    completionHandler(sanitized)
                }
            }
        }
    }

    private final class BoundedHTTPSLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let maxBytes: Int
        private let maxRedirects: Int
        private let allowedMIMEs: Set<String>?
        private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var buffer = Data()
        private var response: URLResponse?
        private var redirectCount = 0
        private var blockedRedirect = false
        private var cancelled = false
        private var finished = false

        init(
            maxBytes: Int,
            allowedMIMEs: Set<String>?,
            maxRedirects: Int = 10,
            continuation: CheckedContinuation<(Data, URLResponse), Error>
        ) {
            self.maxBytes = maxBytes
            self.allowedMIMEs = allowedMIMEs
            self.maxRedirects = maxRedirects
            self.continuation = continuation
        }

        func start(session: URLSession, request: URLRequest) {
            let dataTask = session.dataTask(with: request)
            lock.lock()
            self.session = session
            if cancelled || finished {
                lock.unlock()
                session.finishTasksAndInvalidate()
                finish(.failure(BoundedFetchError.cancelled))
                return
            }
            self.task = dataTask
            lock.unlock()
            dataTask.resume()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let currentTask = task
            lock.unlock()
            currentTask?.cancel()
            finish(.failure(BoundedFetchError.cancelled))
        }

        private func finish(_ result: Result<(Data, URLResponse), Error>) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            let cont = continuation
            continuation = nil
            let currentSession = session
            session = nil
            task = nil
            buffer = Data()
            response = nil
            lock.unlock()
            currentSession?.finishTasksAndInvalidate()
            cont?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            lock.lock()
            guard !finished, !cancelled else {
                lock.unlock()
                completionHandler(nil)
                return
            }
            redirectCount += 1
            let exceededRedirects = redirectCount > maxRedirects
            lock.unlock()

            guard !exceededRedirects,
                  let url = request.url,
                  url.scheme?.lowercased() == "https",
                  url.port == nil || url.port == 443,
                  let host = url.host,
                  !NetworkSecurity.isBlockedHost(host) else {
                lock.lock()
                blockedRedirect = true
                lock.unlock()
                completionHandler(nil)
                return
            }

            var sanitized = request
            if url.user != nil || url.password != nil {
                sanitized.url = NetworkSecurity.strippingCredentials(from: url)
                sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            }

            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self else {
                    completionHandler(nil)
                    return
                }
                if NetworkSecurity.resolvesToBlockedAddress(host) {
                    self.lock.lock()
                    self.blockedRedirect = true
                    self.lock.unlock()
                    completionHandler(nil)
                    return
                }
                self.lock.lock()
                let isDone = self.finished || self.cancelled
                self.lock.unlock()
                completionHandler(isDone ? nil : sanitized)
            }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            lock.lock()
            let wasBlocked = blockedRedirect
            let isDone = finished || cancelled
            lock.unlock()

            if isDone {
                completionHandler(.cancel)
                return
            }
            if wasBlocked {
                completionHandler(.cancel)
                finish(.failure(BoundedFetchError.invalidURL))
                return
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                completionHandler(.cancel)
                finish(.failure(BoundedFetchError.httpStatus(http.statusCode)))
                return
            }
            if let allowedMIMEs,
               let mime = response.mimeType?.lowercased(),
               !allowedMIMEs.contains(mime) {
                completionHandler(.cancel)
                finish(.failure(BoundedFetchError.disallowedMIME))
                return
            }
            if response.expectedContentLength > Int64(maxBytes) {
                completionHandler(.cancel)
                finish(.failure(BoundedFetchError.tooLarge))
                return
            }

            lock.lock()
            self.response = response
            if response.expectedContentLength > 0 {
                let reserve = min(maxBytes, Int(response.expectedContentLength))
                self.buffer.reserveCapacity(reserve)
            }
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            guard !finished, !cancelled else {
                lock.unlock()
                dataTask.cancel()
                return
            }
            if data.count > maxBytes - buffer.count {
                lock.unlock()
                dataTask.cancel()
                finish(.failure(BoundedFetchError.tooLarge))
                return
            }
            buffer.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                if (error as? URLError)?.code == .cancelled {
                    finish(.failure(BoundedFetchError.cancelled))
                } else {
                    finish(.failure(BoundedFetchError.network(error.localizedDescription)))
                }
                return
            }
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            let wasBlocked = blockedRedirect
            let collected = buffer
            let finalResponse = response
            lock.unlock()

            if wasBlocked {
                finish(.failure(BoundedFetchError.invalidURL))
                return
            }
            guard let finalResponse else {
                finish(.failure(BoundedFetchError.network("Empty response")))
                return
            }
            finish(.success((collected, finalResponse)))
        }
    }

    static func isBlockedHost(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost")
            || host.hasSuffix(".local") || host.hasSuffix(".internal") {
            return true
        }
        // Single-label and intranet suffixes resolve via search domains
        // / mDNS to LAN hosts; a public article/feed host is dotted.
        // (Literal IPs are handled below and contain dots/colons.)
        let intranetSuffixes = [".home.arpa", ".lan", ".corp", ".intranet",
                                ".localdomain", ".home", ".private", ".invalid",
                                ".example", ".test", ".onion"]
        if intranetSuffixes.contains(where: { host.hasSuffix($0) }) {
            return true
        }
        if !host.contains("."), !host.contains(":"),
           parseIPv4Bytes(host) == nil {
            return true
        }
        if host.contains("_") { return true }
        if let ipv4Bytes = parseIPv4Bytes(host) {
            return isBlockedIPv4Octets(ipv4Bytes[0], ipv4Bytes[1], ipv4Bytes[2], ipv4Bytes[3])
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, host, &ipv6) == 1 {
            let b = withUnsafeBytes(of: &ipv6) { Array($0) }
            if b.count == 16 {
                return isBlockedIPv6Bytes(b)
            }
        }
        // Catch hybrid IPv4-mapped/compatible IPv6 strings with non-canonical IPv4 tails
        // such as `::ffff:0177.0.0.1`, `::ffff:127.1`, or `::ffff:0x7f000001`.
        if let lastColon = host.lastIndex(of: ":") {
            let tail = String(host[host.index(after: lastColon)...])
            if let tailIPv4 = parseIPv4Bytes(tail) {
                let candidate = String(host[...lastColon]) + "0.0.0.0"
                var hybrid = in6_addr()
                if inet_pton(AF_INET6, candidate, &hybrid) == 1 {
                    var b = withUnsafeBytes(of: &hybrid) { Array($0) }
                    if b.count == 16 {
                        b[12] = tailIPv4[0]
                        b[13] = tailIPv4[1]
                        b[14] = tailIPv4[2]
                        b[15] = tailIPv4[3]
                        return isBlockedIPv6Bytes(b)
                    }
                }
            }
        }
        return false
    }

    /// Resolves `rawHost` via `getaddrinfo` and returns `true` if ANY resolved
    /// address falls in a loopback, private, link-local, CGNAT, multicast, or
    /// reserved range. Run off the main actor.
    static func resolvesToBlockedAddress(_ rawHost: String) -> Bool {
        let host = normalizeHost(rawHost)
        guard !host.isEmpty else { return true }
        if isBlockedHost(host) { return true }
        if parseIPv4Bytes(host) != nil { return false }
        var literalV6 = in6_addr()
        if inet_pton(AF_INET6, host, &literalV6) == 1 { return false }

        // Fail closed: a resolution error, timeout, or empty answer
        // blocks the fetch. (Residual risk: URLSession re-resolves at
        // connect time and offers no IP pinning, so TTL-0 rebinding
        // between this check and connect cannot be fully eliminated
        // without a custom transport; redirect re-checks + HTTPS +
        // port-443-only narrow it. Documented in the Area 5 PR.)
        guard let addresses = resolveAddresses(host, timeout: 5),
              !addresses.isEmpty else {
            return true
        }
        for bytes in addresses {
            if bytes.count == 4,
               isBlockedIPv4Octets(bytes[0], bytes[1], bytes[2], bytes[3]) {
                return true
            }
            if bytes.count == 16, isBlockedIPv6Bytes(bytes) {
                return true
            }
        }
        return false
    }

    /// `getaddrinfo` with a hard timeout. The lookup itself cannot be
    /// cancelled; on timeout the caller unblocks (fail-closed) and the
    /// detached lookup finishes into a discarded box.
    private static func resolveAddresses(
        _ host: String, timeout: TimeInterval
    ) -> [[UInt8]]? {
        final class Box: @unchecked Sendable {
            var value: [[UInt8]]?
            let lock = NSLock()
        }
        let box = Box()
        let semaphore = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            var hints = addrinfo()
            hints.ai_family = AF_UNSPEC
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo(host, nil, &hints, &result)
            var addresses: [[UInt8]] = []
            if status == 0, let result {
                var pointer: UnsafeMutablePointer<addrinfo>? = result
                while let info = pointer {
                    if let sa = info.pointee.ai_addr {
                        if info.pointee.ai_family == AF_INET,
                           info.pointee.ai_addrlen >= MemoryLayout<sockaddr_in>.size {
                            var addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                                $0.pointee.sin_addr
                            }
                            addresses.append(withUnsafeBytes(of: &addr) { Array($0) })
                        } else if info.pointee.ai_family == AF_INET6,
                                  info.pointee.ai_addrlen >= MemoryLayout<sockaddr_in6>.size {
                            var addr6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                                $0.pointee.sin6_addr
                            }
                            addresses.append(withUnsafeBytes(of: &addr6) { Array($0) })
                        }
                    }
                    pointer = info.pointee.ai_next
                }
                freeaddrinfo(result)
            }
            box.lock.lock()
            box.value = status == 0 ? addresses : nil
            box.lock.unlock()
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else {
            return nil
        }
        box.lock.lock()
        defer { box.lock.unlock() }
        return box.value
    }

    static func resolvesToBlockedAddressAsync(_ rawHost: String) async -> Bool {
        await Task.detached(priority: .utility) {
            resolvesToBlockedAddress(rawHost)
        }.value
    }

    private static func parseIPv4Bytes(_ host: String) -> [UInt8]? {
        var ipv4 = in_addr()
        if inet_pton(AF_INET, host, &ipv4) == 1 {
            let b = withUnsafeBytes(of: &ipv4) { Array($0) }
            if b.count == 4 { return b }
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var values: [UInt64] = []
        values.reserveCapacity(parts.count)
        for part in parts {
            guard let parsed = parseIPv4Component(part) else { return nil }
            values.append(parsed)
        }
        switch values.count {
        case 1:
            let a = values[0]
            guard a <= 0xFFFF_FFFF else { return nil }
            return [
                UInt8((a >> 24) & 0xFF),
                UInt8((a >> 16) & 0xFF),
                UInt8((a >> 8) & 0xFF),
                UInt8(a & 0xFF),
            ]
        case 2:
            let (a, b) = (values[0], values[1])
            guard a <= 0xFF, b <= 0x00FF_FFFF else { return nil }
            return [
                UInt8(a),
                UInt8((b >> 16) & 0xFF),
                UInt8((b >> 8) & 0xFF),
                UInt8(b & 0xFF),
            ]
        case 3:
            let (a, b, c) = (values[0], values[1], values[2])
            guard a <= 0xFF, b <= 0xFF, c <= 0xFFFF else { return nil }
            return [
                UInt8(a),
                UInt8(b),
                UInt8((c >> 8) & 0xFF),
                UInt8(c & 0xFF),
            ]
        default:
            guard values.allSatisfy({ $0 <= 0xFF }) else { return nil }
            return values.map(UInt8.init)
        }
    }

    private static func parseIPv4Component(_ raw: Substring) -> UInt64? {
        guard !raw.isEmpty else { return nil }
        if raw.hasPrefix("0x") || raw.hasPrefix("0X") {
            let hex = raw.dropFirst(2)
            guard !hex.isEmpty, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            return UInt64(hex, radix: 16)
        }
        if raw.count > 1, raw.hasPrefix("0") {
            guard raw.allSatisfy({ $0 >= "0" && $0 <= "7" }) else { return nil }
            return UInt64(raw, radix: 8)
        }
        guard raw.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return UInt64(raw, radix: 10)
    }

    private static func isBlockedIPv4Octets(
        _ first: UInt8,
        _ second: UInt8,
        _ third: UInt8,
        _ fourth: UInt8
    ) -> Bool {
        _ = fourth
        if first == 0 || first == 10 || first == 127 { return true }
        if first == 100 && (64...127).contains(second) { return true }
        if first == 169 && second == 254 { return true }
        if first == 172 && (16...31).contains(second) { return true }
        if first == 192 && second == 0 && third == 0 { return true }
        if first == 192 && second == 0 && third == 2 { return true } // TEST-NET-1
        if first == 192 && second == 31 && third == 196 { return true } // AS112
        if first == 192 && second == 52 && third == 193 { return true } // AMT
        if first == 192 && second == 88 && third == 99 { return true } // 6to4 relay (deprecated)
        if first == 192 && second == 168 { return true }
        if first == 192 && second == 175 && third == 48 { return true } // direct delegation
        if first == 198 && (18...19).contains(second) { return true }
        if first == 198 && second == 51 && third == 100 { return true } // TEST-NET-2
        if first == 203 && second == 0 && third == 113 { return true } // TEST-NET-3
        if first >= 224 { return true } // multicast (224–239) and reserved/broadcast (240–255)
        return false
    }

    private static func isBlockedIPv6Bytes(_ b: [UInt8]) -> Bool {
        let isAllZero = b.allSatisfy { $0 == 0 }
        let isLoopback = b[0..<15].allSatisfy { $0 == 0 } && b[15] == 1
        if isAllZero || isLoopback { return true }
        if (b[0] & 0xFE) == 0xFC { return true } // fc00::/7 ULA
        if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 { return true } // fe80::/10 link-local
        if b[0] == 0xFE && (b[1] & 0xC0) == 0xC0 { return true } // fec0::/10 deprecated site-local
        if b[0] == 0xFF { return true } // ff00::/8 multicast
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xFF && b[11] == 0xFF {
            return isBlockedIPv4Octets(b[12], b[13], b[14], b[15]) // ::ffff:0:0/96
        }
        if b[0..<12].allSatisfy({ $0 == 0 }) {
            return isBlockedIPv4Octets(b[12], b[13], b[14], b[15]) // deprecated IPv4-compatible ::/96
        }
        if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B {
            if b[4..<12].allSatisfy({ $0 == 0 }) {
                return isBlockedIPv4Octets(b[12], b[13], b[14], b[15]) // NAT64 64:ff9b::/96
            }
            if b[4] == 0x00 && b[5] == 0x01 {
                return true // local-use NAT64 64:ff9b:1::/48
            }
        }
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8 {
            return true // 2001:db8::/32 documentation
        }
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x02 {
            return true // 2001:2::/48 benchmarking
        }
        if b[0] == 0x20 && b[1] == 0x01 && (b[2] & 0xF0) == 0x10 {
            return true // 2001:10::/28 ORCHID (deprecated)
        }
        if b[0] == 0x20 && b[1] == 0x01 && (b[2] & 0xF0) == 0x20 {
            return true // 2001:20::/28 ORCHIDv2
        }
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00 {
            // Teredo 2001::/32: server IPv4 in bytes 4-7, client IPv4
            // XOR-obfuscated in bytes 12-15. Block if either is blocked.
            let client: [UInt8] = [b[12] ^ 0xFF, b[13] ^ 0xFF, b[14] ^ 0xFF, b[15] ^ 0xFF]
            return isBlockedIPv4Octets(b[4], b[5], b[6], b[7])
                || isBlockedIPv4Octets(client[0], client[1], client[2], client[3])
        }
        if b[0] == 0x3F && b[1] == 0xFF && (b[2] & 0xF0) == 0x00 {
            return true // 3fff::/20 documentation
        }
        if b[0] == 0x5F && b[1] == 0x00 {
            return true // 5f00::/16 SRv6 SIDs
        }
        if b[0] == 0x20 && b[1] == 0x02 {
            return isBlockedIPv4Octets(b[2], b[3], b[4], b[5]) // 6to4 embedded IPv4
        }
        return false
    }

    static func fetchBoundedHTTPS(
        from url: URL,
        maxBytes: Int,
        requestTimeout: TimeInterval = 20,
        resourceTimeout: TimeInterval = 60,
        headers: [String: String] = [:],
        allowedMIMEs: Set<String>? = nil
    ) async throws -> (Data, URLResponse) {
        let stripped = strippingCredentials(from: url)
        guard let scheme = stripped.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw BoundedFetchError.invalidURL
        }
        guard scheme == "https" else {
            throw BoundedFetchError.insecureURL
        }
        guard let host = stripped.host, !isBlockedHost(host),
              stripped.port == nil || stripped.port == 443 else {
            throw BoundedFetchError.invalidURL
        }
        if await resolvesToBlockedAddressAsync(host) {
            throw BoundedFetchError.invalidURL
        }
        try Task.checkCancellation()

        var request = URLRequest(url: stripped, timeoutInterval: requestTimeout)
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = requestTimeout
        config.timeoutIntervalForResource = max(requestTimeout, resourceTimeout)

        final class LoaderBox: @unchecked Sendable {
            private let lock = NSLock()
            private var loader: BoundedHTTPSLoader?
            private var cancelled = false

            func install(_ loader: BoundedHTTPSLoader) -> Bool {
                lock.lock()
                if cancelled {
                    lock.unlock()
                    return false
                }
                self.loader = loader
                lock.unlock()
                return true
            }

            func cancel() {
                lock.lock()
                cancelled = true
                let current = loader
                lock.unlock()
                current?.cancel()
            }
        }

        let box = LoaderBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let loader = BoundedHTTPSLoader(
                    maxBytes: maxBytes,
                    allowedMIMEs: allowedMIMEs,
                    continuation: continuation
                )
                guard box.install(loader), !Task.isCancelled else {
                    loader.cancel()
                    return
                }
                let session = URLSession(configuration: config, delegate: loader, delegateQueue: nil)
                loader.start(session: session, request: request)
            }
        } onCancel: {
            box.cancel()
        }
    }

    static func fetchBoundedHTTPSData(
        from url: URL,
        maxBytes: Int,
        timeout: TimeInterval = 12,
        userAgent: String = "PocketReader/1.0"
    ) async -> Data? {
        do {
            let (data, _) = try await fetchBoundedHTTPS(
                from: url,
                maxBytes: maxBytes,
                requestTimeout: timeout,
                resourceTimeout: max(timeout, 20),
                headers: ["User-Agent": userAgent]
            )
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }
}

private typealias RedirectGuardDelegate = NetworkSecurity.HTTPSRedirectGuard

enum ArticleExtractor {
    /// Hard cap on extracted characters handed to the speech pipeline.
    static let maxCharacters = 60_000
    /// Hard safety ceiling for raw web extraction; texts above `maxCharacters`
    /// are automatically split into book chapters by `ImportCoordinator`.
    static let maxArticleCharacters = 2_000_000
    private static let maxResponseBytes = 5_000_000
    private static let minimumTextCharacters = 200

    /// Returns the URL when `text` is a single http(s) URL and nothing else.
    static func looksLikeSingleURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: { $0.isWhitespace }),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    static func isBlockedHost(_ rawHost: String) -> Bool {
        NetworkSecurity.isBlockedHost(rawHost)
    }

    static func extract(from url: URL) async throws -> ExtractedArticle {
        let safeURL = NetworkSecurity.strippingCredentials(from: url)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await NetworkSecurity.fetchBoundedHTTPS(
                from: safeURL,
                maxBytes: maxResponseBytes,
                requestTimeout: 20,
                resourceTimeout: 60,
                headers: [
                    "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) "
                        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
                    "Accept": "text/html,application/xhtml+xml",
                ],
                allowedMIMEs: ["text/html", "application/xhtml+xml"]
            )
        } catch let error as NetworkSecurity.BoundedFetchError {
            switch error {
            case .invalidURL:
                throw ArticleExtractionError.invalidURL
            case .insecureURL:
                throw ArticleExtractionError.insecureURL
            case .httpStatus(let code):
                throw Self.error(forHTTPStatus: code)
            case .disallowedMIME:
                throw ArticleExtractionError.notHTML
            case .tooLarge:
                throw ArticleExtractionError.tooLarge
            case .cancelled:
                throw CancellationError()
            case .network(let message):
                throw ArticleExtractionError.network(message)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ArticleExtractionError.network(error.localizedDescription)
        }

        let encodingName = response.textEncodingName
        let finalSourceURL = NetworkSecurity.strippingCredentials(from: response.url ?? safeURL)
        return try await Task.detached(priority: .userInitiated) {
            guard let html = decodeHTML(data: data, encodingName: encodingName) else {
                throw ArticleExtractionError.notHTML
            }
            return try parse(html: html, sourceURL: finalSourceURL)
        }.value
    }

    private static func decodeHTML(data: Data, encodingName: String?) -> String? {
        if let encodingName {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(encodingName as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
                if let decoded = String(data: data, encoding: encoding) { return decoded }
            }
        }
        if data.count >= 2 {
            let first = data[data.startIndex]
            let second = data[data.index(after: data.startIndex)]
            if (first == 0xFF && second == 0xFE) || (first == 0xFE && second == 0xFF) {
                if let decoded = String(data: data, encoding: .utf16) { return decoded }
            }
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1)
    }

    // MARK: - Parsing (internal so it stays unit-testable without network)

    static func parse(html: String, sourceURL: URL) throws -> ExtractedArticle {
        let sourceURL = NetworkSecurity.strippingCredentials(from: sourceURL)
        var strippedForTitle = replacing(#"<!--[\s\S]*?-->"#, in: html, with: " ")
        strippedForTitle = removingBlocks(tags: ["script", "style", "noscript", "svg", "iframe", "template"], from: strippedForTitle)
        strippedForTitle = removingHiddenElements(from: strippedForTitle)
        let title = extractTitle(from: strippedForTitle)
        let cleaned = removingBlocks(tags: ["nav", "footer", "aside", "form", "button",
                                            "select", "textarea", "dialog", "figure"],
                                     from: strippedForTitle)

        // Prefer the best-scoring <article>/<main>/[role=main] candidate;
        // fall back to <body> when none holds enough real content (listing
        // pages, docs, blogs without semantic markup).
        let body = innerHTML(tag: "body", in: cleaned).first ?? cleaned
        var scope = body
        var bestScore = 0.0
        // Cap + de-duplicate candidates: nested article/main wrappers
        // otherwise re-prepare/re-score the same bytes O(n^2) times.
        var seenCandidates = Set<Int>()
        let candidates = contentCandidates(in: cleaned)
            .filter { seenCandidates.insert($0.hashValue).inserted }
            .prefix(8)
        for candidate in candidates {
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
        let joined = blocks.joined(separator: "\n\n")
        let text = String(joined.prefix(maxArticleCharacters))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Paywall assessment runs on the original HTML: JSON-LD lives in
        // <script> tags that extraction strips, and the paywall copy is
        // itself boilerplate that gets removed from the article text.
        let signals = paywallSignals(in: html)
        let decision = paywallDecision(signals: signals, extractedCharacterCount: text.count)
        if decision == .blocked {
            throw ArticleExtractionError.paywall
        }
        guard text.count >= minimumTextCharacters else {
            // Little/no text plus any paywall signal is a paywall, not a
            // generic extraction failure — say so, with the Safari route.
            throw signals.isEmpty
                ? ArticleExtractionError.tooLittleText
                : ArticleExtractionError.paywall
        }

        var warnings: [String] = []
        if decision == .partialWarning {
            warnings.append(
                "This page appears to be paywalled, so this may only be part of the article. "
                + "For the full text, open it in Safari and use Share → Read with Pocket Reader, or paste the text."
            )
        }
        if joined.count > maxArticleCharacters {
            warnings.append(
                "Article text was shortened to \(maxArticleCharacters.formatted()) characters."
            )
        }
        if text.count < 600 {
            warnings.append(
                "Only a short amount of text was found on that page, so it may be incomplete."
            )
        }
        let meta = CoverArt.articleMetadata(from: html, sourceURL: sourceURL)
        return ExtractedArticle(
            title: title,
            text: text,
            sourceURL: sourceURL,
            warnings: warnings,
            author: meta.author,
            coverImageURL: meta.coverImageURL
        )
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
        // Any element with role="main" (usually a <div>), extracted
        // with balanced nesting for its own tag name: a non-greedy
        // regex stops at the first inner </div> and silently drops
        // the rest of the article.
        let openingPattern = #"<(\w+)\b(?:[^>"']|"[^"]*"|'[^']*')*>"#
        guard let regex = try? NSRegularExpression(
            pattern: openingPattern, options: [.caseInsensitive]) else { return candidates }
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let tagRange = Range(match.range, in: html),
                  let nameRange = Range(match.range(at: 1), in: html) else { continue }
            let openingTag = String(html[tagRange])
            guard !openingTag.hasSuffix("/>"),
                  openingTag.range(
                    of: #"\brole\s*=\s*[\"']main[\"']"#,
                    options: [.regularExpression, .caseInsensitive]) != nil,
                  let inner = balancedInnerHTML(
                    tag: String(html[nameRange]),
                    openingTagEnd: tagRange.upperBound,
                    in: html)
            else { continue }
            candidates.append(inner)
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
            // Recurse into blockquotes containing paragraphs so quoted <p>s aren't lost.
            if tag == "blockquote", inner.range(of: #"<p\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                for nested in extractBlocks(from: inner, title: title) {
                    let key = nested.text.lowercased().filter { $0.isLetter || $0.isNumber }
                    if seen.insert(key).inserted {
                        blocks.append(nested)
                    }
                }
                continue
            }
            let rawText = plainText(fromHTMLFragment: inner)
            guard !rawText.isEmpty, !isBoilerplateLine(rawText) else { continue }
            if let title, rawText.caseInsensitiveCompare(title) == .orderedSame { continue }

            // Keep original structure as markdown-style markers the
            // reader renders (heading/list/quote) and speech strips.
            let text: String
            switch tag {
            case "h1": text = "# " + rawText
            case "h2": text = "## " + rawText
            case "h3", "h4", "h5", "h6": text = "### " + rawText
            case "li": text = "• " + rawText
            case "blockquote": text = "> " + rawText
            default: text = rawText
            }

            let density = linkDensity(of: inner, totalText: rawText)
            let length = rawText.count
            let keep: Bool
            switch tag {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                keep = (3...200).contains(length) && density < 0.6
            case "li":
                keep = length >= 20 && density < 0.6
            case "blockquote", "pre":
                keep = length >= 30 && density < 0.5
            default: // p
                let sentenceLike = rawText.contains(where: { ".!?…".contains($0) })
                keep = density < 0.5 && (length >= 50 || (length >= 30 && sentenceLike))
            }
            guard keep else { continue }

            let key = text.lowercased().filter { $0.isLetter || $0.isNumber }
            guard seen.insert(key).inserted else { continue }
            if let last = blocks.last {
                let lastLower = last.text.lowercased()
                let textLower = text.lowercased()
                let ratio = Double(min(lastLower.count, textLower.count)) / Double(max(1, max(lastLower.count, textLower.count)))
                if ratio > 0.8 && (lastLower.contains(textLower) || textLower.contains(lastLower)) {
                    continue
                }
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

    // MARK: - Paywall detection (pure, unit-testable)

    /// Maps an HTTP status to the error the UI should show. 401/402/403
    /// are access/paywall problems with a Safari-Share remedy, distinct
    /// from generic fetch failures (404, 500, ...).
    static func error(forHTTPStatus code: Int) -> ArticleExtractionError {
        switch code {
        case 401, 402, 403: return .accessBlocked(code)
        default: return .httpStatus(code)
        }
    }

    static func paywallSignals(in html: String) -> Set<PaywallSignal> {
        var signals: Set<PaywallSignal> = []
        let lower = html.lowercased()
        // Schema.org JSON-LD: "isAccessibleForFree": false (bool or string).
        if lower.range(
            of: #""isaccessibleforfree"\s*:\s*(false|"false"|'false')"#,
            options: .regularExpression) != nil {
            signals.insert(.jsonLDNotFree)
        }
        let visibleHTML = replacing(
            #"<!--[\s\S]*?-->"#,
            in: removingBlocks(tags: ["script", "style"], from: html),
            with: ""
        ).lowercased()
        let phrases = [
            "subscribe to continue reading", "subscribe to read this",
            "subscribe to continue", "this article is for subscribers",
            "this content is for subscribers", "for subscribers only",
            "already a subscriber", "sign in to continue reading",
            "log in to continue reading", "create a free account to continue",
            "you've reached your limit", "you have reached your article limit",
            "remaining free articles", "subscribe for unlimited access",
            "to continue reading, subscribe", "continue reading with a subscription",
        ]
        if phrases.contains(where: { visibleHTML.contains($0) }) {
            signals.insert(.markerPhrase)
        }
        if visibleHTML.range(
            of: #"(?:class|id)\s*=\s*["'][^"']*(paywall|metered-content|subscriber-only|subscription-wall|regwall|article-meter)[^"']*["']"#,
            options: .regularExpression) != nil {
            signals.insert(.container)
        }
        return signals
    }

    /// Decides, from the signals and how much text was actually
    /// extracted, whether to refuse, warn about a partial preview, or
    /// stay quiet. A long extraction with a stray subscribe banner in
    /// the footer is not treated as paywalled.
    static func paywallDecision(
        signals: Set<PaywallSignal>,
        extractedCharacterCount: Int
    ) -> PaywallDecision {
        if signals.contains(.jsonLDNotFree) {
            // The publisher declares the article is not free. A short
            // extraction is just the preview; a long one may still be
            // partial, so warn rather than refuse.
            return extractedCharacterCount < 1_500 ? .blocked : .partialWarning
        }
        if signals.contains(.markerPhrase) {
            if extractedCharacterCount < 800 { return .blocked }
            return extractedCharacterCount < 4_000 ? .partialWarning : .none
        }
        if signals.contains(.container) {
            return extractedCharacterCount < 1_200 ? .partialWarning : .none
        }
        return .none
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

    /// Inner HTML of every `<tag>…</tag>` element, outermost and
    /// nested alike. Each element is matched by walking balanced
    /// open/close depth for `tag`, so a nested `<article>` (or a
    /// `<div>` inside `<div role="main">`, via the caller above)
    /// does not truncate the outer element at the first inner
    /// closing tag the way a non-greedy regex does.
    private static func innerHTML(tag: String, in html: String) -> [String] {
        let openingPattern = #"<\s*"# + NSRegularExpression.escapedPattern(for: tag)
            + #"\b(?:[^>"']|"[^"]*"|'[^']*')*>"#
        guard let regex = try? NSRegularExpression(
            pattern: openingPattern, options: [.caseInsensitive]) else { return [] }
        var results: [String] = []
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let tagRange = Range(match.range, in: html),
                  !html[tagRange].hasSuffix("/>"),
                  let inner = balancedInnerHTML(
                    tag: tag, openingTagEnd: tagRange.upperBound, in: html)
            else { continue }
            results.append(inner)
        }
        return results
    }

    /// The content between an already-matched opening tag (ending at
    /// `openingTagEnd`) and its matching close tag, counting nested
    /// elements of the same name. Self-closing tags don't change the
    /// depth; an element with no matching close yields nil.
    private static func balancedInnerHTML(
        tag: String, openingTagEnd: String.Index, in html: String
    ) -> String? {
        let pattern = #"<\s*(/?)\s*"# + NSRegularExpression.escapedPattern(for: tag)
            + #"\b(?:[^>"']|"[^"]*"|'[^']*')*>"#
        guard let regex = try? NSRegularExpression(
            pattern: pattern, options: [.caseInsensitive]) else { return nil }
        var depth = 1
        let searchRange = NSRange(openingTagEnd..., in: html)
        for match in regex.matches(in: html, range: searchRange) {
            guard let tagRange = Range(match.range, in: html) else { continue }
            let isClosing = Range(match.range(at: 1), in: html)
                .map { !html[$0].isEmpty } ?? false
            if isClosing {
                depth -= 1
                if depth == 0 {
                    return String(html[openingTagEnd..<tagRange.lowerBound])
                }
            } else if !html[tagRange].hasSuffix("/>") {
                depth += 1
            }
        }
        return nil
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
            #"<meta[^>]+property\s*=\s*["']og:title["'][^>]+content\s*=\s*"([^"]+)""#,
            #"<meta[^>]+property\s*=\s*["']og:title["'][^>]+content\s*=\s*'([^']+)'"#,
            #"<meta[^>]+content\s*=\s*"([^"]+)"[^>]+property\s*=\s*["']og:title["']"#,
            #"<meta[^>]+content\s*=\s*'([^']+)'[^>]+property\s*=\s*["']og:title["']"#,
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
        return String(cleaned.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
    }

    /// Drops subtrees a browser would not show (`display:none`,
    /// `visibility:hidden`, `aria-hidden="true"`, `hidden` attribute).
    /// Hidden text is how paywalled full text ships in page source;
    /// extracting it would circumvent the paywall the UI promises not
    /// to bypass. Iterative regex removal, bounded passes.
    private static func removingHiddenElements(from html: String) -> String {
        let pattern = #"<(div|section|article|main|span|p|li|ul|ol|table|aside|figure|blockquote|h[1-6])\b[^>]*(?:\bhidden\b(?!\s*=\s*["']false)|aria-hidden\s*=\s*["']true["']|style\s*=\s*["'][^"']*(?:display\s*:\s*none|visibility\s*:\s*hidden)[^"']*["'])[^>]*>[\s\S]*?</\1\s*>"#
        var result = html
        for _ in 0..<4 {
            let next = replacing(pattern, in: result, with: "\n\n")
            if next == result { break }
            result = next
        }
        return result
    }

    private static func replacing(_ pattern: String, in string: String,
                                  with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return string }
        return regex.stringByReplacingMatches(
            in: string, range: NSRange(string.startIndex..., in: string), withTemplate: template)
    }

    private static func decodeEntities(_ string: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"&(?:([a-zA-Z]+)|#(\d+)|#x([0-9a-fA-F]+));"#) else {
            return string
        }
        let named: [String: String] = [
            "nbsp": " ", "amp": "&", "lt": "<", "gt": ">",
            "quot": "\"", "apos": "'", "rsquo": "'",
            "lsquo": "'", "rdquo": "\"", "ldquo": "\"",
            "mdash": "—", "ndash": "–", "hellip": "…",
            "copy": "©", "reg": "®", "trade": "™",
        ]
        var result = ""
        result.reserveCapacity(string.count)
        var cursor = string.startIndex
        for match in regex.matches(in: string, range: NSRange(string.startIndex..., in: string)) {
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
}

extension ArticleExtractor {
    /// Call-site compatible form: true when `text` is a single URL.
    static func looksLikeSingleURL(_ text: String) -> Bool {
        validatedURL(from: text) != nil
    }

    /// Call-site compatible form taking the raw user-entered string.
    static func extract(from raw: String) async throws -> ExtractedArticle {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased().hasPrefix("http://") {
            throw ArticleExtractionError.insecureURL
        }
        guard let url = validatedURL(from: trimmed) else {
            throw ArticleExtractionError.invalidURL
        }
        return try await extract(from: url)
    }

    /// `ImportedText` form of URL extraction, warnings included.
    static func extractImportedText(from raw: String) async throws -> ImportedText {
        try await extract(from: raw).importedText
    }

    static func extractImportedText(from url: URL) async throws -> ImportedText {
        try await extract(from: url).importedText
    }

    static func validatedURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace }) else { return nil }
        let lowerTrimmed = trimmed.lowercased()
        let hasExplicitScheme = lowerTrimmed.hasPrefix("https://") || lowerTrimmed.hasPrefix("http://")
        if !hasExplicitScheme {
            // Reject explicit non-HTTP schemes (mailto:, tel:, javascript:, etc.).
            let beforeSlash = trimmed.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
            if let colonIndex = beforeSlash.firstIndex(of: ":") {
                let afterColon = beforeSlash[beforeSlash.index(after: colonIndex)...]
                let isNumericPort = !afterColon.isEmpty && afterColon.allSatisfy(\.isASCII) && afterColon.allSatisfy(\.isNumber)
                if !isNumericPort { return nil }
            }
        }
        let candidate = hasExplicitScheme ? trimmed : "https://" + trimmed
        guard let url = URL(string: candidate),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              url.user == nil,
              url.password == nil,
              let host = url.host,
              url.port == nil || url.port == 443,
              !isBlockedHost(host) else { return nil }
        if !hasExplicitScheme {
            let parts = host.split(separator: ".")
            guard parts.count >= 2, let rawTLD = parts.last, rawTLD.count >= 2 else {
                return nil
            }
            let tld = rawTLD.lowercased()
            guard tld.allSatisfy({ $0.isASCII && $0.isLowercase }) else {
                return nil
            }
            let commonTLDs: Set<String> = ["com", "org", "net", "io", "dev", "app", "co", "edu", "gov", "uk", "de", "fr", "in", "ai", "me", "info", "blog", "news", "substack"]
            guard trimmed.contains("/") || host.lowercased().hasPrefix("www.") || commonTLDs.contains(tld) else {
                return nil
            }
        }
        return url
    }
}
