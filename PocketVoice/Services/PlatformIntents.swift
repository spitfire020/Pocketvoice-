import AppIntents
import Foundation

/// Shortcuts / Siri: "Read text with PocketVoice", "Read URL with PocketVoice".
/// Intents stash the request in the App Group inbox (same keys the Share
/// Extension uses) and open the app, which consumes it on activation.
struct SpeakTextIntent: AppIntent {
    static let title: LocalizedStringResource = "Read Text"
    static let description = IntentDescription("Open PocketVoice and read the given text aloud on-device.")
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
        return .result(dialog: "Opening PocketVoice to read that.")
    }
}

struct ReadURLIntent: AppIntent {
    static let title: LocalizedStringResource = "Read Web Page"
    static let description = IntentDescription("Open PocketVoice and extract readable text from a web page to listen to.")
    static let openAppWhenRun = true

    @Parameter(title: "URL")
    var url: URL

    func perform() async throws -> some IntentResult & ProvidesDialog {
        PlatformIntentInbox.store(text: nil, url: url.absoluteString, title: nil, sourceURL: nil)
        return .result(dialog: "Opening PocketVoice to read that page.")
    }
}

enum PlatformIntentInbox {
    private static let appGroupID = "group.com.vignesh.pocketvoice"

    static func store(text: String?, url: String?, title: String? = nil, sourceURL: String? = nil) {
        // App Group when provisioned; standard defaults as a same-app fallback.
        let defaults: UserDefaults
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupID) != nil,
           let group = UserDefaults(suiteName: appGroupID) {
            defaults = group
        } else {
            defaults = .standard
        }
        if let text {
            defaults.set(text, forKey: "pendingShareSpeakText")
            defaults.set(title, forKey: "pendingShareSpeakTitle")
            defaults.set(sourceURL, forKey: "pendingShareSpeakSourceURL")
            defaults.removeObject(forKey: "pendingShareExtractURL")
        } else if let url {
            defaults.set(url, forKey: "pendingShareExtractURL")
            defaults.removeObject(forKey: "pendingShareSpeakText")
            defaults.removeObject(forKey: "pendingShareSpeakTitle")
            defaults.removeObject(forKey: "pendingShareSpeakSourceURL")
        }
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
    }
}
