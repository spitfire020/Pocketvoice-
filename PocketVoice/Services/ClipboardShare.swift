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

    var isExpired: Bool {
        guard let expiresAt else { return false }
        return expiresAt <= Date()
    }

    func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return false }
        return expiresAt <= now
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
        payload += "---\n" + body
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

    static func parse(_ raw: String, now: Date = Date()) -> ParseResult {
        guard raw.hasPrefix(marker) else { return .notSharePayload }
        var title: String?
        var sourceURL: String?
        var expiresAt: Date?
        var body: String
        if let separator = raw.range(of: "\n---\n") {
            let header = String(raw[..<separator.lowerBound])
            body = String(raw[separator.upperBound...])
            // First occurrence of each header wins: a duplicated header
            // must not let a later line override title/URL/expiry.
            for line in header.split(separator: "\n") {
                if line.hasPrefix("Title: "), title == nil {
                    title = String(line.dropFirst("Title: ".count).prefix(Self.maxTitleCharacters))
                } else if line.hasPrefix("URL: "), sourceURL == nil {
                    sourceURL = Self.sanitisedURLHeader(String(line.dropFirst("URL: ".count)))
                } else if line.hasPrefix("Expires: "), expiresAt == nil {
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
                }
            }
        } else {
            // Marker with no header separator: everything after the
            // marker line is the body.
            body = String(raw.dropFirst(marker.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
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
