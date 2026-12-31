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
        PlatformIntentInbox.store(
            text: text,
            url: nil,
            title: pageTitle,
            sourceURL: sourceURL?.absoluteString
        )
        return .result(dialog: "Opening Pocket Reader to read that.")
    }
}

struct ReadURLIntent: AppIntent {
    static let title: LocalizedStringResource = "Read Web Page"
    static let description = IntentDescription("Open Pocket Reader and extract readable text from a web page to listen to.")
    static let openAppWhenRun = true

    @Parameter(title: "URL")
    var url: URL

    func perform() async throws -> some IntentResult & ProvidesDialog {
        PlatformIntentInbox.store(text: nil, url: url.absoluteString, title: nil, sourceURL: nil)
        return .result(dialog: "Opening Pocket Reader to read that page.")
    }
}

enum PlatformIntentInbox {
    static func store(text: String?, url: String?, title: String? = nil, sourceURL: String? = nil) {
        // App Group when provisioned; standard defaults as a same-app fallback.
        let defaults: UserDefaults
        if let group = AppGroupResolver.defaults {
            defaults = group
        } else {
            defaults = .standard
        }
        let cleanText = text.map {
            String($0.prefix(ClipboardSharePayload.maxBodyCharacters))
        }
        let cleanTitle = title.map { String($0.prefix(500)) }
        let cleanSource = ClipboardSharePayload
            .sanitizedStoredURLString(sourceURL)
        let cleanURL = ClipboardSharePayload.sanitizedStoredURLString(url)
        // Queue by ID with TTL; legacy keys kept for current consumer.
        SharedInboxQueue.append(
            SharedInboxRecord(
                text: cleanText, url: cleanText == nil ? cleanURL : nil,
                title: cleanTitle, sourceURL: cleanSource),
            to: defaults)
        if let cleanText {
            defaults.set(cleanText, forKey: "pendingShareSpeakText")
            defaults.set(cleanTitle, forKey: "pendingShareSpeakTitle")
            defaults.set(cleanSource, forKey: "pendingShareSpeakSourceURL")
            defaults.removeObject(forKey: "pendingShareExtractURL")
        } else if let cleanURL {
            defaults.set(cleanURL, forKey: "pendingShareExtractURL")
            defaults.removeObject(forKey: "pendingShareSpeakText")
            defaults.removeObject(forKey: "pendingShareSpeakTitle")
            defaults.removeObject(forKey: "pendingShareSpeakSourceURL")
        }
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .pocketVoiceSharedInboxDidUpdate, object: nil)
        }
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
