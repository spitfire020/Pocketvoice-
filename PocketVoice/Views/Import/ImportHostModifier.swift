import SwiftUI
import UniformTypeIdentifiers

/// Hosts all import sheets, file pickers, URL entry, YouTube help alert, and
/// the lightweight composer sheet once at `ContentView` level so Home Quick Add,
/// Library's "+" sheet, Safari Share, and Shortcuts work from any tab.
struct ImportHostModifier: ViewModifier {
    @Environment(AppState.self) private var appState
    @AppStorage("hasSeenOnboarding") private var hasSeenOnboarding = false

    /// Presentations attached to the shell are swallowed under
    /// the onboarding/reader fullScreenCover (V6): gate them and
    /// let the pending state present when the cover closes.
    /// Setters must not cancel pending work while gated.
    private var coverPresented: Bool {
        !hasSeenOnboarding || appState.presentLiveReader
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                appState.importCoordinator.drainSharedInboxQueue()
            }
            .sheet(item: activeSheetBinding) { sheet in
                sheetContent(for: sheet)
                    .keyboardDoneToolbar()
                    .onDisappear { KeyboardDismissal.dismiss() }
            }
            .fileImporter(
                isPresented: fileImporterBinding,
                allowedContentTypes: appState.importCoordinator.importContentTypes,
                allowsMultipleSelection: false
            ) { result in
                appState.importCoordinator.handleFileImport(result)
            }
            .alert(
                "Import shared content?",
                isPresented: pendingExternalBinding,
                presenting: appState.importCoordinator.pendingExternalImport
            ) { _ in
                Button("Import") {
                    appState.importCoordinator.confirmPendingExternalImport()
                }
                Button("Cancel", role: .cancel) {
                    appState.importCoordinator.cancelPendingExternalImport()
                }
            } message: { item in
                Text(item.summary
                    + "\n\nThis came from outside Pocket Reader, so nothing "
                    + "was fetched or saved yet.")
            }
            .alert("YouTube link", isPresented: youtubeHelpBinding) {
                Button("Paste transcript") {
                    appState.importCoordinator.importPastedClipboard()
                }
                Button("Import .srt / .vtt file") {
                    appState.importCoordinator.request(.file(subtitlesOnly: true))
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(
                    "YouTube doesn't offer video transcripts to other apps, so Pocket Reader "
                    + "can't fetch this one directly. Copy the transcript text (on YouTube: "
                    + "… → Open transcript) and paste it here, or import a subtitle "
                    + "(.srt/.vtt) file you already have."
                )
            }
    }

    // MARK: - Bindings (hoisted to keep SwiftUI type-checking fast)

    private var activeSheetBinding: Binding<ImportCoordinator.ActiveSheet?> {
        Binding(
            get: { coverPresented ? nil : appState.importCoordinator.activeSheet },
            set: { if !coverPresented { appState.importCoordinator.activeSheet = $0 } }
        )
    }

    private var fileImporterBinding: Binding<Bool> {
        Binding(
            get: { !coverPresented && appState.importCoordinator.isPresentingFileImporter },
            set: { if !coverPresented { appState.importCoordinator.isPresentingFileImporter = $0 } }
        )
    }

    private var pendingExternalBinding: Binding<Bool> {
        Binding(
            get: {
                !coverPresented
                    && appState.importCoordinator.pendingExternalImport != nil
            },
            set: { presented in
                // Gated dismissal is not a user cancel (V6).
                if !presented, !coverPresented,
                   appState.importCoordinator.pendingExternalImport != nil {
                    appState.importCoordinator.cancelPendingExternalImport()
                }
            }
        )
    }

    private var youtubeHelpBinding: Binding<Bool> {
        Binding(
            get: { !coverPresented && appState.importCoordinator.showYouTubeHelp },
            set: { if !coverPresented { appState.importCoordinator.showYouTubeHelp = $0 } }
        )
    }

    // MARK: - Sheet content

    @ViewBuilder
    private func sheetContent(for sheet: ImportCoordinator.ActiveSheet) -> some View {
        switch sheet {
        case .addPicker:
            AddToLibrarySheet()
                .environment(appState)
        case .scan:
            documentScanSheet
        case .feed(let initialURL):
            feedImportSheet(initialURL: initialURL)
        case .urlEntry(let prefill):
            URLImportSheet(initialURL: prefill)
                .environment(appState)
        case .composer(let seed):
            SpeakView(presentation: .composer, seed: seed)
                .environment(appState)
                .presentationDragIndicator(.visible)
                .presentationBackground(Theme.backgroundColor)
        }
    }

    private func feedImportSheet(initialURL: String?) -> some View {
        FeedImportSheet(initialURL: initialURL) { imported in
            Task { @MainActor in
                _ = await appState.importCoordinator.accept(imported)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var documentScanSheet: some View {
        DocumentScanView(
            onScanStart: {
                appState.importCoordinator.isScanProcessing = true
                appState.importCoordinator.isImportingDocument = true
                appState.importCoordinator.progressMessage = "Scanning pages…"
            },
            onImported: { imported in
                appState.importCoordinator.activeSheet = nil
                appState.importCoordinator.isScanProcessing = false
                appState.importCoordinator.isImportingDocument = false
                appState.importCoordinator.progressMessage = nil
                Task { @MainActor in
                    _ = await appState.importCoordinator.accept(imported)
                }
            },
            onCancel: {
                appState.importCoordinator.activeSheet = nil
                appState.importCoordinator.isScanProcessing = false
                appState.importCoordinator.isImportingDocument = false
                appState.importCoordinator.progressMessage = nil
            },
            onError: { message in
                appState.importCoordinator.activeSheet = nil
                appState.importCoordinator.isScanProcessing = false
                appState.importCoordinator.isImportingDocument = false
                appState.importCoordinator.progressMessage = nil
                appState.importCoordinator.retryAction = nil
                appState.importCoordinator.errorMessage = message
            }
        )
        .interactiveDismissDisabled(appState.importCoordinator.isScanProcessing)
    }
}

/// Compact sheet for entering a web article / podcast URL to extract straight into Library.
private struct URLImportSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var urlText: String
    @FocusState private var focusedField: SpeakFocusField?

    init(initialURL: String?) {
        _urlText = State(initialValue: initialURL ?? "")
    }

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(alignment: .leading, spacing: 14) {
                    SpeakURLCard(
                        urlText: $urlText,
                        focusedField: $focusedField,
                        isExtracting: appState.importCoordinator.isExtracting,
                        onClose: { dismiss() },
                        onExtract: { submit() }
                    )
                    Text("Paste any web article link, RSS feed, or Apple Podcasts URL. Pocket Reader will save it straight to your Library.")
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 4)
                    Spacer()
                }
                .padding(.horizontal, Theme.screenMargin)
                .padding(.top, 12)
            }
            .navigationTitle("Web URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(Theme.textSecondary)
                }
            }
            .onAppear {
                focusedField = .url
            }
        }
        .presentationDetents([.height(260), .medium])
        .presentationDragIndicator(.visible)
        .paperSheet()
    }

    private func submit() {
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        focusedField = nil
        appState.importCoordinator.extractURL(trimmed, shared: false)
    }
}
