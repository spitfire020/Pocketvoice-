import Foundation
import UIKit
import UniformTypeIdentifiers

/// Clipboard handoff payload between the Share Extension and the app,
/// used when free-signing installs don't provision the App Group.
///
/// The payload keeps the long-standing `PocketVoiceShare:v1` marker as
/// its plain-text form, and is also written under a PocketVoice-specific
/// pasteboard type. That custom type is what lets the app recognise —
/// from `UIPasteboard.types` alone, without reading any content — that
/// the clipboard holds a PocketVoice share. Reading another app's
/// clipboard content is what triggers the iOS paste prompt, so on
/// activation the app must never read first and check the marker after:
/// it gates on the custom type (plus `detectPatterns` for probable web
/// URLs) and only then reads. Unrelated copies are never read.
///
/// Payloads expire: the writer sets a pasteboard expiration date and
/// `localOnly` (no Universal Clipboard sync of article text), and the
/// payload itself carries an `Expires:` header the parser enforces, so
/// a stale share is not imported long after the fact. Expiry is capped
/// at `timeToLive` (+ slack for clock skew) from parse time: a forged
/// far-future `Expires:` is rejected, not honoured. Legacy payloads
/// without an `Expires:` header still parse for compatibility, but the
/// app's consume path requires a fresh expiry before importing.
struct ClipboardSharePayload: Equatable {
    static let marker = "PocketVoiceShare:v1"
    /// Pasteboard type only PocketVoice writes; its presence is the
    /// no-read signal that a share payload is waiting.
    static let pasteboardType = "com.vignesh.pocketvoice.share-payload"
    /// How long a copied share stays importable.
    static let timeToLive: TimeInterval = 30 * 60
    /// Clock-skew allowance when validating a payload's expiry.
    static let expirySlack: TimeInterval = 5 * 60
    static let maxTitleCharacters = 200
    static let maxSourceURLCharacters = 2_048

    var title: String?
    var sourceURL: String?
    var body: String
    var expiresAt: Date?

    var isExpired: Bool { isExpired(at: Date()) }

    func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return true }
        return expiresAt <= now
            || expiresAt > now.addingTimeInterval(Self.timeToLive + Self.expirySlack)
    }

    /// True when the body is a single http(s) URL to extract, rather
    /// than article text to speak directly.
    var isURLBody: Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains(where: { $0.isWhitespace }),
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return false
        }
        return true
    }

    /// Serialises with an expiry `timeToLive` from `now` unless an
    /// explicit `expiresAt` is already set.
    func encodedString(now: Date = Date()) -> String {
        var payload = Self.marker + "\n"
        if let title = Self.sanitisedHeaderValue(title) {
            payload += "Title: \(title)\n"
        }
        if let sourceURL = Self.sanitisedURLHeader(sourceURL) {
            payload += "URL: \(sourceURL)\n"
        }
        let requested = expiresAt ?? now.addingTimeInterval(Self.timeToLive)
        let expiry = min(requested, now.addingTimeInterval(Self.timeToLive))
        payload += "Expires: \(Int64(expiry.timeIntervalSince1970))\n"
        payload += "---\n" + String(body.prefix(Self.maxBodyCharacters))
        return payload
    }

    private static func sanitisedHeaderValue(_ value: String?, maxCharacters: Int = maxTitleCharacters) -> String? {
        guard let value else { return nil }
        let cleaned = value
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(maxCharacters))
    }

    private static func sanitisedURLHeader(_ value: String?) -> String? {
        guard let cleaned = sanitisedHeaderValue(value, maxCharacters: maxSourceURLCharacters),
              cleaned.count <= maxSourceURLCharacters,
              let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            return nil
        }
        return strippingCredentials(from: url).absoluteString
    }

    static func strippingCredentials(from url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user != nil || components.password != nil else {
            return url
        }
        components.user = nil
        components.password = nil
        return components.url ?? url
    }

    enum ParseResult: Equatable {
        case valid(ClipboardSharePayload)
        /// A PocketVoice payload whose expiry has passed.
        case expired
        /// Marker present but no usable body.
        case empty
        /// Not a PocketVoice payload at all.
        case notSharePayload
    }

    static let maxBodyCharacters = 2_000_000

    static func parse(_ raw: String, now: Date = Date()) -> ParseResult {
        // Stricter rules aligned with PR #104 (keep these at merge):
        // marker is a whole first line, duplicate/unknown headers are
        // rejected outright, expiry is required, body is capped.
        guard raw == marker || raw.hasPrefix(marker + "\n") else {
            return .notSharePayload
        }
        guard raw.count <= maxBodyCharacters + 4_096 else { return .expired }
        var title: String?
        var sourceURL: String?
        var expiresAt: Date?
        guard let separator = raw.range(of: "\n---\n") else {
            return .expired
        }
        let header = String(raw[..<separator.lowerBound])
        let body = String(raw[separator.upperBound...])
        var seenHeaders = Set<String>()
        for line in header.split(separator: "\n").dropFirst() {
            let key: String
            if line.hasPrefix("Title: ") {
                key = "title"
                title = sanitisedHeaderValue(String(line.dropFirst("Title: ".count)))
            } else if line.hasPrefix("URL: ") {
                key = "url"
                sourceURL = Self.sanitisedURLHeader(String(line.dropFirst("URL: ".count)))
            } else if line.hasPrefix("Expires: ") {
                key = "expires"
                let rawExpiry = String(line.dropFirst("Expires: ".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard let seconds = TimeInterval(rawExpiry),
                      seconds.isFinite,
                      seconds > 0,
                      seconds <= now.addingTimeInterval(Self.timeToLive + Self.expirySlack)
                          .timeIntervalSince1970 else {
                    return .expired
                }
                expiresAt = Date(timeIntervalSince1970: seconds)
            } else {
                return .expired
            }
            guard seenHeaders.insert(key).inserted else { return .expired }
        }
        guard expiresAt != nil else { return .expired }
        let payload = ClipboardSharePayload(
            title: title, sourceURL: sourceURL, body: body, expiresAt: expiresAt
        )
        if payload.isExpired(at: now) { return .expired }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .empty
        }
        return .valid(payload)
    }

    // MARK: - Pasteboard writing (Share Extension + manual re-copy)

    /// Writes the payload under both the PocketVoice type (the app's
    /// no-read detection signal) and plain text (the marker form, for
    /// manual paste), expiring after `timeToLive` and never syncing
    /// to other devices via Universal Clipboard.
    /// - Parameter plainTextOverride: when the user enabled
    ///   auto-copy-shared-text, the plain-text representation is the
    ///   clean article text (for pasting elsewhere) while the
    ///   PocketVoice type still carries the marked payload for the app.
    static func writeToPasteboard(
        _ payload: ClipboardSharePayload,
        plainTextOverride: String? = nil,
        now: Date = Date(),
        pasteboard: UIPasteboard = .general
    ) {
        let expiry = min(payload.expiresAt ?? now.addingTimeInterval(timeToLive),
                         now.addingTimeInterval(timeToLive))
        var dated = payload
        dated.expiresAt = expiry
        writeEncodedToPasteboard(
            dated.encodedString(now: now),
            plainTextOverride: plainTextOverride,
            expiresAt: expiry,
            pasteboard: pasteboard
        )
    }

    static func writeEncodedToPasteboard(
        _ encoded: String,
        plainTextOverride: String? = nil,
        expiresAt: Date,
        pasteboard: UIPasteboard = .general
    ) {
        pasteboard.setItems(
            [[
                pasteboardType: encoded,
                UTType.plainText.identifier: plainTextOverride ?? encoded,
            ]],
            options: [
                .localOnly: true,
                .expirationDate: expiresAt,
            ]
        )
    }
}

/// Pure activation-gate decision: whether the app may read the
/// pasteboard at all. Reading is allowed only for a recognised
/// PocketVoice share payload; a probable web URL (from
/// `detectPatterns`, which does not read content or prompt) is noted
/// but never read or auto-imported on activation — copying a link in
/// another app is not a request for PocketVoice to fetch it, and
/// reading it would raise the paste prompt.
enum ClipboardGate {
    enum Decision: Equatable {
        /// Nothing new since the last activation check.
        case ignoreUnchanged
        /// New clipboard content, but not a PocketVoice share: do not
        /// read it (avoids the paste prompt for unrelated copies).
        case ignoreNotSharePayload(detectedProbableWebURL: Bool)
        /// A PocketVoice share payload is waiting: read and import it.
        case readSharePayload
    }

    static func decision(
        changeCount: Int,
        lastSeenChangeCount: Int,
        hasSharePayloadType: Bool,
        detectedProbableWebURL: Bool
    ) -> Decision {
        guard changeCount != lastSeenChangeCount else { return .ignoreUnchanged }
        guard hasSharePayloadType else {
            return .ignoreNotSharePayload(detectedProbableWebURL: detectedProbableWebURL)
        }
        return .readSharePayload
    }
}

/// One-shot, in-memory record that the user already confirmed this
/// exact external payload at the app-level gate (PR #108), so the
/// importer staging gate (PR #104) must not ask a second time for
/// the same payload. Identical code in both PRs; keep one copy at
/// merge. Entries expire quickly, are consumed on first use, and
/// are never persisted: a relaunch re-asks, which is the safe side.
enum ExternalImportConfirmationGate {
    private static let lock = NSLock()
    private static var confirmed: [String: Date] = [:]
    static let timeToLive: TimeInterval = 120

    private static func key(url: String?, text: String?) -> String? {
        if let url = url?.trimmingCharacters(in: .whitespacesAndNewlines),
           !url.isEmpty {
            return "url\u{1}" + url
        }
        if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            return "text\u{1}" + text
        }
        return nil
    }

    static func markConfirmed(url: String?, text: String?, now: Date = Date()) {
        guard let key = key(url: url, text: text) else { return }
        lock.lock()
        defer { lock.unlock() }
        confirmed = confirmed.filter { $0.value > now }
        if confirmed.count >= 10, confirmed[key] == nil {
            if let oldest = confirmed.min(by: { $0.value < $1.value })?.key {
                confirmed.removeValue(forKey: oldest)
            }
        }
        confirmed[key] = now.addingTimeInterval(timeToLive)
    }

    /// True exactly once per mark, and only before expiry.
    static func consume(url: String?, text: String?, now: Date = Date()) -> Bool {
        guard let key = key(url: url, text: text) else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let expiry = confirmed.removeValue(forKey: key) else {
            return false
        }
        return expiry > now
    }

    static func resetForTesting() {
        lock.lock()
        defer { lock.unlock() }
        confirmed.removeAll()
    }
}
