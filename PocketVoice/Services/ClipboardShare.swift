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
/// a stale share is not imported long after the fact. Payloads without
/// an `Expires:` header, or expiring beyond `timeToLive` + clock skew,
/// are rejected: the pasteboard type is not authentication, so a forged
/// or legacy payload must not stay importable forever.
struct ClipboardSharePayload: Equatable {
    static let marker = "PocketVoiceShare:v1"
    /// Pasteboard type only PocketVoice writes; its presence is the
    /// no-read signal that a share payload is waiting.
    static let pasteboardType = "com.vignesh.pocketvoice.share-payload"
    /// How long a copied share stays importable.
    static let timeToLive: TimeInterval = 30 * 60

    var title: String?
    var sourceURL: String?
    var body: String
    var expiresAt: Date?

    /// Clock-skew allowance when validating a writer's expiry.
    static let expirySkew: TimeInterval = 5 * 60
    static let maxTitleCharacters = 200
    static let maxSourceURLCharacters = 2_048
    /// Alias matching main's (#108) name for the same allowance.
    static let expirySlack: TimeInterval = expirySkew
    static let maxBodyCharacters = 2_000_000

    var isExpired: Bool { isExpired(at: Date()) }

    func isExpired(at now: Date) -> Bool {
        guard let expiresAt else { return true }
        return expiresAt <= now
            || expiresAt > now.addingTimeInterval(Self.timeToLive + Self.expirySkew)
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
        let expiry = min(
            max(requested, now.addingTimeInterval(1)),
            now.addingTimeInterval(Self.timeToLive)
        )
        payload += "Expires: \(Int64(expiry.timeIntervalSince1970))\n"
        payload += "---\n" + String(body.prefix(Self.maxBodyCharacters))
        return payload
    }

    private static func sanitisedHeaderValue(
        _ value: String?, maxCharacters: Int = maxTitleCharacters
    ) -> String? {
        guard let value else { return nil }
        let cleaned = value
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : String(cleaned.prefix(maxCharacters))
    }

    private static func sanitisedURLHeader(_ value: String?) -> String? {
        // Reject (never truncate) an over-long URL: truncation could
        // silently point at a different resource.
        guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.count <= maxSourceURLCharacters,
              let cleaned = sanitisedHeaderValue(
                  value, maxCharacters: maxSourceURLCharacters),
              let url = URL(string: cleaned),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            return nil
        }
        return sanitizedStoredURL(url)?.absoluteString
    }

    static func strippingCredentials(from url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.user != nil || components.password != nil else {
            return url
        }
        components.user = nil
        components.password = nil
        // Never fall back to the credential-bearing original.
        return components.url ?? sanitizedStoredURL(url) ?? url
            .deletingLastPathComponent()
    }

    /// Query keys that commonly carry credentials/tracking tokens and
    /// must never be persisted in a stored source/feed URL.
    static let sensitiveQueryKeys: Set<String> = [
        "api_key", "apikey", "api-key", "x-api-key", "access_token",
        "accesstoken", "auth", "auth_token", "authtoken", "token",
        "refresh_token", "refreshtoken", "id_token", "idtoken",
        "client_secret", "clientsecret", "private_key", "privatekey",
        "jwt", "bearer", "credential", "credentials",
        "key", "secret", "password", "passwd", "session", "sessionid",
        "session_id", "sig", "signature", "expires", "x-amz-signature",
        "x-amz-credential", "x-amz-security-token", "awsaccesskeyid",
        "googleaccessid",
    ]

    /// Stored-URL form: http(s) only, no userinfo, no sensitive query
    /// items, no fragment. Returns nil for other schemes/hostless URLs.
    static func sanitizedStoredURL(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        components.user = nil
        components.password = nil
        components.fragment = nil
        if let items = components.queryItems {
            let kept = items.filter {
                !sensitiveQueryKeys.contains($0.name.lowercased())
            }
            components.queryItems = kept.isEmpty ? nil : kept
        }
        return components.url
    }

    static func sanitizedStoredURLString(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(
                  in: .whitespacesAndNewlines),
              trimmed.count <= maxSourceURLCharacters,
              let raw = sanitisedHeaderValue(
                  raw, maxCharacters: maxSourceURLCharacters),
              let url = URL(string: raw) else { return nil }
        return sanitizedStoredURL(url)?.absoluteString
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
        // Marker must be a whole first line, not a prefix of other text.
        guard raw == marker || raw.hasPrefix(marker + "\n") else {
            return .notSharePayload
        }
        guard raw.count <= maxBodyCharacters + 4_096 else { return .expired }
        var title: String?
        var sourceURL: String?
        var expiresAt: Date?
        var seenHeaders = Set<String>()
        guard let separator = raw.range(of: "\n---\n") else {
            // No header block means no expiry: legacy/forged payloads
            // are not importable (see type doc).
            return .expired
        }
        let header = String(raw[..<separator.lowerBound])
        let body = String(raw[separator.upperBound...])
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
                      seconds.isFinite, seconds > 0,
                      seconds <= now.addingTimeInterval(
                          Self.timeToLive + Self.expirySkew)
                          .timeIntervalSince1970 else {
                    return .expired
                }
                expiresAt = Date(timeIntervalSince1970: seconds)
            } else {
                return .expired
            }
            // Duplicate headers are ambiguous (last-wins let a forged
            // second Expires extend a payload): reject outright.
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
        let expiry = min(
            max(payload.expiresAt ?? now.addingTimeInterval(timeToLive),
                now.addingTimeInterval(1)),
            now.addingTimeInterval(timeToLive)
        )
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


/// One queued share/Shortcut handoff. The legacy single-slot inbox keys
/// (`pendingShare*`) lose a share when a second arrives before the app
/// opens and carry no expiry; records here are queued by ID with a TTL
/// and cleared by ID only, so a share arriving during import of an
/// earlier one is never deleted by the earlier one's completion.
/// Lives in this file because it is compiled into the app, the share
/// extension, and (via the app) Shortcuts intents.
struct SharedInboxRecord: Codable, Equatable, Identifiable {
    var id: UUID
    var createdAt: Date
    var expiresAt: Date
    var text: String?
    var url: String?
    var title: String?
    var sourceURL: String?

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        text: String?,
        url: String?,
        title: String?,
        sourceURL: String?
    ) {
        self.id = id
        self.createdAt = createdAt
        self.expiresAt = createdAt.addingTimeInterval(ClipboardSharePayload.timeToLive)
        self.text = text.map { String($0.prefix(ClipboardSharePayload.maxBodyCharacters)) }
        self.url = ClipboardSharePayload.sanitizedStoredURLString(url)
        self.title = title.map {
            String($0.prefix(ClipboardSharePayload.maxTitleCharacters))
        }
        self.sourceURL = ClipboardSharePayload.sanitizedStoredURLString(sourceURL)
    }

    var isUsable: Bool {
        let hasText = !(text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return hasText || url != nil
    }

    /// Content identity for de-duplicating the same share arriving via
    /// both the queue and the legacy single-slot keys.
    var dedupeKey: String {
        (url ?? "") + "\u{1}" + (text ?? "")
    }
}

enum SharedInboxQueue {
    static let defaultsKey = "pendingShareInboxQueueV1"
    static let maxRecords = 10

    static func load(from defaults: UserDefaults, now: Date = Date()) -> [SharedInboxRecord] {
        guard let data = defaults.data(forKey: defaultsKey),
              let records = try? JSONDecoder().decode([SharedInboxRecord].self, from: data)
        else { return [] }
        // Decoded records bypass the memberwise init's caps and
        // sanitisation (crafted/restored defaults): re-apply them,
        // dedupe by ID and content, and bound the count so a huge
        // queue cannot flood the confirmation staging.
        var seenIDs = Set<UUID>()
        var seenKeys = Set<String>()
        let usable = records.compactMap { record -> SharedInboxRecord? in
            guard record.isUsable,
                  record.expiresAt > now,
                  record.createdAt <= now.addingTimeInterval(
                      ClipboardSharePayload.expirySkew),
                  record.expiresAt <= record.createdAt.addingTimeInterval(
                      ClipboardSharePayload.timeToLive
                          + ClipboardSharePayload.expirySkew),
                  seenIDs.insert(record.id).inserted else { return nil }
            var clean = record
            clean.text = record.text.map {
                String($0.prefix(ClipboardSharePayload.maxBodyCharacters))
            }
            clean.url = ClipboardSharePayload.sanitizedStoredURLString(record.url)
            clean.title = record.title.map {
                String($0.prefix(ClipboardSharePayload.maxTitleCharacters))
            }
            clean.sourceURL = ClipboardSharePayload
                .sanitizedStoredURLString(record.sourceURL)
            guard clean.isUsable,
                  seenKeys.insert(clean.dedupeKey).inserted else { return nil }
            return clean
        }
        return Array(usable.suffix(maxRecords))
    }

    @discardableResult
    private static func save(
        _ records: [SharedInboxRecord], to defaults: UserDefaults
    ) -> Bool {
        if records.isEmpty {
            defaults.removeObject(forKey: defaultsKey)
            return true
        }
        guard let data = try? JSONEncoder().encode(records) else {
            return false
        }
        defaults.set(data, forKey: defaultsKey)
        return true
    }

    /// Appends (de-duplicating identical content, pruning expired,
    /// dropping oldest beyond the cap) instead of overwriting.
    @discardableResult
    static func append(
        _ record: SharedInboxRecord,
        to defaults: UserDefaults,
        now: Date = Date()
    ) -> Bool {
        guard record.isUsable else { return false }
        var records = load(from: defaults, now: now)
            .filter { $0.dedupeKey != record.dedupeKey }
        records.append(record)
        if records.count > maxRecords {
            records.removeFirst(records.count - maxRecords)
        }
        return save(records, to: defaults)
    }

    /// Clears only the named records; records that arrived meanwhile
    /// survive. Also prunes expired records.
    static func remove(ids: Set<UUID>, from defaults: UserDefaults, now: Date = Date()) {
        save(load(from: defaults, now: now).filter { !ids.contains($0.id) }, to: defaults)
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

    /// Exact-payload identity: url AND text AND title AND sourceURL.
    /// Title/sourceURL are attacker-controlled metadata that gets
    /// saved and shown; keying only on url-or-text let a payload
    /// with the same body but different title/source inherit a
    /// confirmation the user gave for different metadata. Fields
    /// are normalised the way staging normalises them (trimmed,
    /// title capped, URLs sanitised) so mark/consume of the same
    /// payload still match. Nil and empty stay distinct.
    private static func key(
        url: String?, text: String?, title: String?, sourceURL: String?
    ) -> String? {
        func field(_ value: String?) -> String {
            guard let value else { return "\u{2}" }
            return "\u{3}" + value
        }
        let cleanURL = ClipboardSharePayload.sanitizedStoredURLString(url)
            ?? url?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanText = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasURL = !(cleanURL?.isEmpty ?? true)
        let hasText = !(cleanText?.isEmpty ?? true)
        guard hasURL || hasText else { return nil }
        let cleanTitle = title.map {
            String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        }
        let cleanSource = ClipboardSharePayload.sanitizedStoredURLString(sourceURL)
            ?? sourceURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        return [field(cleanURL), field(cleanText),
                field(cleanTitle), field(cleanSource)]
            .joined(separator: "\u{1}")
    }

    static func markConfirmed(
        url: String?, text: String?,
        title: String? = nil, sourceURL: String? = nil,
        now: Date = Date()
    ) {
        guard let confirmationKey = key(
            url: url, text: text, title: title, sourceURL: sourceURL)
        else { return }
        lock.lock()
        defer { lock.unlock() }
        confirmed = confirmed.filter { $0.value > now }
        if confirmed.count >= 10, confirmed[confirmationKey] == nil {
            if let oldest = confirmed.min(by: { $0.value < $1.value })?.key {
                confirmed.removeValue(forKey: oldest)
            }
        }
        confirmed[confirmationKey] = now.addingTimeInterval(timeToLive)
    }

    /// True exactly once per mark, and only before expiry.
    static func consume(
        url: String?, text: String?,
        title: String? = nil, sourceURL: String? = nil,
        now: Date = Date()
    ) -> Bool {
        guard let confirmationKey = key(
            url: url, text: text, title: title, sourceURL: sourceURL)
        else { return false }
        lock.lock()
        defer { lock.unlock() }
        guard let expiry = confirmed.removeValue(forKey: confirmationKey) else {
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
