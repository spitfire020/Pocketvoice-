import Foundation
import Observation
import UIKit
import UniformTypeIdentifiers

struct ComposeSeed: Equatable, Identifiable {
    let id: UUID
    var text: String?
    var editingClipID: UUID?

    init(id: UUID = UUID(), text: String? = nil, editingClipID: UUID? = nil) {
        self.id = id
        self.text = text
        self.editingClipID = editingClipID
    }
}

enum ImportRequest: Equatable {
    case addPicker
    case paste
    case write
    case edit(clipID: UUID, text: String)
    case url(prefill: String?)
    case file(subtitlesOnly: Bool = false)
    case scan
    case feed(initialURL: String?)
}

/// An import that arrived from outside the app process (deep link,
/// share inbox, clipboard payload, Shortcut). The custom URL scheme
/// and pasteboard type are not authentication — any app/webpage can
/// forge them — so these are staged for explicit confirmation before
/// any fetch or Library write. Persisted so staging survives process
/// death; the legacy inbox keys may then be cleared safely.
/// NOTE (cross-boundary): `PocketVoiceApp` (Area 1) still owns
/// `continue` autoplay, tab-route presentation dismissal, and
/// clipboard changeCount marking; those cannot be fixed importer-side
/// and are listed as exceptions in the Area 5 PR.
struct PendingExternalImport: Codable, Equatable, Identifiable {
    var id: UUID
    var createdAt: Date
    var url: String?
    var text: String?
    var title: String?
    var sourceURL: String?

    var dedupeKey: String {
        (url ?? "") + "\u{1}" + (text ?? "") + "\u{1}"
            + (title ?? "") + "\u{1}" + (sourceURL ?? "")
    }
    var host: String? {
        (url ?? sourceURL).flatMap { URL(string: $0)?.host }
    }
    var summary: String {
        if let url {
            return "Fetch and import \(host ?? url)?"
        }
        let preview = (title?.isEmpty == false ? title! : nil)
            ?? String((text ?? "").prefix(120))
        return "Import shared text\(preview.isEmpty ? "" : ": \u{201C}\(preview)\u{201D}")?"
    }
}

/// Shared ingestion pipeline owned by `AppState`.
/// Handles file/EPUB/PDF/DOCX/TXT/subtitle imports, clipboard paste, URL/article
/// extraction, camera scans, RSS/Podcast feeds, and Safari Share / Shortcuts
/// handoffs — saving directly to `LibraryStore` without passing through an editor.
@Observable
@MainActor
final class ImportCoordinator {
    enum ActiveSheet: Identifiable, Equatable {
        case addPicker
        case scan
        case feed(initialURL: String?)
        case urlEntry(prefill: String?)
        case composer(ComposeSeed)

        var id: String {
            switch self {
            case .addPicker: return "addPicker"
            case .scan: return "scan"
            case .feed(let url): return "feed-\(url ?? "")"
            case .urlEntry(let prefill): return "urlEntry-\(prefill ?? "")"
            case .composer(let seed): return "composer-\(seed.id.uuidString)"
            }
        }
    }

    static let maxImportBytes = 20_000_000
    static var maxCharacters: Int { ArticleExtractor.maxCharacters }

    @ObservationIgnored weak var appState: AppState?

    var activeSheet: ActiveSheet?
    var isPresentingFileImporter = false
    var subtitleImportOnly = false
    var showYouTubeHelp = false
    var isScanProcessing = false

    var isExtracting = false
    var isImportingDocument = false
    var isWorking: Bool { isExtracting || isImportingDocument }
    var progressMessage: String?

    var notice: String?
    var errorMessage: String?
    var retryAction: (() -> Void)?

    /// Set when an incoming share/deep-link import runs during launch so
    /// `resumeLastDocumentIfNeeded` does not clobber it.
    @ObservationIgnored var didHandleImportOnLaunch = false

    @ObservationIgnored private var extractTask: Task<Void, Never>?
    @ObservationIgnored private var activeExtractID: UUID?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var activeImportID: UUID?
    @ObservationIgnored private var pendingAfterOnboarding: [() -> Void] = []
    @ObservationIgnored private var deferredPresentationTask: Task<Void, Never>?
    @ObservationIgnored private var presentationGeneration = 0

    /// External imports awaiting confirmation (FIFO; UI shows first).
    var pendingExternalImports: [PendingExternalImport] = []
    var pendingExternalImport: PendingExternalImport? {
        pendingExternalImports.first
    }
    @ObservationIgnored private var pendingTerminalCallbacks: [UUID: () -> Void] = [:]
    private static let pendingExternalKey = "pendingExternalImportsV1"
    private static let maxPendingExternal = 10

    init() {
        pendingExternalImports = Self.loadPendingExternal()
        drainSharedInboxQueue()
    }

    private static func loadPendingExternal(
        defaults: UserDefaults = .standard, now: Date = Date()
    ) -> [PendingExternalImport] {
        guard let data = defaults.data(forKey: pendingExternalKey),
              let items = try? JSONDecoder().decode(
                [PendingExternalImport].self, from: data)
        else { return [] }
        // Persisted staging is untrusted on decode: re-apply caps
        // and URL sanitisation, dedupe, and bound the queue.
        var seen = Set<String>()
        let usable = items.compactMap { item -> PendingExternalImport? in
            guard item.createdAt <= now.addingTimeInterval(
                      ClipboardSharePayload.expirySkew),
                  now.timeIntervalSince(item.createdAt)
                      <= ClipboardSharePayload.timeToLive else { return nil }
            var clean = item
            clean.text = item.text.map {
                String($0.prefix(ArticleExtractor.maxArticleCharacters))
            }
            clean.url = ClipboardSharePayload.sanitizedStoredURLString(item.url)
            clean.title = item.title.map { String($0.prefix(500)) }
            clean.sourceURL = ClipboardSharePayload
                .sanitizedStoredURLString(item.sourceURL)
            let hasText = !(clean.text?.trimmingCharacters(
                in: .whitespacesAndNewlines).isEmpty ?? true)
            guard hasText || clean.url != nil,
                  seen.insert(clean.dedupeKey).inserted else { return nil }
            return clean
        }
        return Array(usable.suffix(maxPendingExternal))
    }

    private func persistPendingExternal() {
        if pendingExternalImports.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.pendingExternalKey)
        } else if let data = try? JSONEncoder().encode(pendingExternalImports) {
            UserDefaults.standard.set(data, forKey: Self.pendingExternalKey)
        }
    }

    /// Stages an external import for confirmation. Returns false only
    /// for empty content. De-duplicates identical content (the same
    /// share can arrive via queue + legacy keys + clipboard).
    @discardableResult
    func stageExternalImport(
        url: String?, text: String?, title: String?, sourceURL: String?,
        onTerminal: (() -> Void)? = nil
    ) -> Bool {
        let cleanText = text.map {
            String($0.prefix(ArticleExtractor.maxArticleCharacters))
        }
        let hasText = !(cleanText?.trimmingCharacters(
            in: .whitespacesAndNewlines).isEmpty ?? true)
        let cleanURL = url.flatMap {
            ClipboardSharePayload.sanitizedStoredURLString($0)
        }
        // Single confirmation gate (104x108 reconciliation): the
        // app-level alert in PR #108 already confirmed this exact
        // payload (url, text, title and sourceURL), so execute now
        // instead of staging a second confirmation. One-shot and
        // short-lived; anything else stages below as before.
        if ExternalImportConfirmationGate.consume(
            url: url, text: text, title: title, sourceURL: sourceURL) {
            // The same share may already be staged (queue + legacy
            // keys + clipboard arrivals): executing the confirmed
            // copy must remove the staged duplicate, or the user is
            // asked to confirm/import it a second time.
            let duplicateKey = PendingExternalImport(
                id: UUID(), createdAt: Date(),
                url: hasText ? nil : cleanURL,
                text: hasText ? cleanText : nil,
                title: title.map { String($0.prefix(500)) },
                sourceURL: ClipboardSharePayload.sanitizedStoredURLString(sourceURL)
            ).dedupeKey
            let duplicates = pendingExternalImports.filter {
                $0.dedupeKey == duplicateKey
            }
            if !duplicates.isEmpty {
                pendingExternalImports.removeAll {
                    $0.dedupeKey == duplicateKey
                }
                persistPendingExternal()
                for duplicate in duplicates {
                    pendingTerminalCallbacks.removeValue(
                        forKey: duplicate.id)?()
                }
            }
            if text == nil, let cleanURL {
                extractURL(cleanURL, shared: false, onTerminal: onTerminal)
            } else if hasText, let cleanText {
                // Execute the cleaned/capped/sanitised payload the
                // gate keyed on, never the raw caller values.
                let cleanTitle = title.map { String($0.prefix(500)) }
                let cleanSource = ClipboardSharePayload
                    .sanitizedStoredURLString(sourceURL)
                Task { @MainActor [weak self] in
                    guard let self else { onTerminal?(); return }
                    let accepted = await accept(
                        ImportedText(
                            title: cleanTitle, text: cleanText,
                            sourceURL: cleanSource.flatMap { URL(string: $0) }
                        ),
                        shared: true
                    ) != nil
                    if !accepted {
                        errorMessage = "Couldn't save that shared text to Library."
                    }
                    onTerminal?()
                }
            } else {
                onTerminal?()
            }
            return true
        }
        guard hasText || cleanURL != nil else {
            onTerminal?()
            return false
        }
        let item = PendingExternalImport(
            id: UUID(),
            createdAt: Date(),
            url: hasText ? nil : cleanURL,
            text: hasText ? cleanText : nil,
            title: title.map { String($0.prefix(500)) },
            sourceURL: ClipboardSharePayload.sanitizedStoredURLString(sourceURL)
        )
        if let existing = pendingExternalImports.first(
            where: { $0.dedupeKey == item.dedupeKey }) {
            if let onTerminal {
                let prior = pendingTerminalCallbacks[existing.id]
                pendingTerminalCallbacks[existing.id] = {
                    prior?()
                    onTerminal()
                }
            }
            return true
        }
        pendingExternalImports.append(item)
        if pendingExternalImports.count > Self.maxPendingExternal {
            let dropped = pendingExternalImports.removeFirst()
            pendingTerminalCallbacks.removeValue(forKey: dropped.id)?()
            // Bounded queue, but never silently: the dropped share
            // is named in a notice instead of vanishing.
            notice = "An older shared import was dropped because too many were waiting for confirmation."
        }
        if let onTerminal {
            pendingTerminalCallbacks[item.id] = onTerminal
        }
        persistPendingExternal()
        didHandleImportOnLaunch = true
        return true
    }

    func confirmPendingExternalImport() {
        guard !pendingExternalImports.isEmpty else { return }
        let item = pendingExternalImports.removeFirst()
        persistPendingExternal()
        let onTerminal = pendingTerminalCallbacks.removeValue(forKey: item.id)
        if let url = item.url {
            extractURL(url, shared: false, onTerminal: onTerminal)
        } else if let text = item.text {
            Task { @MainActor [weak self] in
                guard let self else { onTerminal?(); return }
                let accepted = await accept(
                    ImportedText(
                        title: item.title,
                        text: text,
                        sourceURL: item.sourceURL.flatMap { URL(string: $0) }
                    ),
                    shared: true
                ) != nil
                if !accepted {
                    errorMessage = "Couldn't save that shared text to Library."
                }
                onTerminal?()
            }
        } else {
            onTerminal?()
        }
    }

    func cancelPendingExternalImport() {
        guard !pendingExternalImports.isEmpty else { return }
        let item = pendingExternalImports.removeFirst()
        persistPendingExternal()
        pendingTerminalCallbacks.removeValue(forKey: item.id)?()
        notice = "Shared import cancelled."
    }

    /// Drains queued share/Shortcut records (App Group + standard)
    /// into the confirmation queue, clearing by ID only.
    func drainSharedInboxQueue() {
        var sources: [UserDefaults] = [.standard]
        if let group = AppGroupResolver.defaults {
            sources.insert(group, at: 0)
        }
        for defaults in sources {
            let records = SharedInboxQueue.load(from: defaults)
            guard !records.isEmpty else { continue }
            for record in records {
                stageExternalImport(
                    url: record.url, text: record.text,
                    title: record.title, sourceURL: record.sourceURL
                )
            }
            SharedInboxQueue.remove(
                ids: Set(records.map(\.id)), from: defaults)
        }
    }

    var importContentTypes: [UTType] {
        subtitleImportOnly
            ? [
                UTType(filenameExtension: "srt") ?? .plainText,
                UTType(filenameExtension: "vtt") ?? .plainText,
                .plainText,
            ]
            : [
                .plainText, .text, .pdf, .image,
                UTType(filenameExtension: "docx") ?? .data,
                UTType(filenameExtension: "srt") ?? .plainText,
                UTType(filenameExtension: "vtt") ?? .plainText,
            ] + DocumentImporter.epubContentTypes
    }

    // MARK: - Onboarding deferral

    private var isOnboardingActive: Bool {
        !UserDefaults.standard.bool(forKey: "hasSeenOnboarding")
    }

    func flushPendingAfterOnboarding() {
        guard !isOnboardingActive else { return }
        let actions = pendingAfterOnboarding
        pendingAfterOnboarding.removeAll()
        for action in actions {
            action()
        }
    }

    private func runOrDeferForOnboarding(_ action: @escaping () -> Void) {
        if isOnboardingActive {
            pendingAfterOnboarding.append(action)
        } else {
            action()
        }
    }

    // MARK: - Presentation helpers

    var hasActivePresentation: Bool {
        activeSheet != nil || isPresentingFileImporter || showYouTubeHelp
    }

    private var hasAnyPresentation: Bool {
        hasActivePresentation || (appState?.presentSettings == true)
    }

    func dismissAllPresentations() {
        deferredPresentationTask?.cancel()
        deferredPresentationTask = nil
        activeSheet = nil
        isPresentingFileImporter = false
        showYouTubeHelp = false
        appState?.cancelPendingSettingsPresentation()
    }

    /// Presents a new sheet, file importer, or alert cleanly. If another
    /// presentation is currently visible, dismisses it first so SwiftUI does
    /// not drop the second presentation on the same presenter.
    private func presentAfterDismissingIfNeeded(_ present: @escaping () -> Void) {
        deferredPresentationTask?.cancel()
        presentationGeneration += 1
        let generation = presentationGeneration
        if hasAnyPresentation {
            activeSheet = nil
            isPresentingFileImporter = false
            showYouTubeHelp = false
            appState?.cancelPendingSettingsPresentation()
            deferredPresentationTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, let self,
                      self.presentationGeneration == generation else { return }
                present()
            }
        } else {
            present()
        }
    }

    // MARK: - Entry points

    func request(_ request: ImportRequest) {
        // Capture paste content now: deferring the read to after
        // onboarding would import whatever the clipboard holds then.
        if case .paste = request, isOnboardingActive {
            let captured = UIPasteboard.general.hasStrings
                ? UIPasteboard.general.string : nil
            runOrDeferForOnboarding { [weak self] in
                guard let self else { return }
                self.dismissAllPresentations()
                if let captured {
                    self.importPastedString(captured)
                } else {
                    self.errorMessage = "Clipboard is empty — copy some text or a link first."
                }
            }
            return
        }
        runOrDeferForOnboarding { [weak self] in
            self?.performRequest(request)
        }
    }

    private func performRequest(_ request: ImportRequest) {
        switch request {
        case .addPicker:
            presentAfterDismissingIfNeeded { [weak self] in
                self?.activeSheet = .addPicker
            }
        case .paste:
            dismissAllPresentations()
            importPastedClipboard()
        case .write:
            presentAfterDismissingIfNeeded { [weak self] in
                self?.activeSheet = .composer(ComposeSeed())
            }
        case .edit(let clipID, let text):
            presentAfterDismissingIfNeeded { [weak self] in
                self?.activeSheet = .composer(ComposeSeed(text: text, editingClipID: clipID))
            }
        case .url(let prefill):
            presentAfterDismissingIfNeeded { [weak self] in
                self?.activeSheet = .urlEntry(prefill: prefill)
            }
        case .file(let subtitlesOnly):
            presentAfterDismissingIfNeeded { [weak self] in
                self?.subtitleImportOnly = subtitlesOnly
                self?.isPresentingFileImporter = true
            }
        case .scan:
            guard DocumentScanView.isAvailable else {
                errorMessage = "Camera document scanning isn't available on this device."
                return
            }
            presentAfterDismissingIfNeeded { [weak self] in
                self?.activeSheet = .scan
            }
        case .feed(let initialURL):
            presentAfterDismissingIfNeeded { [weak self] in
                self?.activeSheet = .feed(initialURL: initialURL)
            }
        }
    }

    func clearMessages() {
        notice = nil
        errorMessage = nil
        retryAction = nil
    }

    func cancel() {
        deferredPresentationTask?.cancel()
        deferredPresentationTask = nil
        presentationGeneration += 1
        pendingAfterOnboarding.removeAll()
        cancelExtraction()
        importTask?.cancel()
        importTask = nil
        activeImportID = nil
        isImportingDocument = false
        progressMessage = nil
    }

    private func cancelExtraction() {
        extractTask?.cancel()
        extractTask = nil
        activeExtractID = nil
        isExtracting = false
        if !isImportingDocument {
            progressMessage = nil
        }
    }

    // MARK: - Clipboard paste

    func importPastedClipboard() {
        guard !isExtracting else { return }
        guard UIPasteboard.general.hasStrings,
              let rawPasted = UIPasteboard.general.string else {
            retryAction = nil
            errorMessage = "Clipboard is empty — copy some text or a link first."
            return
        }
        importPastedString(rawPasted)
    }

    /// Processes a raw pasted string (Share payload, subtitles, single URL, or plain text).
    /// Separated from `UIPasteboard.general` so routing can be unit-tested directly.
    func importPastedString(_ rawPasted: String) {
        switch ClipboardSharePayload.parse(rawPasted) {
        case .valid(let payload):
            // A marked payload is external content even when Paste was
            // tapped: confirm host/text before fetching or saving.
            if payload.isURLBody {
                let url = payload.body.trimmingCharacters(in: .whitespacesAndNewlines)
                stageExternalImport(
                    url: url, text: nil,
                    title: payload.title, sourceURL: payload.sourceURL)
            } else {
                stageExternalImport(
                    url: nil, text: payload.body,
                    title: payload.title, sourceURL: payload.sourceURL)
            }
            return
        case .expired:
            retryAction = nil
            errorMessage = "That shared text has expired — share it again from Safari, or paste the text directly."
            return
        case .empty:
            // Marked payload with no body: falling through would
            // save the literal marker/header as a clip.
            retryAction = nil
            errorMessage = "That shared text was empty — share it again, or paste the text directly."
            return
        case .notSharePayload:
            break
        }

        let pasted = rawPasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pasted.isEmpty else {
            retryAction = nil
            errorMessage = "Clipboard is empty — copy some text or a link first."
            return
        }

        errorMessage = nil
        retryAction = nil
        notice = nil

        if SubtitleParser.looksLikeSubtitles(pasted) {
            let parsed = SubtitleParser.parse(pasted)
            if parsed.text.isEmpty {
                retryAction = nil
                errorMessage = "No readable text was found in those subtitles."
            } else {
                Task { @MainActor [weak self] in
                    _ = await self?.accept(ImportedText(text: parsed.text, warnings: parsed.warnings))
                }
            }
        } else if ArticleExtractor.looksLikeSingleURL(pasted) {
            extractURL(pasted, shared: false)
        } else {
            cancelExtraction()
            let wasTruncated = pasted.count > ArticleExtractor.maxArticleCharacters
            let finalText = String(pasted.prefix(ArticleExtractor.maxArticleCharacters))
            var warnings: [String] = []
            if wasTruncated {
                warnings.append("Pasted text was shortened to \(ArticleExtractor.maxArticleCharacters.formatted()) characters.")
            }
            Task { @MainActor [weak self] in
                _ = await self?.accept(ImportedText(text: finalText, warnings: warnings))
            }
        }
    }

    // MARK: - File & document import

    func handleFileImport(_ result: Result<[URL], Error>) {
        errorMessage = nil
        retryAction = nil
        notice = nil
        switch result {
        case .success(let urls):
            guard let picked = urls.first else { return }
            cancelExtraction()
            let accessed = picked.startAccessingSecurityScopedResource()
            let ext = picked.pathExtension.lowercased()
            if ext == "docx" || ext == "pdf" || ext == "zip"
                || DocumentImporter.isDocument(picked)
                || DocumentImporter.isImageFile(picked) {
                importDocument(picked, accessed: accessed)
                return
            }
            if let fileType = UTType(filenameExtension: ext),
               fileType.conforms(to: .audiovisualContent) {
                if accessed { picked.stopAccessingSecurityScopedResource() }
                errorMessage = "That file type isn't supported for text import."
                return
            }
            importTask?.cancel()
            let importID = UUID()
            activeImportID = importID
            isImportingDocument = true
            progressMessage = "Importing \(picked.lastPathComponent)…"
            let intentToken = appState?.libraryStore.importIntentToken()
            importTask = Task { @MainActor [weak self] in
                var handedOff = false
                defer {
                    if !handedOff && accessed { picked.stopAccessingSecurityScopedResource() }
                    if !handedOff, let self, self.activeImportID == importID {
                        self.isImportingDocument = false
                        self.importTask = nil
                        self.activeImportID = nil
                        if !self.isExtracting {
                            self.progressMessage = nil
                        }
                    }
                }
                do {
                    enum FileOutcome {
                        case isEPUB
                        case imported(ImportedText)
                        case emptySubtitles
                    }
                    let maxBytes = Self.maxImportBytes
                    let outcome: FileOutcome = try await Task.detached(priority: .userInitiated) {
                        try DocumentImporter.withCoordinatedAccess(to: picked) { coordinatedURL in
                            if ext.isEmpty && DocumentImporter.looksLikeEPUBContainer(at: coordinatedURL) {
                                return .isEPUB
                            }
                            if let size = (try? coordinatedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize),
                               size > maxBytes {
                                throw NSError(
                                    domain: "PocketVoice",
                                    code: 10,
                                    userInfo: [NSLocalizedDescriptionKey: "That file is too large to import (maximum 20 MB)."]
                                )
                            }
                            let handle = try FileHandle(forReadingFrom: coordinatedURL)
                            defer { try? handle.close() }
                            // Loop: FileProviders may return short reads;
                            // a single read silently truncated imports.
                            var data = Data()
                            while let chunk = try handle.read(upToCount: 262_144),
                                  !chunk.isEmpty {
                                if data.count + chunk.count > maxBytes + 1 {
                                    data.append(chunk.prefix(maxBytes + 1 - data.count))
                                    break
                                }
                                data.append(chunk)
                            }
                            guard data.count <= maxBytes else {
                                throw NSError(
                                    domain: "PocketVoice",
                                    code: 10,
                                    userInfo: [NSLocalizedDescriptionKey: "That file is too large to import (maximum 20 MB)."]
                                )
                            }
                            // Content sniffing beats extension: a
                            // misnamed EPUB/DOCX/PDF/binary must not be
                            // decoded as mojibake text.
                            if DocumentImporter.looksLikeZipContainer(data)
                                || data.starts(with: Array("%PDF-".utf8)) {
                                return .isEPUB
                            }
                            let decoded: String?
                            if data.count >= 2 && ((data[0] == 0xFF && data[1] == 0xFE) || (data[0] == 0xFE && data[1] == 0xFF)) {
                                decoded = String(data: data, encoding: .utf16)
                            } else if DocumentImporter.looksLikeUTF16WithoutBOM(data) {
                                decoded = String(data: data, encoding: .utf16LittleEndian)
                                    ?? String(data: data, encoding: .utf16BigEndian)
                            } else if let utf8 = String(data: data, encoding: .utf8) {
                                decoded = utf8.hasPrefix("\u{FEFF}")
                                    ? String(utf8.dropFirst()) : utf8
                            } else if data.contains(0) {
                                decoded = nil
                            } else {
                                decoded = String(data: data, encoding: .windowsCP1252)
                            }
                            guard let content = decoded else {
                                throw NSError(
                                    domain: "PocketVoice",
                                    code: 11,
                                    userInfo: [NSLocalizedDescriptionKey: "Couldn't decode that file as text."]
                                )
                            }
                            let subtitleFormat: SubtitleFormat? = ext == "srt" ? .srt
                                : ext == "vtt" ? .vtt
                                : SubtitleParser.detectFormat(in: content)
                            if let subtitleFormat {
                                let parsed = SubtitleParser.parse(content, format: subtitleFormat)
                                guard !parsed.text.isEmpty else { return .emptySubtitles }
                                return .imported(ImportedText(
                                    title: ImportedText.title(fromFileURL: picked),
                                    text: parsed.text,
                                    warnings: parsed.warnings
                                ))
                            }
                            guard !content.trimmingCharacters(
                                in: .whitespacesAndNewlines).isEmpty else {
                                throw NSError(
                                    domain: "PocketVoice",
                                    code: 12,
                                    userInfo: [NSLocalizedDescriptionKey: "That file is empty."]
                                )
                            }
                            return .imported(ImportedText(
                                title: ImportedText.title(fromFileURL: picked),
                                text: content
                            ))
                        }
                    }.value
                    try Task.checkCancellation()
                    guard let self, self.activeImportID == importID else { return }
                    switch outcome {
                    case .isEPUB:
                        handedOff = true
                        self.importDocument(picked, accessed: accessed)
                    case .emptySubtitles:
                        self.errorMessage = "No readable text was found in that subtitle file."
                    case .imported(let imported):
                        _ = await self.accept(imported, intentToken: intentToken)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    guard let self, !Task.isCancelled, self.activeImportID == importID else { return }
                    self.errorMessage = "Couldn't read that file as text: \(error.localizedDescription)"
                }
            }
        case .failure(let error):
            if !(error is CancellationError) {
                errorMessage = "Import failed: \(error.localizedDescription)"
            }
        }
    }

    func importDocument(_ picked: URL, accessed: Bool) {
        importTask?.cancel()
        let intentToken = appState?.libraryStore.importIntentToken()
        let importID = UUID()
        activeImportID = importID
        isImportingDocument = true
        progressMessage = "Importing \(picked.lastPathComponent)…"
        if let appState {
            appState.selectedTab = .library
        }
        importTask = Task { @MainActor [weak self] in
            defer {
                if accessed { picked.stopAccessingSecurityScopedResource() }
                if let self, self.activeImportID == importID {
                    self.isImportingDocument = false
                    self.importTask = nil
                    self.activeImportID = nil
                    if !self.isExtracting {
                        self.progressMessage = nil
                    }
                }
            }
            do {
                let ext = picked.pathExtension.lowercased()
                let sniffed = await Task.detached(priority: .userInitiated) {
                    DocumentImporter.sniffedKind(at: picked)
                }.value
                let isEPUBFile = DocumentImporter.isEPUB(picked) || sniffed == .epub
                let isPDFFile = ext == "pdf" || sniffed == .pdf

                try await performDocumentImport(picked: picked, ext: ext, sniffed: sniffed, importID: importID, intentToken: intentToken)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled, self.activeImportID == importID else { return }
                self.retryAction = nil
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// EPUB/PDF/text dispatch extracted from importDocument's Task
    /// closure: the combined closure exceeded the type-checker
    /// budget (CI ImportCoordinator.swift:752).
    private func performDocumentImport(picked: URL, ext: String, sniffed: DocumentImporter.SniffedKind, importID: UUID, intentToken: Int?) async throws {
        let isEPUBFile = DocumentImporter.isEPUB(picked) || sniffed == .epub
        let isPDFFile = ext == "pdf" || sniffed == .pdf
            if isEPUBFile {
                var book = try await DocumentImporter.extractEPUBBook(from: picked)
                try Task.checkCancellation()
                guard activeImportID == importID else { return }
                let meta = await Task.detached(priority: .utility) {
                    CoverArt.epubMetadata(from: picked)
                }.value
                book.author = meta.author
                book.coverImageData = meta.coverImageData
                try Task.checkCancellation()
                guard activeImportID == importID else { return }
                _ = await acceptBook(book, intentToken: intentToken)
            } else if isPDFFile {
                let book = try await AdvancedImporter.extractPDFBook(from: picked) { [weak self] done, total in
                    // Throttle: one MainActor task per page flooded
                    // the main actor on 5,000-page books.
                    guard done == total || done % 25 == 0 else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.activeImportID == importID else { return }
                        self.progressMessage = "Importing PDF (\(done)/\(total))…"
                    }
                }
                try Task.checkCancellation()
                guard activeImportID == importID else { return }
                _ = await acceptBook(book, intentToken: intentToken)
            } else {
                let imported: ImportedText
                if ext == "docx" || sniffed == .docx {
                    imported = try await AdvancedImporter.extractDOCXImportedText(from: picked)
                } else if ext == "pdf" {
                    // Reached only if PDF book path above was not
                    // taken (kept for safety).
                    imported = try await AdvancedImporter.extractImportedText(from: picked)
                } else {
                    imported = try await DocumentImporter.extractImportedText(from: picked)
                }
                try Task.checkCancellation()
                guard activeImportID == importID else { return }
                _ = await accept(imported, intentToken: intentToken)
            }
    }

    // MARK: - URL & feed extraction

    /// `onTerminal` fires exactly once when the extraction reaches a
    /// terminal outcome (accepted, sheet presented, or error shown with
    /// retry). Share-inbox callers keep their payload until then, so a
    /// process death mid-extraction does not lose the shared URL.
    func extractURL(_ raw: String, shared: Bool = false, onTerminal: (() -> Void)? = nil) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onTerminal?()
            return
        }
        if shared {
            // External URL: confirm before any fetch (incl. feed
            // classification side effects). onTerminal fires only on
            // confirm-completion or cancel, so the inbox payload is
            // not cleared while merely staged.
            stageExternalImport(
                url: trimmed, text: nil, title: nil, sourceURL: nil,
                onTerminal: onTerminal)
            return
        }

        switch FeedImporter.classify(trimmed) {
        case .youtube:
            cancelExtraction()
            errorMessage = nil
            retryAction = nil
            appState?.selectedTab = .library
            runOrDeferForOnboarding { [weak self] in
                self?.presentAfterDismissingIfNeeded { [weak self] in
                    self?.showYouTubeHelp = true
                }
            }
            onTerminal?()
            return
        case .spotify:
            cancelExtraction()
            if case .urlEntry = activeSheet {
                activeSheet = nil
            }
            retryAction = nil
            appState?.selectedTab = .library
            errorMessage = "Spotify doesn't publish podcast RSS feeds or transcripts for other apps, "
                + "so Pocket Reader can't read that link. Paste the podcast's RSS feed URL or its "
                + "Apple Podcasts link (Add → RSS / Podcast), or paste the episode text."
            onTerminal?()
            return
        case .feed, .applePodcasts:
            cancelExtraction()
            errorMessage = nil
            retryAction = nil
            appState?.selectedTab = .library
            runOrDeferForOnboarding { [weak self] in
                self?.presentAfterDismissingIfNeeded { [weak self] in
                    self?.activeSheet = .feed(initialURL: trimmed)
                }
            }
            onTerminal?()
            return
        case .article, .invalid:
            break
        }

        // Validate before touching playback/navigation: an
        // invalid link must not kill a live stream or yank the
        // user to Library (import must not hijack, A x H).
        guard ArticleExtractor.validatedURL(from: trimmed) != nil else {
            errorMessage = "That doesn't look like a valid web link."
            retryAction = nil
            onTerminal?()
            return
        }
        cancelExtraction()
        appState?.liveStream.stop()
        errorMessage = nil
        retryAction = nil
        notice = nil
        if case .urlEntry = activeSheet {
            activeSheet = nil
        }
        appState?.selectedTab = .library

        let extractID = UUID()
        activeExtractID = extractID
        let intentToken = appState?.libraryStore.importIntentToken()
        isExtracting = true
        progressMessage = "Extracting article…"

        extractTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.activeExtractID == extractID {
                    self.isExtracting = false
                    self.extractTask = nil
                    self.activeExtractID = nil
                    if !self.isImportingDocument {
                        self.progressMessage = nil
                    }
                }
                onTerminal?()
            }
            do {
                let article = try await ArticleExtractor.extract(from: trimmed)
                try Task.checkCancellation()
                guard let self, self.activeExtractID == extractID else { return }
                // Detach before accept(): accept() cancels any
                // in-flight extraction, which would otherwise
                // cancel this very task mid-commit (oversized
                // text -> addBookAsync observed the cancellation
                // and the import was lost).
                self.extractTask = nil
                self.activeExtractID = nil
                self.isExtracting = false
                if !self.isImportingDocument {
                    self.progressMessage = nil
                }
                _ = await self.accept(article.importedText, shared: shared, intentToken: intentToken)
            } catch is CancellationError {
                // Defer releases the share payload so the inbox guard cannot wedge.
                return
            } catch {
                guard let self, !Task.isCancelled, self.activeExtractID == extractID else { return }
                if let extractionError = error as? ArticleExtractionError,
                   case .notHTML = extractionError,
                   let url = ArticleExtractor.validatedURL(from: trimmed),
                   let feed = try? await FeedImporter().loadFeed(from: url) {
                    guard !Task.isCancelled, self.activeExtractID == extractID else { return }
                    self.notice = "\(feed.title) is a podcast/RSS feed — pick an episode to import."
                    self.runOrDeferForOnboarding { [weak self] in
                        self?.presentAfterDismissingIfNeeded { [weak self] in
                            self?.activeSheet = .feed(initialURL: url.absoluteString)
                        }
                    }
                    return
                }
                if let extractionError = error as? ArticleExtractionError {
                    self.errorMessage = extractionError.errorDescription
                    self.retryAction = extractionError.isPaywallRelated
                        ? nil
                        : { [weak self] in self?.extractURL(trimmed, shared: shared) }
                    TTSEngine.logError(extractionError.errorDescription ?? "Extraction failed")
                } else {
                    let message = TTSEngine.friendlyMessage(for: error)
                    self.errorMessage = message
                    self.retryAction = { [weak self] in self?.extractURL(trimmed, shared: shared) }
                    TTSEngine.logError(message)
                }
            }
        }
    }

    // MARK: - Save & open

    @discardableResult
    func acceptSharedText(_ text: String, title: String?, sourceURL: String?) -> Bool {
        // External text: staged (persisted) for confirmation. True
        // means safely staged, so callers may clear legacy inbox keys.
        stageExternalImport(
            url: nil, text: text, title: title, sourceURL: sourceURL)
    }

    @discardableResult
    func accept(
        _ imported: ImportedText, shared: Bool = false, openReader: Bool = true,
        intentToken: Int? = nil
    ) async -> (clip: LibraryClip, isNew: Bool)? {
        guard let appState else { return nil }
        cancelExtraction()
        var imported = imported
        imported.title = imported.title.map { String($0.prefix(500)) }
        imported.sourceURL = imported.sourceURL.flatMap {
            NetworkSecurity.sanitizedStoredURL($0)
        }
        imported.coverImageURL = imported.coverImageURL.flatMap {
            NetworkSecurity.sanitizedHTTPSURL($0)
        }
        let trimmed = imported.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Nothing readable was found to import."
            return nil
        }
        if trimmed.count > Self.maxCharacters {
            let safeTrimmed = imported.capped(at: ArticleExtractor.maxArticleCharacters)
            let baseTitle = safeTrimmed.title?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let chapterPrefix = (baseTitle.flatMap { $0.isEmpty ? nil : $0 }) ?? "Part"
            let chapters = DocumentImporter.splitOversizedChapter(
                title: chapterPrefix,
                text: safeTrimmed.text,
                sourceRef: nil,
                limit: Self.maxCharacters
            )
            let sourceKind: BookSourceKind = safeTrimmed.sourceURL != nil ? .article : .text
            let book = ImportedBook(
                title: safeTrimmed.title,
                chapters: chapters,
                warnings: safeTrimmed.warnings,
                sourceKind: sourceKind,
                sourceURL: safeTrimmed.sourceURL,
                author: safeTrimmed.author,
                coverImageData: safeTrimmed.coverImageData
            )
            return await acceptBook(book, openReader: openReader, intentToken: intentToken)
        }
        let capped = imported.capped(at: ArticleExtractor.maxArticleCharacters)
        guard let result = appState.libraryStore.addOrFindText(
            text: capped.text,
            voice: appState.selectedVoice,
            sourceURL: capped.sourceURL?.absoluteString,
            sourceTitle: capped.title,
            author: capped.author,
            intentToken: intentToken
        ) else {
            errorMessage = "Couldn't save that item to Library."
            return nil
        }
        Task { @MainActor [weak self] in
            await self?.attachImportedArtwork(
                clipID: result.clip.id,
                author: capped.author,
                coverData: capped.coverImageData,
                coverURL: capped.coverImageURL
            )
        }

        var notices = capped.warnings
        if result.isNew {
            notices.append("Added to Library.")
        } else {
            notices.append("Already in Library.")
        }
        errorMessage = nil
        retryAction = nil
        notice = notices.isEmpty ? nil : notices.joined(separator: " ")
        appState.selectedTab = .library

        if openReader {
            let clipToOpen = result.clip
            runOrDeferForOnboarding { [weak self] in
                guard let self, let appState = self.appState,
                      appState.libraryStore.clip(withID: clipToOpen.id) != nil
                else { return }
                // Dismiss any active import sheet before opening the reader cover.
                if self.hasAnyPresentation {
                    self.dismissAllPresentations()
                    Task { @MainActor [weak appState] in
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        appState?.openLibraryClip(clipToOpen)
                    }
                } else {
                    appState.openLibraryClip(clipToOpen)
                }
            }
        }
        return result
    }

    @discardableResult
    func acceptBook(
        _ book: ImportedBook, openReader: Bool = true, intentToken: Int? = nil
    ) async -> (clip: LibraryClip, isNew: Bool)? {
        guard let appState else { return nil }
        cancelExtraction()

        // Keep short single-chapter imports without lazy OCR as normal Library clips.
        if book.chapters.count == 1,
           let sole = book.chapters.first,
           !sole.needsOCR,
           sole.text.count <= Self.maxCharacters {
            return await accept(
                ImportedText(
                    title: book.title,
                    text: sole.text,
                    sourceURL: book.sourceURL,
                    warnings: book.warnings,
                    author: book.author,
                    coverImageData: book.coverImageData
                ),
                openReader: openReader,
                intentToken: intentToken
            )
        }

        do {
            // Production commits go through addBookAsync: the sync
            // addBook bypassed the in-flight registry and the HxI
            // delete tombstone, so a book deleted during extraction
            // resurrected on commit and concurrent duplicates could
            // both insert.
            let result = try await appState.libraryStore.addBookAsync(
                title: book.title.map { String($0.prefix(500)) },
                sourceURL: book.sourceURL.flatMap {
                    NetworkSecurity.sanitizedStoredURL($0)?.absoluteString
                },
                sourceKind: book.sourceKind,
                chapters: book.chapters,
                voice: appState.selectedVoice,
                sourcePDFURL: book.sourcePDFURL,
                author: book.author,
                intentToken: intentToken
            )
            appState.libraryStore.applyCoverMetadata(
                clipID: result.clip.id,
                author: book.author,
                coverData: book.coverImageData
            )
            var notices = book.warnings
            if result.isNew {
                notices.append("Added book (\(book.chapters.count) chapters) to Library.")
            } else {
                notices.append("Already in Library.")
            }
            errorMessage = nil
            retryAction = nil
            notice = notices.isEmpty ? nil : notices.joined(separator: " ")
            appState.selectedTab = .library

            if openReader {
                let clipToOpen = result.clip
                runOrDeferForOnboarding { [weak self] in
                    guard let self, let appState = self.appState,
                      appState.libraryStore.clip(withID: clipToOpen.id) != nil
                else { return }
                    if self.hasAnyPresentation {
                        self.dismissAllPresentations()
                        Task { @MainActor [weak appState] in
                            try? await Task.sleep(nanoseconds: 200_000_000)
                            appState?.openLibraryClip(clipToOpen)
                        }
                    } else {
                        appState.openLibraryClip(clipToOpen)
                    }
                }
            }
            return result
        } catch {
            errorMessage = "Couldn't save book to Library: \(error.localizedDescription)"
            return nil
        }
    }

    private func attachImportedArtwork(
        clipID: UUID,
        author: String?,
        coverData: Data?,
        coverURL: URL?
    ) async {
        var data = coverData
        if data == nil, let coverURL {
            data = await CoverArt.downloadImage(from: coverURL)
        }
        appState?.libraryStore.applyCoverMetadata(clipID: clipID, author: author, coverData: data)
    }
}
