import AppIntents
import Foundation

/// Shortcuts / Siri: "Read text with PocketVoice", "Read URL with PocketVoice".
/// Intents stash the request in the App Group inbox (same keys the Share
/// Extension uses) and open the app, which consumes it on activation.
struct SpeakTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Read Text"
    static let description = IntentDescription("Open Pocket Reader and read the given text aloud on-device.")
    static let openAppWhenRun = true

    @Parameter(title: "Text")
    var text: String

    @Parameter(title: "Title")
    var pageTitle: String?

    @Parameter(title: "Source URL")
    var sourceURL: URL?

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let stored = PlatformIntentInbox.store(
            text: text,
            url: nil,
            title: pageTitle,
            sourceURL: sourceURL?.absoluteString
        )
        return .result(dialog: stored
            ? "Opening Pocket Reader to read that."
            : "There was no text to read.")
    }
}

struct ReadURLIntent: AppIntent {
    static let title: LocalizedStringResource = "Read Web Page"
    static let description = IntentDescription("Open Pocket Reader and extract readable text from a web page to listen to.")
    static let openAppWhenRun = true

    @Parameter(title: "URL")
    var url: URL

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let stored = PlatformIntentInbox.store(
            text: nil, url: url.absoluteString, title: nil, sourceURL: nil)
        return .result(dialog: stored
            ? "Opening Pocket Reader to read that page."
            : "That link can't be read in Pocket Reader.")
    }
}

/// Sanitised Shortcuts payload: exactly one of speakable text or an
/// extractable http(s) URL, or nil when the intent carried nothing
/// usable (blank text, non-http URL). Text wins over URL, matching
/// the legacy single-slot consumer.
struct PlatformIntentPayload: Equatable {
    var text: String?
    var url: String?
    var title: String?
    var sourceURL: String?

    init?(text: String?, url: String?, title: String?, sourceURL: String?) {
        let cleanText = text.flatMap { raw -> String? in
            let capped = String(
                raw.prefix(ClipboardSharePayload.maxBodyCharacters))
            return capped.trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty ? nil : capped
        }
        let cleanURL = ClipboardSharePayload.sanitizedStoredURLString(url)
        guard cleanText != nil || cleanURL != nil else { return nil }
        self.text = cleanText
        self.url = cleanText == nil ? cleanURL : nil
        // Titles are single-line display strings: collapse newlines
        // (header-injection into any line-based consumer) and cap.
        self.title = title.flatMap { raw -> String? in
            let collapsed = raw
                .components(separatedBy: .whitespacesAndNewlines)
                .filter { !$0.isEmpty }
                .joined(separator: " ")
            return collapsed.isEmpty
                ? nil : String(collapsed.prefix(500))
        }
        self.sourceURL = ClipboardSharePayload
            .sanitizedStoredURLString(sourceURL)
    }
}

enum PlatformIntentInbox {
    /// Stores a Shortcuts request. Returns false (and writes
    /// nothing, leaving any earlier pending request untouched) when
    /// the payload is unusable — previously blank text overwrote the
    /// legacy slot with "" and deleted a pending URL request.
    @discardableResult
    static func store(
        text: String?, url: String?, title: String? = nil,
        sourceURL: String? = nil, defaults: UserDefaults? = nil
    ) -> Bool {
        guard let payload = PlatformIntentPayload(
            text: text, url: url, title: title, sourceURL: sourceURL)
        else { return false }
        // App Group when provisioned; standard defaults as a same-app fallback.
        let defaults = defaults ?? AppGroupResolver.defaults ?? .standard
        // Queue by ID with TTL; legacy keys kept for current consumer.
        SharedInboxQueue.append(
            SharedInboxRecord(
                text: payload.text, url: payload.url,
                title: payload.title, sourceURL: payload.sourceURL),
            to: defaults)
        if let cleanText = payload.text {
            defaults.set(cleanText, forKey: "pendingShareSpeakText")
            defaults.set(payload.title, forKey: "pendingShareSpeakTitle")
            defaults.set(payload.sourceURL, forKey: "pendingShareSpeakSourceURL")
            defaults.removeObject(forKey: "pendingShareExtractURL")
        } else if let cleanURL = payload.url {
            defaults.set(cleanURL, forKey: "pendingShareExtractURL")
            defaults.removeObject(forKey: "pendingShareSpeakText")
            defaults.removeObject(forKey: "pendingShareSpeakTitle")
            defaults.removeObject(forKey: "pendingShareSpeakSourceURL")
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .pocketVoiceSharedInboxDidUpdate, object: nil)
        }
        return true
    }

    static let continueListeningKey = "pendingContinueListening"

    static func storeContinueListening() {
        let defaults = AppGroupResolver.defaults ?? .standard
        defaults.set(true, forKey: continueListeningKey)
        UserDefaults.standard.set(true, forKey: continueListeningKey)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .pocketVoiceContinueListening, object: nil)
        }
    }

    static func consumeContinueListening() -> Bool {
        let group = AppGroupResolver.defaults
        let pending = (group?.bool(forKey: continueListeningKey) ?? false)
            || UserDefaults.standard.bool(forKey: continueListeningKey)
        group?.removeObject(forKey: continueListeningKey)
        UserDefaults.standard.removeObject(forKey: continueListeningKey)
        return pending
    }
}

extension Notification.Name {
    static let pocketVoiceSharedInboxDidUpdate = Notification.Name("com.vignesh.pocketvoice.sharedInboxDidUpdate")
    static let pocketVoiceContinueListening = Notification.Name("com.vignesh.pocketvoice.continueListening")
}

struct ContinueListeningIntent: AppIntent {
    static let title: LocalizedStringResource = "Continue Listening"
    static let description = IntentDescription("Open Pocket Reader and continue the last book, article, or clip.")
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult & ProvidesDialog {
        PlatformIntentInbox.storeContinueListening()
        return .result(dialog: "Continuing in Pocket Reader.")
    }
}

struct PocketVoiceShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SpeakTextIntent(),
            phrases: ["Read text with \(.applicationName)", "Speak with \(.applicationName)"],
            shortTitle: "Read Text",
            systemImageName: "text.bubble.fill")
        AppShortcut(
            intent: ReadURLIntent(),
            phrases: ["Read a web page with \(.applicationName)"],
            shortTitle: "Read Web Page",
            systemImageName: "link")
        AppShortcut(
            intent: ContinueListeningIntent(),
            phrases: [
                "Continue listening with \(.applicationName)",
                "Continue reading in \(.applicationName)"
            ],
            shortTitle: "Continue Listening",
            systemImageName: "play.circle.fill")
    }
}
