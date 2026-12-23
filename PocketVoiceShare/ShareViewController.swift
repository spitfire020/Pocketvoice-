import UIKit
import UniformTypeIdentifiers

/// Safari Share Extension that hands a shared URL or text to PocketVoice via the
/// shared App Group container (the sanctioned iOS 18+ pattern), with a clipboard
/// fallback if the App Group entitlement is unavailable when sideloaded.
final class ShareViewController: UIViewController {
    private static let appGroupID = "group.com.vignesh.pocketvoice"
    private static let pendingURLKey = "pendingShareExtractURL"
    private static let pendingTextKey = "pendingShareSpeakText"

    private let titleLabel = UILabel()
    private let statusLabel = UILabel()
    private let copyButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)
    private var fallbackCopyValue: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        setupUI()
        Task { await handleInputItems() }
    }

    private func setupUI() {
        titleLabel.text = "Read with PocketVoice"
        titleLabel.font = .systemFont(ofSize: 22, weight: .bold)
        titleLabel.textAlignment = .center

        statusLabel.text = "Saving for PocketVoice…"
        statusLabel.font = .preferredFont(forTextStyle: .body)
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center

        copyButton.setTitle("Copy again", for: .normal)
        copyButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        copyButton.isHidden = true
        copyButton.addTarget(self, action: #selector(copyTapped), for: .touchUpInside)

        var doneConfig = UIButton.Configuration.filled()
        doneConfig.title = "Done"
        doneConfig.baseBackgroundColor = UIColor(red: 0.45, green: 0.35, blue: 0.95, alpha: 1.0)
        doneConfig.cornerStyle = .medium
        doneButton.configuration = doneConfig
        doneButton.addTarget(self, action: #selector(doneTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [titleLabel, statusLabel, copyButton, doneButton])
        stack.axis = .vertical
        stack.spacing = 16
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor, constant: -16),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            doneButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 140),
        ])
    }

    private func handleInputItems() async {
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else {
            statusLabel.text = "Nothing shareable was found."
            return
        }

        let providers = items.flatMap { $0.attachments ?? [] }

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = await loadURL(from: provider) {
                store(urlString: url.absoluteString, text: nil)
                return
            }
        }

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let text = await loadText(from: provider) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let url = URL(string: trimmed), url.scheme?.lowercased() == "https" {
                    store(urlString: trimmed, text: nil)
                } else if !trimmed.isEmpty {
                    store(urlString: nil, text: String(trimmed.prefix(20_000)))
                } else {
                    statusLabel.text = "The shared text was empty."
                }
                return
            }
        }

        statusLabel.text = "Share a web page link or text to read it in PocketVoice."
    }

    private func store(urlString: String?, text: String?) {
        // UserDefaults(suiteName:) can return non-nil even when the App Group entitlement
        // is stripped during sideloading, so verify the shared container exists first.
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Self.appGroupID) != nil,
           let defaults = UserDefaults(suiteName: Self.appGroupID) {
            if let urlString {
                defaults.set(urlString, forKey: Self.pendingURLKey)
                defaults.removeObject(forKey: Self.pendingTextKey)
                statusLabel.text = "Saved! Open PocketVoice and it will extract this article in the Speak tab."
                fallbackCopyValue = urlString
            } else if let text {
                defaults.set(text, forKey: Self.pendingTextKey)
                defaults.removeObject(forKey: Self.pendingURLKey)
                statusLabel.text = "Saved! Open PocketVoice and the text will appear in the Speak tab."
                fallbackCopyValue = text
            }
            copyButton.setTitle("Also copy", for: .normal)
            copyButton.isHidden = false
            openPocketVoice(urlString: urlString, text: text)
            return
        }

        if let value = urlString ?? text {
            UIPasteboard.general.string = value
            fallbackCopyValue = value
            statusLabel.text = "Copied! Open PocketVoice and paste it into the Speak tab."
            copyButton.setTitle("Copy again", for: .normal)
            copyButton.isHidden = false
        }
        openPocketVoice(urlString: urlString, text: text)
    }

    @objc private func copyTapped() {
        if let fallbackCopyValue {
            UIPasteboard.general.string = fallbackCopyValue
            copyButton.setTitle("Copied!", for: .normal)
        }
    }

    /// Attempts to open PocketVoice directly via its URL scheme.
    /// iOS may refuse from a share extension; caller falls back to the
    /// saved/clipboard flow already shown in the UI.
    private func openPocketVoice(urlString: String?, text: String?) {
        var components = URLComponents()
        components.scheme = "pocketvoice"
        if let urlString {
            components.host = "extract"
            components.queryItems = [URLQueryItem(name: "url", value: urlString)]
        } else if let text {
            components.host = "speak"
            components.queryItems = [URLQueryItem(name: "text", value: String(text.prefix(2000)))]
        } else { return }
        guard let url = components.url else { return }
        extensionContext?.open(url) { [weak self] opened in
            if opened {
                self?.extensionContext?.completeRequest(returningItems: nil)
            }
        }
    }

    @objc private func doneTapped() {
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else if let text = item as? String, let url = URL(string: text) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadText(from provider: NSItemProvider) async -> String? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { item, _ in
                continuation.resume(returning: item as? String)
            }
        }
    }
}
