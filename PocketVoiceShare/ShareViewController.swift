import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// Safari Share Extension that hands a shared webpage's rendered text, title,
/// and URL to the app.
///
/// Attachments handled, in order:
/// 0. `NSExtensionJavaScriptPreprocessingResultsKey` from `ExtractPage.js`
///    (`com.apple.property-list`) — extracts the live DOM / user selection
///    directly inside Safari (including logged-in and JS-rendered pages).
/// 1. Webpage content (`public.html`, `public.xhtml`, `com.apple.webarchive`).
/// 2. Plain text / `attributedContentText`.
/// 3. `public.url` (last resort only when no readable text is present).
///
/// Because iOS 18+ blocks Share Extensions from force-foregrounding their
/// host app via `extensionContext?.open(_:)`, when `open` returns `false` we
/// post an immediate tappable local notification so one tap opens PocketVoice
/// with the full text waiting in the App Group inbox.
final class ShareViewController: UIViewController {
    private static let pendingURLKey = "pendingShareExtractURL"
    private static let pendingTextKey = "pendingShareSpeakText"
    private static let pendingTitleKey = "pendingShareSpeakTitle"
    private static let pendingSourceURLKey = "pendingShareSpeakSourceURL"
    private static let autoCopyKey = "autoCopySharedText"
    /// Deep-link payloads stay short: full text travels via the App Group.
    private nonisolated static let maxStoredCharacters = 2_000_000
    private nonisolated static let maxAttachmentBytes = 12_000_000

    private let cardView = UIView()
    private let badgeImageView = UIImageView()
    private let titleLabel = UILabel()
    private let metaLabel = UILabel()
    private let statusLabel = UILabel()
    private let copyButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)
    private var fallbackCopyValue: String?
    private var didFinish = false
    private var didHandleInput = false
    private var inputTask: Task<Void, Never>?
    private var extractionDeadline: Date?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor { traits in
            PaperPalette.canvas(dark: traits.userInterfaceStyle == .dark).uiColor
        }
        setupUI()
        enableDoneButtonWatchdog()
        inputTask = Task { [weak self] in
            await self?.handleInputItems()
        }
    }

    private func setupUI() {
        let accentColor = UIColor { traits in
            PaperPalette.amber(dark: traits.userInterfaceStyle == .dark).uiColor
        }
        let inkColor = UIColor { traits in
            PaperPalette.ink(dark: traits.userInterfaceStyle == .dark).uiColor
        }
        let mutedColor = UIColor { traits in
            PaperPalette.muted(dark: traits.userInterfaceStyle == .dark).uiColor
        }

        cardView.translatesAutoresizingMaskIntoConstraints = false
        cardView.layer.cornerRadius = 20
        cardView.layer.cornerCurve = .continuous
        cardView.layer.borderWidth = 0.75
        cardView.layer.borderColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.10)
                : UIColor(red: 28 / 255, green: 25 / 255, blue: 23 / 255, alpha: 0.10)
        }.cgColor
        cardView.backgroundColor = UIColor { traits in
            PaperPalette.card(dark: traits.userInterfaceStyle == .dark).uiColor
        }
        view.addSubview(cardView)

        let badgeContainer = UIView()
        badgeContainer.translatesAutoresizingMaskIntoConstraints = false
        badgeContainer.backgroundColor = accentColor
        badgeContainer.layer.cornerRadius = 22
        badgeImageView.translatesAutoresizingMaskIntoConstraints = false
        badgeImageView.image = UIImage(systemName: "book.fill")
        badgeImageView.tintColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 23 / 255, green: 21 / 255, blue: 18 / 255, alpha: 1)
                : UIColor(red: 28 / 255, green: 25 / 255, blue: 23 / 255, alpha: 1)
        }
        badgeImageView.contentMode = .scaleAspectFit
        badgeContainer.addSubview(badgeImageView)

        titleLabel.text = "Read with Pocket Reader"
        if let serif = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .title3).withDesign(.serif) {
            titleLabel.font = UIFont(descriptor: serif, size: 22)
        } else {
            titleLabel.font = .preferredFont(forTextStyle: .headline)
        }
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = inkColor
        titleLabel.numberOfLines = 0
        titleLabel.textAlignment = .center

        metaLabel.font = .preferredFont(forTextStyle: .caption1)
        metaLabel.adjustsFontForContentSizeCategory = true
        metaLabel.textColor = accentColor
        metaLabel.textAlignment = .center
        metaLabel.numberOfLines = 2
        metaLabel.isHidden = true

        statusLabel.text = "Preparing page text for Pocket Reader…"
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.textColor = mutedColor
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        copyButton.setTitle("Copy text", for: .normal)
        copyButton.titleLabel?.font = .preferredFont(forTextStyle: .subheadline)
        copyButton.titleLabel?.adjustsFontForContentSizeCategory = true
        copyButton.setTitleColor(inkColor, for: .normal)
        copyButton.backgroundColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 42 / 255, green: 38 / 255, blue: 33 / 255, alpha: 1)
                : UIColor(red: 243 / 255, green: 237 / 255, blue: 226 / 255, alpha: 1)
        }
        copyButton.layer.borderWidth = 0.75
        copyButton.layer.borderColor = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor.white.withAlphaComponent(0.10)
                : UIColor(red: 28 / 255, green: 25 / 255, blue: 23 / 255, alpha: 0.10)
        }.cgColor
        copyButton.layer.cornerRadius = 22
        copyButton.isHidden = true
        copyButton.addTarget(self, action: #selector(copyFallback), for: .touchUpInside)

        // Disabled until the share is stored (V9): an early tap
        // used to complete the request and discard the share.
        doneButton.setTitle("Preparing…", for: .normal)
        doneButton.isEnabled = false
        doneButton.alpha = 0.5
        doneButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        doneButton.titleLabel?.adjustsFontForContentSizeCategory = true
        doneButton.setTitleColor(UIColor { traits in
            PaperPalette.canvas(dark: traits.userInterfaceStyle == .dark).uiColor
        }, for: .normal)
        doneButton.backgroundColor = inkColor
        doneButton.layer.cornerRadius = 22
        doneButton.addTarget(self, action: #selector(finish), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [badgeContainer, titleLabel, metaLabel, statusLabel, copyButton, doneButton])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        cardView.addSubview(stack)

        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            cardView.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 20),
            cardView.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -20),
            cardView.centerYAnchor.constraint(equalTo: safe.centerYAnchor),
            cardView.topAnchor.constraint(greaterThanOrEqualTo: safe.topAnchor, constant: 20),
            cardView.bottomAnchor.constraint(lessThanOrEqualTo: safe.bottomAnchor, constant: -20),

            badgeContainer.widthAnchor.constraint(equalToConstant: 44),
            badgeContainer.heightAnchor.constraint(equalToConstant: 44),
            badgeContainer.centerXAnchor.constraint(equalTo: stack.centerXAnchor),
            badgeImageView.centerXAnchor.constraint(equalTo: badgeContainer.centerXAnchor),
            badgeImageView.centerYAnchor.constraint(equalTo: badgeContainer.centerYAnchor),
            badgeImageView.widthAnchor.constraint(equalToConstant: 24),
            badgeImageView.heightAnchor.constraint(equalToConstant: 24),

            copyButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            doneButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            stack.leadingAnchor.constraint(equalTo: cardView.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: cardView.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: cardView.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: cardView.bottomAnchor, constant: -22)
        ])
    }

    private func updatePreviewMeta(title: String?, sourceURL: String?, text: String?) {
        var parts: [String] = []
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(title.trimmingCharacters(in: .whitespacesAndNewlines))
        } else if let sourceURL, let host = URL(string: sourceURL)?.host {
            parts.append(host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)
        }
        if let text {
            let words = text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
            if words > 20 {
                let minutes = max(1, Int((Double(words) / 155.0).rounded()))
                parts.append("~\(minutes) min listen")
            }
        }
        if parts.isEmpty {
            metaLabel.isHidden = true
        } else {
            metaLabel.text = parts.joined(separator: " · ")
            metaLabel.isHidden = false
        }
    }

    @objc private func copyFallback() {
        if let fallbackCopyValue {
            if fallbackCopyValue.hasPrefix(ClipboardSharePayload.marker),
               case .valid(var payload) = ClipboardSharePayload.parse(fallbackCopyValue) {
                // Re-encode so header expiry and pasteboard expiry agree.
                payload.expiresAt = Date().addingTimeInterval(
                    ClipboardSharePayload.timeToLive)
                ClipboardSharePayload.writeToPasteboard(payload)
            } else if fallbackCopyValue.hasPrefix(ClipboardSharePayload.marker) {
                statusLabel.text = "That share has expired — share it again."
                return
            } else {
                UIPasteboard.general.setItems(
                    [[UTType.plainText.identifier: fallbackCopyValue]],
                    options: [
                        .localOnly: true,
                        .expirationDate: Date().addingTimeInterval(
                            ClipboardSharePayload.timeToLive),
                    ]
                )
            }
        }
        statusLabel.text = "Copied! Open Pocket Reader to listen."
    }

    @objc private func finish() {
        // Done tap, open() completion and notification paths can race;
        // completing the request twice is undefined.
        guard !didFinish else { return }
        didFinish = true
        inputTask?.cancel()
        inputTask = nil
        extensionContext?.completeRequest(returningItems: nil)
    }

    // MARK: - Attachment handling

    private func handleInputItems() async {
        guard !didHandleInput else { return }
        didHandleInput = true
        extractionDeadline = Date().addingTimeInterval(8.0)
        defer { extractionDeadline = nil }
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        let providers = items.flatMap { $0.attachments ?? [] }

        // 0. Live Safari DOM extraction via ExtractPage.js (preferred!).
        if let page = await loadPreprocessedPage(from: providers) {
            guard !Task.isCancelled, !didFinish else { return }
            let cleanText = String(page.text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxStoredCharacters))
            if cleanText.count >= 10 {
                let storedInAppGroup = store(
                    urlString: nil,
                    text: cleanText,
                    title: page.title,
                    sourceURL: page.url
                )
                statusLabel.text = storedInAppGroup
                    ? "Saved page text. Opening Pocket Reader…"
                    : "Copied to clipboard. Opening Pocket Reader…"
                openApp(text: cleanText, title: page.title, storedInAppGroup: storedInAppGroup)
                return
            }
            if let pageURL = page.url, Self.isHTTPURLString(pageURL) {
                let storedInAppGroup = store(urlString: pageURL, text: nil, title: page.title, sourceURL: pageURL)
                statusLabel.text = storedInAppGroup
                    ? "Saved link. Opening Pocket Reader…"
                    : "Copied link. Opening Pocket Reader…"
                openApp(urlString: pageURL, title: page.title, storedInAppGroup: storedInAppGroup)
                return
            }
        }

        // 1. Webpage / HTML / webarchive attachment fallback.
        if let htmlText = await loadWebpageText(from: providers), htmlText.count >= 40 {
            let cappedHTMLText = String(htmlText.prefix(Self.maxStoredCharacters))
            let fallbackURL = await loadURLString(from: providers)
            guard !Task.isCancelled, !didFinish else { return }
            let storedInAppGroup = store(urlString: nil, text: cappedHTMLText, title: nil, sourceURL: fallbackURL)
            statusLabel.text = storedInAppGroup
                ? "Saved page text. Opening Pocket Reader…"
                : "Copied to clipboard. Opening Pocket Reader…"
            openApp(text: cappedHTMLText, title: nil, storedInAppGroup: storedInAppGroup)
            return
        }

        // 2. Plain text (routing bare HTTP(S) URLs to URL extraction).
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let item = await loadItem(from: provider, identifier: UTType.plainText.identifier),
               let rawText = Self.text(fromLoadedItem: item) {
                guard !Task.isCancelled, !didFinish else { return }
                let trimmed = String(rawText.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxStoredCharacters))
                guard !trimmed.isEmpty else { continue }
                if Self.isHTTPURLString(trimmed) {
                    let storedInAppGroup = store(urlString: trimmed, text: nil, title: nil, sourceURL: trimmed)
                    statusLabel.text = storedInAppGroup ? "Opening Pocket Reader…" : "Copied link. Opening Pocket Reader…"
                    openApp(urlString: trimmed, title: nil, storedInAppGroup: storedInAppGroup)
                    return
                }
                let storedInAppGroup = store(urlString: nil, text: trimmed, title: nil, sourceURL: nil)
                statusLabel.text = storedInAppGroup ? "Opening Pocket Reader…" : "Copied to clipboard. Opening Pocket Reader…"
                openApp(text: trimmed, title: nil, storedInAppGroup: storedInAppGroup)
                return
            }
        }

        // 3. Prefer public.url over short headline-only attributedContentText.
        let urlFallback = await loadURLString(from: providers)
        guard !Task.isCancelled, !didFinish else { return }
        if let attributed = items.compactMap(\.attributedContentText).first?.string {
            let trimmedAttributed = String(attributed.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maxStoredCharacters))
            if !trimmedAttributed.isEmpty {
                if let urlFallback, trimmedAttributed.count < 200 {
                    let storedInAppGroup = store(urlString: urlFallback, text: nil, title: trimmedAttributed, sourceURL: urlFallback)
                    statusLabel.text = storedInAppGroup ? "Opening Pocket Reader…" : "Copied link. Opening Pocket Reader…"
                    openApp(urlString: urlFallback, title: trimmedAttributed, storedInAppGroup: storedInAppGroup)
                    return
                }
                let storedInAppGroup = store(urlString: nil, text: trimmedAttributed, title: nil, sourceURL: urlFallback)
                statusLabel.text = storedInAppGroup ? "Opening Pocket Reader…" : "Copied to clipboard. Opening Pocket Reader…"
                openApp(text: trimmedAttributed, title: nil, storedInAppGroup: storedInAppGroup)
                return
            }
        }

        // 4. URL fallback (only when no readable text was provided).
        if let urlFallback {
            let storedInAppGroup = store(urlString: urlFallback, text: nil, title: nil, sourceURL: urlFallback)
            statusLabel.text = storedInAppGroup ? "Opening Pocket Reader…" : "Copied link. Opening Pocket Reader…"
            openApp(urlString: urlFallback, title: nil, storedInAppGroup: storedInAppGroup)
            return
        }

        statusLabel.text = "Nothing readable was shared."
        enableDoneButton()
    }

    /// V9 must not trap the user: if extraction hangs past the
    /// deadline (detached HTML parse has no timeout), Done enables
    /// anyway so the share sheet can always be dismissed.
    private func enableDoneButtonWatchdog() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, !self.didFinish else { return }
            self.enableDoneButton()
        }
    }

    private func enableDoneButton() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.doneButton.setTitle("Done", for: .normal)
            self.doneButton.isEnabled = true
            self.doneButton.alpha = 1
        }
    }

    private func loadPreprocessedPage(from providers: [NSItemProvider]) async -> (text: String, title: String?, url: String?)? {
        let plistID = UTType.propertyList.identifier
        for provider in providers where provider.hasItemConformingToTypeIdentifier(plistID) {
            guard let item = await loadItem(from: provider, identifier: plistID),
                  let dict = item as? NSDictionary,
                  let results = dict[NSExtensionJavaScriptPreprocessingResultsKey] as? NSDictionary else {
                continue
            }
            let text = String(((results["text"] as? String) ?? "")
                .prefix(Self.maxStoredCharacters))
            let rawTitle = (results["title"] as? String)
                .map { String($0.prefix(500)) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let rawURL = (results["url"] as? String)
                .map { String($0.prefix(4_096)) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (text, (rawTitle?.isEmpty == false) ? rawTitle : nil, (rawURL?.isEmpty == false) ? rawURL : nil)
        }
        return nil
    }

    private static func isHTTPURLString(_ string: String) -> Bool {
        guard let url = URL(string: string),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return false
        }
        return true
    }

    private func loadURLString(from providers: [NSItemProvider]) async -> String? {
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let item = await loadItem(from: provider, identifier: UTType.url.identifier) {
                if let url = item as? URL, Self.isHTTPURLString(url.absoluteString) {
                    return url.absoluteString
                }
                if let string = item as? String, Self.isHTTPURLString(string) {
                    return string
                }
            }
        }
        return nil
    }

    /// `public.html` / `public.xhtml` / web-archive attachments, however the
    /// host app packages them: Data, String, file URL, attributed string,
    /// or a dictionary (Safari's webpage dictionary / web-archive plist).
    private func loadWebpageText(from providers: [NSItemProvider]) async -> String? {
        let identifiers = [UTType.html.identifier, "public.xhtml", UTType.webArchive.identifier]
        for provider in providers {
            for identifier in identifiers where provider.hasItemConformingToTypeIdentifier(identifier) {
                if let item = await loadItem(from: provider, identifier: identifier),
                   let html = Self.htmlString(fromLoadedItem: item) {
                    // Parse off the main actor: regex passes over a
                    // hostile page must not hang/jetsam the extension UI.
                    let capped = String(html.prefix(Self.maxAttachmentBytes))
                    let parseTask = Task.detached(priority: .userInitiated) {
                        Self.text(fromHTML: capped)
                    }
                    if let text = await parseTask.value {
                        return text
                    }
                }
                if let data = await loadData(from: provider, identifier: identifier),
                   data.count <= Self.maxAttachmentBytes,
                   let html = Self.htmlString(fromData: data) {
                    let capped = String(html.prefix(Self.maxAttachmentBytes))
                    let parseTask = Task.detached(priority: .userInitiated) {
                        Self.text(fromHTML: capped)
                    }
                    if let text = await parseTask.value {
                        return text
                    }
                }
            }
        }
        return nil
    }

    /// Thread-safe one-shot continuation guard so stalled host callbacks never hang.
    private final class OnceBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var resumed = false
        private let continuation: CheckedContinuation<T, Never>
        init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }
        func resume(_ value: T) {
            lock.lock()
            guard !resumed else { lock.unlock(); return }
            resumed = true
            lock.unlock()
            continuation.resume(returning: value)
        }
    }

    private func remainingFetchTimeout(defaultSeconds: TimeInterval = 5) -> TimeInterval? {
        guard let deadline = extractionDeadline else { return defaultSeconds }
        let remaining = deadline.timeIntervalSinceNow
        return remaining > 0.1 ? min(defaultSeconds, remaining) : nil
    }

    private func loadItem(from provider: NSItemProvider, identifier: String) async -> NSSecureCoding? {
        guard let timeout = remainingFetchTimeout() else { return nil }
        return await withCheckedContinuation { continuation in
            let box = OnceBox(continuation)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                box.resume(nil)
            }
            provider.loadItem(forTypeIdentifier: identifier, options: nil) { item, _ in
                box.resume(item)
            }
        }
    }

    private func loadData(from provider: NSItemProvider, identifier: String) async -> Data? {
        guard let timeout = remainingFetchTimeout() else { return nil }
        return await withCheckedContinuation { continuation in
            let box = OnceBox(continuation)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                box.resume(nil)
            }
            _ = provider.loadDataRepresentation(forTypeIdentifier: identifier) { data, _ in
                box.resume(data)
            }
        }
    }

    private static func text(fromLoadedItem item: NSSecureCoding) -> String? {
        if let string = item as? String {
            return String(string.prefix(maxStoredCharacters))
        }
        if let attributed = item as? NSAttributedString {
            return String(attributed.string.prefix(maxStoredCharacters))
        }
        if let data = item as? Data, data.count <= maxAttachmentBytes {
            return String(data: data, encoding: .utf8)
        }
        if let url = item as? URL, url.isFileURL,
           let data = readCapped(url) {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    private static func htmlString(fromLoadedItem item: NSSecureCoding) -> String? {
        if let string = item as? String {
            return String(string.prefix(maxAttachmentBytes))
        }
        if let attributed = item as? NSAttributedString {
            return String(attributed.string.prefix(maxAttachmentBytes))
        }
        if let data = item as? Data, data.count <= maxAttachmentBytes {
            return htmlString(fromData: data)
        }
        if let url = item as? URL, url.isFileURL,
           let data = readCapped(url) { return htmlString(fromData: data) }
        if let dictionary = item as? [String: Any] { return htmlString(fromDictionary: dictionary) }
        if let dictionary = item as? NSDictionary {
            return htmlString(fromDictionary: dictionary as? [String: Any] ?? [:])
        }
        return nil
    }

    private static func readCapped(_ url: URL) -> Data? {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize),
           size > maxAttachmentBytes {
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var data = Data()
        while let chunk = (try? handle.read(upToCount: 262_144)) ?? nil, !chunk.isEmpty {
            if data.count + chunk.count > maxAttachmentBytes { return nil }
            data.append(chunk)
        }
        return data
    }

    private static func htmlString(fromData data: Data, encodingName: String? = nil) -> String? {
        guard data.count <= maxAttachmentBytes else { return nil }
        if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
           let dictionary = plist as? [String: Any],
           let html = htmlString(fromDictionary: dictionary) {
            return html
        }
        if let encodingName {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(encodingName as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
                if let string = String(data: data, encoding: encoding), string.contains("<") {
                    return string
                }
            }
        }
        if let string = String(data: data, encoding: .utf8), string.contains("<") {
            return string
        }
        if data.count >= 2,
           ((data[data.startIndex] == 0xFF && data[data.index(after: data.startIndex)] == 0xFE)
            || (data[data.startIndex] == 0xFE && data[data.index(after: data.startIndex)] == 0xFF)),
           let string = String(data: data, encoding: .utf16), string.contains("<") {
            return string
        }
        return nil
    }

    /// Prefer WebMainResource from Apple web-archive plists so binary
    /// subresources (images, scripts, fonts) are never decoded as HTML.
    private static func htmlString(fromDictionary dictionary: [String: Any]) -> String? {
        if let main = dictionary["WebMainResource"] as? [String: Any],
           let html = htmlResource(from: main) {
            return html
        }
        if let html = htmlResource(from: dictionary) {
            return html
        }
        for key in ["HTML", "html", "WebResourceData", "webpage"] {
            if let string = dictionary[key] as? String, string.contains("<") {
                return String(string.prefix(maxAttachmentBytes))
            }
            if let data = dictionary[key] as? Data, let string = htmlString(fromData: data) { return string }
        }
        return nil
    }

    private static func htmlResource(from resource: [String: Any]) -> String? {
        if let mime = (resource["WebResourceMIMEType"] as? String)?.lowercased(),
           !mime.contains("html"), !mime.contains("xml") {
            return nil
        }
        let encodingName = resource["WebResourceTextEncodingName"] as? String
        if let data = resource["WebResourceData"] as? Data {
            return htmlString(fromData: data, encodingName: encodingName)
        }
        if let string = resource["WebResourceData"] as? String, string.contains("<") {
            return String(string.prefix(maxAttachmentBytes))
        }
        return nil
    }

    // MARK: - HTML to text (lightweight; app-side ArticleExtractor is the
    // full readability pass for URL shares)

    nonisolated static func text(fromHTML html: String) -> String? {
        var scope = String(html.prefix(maxAttachmentBytes))
        for tag in ["article", "main"] {
            if let inner = firstInnerHTML(tag: tag, in: scope), inner.count > 200 {
                scope = inner
                break
            }
        }
        var working = replacing(#"<!--[\s\S]*?-->"#, in: scope, with: " ")
        for tag in ["script", "style", "noscript", "svg", "nav", "header", "footer",
                    "aside", "form", "button", "select", "textarea", "dialog", "figure",
                    "template"] {
            working = replacing(#"<\s*"# + tag + #"\b[^>]*>[\s\S]*?</\s*"# + tag + #"\s*>"#,
                                in: working, with: "\n\n")
        }
        for _ in 0..<4 {
            let next = replacing(
                #"<(div|section|article|span|p|li|ul|ol|table|aside|figure|blockquote|h[1-6])\b[^>]*(?:\bhidden\b(?!\s*=\s*["']false)|aria-hidden\s*=\s*["']true["']|style\s*=\s*["'][^"']*(?:display\s*:\s*none|visibility\s*:\s*hidden)[^"']*["'])[^>]*>[\s\S]*?</\1\s*>"#,
                in: working, with: "\n\n")
            if next == working { break }
            working = next
        }
        working = replacing(#"(?i)<h1\b[^>]*>"#, in: working, with: "\n\n# ")
        working = replacing(#"(?i)<h2\b[^>]*>"#, in: working, with: "\n\n## ")
        working = replacing(#"(?i)<h[3-6]\b[^>]*>"#, in: working, with: "\n\n### ")
        working = replacing(#"(?i)<li\b[^>]*>"#, in: working, with: "\n\n• ")
        working = replacing(#"(?i)<blockquote\b[^>]*>"#, in: working, with: "\n\n> ")
        working = replacing(#"(?i)<br\s*/?>"#, in: working, with: "\n")
        working = replacing(#"(?i)</(p|h[1-6]|li|blockquote|pre|tr|div|section)>"#,
                            in: working, with: "\n\n")
        working = replacing(#"<[^>]+>"#, in: working, with: " ")
        working = decodeEntities(working)

        var seen = Set<String>()
        var lines: [String] = []
        for rawLine in working.components(separatedBy: .newlines) {
            let line = rawLine.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            guard line.count >= 2, !isBoilerplateLine(line) else { continue }
            let key = line.lowercased()
            guard seen.insert(key).inserted else { continue }
            lines.append(line)
        }
        let text = String(lines.joined(separator: "\n\n").prefix(maxStoredCharacters))
        return text.isEmpty ? nil : text
    }

    private nonisolated static func isBoilerplateLine(_ line: String) -> Bool {
        guard line.count < 120 else { return false }
        let lower = line.lowercased()
        let markers = ["cookie", "accept all", "privacy policy", "terms of use",
                       "all rights reserved", "advertisement", "subscribe", "sign up",
                       "follow us", "share this", "read more", "related articles",
                       "skip to content", "copyright"]
        return markers.contains { lower.contains($0) }
    }

    /// Balanced-tag extraction: a non-greedy regex stops at the first
    /// nested `</article>`/`</main>`, truncating wrapped articles.
    private nonisolated static func firstInnerHTML(tag: String, in html: String) -> String? {
        guard let openRegex = try? NSRegularExpression(
            pattern: #"<\s*"# + tag + #"\b[^>]*>"#, options: [.caseInsensitive]),
              let tagRegex = try? NSRegularExpression(
                pattern: #"<\s*(/?)\s*"# + tag + #"\b[^>]*?(/?)>"#,
                options: [.caseInsensitive]),
              let open = openRegex.firstMatch(
                in: html, range: NSRange(html.startIndex..., in: html)),
              let openRange = Range(open.range, in: html) else { return nil }
        if html[openRange].hasSuffix("/>") { return nil }
        var depth = 1
        var searchStart = openRange.upperBound
        while searchStart < html.endIndex,
              let match = tagRegex.firstMatch(
                in: html,
                range: NSRange(searchStart..., in: html)),
              let matchRange = Range(match.range, in: html) {
            let isClosing = match.range(at: 1).length > 0
            let isSelfClosing = match.range(at: 2).length > 0
            if isClosing {
                depth -= 1
                if depth == 0 {
                    return String(html[openRange.upperBound..<matchRange.lowerBound])
                }
            } else if !isSelfClosing {
                depth += 1
            }
            searchStart = matchRange.upperBound
        }
        return nil
    }

    private nonisolated static func replacing(_ pattern: String, in string: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return string
        }
        return regex.stringByReplacingMatches(
            in: string, range: NSRange(string.startIndex..., in: string), withTemplate: template)
    }

    private nonisolated static func decodeEntities(_ string: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"&(?:([a-zA-Z]+)|#(\d+)|#x([0-9a-fA-F]+));"#) else {
            return string
        }
        let named: [String: String] = [
            "nbsp": " ", "amp": "&", "lt": "<", "gt": ">",
            "quot": "\"", "apos": "'", "rsquo": "'",
            "lsquo": "'", "rdquo": "\"", "ldquo": "\"",
            "mdash": "—", "ndash": "–", "hellip": "…",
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

    // MARK: - Hand-off to the app

    @discardableResult
    private func store(urlString: String?, text: String?, title: String?, sourceURL: String?) -> Bool {
        DispatchQueue.main.async { [weak self] in
            self?.updatePreviewMeta(title: title, sourceURL: sourceURL ?? urlString, text: text)
        }
        let storedText = text.map { String($0.prefix(Self.maxStoredCharacters)) }
        let cleanTitle = title.map { String($0.prefix(500)) }
        let cleanSourceURL = ClipboardSharePayload
            .sanitizedStoredURLString(sourceURL)
        let cleanURL = ClipboardSharePayload.sanitizedStoredURLString(urlString)
        var storedInAppGroup = false
        var didAutoCopy = false
        if let defaults = AppGroupResolver.defaults {
            // Queue by ID with TTL (primary); legacy single-slot keys
            // kept for the current app consumer, de-duplicated on drain.
            SharedInboxQueue.append(
                SharedInboxRecord(
                    text: storedText, url: storedText == nil ? cleanURL : nil,
                    title: cleanTitle, sourceURL: cleanSourceURL),
                to: defaults)
            if let storedText {
                defaults.set(storedText, forKey: Self.pendingTextKey)
                defaults.set(cleanTitle, forKey: Self.pendingTitleKey)
                defaults.set(cleanSourceURL, forKey: Self.pendingSourceURLKey)
                defaults.removeObject(forKey: Self.pendingURLKey)
                // The clipboard payload below is the reliable handoff
                // (the App Group may not be provisioned under free
                // signing); the auto-copy preference is honoured as
                // its plain-text representation instead of a separate
                // copy the payload would overwrite.
            } else if let cleanURL {
                defaults.set(cleanURL, forKey: Self.pendingURLKey)
                defaults.removeObject(forKey: Self.pendingTextKey)
                defaults.removeObject(forKey: Self.pendingTitleKey)
                defaults.removeObject(forKey: Self.pendingSourceURLKey)
            }
            storedInAppGroup = true
        }
        // Clipboard-first handoff: free sideload signing does not provision
        // the App Group, so the pasteboard is the reliable channel. The
        // payload is written under a PocketVoice pasteboard type (plus
        // the PocketVoiceShare:v1 marker as plain text), local-only and
        // expiring, so the app can recognise it without reading — and
        // prompting on — unrelated clipboard content.
        var payloadString: String?
        // Double-import race: writing BOTH the App Group inbox and a
        // clipboard payload made the app import the same share twice.
        // The payload is only the fallback when no inbox exists;
        // auto-copy plain text (below) is not a payload, so it cannot
        // trigger a second import.
        let autoCopyEnabled = (AppGroupResolver.defaults
            ?? UserDefaults.standard).bool(forKey: Self.autoCopyKey)
        if storedInAppGroup, let storedText, autoCopyEnabled {
            // Local-only + expiring: plain `string =` synced article
            // text to other devices via Universal Clipboard.
            UIPasteboard.general.setItems(
                [[UTType.plainText.identifier: storedText]],
                options: [
                    .localOnly: true,
                    .expirationDate: Date().addingTimeInterval(
                        ClipboardSharePayload.timeToLive),
                ]
            )
            didAutoCopy = true
        } else if !storedInAppGroup, let storedText {
            let expiry = Date().addingTimeInterval(ClipboardSharePayload.timeToLive)
            let payload = ClipboardSharePayload(
                title: cleanTitle, sourceURL: cleanSourceURL,
                body: storedText, expiresAt: expiry
            )
            ClipboardSharePayload.writeToPasteboard(
                payload,
                plainTextOverride: autoCopyEnabled ? storedText : nil
            )
            payloadString = payload.encodedString()
            didAutoCopy = true
        } else if !storedInAppGroup, let cleanURL {
            let expiry = Date().addingTimeInterval(ClipboardSharePayload.timeToLive)
            let payload = ClipboardSharePayload(
                title: nil, sourceURL: nil, body: cleanURL, expiresAt: expiry
            )
            ClipboardSharePayload.writeToPasteboard(payload)
            payloadString = payload.encodedString()
            didAutoCopy = true
        }
        // Manual re-copy must restore the payload, not plain text, or
        // it would overwrite the handoff the app is waiting for.
        fallbackCopyValue = payloadString ?? storedText ?? cleanURL
        if didAutoCopy {
            copyButton.setTitle("Copied to clipboard", for: .normal)
        } else {
            copyButton.setTitle(storedInAppGroup ? "Copy text" : "Copy to clipboard", for: .normal)
        }
        copyButton.isHidden = fallbackCopyValue == nil
        if !storedInAppGroup, fallbackCopyValue == nil {
            // Sanitiser rejected the payload and no App Group exists:
            // nothing was stored or copied; do not claim success.
            statusLabel.text = "Could not save that share. Try sharing it again."
        }
        enableDoneButton()
        return storedInAppGroup
    }

    private func openApp(urlString: String, title: String?, storedInAppGroup: Bool) {
        var components = URLComponents()
        components.scheme = "pocketvoice"
        // Without an App Group, `store(...)` already placed the full
        // ClipboardSharePayload on the pasteboard. Opening `paste-share`
        // avoids importing the same share twice (once from the deep link and
        // once from `consumeClipboardShare`).
        components.host = storedInAppGroup ? "inbox" : "paste-share"
        open(components, title: title, storedInAppGroup: storedInAppGroup)
    }

    private func openApp(text: String, title: String?, storedInAppGroup: Bool) {
        var components = URLComponents()
        components.scheme = "pocketvoice"
        // Without an App Group, `store(...)` already placed the full text
        // (up to 2M chars) in ClipboardSharePayload on the pasteboard. Using
        // `paste-share` prevents a truncated 2,000-char deep-link import
        // alongside the full clipboard payload.
        components.host = storedInAppGroup ? "inbox" : "paste-share"
        open(components, title: title, storedInAppGroup: storedInAppGroup)
    }

    private func open(_ components: URLComponents, title: String?, storedInAppGroup: Bool) {
        guard let url = components.url else { finish(); return }
        let handleResult: (Bool) -> Void = { [weak self] opened in
            DispatchQueue.main.async {
                if opened {
                    self?.finish()
                } else if storedInAppGroup {
                    self?.postLaunchNotificationIfAuthorized(title: title) { notified in
                        DispatchQueue.main.async {
                            self?.statusLabel.text = notified
                                ? "Page text saved. Tap the notification or open Pocket Reader to listen."
                                : "Page text saved. Open Pocket Reader to listen (or use the Read Text Shortcut for 1-tap launch)."
                        }
                    }
                } else {
                    // No App Group (free signing): text is on the clipboard
                    // with a PocketVoice marker; notification tap opens the
                    // app, which imports it automatically.
                    self?.postLaunchNotificationIfAuthorized(title: title) { notified in
                        DispatchQueue.main.async {
                            self?.statusLabel.text = notified
                                ? "Copied. Tap the notification or open Pocket Reader to listen."
                                : "Copied. Open Pocket Reader to listen."
                        }
                    }
                }
            }
        }

        extensionContext?.open(url, completionHandler: handleResult)
    }

    private func postLaunchNotificationIfAuthorized(title: String?, completion: @escaping (Bool) -> Void) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized
                    || settings.authorizationStatus == .provisional
                    || settings.authorizationStatus == .ephemeral else {
                completion(false)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "Ready to read in Pocket Reader"
            // No page title on the lock screen.
            _ = title
            content.body = "Tap to open Pocket Reader with the shared page."
            let request = UNNotificationRequest(
                identifier: "pocketvoice-share-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            center.add(request) { error in
                completion(error == nil)
            }
        }
    }
}
