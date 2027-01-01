import SwiftUI
import UIKit

struct AboutView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage("voicePolishPreset") private var voicePolishRaw = VoicePolishPreset.natural.rawValue
    @State private var autoCopySharedText = false
    @State private var cacheCleared = false
    @State private var showClearCacheConfirm = false
    @State private var voicesBytes: Int64 = 0
    @State private var tempBytes: Int64 = 0
    @State private var synthesisCacheBytes: Int64 = 0
    @State private var newWord = ""
    @State private var newSpoken = ""
    @State private var showAddPronunciation = false
    @State private var pronunciationToDelete: PronunciationEntry?
    @State private var showSafariSettings = false
    @State private var showNotificationSettings = false
    @State private var notificationState: NotificationPermissionState?
    @State private var showPronunciationSettings = false
    @State private var showICloudSettings = false
    @State private var showDiagnostics = false
    @State private var showAttribution = false
    @State private var showStatsSheet = false
    @State private var previewingID: UUID?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration = 0
    @State private var previewError: String?
    private enum DictField { case word, spoken }
    @FocusState private var dictFocus: DictField?
    @AppStorage(AppearanceMode.storageKey) private var appearanceModeRaw = AppearanceMode.system.rawValue
    @AppStorage(PaperTextureMode.storageKey) private var paperTextureModeRaw = PaperTextureMode.page.rawValue
    @AppStorage("dailyListeningGoalMinutes") private var dailyGoalMinutes = 30
    @AppStorage(AppState.autoAdvanceDefaultsKey) private var autoAdvanceUnread = false
    @AppStorage(SpeechTextNormalizer.skipBoilerplateDefaultsKey) private var skipBoilerplate = true
    @AppStorage(GenerationGuard.keepAwakeDefaultsKey) private var keepAwakeDuringGeneration = true
    @AppStorage("iCloudSyncEnabled") private var iCloudSyncEnabled = false
    @AppStorage("iCloudLastSync") private var iCloudLastSync: Double = 0
    @State private var iCloudStatus: String?
    @State private var iCloudSyncing = false
    @State private var iCloudContainerURL: URL?
    @State private var iCloudChecked = false
    @State private var prosodyVersion = 0
    @State private var showLanguagePacks = false
    @State private var showICloudBackupConfirm = false
    /// True only when the backup confirmation was raised by turning
    /// the iCloud toggle on; cancelling then reverts the preference.
    /// "Back up now" (already enabled) must not revert on cancel.
    @State private var iCloudEnablePendingConfirmation = false
    @State private var showICloudRestoreConfirm = false
    @State private var pendingPrecision: TTSEngine.ModelPrecision?
    @State private var pendingLanguageDownload: SpeechLanguage?
    @State private var languagePackToDelete: SpeechLanguage?
    @State private var cacheStatus: String?
    @ScaledMetric(relativeTo: .largeTitle) private var headerTitleSize: CGFloat = 34

    private static let autoCopyKey = "autoCopySharedText"

    private var hasActiveAudio: Bool {
        appState.hasLiveReaderSession
            || appState.player.playingKey != nil
            || appState.liveStream.isActive
    }

    var body: some View {
        // Split into content/lifecycle/presentation helpers: one
        // body expression exceeded the type-checker budget
        // (CI AboutView.swift:129).
        return settingsPresentations(
            settingsLifecycle(
                NavigationStack {
                    settingsContent
                }
            )
        )
    }

    @ViewBuilder
    private var settingsContent: some View {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .bottom, spacing: 12) {
                            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
                            VStack(alignment: .leading, spacing: 2) {
                                Text("POCKET READER · V\(version)")
                                    .font(.caption2.weight(.bold)).tracking(1.4)
                                    .foregroundStyle(Theme.accentText)
                                Text("Settings")
                                    .font(.system(size: headerTitleSize, weight: .semibold, design: .serif))
                                    .foregroundStyle(Theme.textPrimary)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            Spacer()
                        }

                        settingsSection("APPEARANCE") {
                            appearanceCard
                        }

                        settingsSection("SPEECH ENGINE & STORAGE") {
                            speechEngineStorageCard
                        }

                        settingsSection("READING & PLAYBACK") {
                            readingPlaybackCard
                        }

                        settingsSection("MORE") {
                            flatSettingsRows
                        }

                        storageFooterLine
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)
            }
    }

    private func settingsLifecycle<Content: View>(_ content: Content) -> some View {
        content
            .navigationTitle("Settings")
            .toolbar(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { dictFocus = nil }
                }
            }
            .onAppear {
                autoCopySharedText = Self.readAutoCopyPreference()
                Task { await refreshStorage() }
                Task { await refreshNotificationState() }
            }
            .task {
                let container = await Task.detached(priority: .utility) {
                    FileManager.default.url(forUbiquityContainerIdentifier: nil)
                }.value
                iCloudContainerURL = container
                iCloudChecked = true
            }
            .onDisappear {
                previewGeneration += 1
                previewTask?.cancel()
                previewTask = nil
                previewingID = nil
            }
            .onChange(of: appState.selectedTab) { _, tab in
                if tab == .about {
                    autoCopySharedText = Self.readAutoCopyPreference()
                    Task { await refreshStorage() }
                    Task { await refreshNotificationState() }
                } else {
                    // Keep-alive tab: stop pronunciation preview on leave.
                    previewGeneration += 1
                    previewTask?.cancel()
                    previewTask = nil
                    if let previewingID,
                       appState.player.playingKey == "pronunciation-preview-\(previewingID.uuidString)" {
                        appState.player.stop(persistPosition: false)
                    }
                    previewingID = nil
                }
            }
            .onChange(of: appState.voiceStore.clonedVoices.count) { _, _ in
                Task { await refreshStorage() }
            }
            .onChange(of: appState.libraryStore.downloadedBytes) { _, _ in
                Task { await refreshStorage() }
            }
    }

    private func settingsPresentations<Content: View>(_ content: Content) -> some View {
        content
            .confirmationDialog(
                "Delete pronunciation?",
                isPresented: Binding(
                    get: { pronunciationToDelete != nil },
                    set: { if !$0 { pronunciationToDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let entry = pronunciationToDelete {
                        deletePronunciation(entry)
                    }
                    pronunciationToDelete = nil
                }
                Button("Cancel", role: .cancel) { pronunciationToDelete = nil }
            } message: {
                Text(pronunciationToDelete.map {
                    "\($0.word) will no longer be spoken as “\($0.spoken)”."
                } ?? "")
            }
            .confirmationDialog(
                "Back up to iCloud?",
                isPresented: Binding(
                    get: { showICloudBackupConfirm },
                    set: { presented in
                        showICloudBackupConfirm = presented
                        if !presented, iCloudEnablePendingConfirmation {
                            // Dismissed without confirming (Cancel or
                            // swipe): the toggle-on was never agreed,
                            // so revert the stored preference.
                            iCloudEnablePendingConfirmation = false
                            iCloudSyncEnabled = false
                        }
                    }
                ),
                titleVisibility: .visible
            ) {
                Button("Back up now") {
                    iCloudEnablePendingConfirmation = false
                    Task { await runICloudSync() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This is a one-way backup, not merge sync: backed-up metadata replaces the previous backup, and updated audio/voice files replace older copies. Deletions on this iPhone are not propagated.")
            }
            .confirmationDialog(
                "Restore missing items from iCloud?",
                isPresented: $showICloudRestoreConfirm,
                titleVisibility: .visible
            ) {
                Button("Restore missing") { Task { await runICloudRestore() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only missing or empty files are restored. Existing library, voices and settings on this iPhone are kept. Relaunch afterwards to refresh.")
            }
            .confirmationDialog(
                pendingPrecision.map { "Switch to \($0.title)?" } ?? "Switch model precision?",
                isPresented: Binding(
                    get: { pendingPrecision != nil },
                    set: { if !$0 { pendingPrecision = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Switch and download if needed") {
                    if let pendingPrecision {
                        Task { await appState.engine.setPrecision(pendingPrecision, userInitiated: true) }
                    }
                    pendingPrecision = nil
                }
                Button("Cancel", role: .cancel) { pendingPrecision = nil }
            } message: {
                Text(pendingPrecision.map {
                    "The \($0.title) pack is about \($0.approximateMB) MB. It downloads once and works offline afterwards."
                } ?? "")
            }
            .confirmationDialog(
                pendingLanguageDownload.map { "Download \($0.displayName)?" } ?? "Download language pack?",
                isPresented: Binding(
                    get: { pendingLanguageDownload != nil },
                    set: { if !$0 { pendingLanguageDownload = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Download") {
                    if let pendingLanguageDownload {
                        Task { await appState.engine.downloadLanguage(pendingLanguageDownload, userInitiated: true) }
                    }
                    pendingLanguageDownload = nil
                }
                Button("Cancel", role: .cancel) { pendingLanguageDownload = nil }
            } message: {
                Text(pendingLanguageDownload.map {
                    "The \($0.displayName) pack is \($0.sizeLabel). Wi-Fi is recommended."
                } ?? "")
            }
            .confirmationDialog(
                languagePackToDelete.map { "Delete \($0.displayName) pack?" } ?? "Delete language pack?",
                isPresented: Binding(
                    get: { languagePackToDelete != nil },
                    set: { if !$0 { languagePackToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete pack", role: .destructive) {
                    if let languagePackToDelete {
                        // Re-check at action time: the pack may have
                        // become active while the dialog was up.
                        if appState.engine.language == languagePackToDelete {
                            cacheStatus = "The active language pack cannot be deleted."
                        } else {
                            Task { await appState.engine.deleteLanguage(languagePackToDelete) }
                        }
                    }
                    languagePackToDelete = nil
                }
                Button("Cancel", role: .cancel) { languagePackToDelete = nil }
            } message: {
                Text("You can download it again later. The active language pack cannot be deleted.")
            }
            .sheet(isPresented: $showStatsSheet) {
                StatsView(isSheet: true)
                    .environment(appState)
                    .paperSheet()
            }
    }

    private static func readAutoCopyPreference() -> Bool {
        if let group = AppGroupResolver.defaults {
            return group.bool(forKey: autoCopyKey)
        }
        return false
    }

    private static func writeAutoCopyPreference(_ enabled: Bool) {
        if let group = AppGroupResolver.defaults {
            group.set(enabled, forKey: autoCopyKey)
        }
    }

    /// Pure protected-path check, unit-tested: a file is kept if it is,
    /// contains, or is contained by a protected (playing/queued/active)
    /// URL. Deleting the whole directory deleted the playing preview.
    static func isProtected(_ url: URL, protectedPaths: [String]) -> Bool {
        let path = url.standardizedFileURL.path
        return protectedPaths.contains {
            $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/")
        }
    }

    /// Atomic file replace for iCloud backup: copy to a sibling temp,
    /// then replace, so a failed/interrupted copy never destroys the
    /// previous backup (remove-then-copy did).
    nonisolated static func replaceFileAtomically(from source: URL, to dest: URL) throws {
        let fm = FileManager.default
        let temp = dest.deletingLastPathComponent()
            .appendingPathComponent(".pv-replace-\(UUID().uuidString)")
        do {
            try fm.copyItem(at: source, to: temp)
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: temp)
            } else {
                try fm.moveItem(at: temp, to: dest)
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
    }

    /// Deletes preview-cache files except protected ones (playing /
    /// queued / active synthesis). Enumerated up front so a preview
    /// that starts during the clear writes a new file that is not in
    /// the deletion list and survives; the protected set is re-read
    /// for every file, immediately before deleting it, so a preview
    /// that becomes protected during the clear is kept (a single
    /// snapshot taken before a detached loop deleted it).
    private func clearVoicePreviewsCache() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("VoicePreviews", isDirectory: true)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        Task { @MainActor in
            for file in files {
                let protectedPaths = appState.protectedTempURLs
                    .map { $0.standardizedFileURL.path }
                guard !Self.isProtected(file, protectedPaths: protectedPaths)
                else { continue }
                await Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: file)
                }.value
            }
        }
    }

    // MARK: - Appearance (single design system)

    private var appearanceCard: some View {
        Card(style: .standard, padding: 16) {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ForEach(AppearanceMode.allCases) { mode in
                    let selected = appearanceModeRaw == mode.rawValue
                    Button {
                        appearanceModeRaw = mode.rawValue
                    } label: {
                        VStack(spacing: 5) {
                            appearanceThumbnail(for: mode)
                                .frame(maxWidth: .infinity)
                                .frame(height: 44)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(selected ? Theme.accentColor : Theme.hairline,
                                                      lineWidth: selected ? 2 : 0.9)
                                )
                            Text(mode.title)
                                .font(.caption2.weight(selected ? .bold : .medium))
                                .foregroundStyle(selected ? Theme.accentText : Theme.textSecondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(mode.title) appearance")
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }

            HStack(spacing: 8) {
                ForEach(PaperTextureMode.allCases) { texture in
                    let selected = paperTextureModeRaw == texture.rawValue
                    Button {
                        paperTextureModeRaw = texture.rawValue
                    } label: {
                        VStack(spacing: 4) {
                            textureSwatch(for: texture)
                                .frame(maxWidth: .infinity)
                                .frame(height: 28)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(selected ? Theme.accentColor : Theme.hairline,
                                                      lineWidth: selected ? 2 : 0.9)
                                )
                            Text(texture.title)
                                .font(.caption2.weight(selected ? .bold : .medium))
                                .foregroundStyle(selected ? Theme.accentText : Theme.textSecondary)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(texture.title) page texture")
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
        }
        }
    }

    @ViewBuilder
    private func appearanceThumbnail(for mode: AppearanceMode) -> some View {
        let cream = PaperPalette.canvasLight.color
        let charcoal = PaperPalette.canvasDark.color
        let ink = PaperPalette.inkLight.color
        let creamInk = PaperPalette.inkDark.color
        let amber = PaperPalette.amberLight.color

        ZStack {
            switch mode {
            case .light:
                cream
            case .dark:
                charcoal
            case .system:
                HStack(spacing: 0) {
                    cream
                    charcoal
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Capsule()
                    .fill(mode == .dark ? creamInk : ink)
                    .frame(width: 28, height: 3.5)
                Capsule()
                    .fill(amber)
                    .frame(width: 42, height: 3.5)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
        }
        .accessibilityHidden(true)
    }

    private func textureSwatch(for mode: PaperTextureMode) -> some View {
        let isDark = colorScheme == .dark
        let base = PaperPalette.canvas(dark: isDark).color
        return ZStack {
            base
            switch mode {
            case .page:
                Image(uiImage: isDark ? PaperTextureCache.pageDarkTile : PaperTextureCache.pageLightTile)
                    .resizable(resizingMode: .tile)
                    .blendMode(isDark ? .softLight : .multiply)
                    .opacity(isDark ? 0.85 : 1.0)
            case .linen:
                Image(uiImage: isDark ? PaperTextureCache.linenDarkTile : PaperTextureCache.linenLightTile)
                    .resizable(resizingMode: .tile)
                    .blendMode(isDark ? .softLight : .multiply)
                    .opacity(isDark ? 0.85 : 1.0)
            case .subtle:
                Image(uiImage: isDark ? PaperTextureCache.pageDarkTile : PaperTextureCache.pageLightTile)
                    .resizable(resizingMode: .tile)
                    .blendMode(isDark ? .softLight : .multiply)
                    .opacity(isDark ? 0.35 : 0.45)
            case .flat:
                EmptyView()
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Audio, Model & Storage


    // MARK: - iCloud Sync

    /// iCloud Documents backup for library metadata/clips, cloned voices,
    /// bookmarks, and dictionary. Requires the iCloud entitlement (paid
    /// Apple Developer Program); under free sideload signing the ubiquity
    /// container is unavailable and degrades to an explanatory status.

    private func runICloudSync() async {
        guard let container = iCloudContainerURL else {
            iCloudStatus = "iCloud backup isn't available on this install."
            return
        }
        iCloudSyncing = true
        defer { iCloudSyncing = false }
        appState.libraryStore.flushPendingSave()
        let hasClips = !appState.libraryStore.clips.isEmpty
        let hasCollections = !appState.libraryStore.collections.isEmpty
        let hasVoices = !appState.voiceStore.clonedVoices.isEmpty
        let hasTunings = !appState.voiceStore.tunings.isEmpty
        let hasPronunciations = !appState.pronunciationStore.entries.isEmpty
        let libraryDir = AppDirectories.library
        let voicesDir = AppDirectories.voices
        let documentsDir = AppDirectories.documents
        let result: Result<(copied: Int, foundAny: Bool), Error> = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let remote = container.appendingPathComponent("Documents/PocketVoiceSync", isDirectory: true)
            let sources: [(local: URL, name: String, hasData: Bool)] = [
                (libraryDir.appendingPathComponent("clips.json"), "clips.json", hasClips),
                (libraryDir.appendingPathComponent("collections.json"), "collections.json", hasCollections),
                (voicesDir.appendingPathComponent("voices.json"), "voices.json", hasVoices),
                (voicesDir.appendingPathComponent("voice_tunings.json"), "voice_tunings.json", hasTunings),
                (documentsDir.appendingPathComponent("pronunciations.json"), "pronunciations.json", hasPronunciations),
                (documentsDir.appendingPathComponent("reader-bookmarks.json"), "reader-bookmarks.json", Self.hasNonEmptyBookmarksJSON(at: documentsDir.appendingPathComponent("reader-bookmarks.json"))),
            ]
            do {
                try fm.createDirectory(at: remote, withIntermediateDirectories: true)
                var copied = 0
                var foundAny = false
                // Payload before metadata (mirrors restore): an
                // interrupted backup must not leave clips.json /
                // voices.json referencing audio that never arrived.
                // Audio + cloned voice data files (.bin), one folder each.
                let folders: [(dir: URL, name: String, extensions: Set<String>)] = [
                    (libraryDir, "LibraryAudio", ["wav", "m4a"]),
                    (voicesDir, "VoiceFiles", ["wav", "m4a", "bin"]),
                ]
                for folder in folders {
                    let destDir = remote.appendingPathComponent(folder.name, isDirectory: true)
                    try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
                    for file in (try? fm.contentsOfDirectory(at: folder.dir, includingPropertiesForKeys: nil)) ?? []
                    where !file.lastPathComponent.hasPrefix(".")
                        && folder.extensions.contains(file.pathExtension.lowercased()) {
                        let dest = destDir.appendingPathComponent(file.lastPathComponent)
                        // Replace when the local file changed (size or
                        // mtime), not only when the backup is missing —
                        // otherwise re-recorded voices/audio never update.
                        let srcVals = try? file.resourceValues(
                            forKeys: [.fileSizeKey, .contentModificationDateKey])
                        let dstVals = try? dest.resourceValues(
                            forKeys: [.fileSizeKey, .contentModificationDateKey])
                        let changed = !fm.fileExists(atPath: dest.path)
                            || srcVals?.fileSize != dstVals?.fileSize
                            || (srcVals?.contentModificationDate ?? .distantPast)
                                > (dstVals?.contentModificationDate ?? .distantPast)
                        foundAny = true
                        if changed {
                            try Self.replaceFileAtomically(from: file, to: dest)
                            copied += 1
                        }
                    }
                }
                // External book chapters, per-chapter audio, lazy-OCR source PDFs, texts, and covers.
                copied += try ICloudBookSync.backupBooks(from: libraryDir, to: remote)
                copied += try ICloudBookSync.backupTexts(from: libraryDir, to: remote)
                copied += try ICloudBookSync.backupCovers(from: libraryDir, to: remote)
                // Metadata last, atomically.
                for source in sources where fm.fileExists(atPath: source.local.path) {
                    let dest = remote.appendingPathComponent(source.name)
                    if !source.hasData {
                        // Empty local metadata never overwrites a backup,
                        // and does not count as a successful backup alone.
                        continue
                    }
                    foundAny = true
                    let data = try Data(contentsOf: source.local)
                    try data.write(to: dest, options: .atomic)
                    copied += 1
                }
                return .success((copied: copied, foundAny: foundAny))
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let outcome):
            if outcome.copied > 0 {
                iCloudLastSync = Date().timeIntervalSince1970
                iCloudStatus = "Backed up \(outcome.copied) item\(outcome.copied == 1 ? "" : "s") to iCloud."
            } else if outcome.foundAny {
                iCloudLastSync = Date().timeIntervalSince1970
                iCloudStatus = "iCloud backup is already up to date."
            } else {
                // Never record a successful sync when nothing was found.
                iCloudStatus = "Nothing was backed up — no library, voice or settings files were found to copy."
            }
        case .failure(let error):
            iCloudStatus = "Backup failed: \(error.localizedDescription)"
        }
    }

    private func runICloudRestore() async {
        guard let container = iCloudContainerURL else {
            iCloudStatus = "iCloud restore isn't available on this install."
            return
        }
        iCloudSyncing = true
        defer { iCloudSyncing = false }
        let libraryDir = AppDirectories.library
        let voicesDir = AppDirectories.voices
        let documentsDir = AppDirectories.documents
        let result: Result<Int, Error> = await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let remote = container.appendingPathComponent("Documents/PocketVoiceSync", isDirectory: true)
            guard fm.fileExists(atPath: remote.path) else { return .success(0) }
            let files: [(remoteName: String, local: URL)] = [
                ("clips.json", libraryDir.appendingPathComponent("clips.json")),
                ("collections.json", libraryDir.appendingPathComponent("collections.json")),
                ("voices.json", voicesDir.appendingPathComponent("voices.json")),
                ("voice_tunings.json", voicesDir.appendingPathComponent("voice_tunings.json")),
                ("pronunciations.json", documentsDir.appendingPathComponent("pronunciations.json")),
                ("reader-bookmarks.json", documentsDir.appendingPathComponent("reader-bookmarks.json")),
            ]
            do {
                var restored = 0
                // Restore audio, voice files, books, external texts, and covers BEFORE metadata JSONs
                // so an interrupted restore never leaves clips.json referencing missing sidecars.
                let folders: [(name: String, dest: URL)] = [
                    ("LibraryAudio", libraryDir),
                    ("VoiceFiles", voicesDir),
                ]
                for folder in folders {
                    let srcDir = remote.appendingPathComponent(folder.name, isDirectory: true)
                    try fm.createDirectory(at: folder.dest, withIntermediateDirectories: true)
                    for file in (try? fm.contentsOfDirectory(at: srcDir, includingPropertiesForKeys: nil)) ?? []
                    where !file.lastPathComponent.hasPrefix(".") {
                        let dst = folder.dest.appendingPathComponent(file.lastPathComponent)
                        if !fm.fileExists(atPath: dst.path) {
                            try fm.copyItem(at: file, to: dst)
                            restored += 1
                        }
                    }
                }
                // Missing-only restore for books/texts/covers.
                // ICloudBookSync.restore* reuse the backup copyTree,
                // which replaces existing destination files; restore
                // promises existing on-device items are kept, so use
                // the missing-only tree copy below instead.
                restored += try Self.restoreMissingTree(
                    from: remote.appendingPathComponent(
                        "LibraryBooks", isDirectory: true),
                    to: libraryDir.appendingPathComponent("books", isDirectory: true))
                restored += try Self.restoreMissingTree(
                    from: remote.appendingPathComponent(
                        "LibraryTexts", isDirectory: true),
                    to: libraryDir.appendingPathComponent("texts", isDirectory: true))
                restored += try Self.restoreMissingTree(
                    from: remote.appendingPathComponent(
                        "LibraryCovers", isDirectory: true),
                    to: libraryDir.appendingPathComponent("covers", isDirectory: true))
                for item in files {
                    let src = remote.appendingPathComponent(item.remoteName)
                    guard fm.fileExists(atPath: src.path),
                          !fm.fileExists(atPath: item.local.path)
                            || ICloudBookSync.isEmptyJSONFile(at: item.local) else {
                        continue
                    }
                    try fm.createDirectory(at: item.local.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let data = try Data(contentsOf: src)
                    try data.write(to: item.local, options: .atomic)
                    restored += 1
                }
                return .success(restored)
            } catch {
                return .failure(error)
            }
        }.value
        switch result {
        case .success(let restored):
            iCloudStatus = restored > 0
                ? "Restored \(restored) missing item\(restored == 1 ? "" : "s"). Relaunch Pocket Reader to refresh."
                : "Everything from iCloud is already on this iPhone."
        case .failure(let error):
            iCloudStatus = "Restore failed: \(error.localizedDescription)"
        }
    }

    /// Copies a backup tree into place only where the destination
    /// file is missing (or a zero-byte placeholder, matching the
    /// metadata restore). Existing non-empty files, symlinks and
    /// directories are never replaced; source symlinks and hidden
    /// files are skipped. Returns the number of files restored.
    /// Pure file work, unit-tested.
    nonisolated static func restoreMissingTree(from sourceRoot: URL, to destRoot: URL) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceRoot.path) else { return 0 }
        try fm.createDirectory(at: destRoot, withIntermediateDirectories: true)
        let sourcePath = sourceRoot.standardizedFileURL.path
        guard let enumerator = fm.enumerator(
            at: sourceRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var restored = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true,
                  values?.isSymbolicLink != true else { continue }
            let filePath = file.standardizedFileURL.path
            guard filePath.hasPrefix(sourcePath + "/") else { continue }
            let relative = String(filePath.dropFirst(sourcePath.count + 1))
            guard !relative.isEmpty,
                  !relative.split(separator: "/").contains("..") else { continue }
            let dest = destRoot.appendingPathComponent(relative)
            // Broken symlink: fileExists is false but copyItem would
            // fail on the existing link; treat it as existing.
            let destIsSymlink = (try? dest.resourceValues(
                forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
            if fm.fileExists(atPath: dest.path) || destIsSymlink {
                let destValues = try? dest.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                let isEmptyPlaceholder = destValues?.isRegularFile == true
                    && destValues?.isSymbolicLink != true
                    && (destValues?.fileSize ?? 0) == 0
                guard isEmptyPlaceholder else { continue }
                try fm.removeItem(at: dest)
            }
            try fm.createDirectory(
                at: dest.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try fm.copyItem(at: file, to: dest)
            restored += 1
        }
        return restored
    }

    private nonisolated static func hasNonEmptyBookmarksJSON(at url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return false
        }
        return object.values.contains { value in
            if let array = value as? [Any] { return !array.isEmpty }
            return true
        }
    }

    private func settingsSection<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption2.weight(.bold)).tracking(1.2)
                .foregroundStyle(Theme.textSecondary)
                .padding(.horizontal, 4)
            content()
        }
    }

    private var currentStreakDays: Int {
        appState.currentStreakDays
    }

    private var speechEngineStorageCard: some View {
        let cacheBytes = tempBytes + synthesisCacheBytes
        let downloadedLangBytes = appState.engine.downloadedLanguages.reduce(Int64(0)) {
            $0 + Int64($1.approximateMB) * 1_000_000
        }
        let modelBytes: Int64 = downloadedLangBytes > 0
            ? downloadedLangBytes
            : (appState.engine.modelState == .ready
                ? Int64(appState.engine.language.approximateMB) * 1_000_000
                : 0)
        let audioBytes = appState.libraryStore.downloadedBytes
        let totalBytes = max(1, modelBytes + audioBytes + voicesBytes + cacheBytes)
        let activeSegments: [(color: Color, bytes: Int64)] = [
            (Theme.accentText, modelBytes),
            (Theme.accentColor, audioBytes),
            (Theme.textSecondary, voicesBytes),
            (Theme.textSecondary.opacity(0.35), cacheBytes)
        ].filter { $0.bytes > 0 }

        return Card(style: .standard, padding: 14) {
            VStack(alignment: .leading, spacing: 0) {
                // Speech model precision (Compact int8 / Full fp16)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Speech model")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                            Text("\(appState.engine.language.displayName) · \(appState.engine.precision.rawValue) · ~\(appState.engine.precision.approximateMB) MB · offline")
                                .font(.caption2)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        Spacer(minLength: 4)
                        modelStorageAction
                    }
                    Picker("Model precision", selection: Binding(
                        get: { appState.engine.precision },
                        set: { newPrecision in
                            if newPrecision != appState.engine.precision {
                                pendingPrecision = newPrecision
                            }
                        }
                    )) {
                        ForEach(TTSEngine.ModelPrecision.allCases) { precision in
                            Text(precision == .compact ? "Compact int8" : "Full fp16")
                                .tag(precision)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(appState.engine.modelState == .loading || appState.engine.modelState == .preparing)
                    .accessibilityLabel("Model precision")
                    Text("Compact uses less memory and is the automatic fallback if Full fails on-device. Both packs can stay downloaded.")
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                    if appState.engine.modelState == .preparing,
                       let progress = appState.engine.downloadProgress {
                        ProgressView(value: progress).tint(Theme.accentColor)
                        Text("\(Int((progress * Double(appState.engine.language.approximateMB)).rounded())) of \(appState.engine.language.sizeLabel)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(Theme.textSecondary)
                    } else if case .failed = appState.engine.modelState {
                        Text(modelDetail)
                            .font(.caption2)
                            .foregroundStyle(Theme.danger)
                    }

                    // Color-matched segmented storage bar
                    VStack(alignment: .leading, spacing: 6) {
                        GeometryReader { geo in
                            let spacing: CGFloat = 1.5
                            let count = activeSegments.count
                            let available = max(0, geo.size.width - spacing * CGFloat(max(0, count - 1)))
                            let minW = min(4, available / CGFloat(max(1, count)))
                            let extra = max(0, available - minW * CGFloat(count))
                            HStack(spacing: spacing) {
                                ForEach(Array(activeSegments.enumerated()), id: \.offset) { _, seg in
                                    let segWidth = minW + extra * CGFloat(seg.bytes) / CGFloat(totalBytes)
                                    Rectangle()
                                        .fill(seg.color)
                                        .frame(width: max(0, segWidth))
                                }
                                Spacer(minLength: 0)
                            }
                            .clipShape(Capsule())
                            .background(Theme.elevatedColor, in: Capsule())
                        }
                        .frame(height: 8)
                        LazyVGrid(
                            columns: [GridItem(.flexible(), spacing: 8, alignment: .leading),
                                      GridItem(.flexible(), spacing: 8, alignment: .leading)],
                            alignment: .leading,
                            spacing: 4
                        ) {
                            storageLegendDot(color: Theme.accentText, label: "Model ~\(PocketFormatters.bytes(modelBytes))")
                            storageLegendDot(color: Theme.accentColor, label: "Audio \(PocketFormatters.bytes(audioBytes))")
                            storageLegendDot(color: Theme.textSecondary, label: "Clones \(PocketFormatters.bytes(voicesBytes))")
                            storageLegendDot(color: Theme.textSecondary.opacity(0.35), label: "Cache \(PocketFormatters.bytes(cacheBytes))")
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(.bottom, 12)

                Divider().overlay(Theme.hairline)

                // Speech languages (opt-in downloadable packs)
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showLanguagePacks.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text("Languages")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                        Spacer(minLength: 6)
                        Text(LanguagePackPolicy.summary(active: appState.engine.language, downloaded: appState.engine.downloadedLanguages))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                            .lineLimit(1)
                        Image(systemName: showLanguagePacks ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Languages, \(appState.engine.language.displayName)")

                if showLanguagePacks {
                    VStack(spacing: 8) {
                        ForEach(SpeechLanguage.allCases) { lang in
                            let row = LanguagePackPolicy.rowState(
                                language: lang,
                                active: appState.engine.language,
                                downloaded: appState.engine.downloadedLanguages,
                                isBusy: appState.engine.modelState == .preparing
                                    || appState.engine.modelState == .loading)
                            let isActive = row.isActive
                            let isDownloaded = row.isDownloaded
                            let isBusy = !row.mutationsEnabled
                            HStack(spacing: 10) {
                                Text(lang.codeBadge)
                                    .font(.caption2.weight(.bold).monospaced())
                                    .foregroundStyle(isActive ? Theme.onAccent : Theme.accentText)
                                    .frame(width: 28, height: 22)
                                    .background(
                                        isActive ? Theme.accentColor : Theme.accentColor.opacity(0.12),
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(lang.displayName)
                                        .font(.subheadline.weight(isActive ? .semibold : .medium))
                                        .foregroundStyle(Theme.textPrimary)
                                    Text("\(lang.nativeName) · \(isDownloaded ? "Downloaded" : lang.sizeLabel)")
                                        .font(.caption2)
                                        .foregroundStyle(Theme.textSecondary)
                                }
                                Spacer(minLength: 4)
                                if isDownloaded {
                                    if isActive {
                                        StatusPill(title: "Active")
                                    } else {
                                        Button("Use") {
                                            Task { await appState.engine.setLanguage(lang, userInitiated: true) }
                                        }
                                        .font(.caption.weight(.bold))
                                        .foregroundStyle(Theme.accentText)
                                        .padding(.horizontal, 10)
                                        .frame(minHeight: Theme.minTouchTarget)
                                        .background(Theme.accentColor.opacity(0.14), in: Capsule())
                                        .buttonStyle(PressableButtonStyle())
                                        .disabled(isBusy)
                                    }
                                    if row.showsDelete {
                                        Button(role: .destructive) {
                                            languagePackToDelete = lang
                                        } label: {
                                            Image(systemName: "trash")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(Theme.danger)
                                                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(isBusy)
                                        .accessibilityLabel("Delete \(lang.displayName) pack")
                                    }
                                } else {
                                    Button("Download") {
                                        pendingLanguageDownload = lang
                                    }
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Theme.accentText)
                                    .padding(.horizontal, 10)
                                    .frame(minHeight: Theme.minTouchTarget)
                                    .background(Theme.accentColor.opacity(0.14), in: Capsule())
                                    .buttonStyle(PressableButtonStyle())
                                    .disabled(isBusy)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .padding(.bottom, 10)
                }

                Divider().overlay(Theme.hairline)

                // Cache clear
                HStack {
                    Text("Temporary cache")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer()
                    Button {
                        showClearCacheConfirm = true
                    } label: {
                        Text(cacheCleared ? "Cleared" : "Clear · \(PocketFormatters.bytes(cacheBytes))")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(cacheCleared ? Theme.textSecondary : Theme.accentText)
                    }
                    .frame(minHeight: Theme.minTouchTarget)
                    .buttonStyle(.plain)
                    .disabled(cacheCleared && cacheBytes == 0)
                    .accessibilityLabel("Clear temporary files and cache")
                    .confirmationDialog(
                        "Clear temporary cache?",
                        isPresented: $showClearCacheConfirm,
                        titleVisibility: .visible
                    ) {
                        Button("Clear Cache", role: .destructive) {
                            Task { await clearTemporaryFiles() }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Removes cached speech previews and idle temp files. Saved Library clips and active generations are kept.")
                    }
                }
                .padding(.top, 11)
                if let cacheStatus {
                    Text(cacheStatus)
                        .font(.caption2)
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.top, 6)
                }
            }
        }
    }

    private func storageLegendDot(color: Color, label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(label)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var readingPlaybackCard: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let selectedPolish = VoicePolishPreset(rawValue: voicePolishRaw) ?? .natural
        let today = Int(appState.listeningMinutes(onDayKey: AppState.dayKey()).rounded())
        let streak = currentStreakDays
        let summary = streak > 0
            ? "\(streak)-day streak · \(today) / \(dailyGoalMinutes) min"
            : "\(today) / \(dailyGoalMinutes) min today"
        let _ = prosodyVersion
        let currentProsody = ReaderProsodySettings.load()

        return Card(style: .standard, padding: 14) {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    showStatsSheet = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "flame.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accentColor)
                            .frame(width: 30, height: 30)
                            .background(Theme.accentColor.opacity(colorScheme == .dark ? 0.16 : 0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Listening stats")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .frame(minHeight: Theme.minTouchTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 12)
                .accessibilityLabel("Listening stats, \(summary)")

                Divider().overlay(Theme.hairline)

                settingsMenuRow(title: "Voice tone", value: appState.engine.expressiveness.title) {
                    ForEach(TTSEngine.Expressiveness.allCases) { exp in
                        Button {
                            appState.engine.expressiveness = exp
                            clearVoicePreviewsCache()
                        } label: {
                            if appState.engine.expressiveness == exp {
                                Label(exp.title, systemImage: "checkmark")
                            } else {
                                Text(exp.title)
                            }
                        }
                    }
                }
                Divider().overlay(Theme.hairline)

                settingsMenuRow(title: "Studio polish", value: selectedPolish.title) {
                    ForEach(VoicePolishPreset.allCases) { preset in
                        Button {
                            voicePolishRaw = preset.rawValue
                        } label: {
                            if selectedPolish == preset {
                                Label(preset.title, systemImage: "checkmark")
                            } else {
                                Text(preset.title)
                            }
                        }
                    }
                }
                Divider().overlay(Theme.hairline)

                settingsMenuRow(title: "Pacing & pauses", value: currentProsody.preset.title) {
                    ForEach(ReaderProsodyPreset.selectableCases) { preset in
                        Button {
                            ReaderProsodySettings.settings(for: preset).save()
                            GenerationSettingsEpoch.bump()
                            prosodyVersion += 1
                        } label: {
                            if currentProsody.preset == preset {
                                Label(preset.title, systemImage: "checkmark")
                            } else {
                                Text(preset.title)
                            }
                        }
                    }
                }
                Divider().overlay(Theme.hairline)

                Toggle(isOn: $autoAdvanceUnread) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Auto-play next unread")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Continue with the next clip when one finishes")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .tint(accent)
                .padding(.vertical, 10)

                Divider().overlay(Theme.hairline)

                Toggle(isOn: $skipBoilerplate) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Skip URLs & page noise")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Drops bare links, page numbers, and repeated headers")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .tint(accent)
                .padding(.vertical, 10)

                Divider().overlay(Theme.hairline)

                Toggle(isOn: $keepAwakeDuringGeneration) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Keep awake while generating")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Prevents screen lock during long offline renders")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .tint(accent)
                .onChange(of: keepAwakeDuringGeneration) { _, enabled in
                    if !enabled {
                        GenerationGuard.shared.releaseAllKeepAwake()
                    }
                }
                .padding(.vertical, 10)

                Divider().overlay(Theme.hairline)

                Toggle(isOn: Binding(
                    get: { appState.engine.useCompatibilityComputeUnits },
                    set: { enabled in
                        Task { await appState.engine.setCompatibilityComputeUnits(enabled, userInitiated: true) }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Compatibility mode")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Theme.textPrimary)
                        Text("Skip Neural Engine if audio stalls")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
                .tint(accent)
                .disabled(appState.engine.modelState == .loading || appState.engine.modelState == .preparing)
                .padding(.top, 10)
            }
        }
    }

    private func settingsMenuRow<Items: View>(
        title: String,
        value: String,
        @ViewBuilder items: () -> Items
    ) -> some View {
        Menu {
            items()
        } label: {
            HStack(spacing: 8) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 6)
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("\(title), \(value)")
    }

    // MARK: - Flat Hairline Settings Rows

    private var flatSettingsRows: some View {
        let hasAppGroup = AppGroupResolver.defaults != nil
        let entryCount = appState.pronunciationStore.entries.count
        let iCloudValue: String = {
            if !iCloudChecked { return "Checking…" }
            if iCloudContainerURL == nil { return "Local only" }
            return iCloudSyncEnabled ? "On" : "Off"
        }()

        return Card(style: .standard, padding: 14) {
            VStack(spacing: 0) {
                settingsDisclosureRow(
                    title: "Pronunciation dictionary",
                    value: entryCount == 0 ? "Add" : "\(entryCount)",
                    isExpanded: $showPronunciationSettings
                ) {
                    pronunciationExpandedContent
                }
                Divider().overlay(Theme.hairline)
                settingsDisclosureRow(
                    title: "Safari Share & Shortcuts",
                    value: hasAppGroup ? (autoCopySharedText ? "Auto-copy on" : "Setup") : "Tips",
                    isExpanded: $showSafariSettings
                ) {
                    safariShareExpandedContent
                }
                Divider().overlay(Theme.hairline)
                settingsDisclosureRow(
                    title: "Notifications",
                    value: notificationState?.settingsValue ?? "Checking…",
                    isExpanded: $showNotificationSettings
                ) {
                    notificationsExpandedContent
                }
                Divider().overlay(Theme.hairline)
                settingsDisclosureRow(
                    title: "iCloud backup",
                    value: iCloudValue,
                    isExpanded: $showICloudSettings
                ) {
                    iCloudExpandedContent
                }
                Divider().overlay(Theme.hairline)
                settingsDisclosureRow(
                    title: "Diagnostics & logs",
                    value: "Export",
                    isExpanded: $showDiagnostics
                ) {
                    diagnosticsExpandedContent
                }
                Divider().overlay(Theme.hairline)
                settingsDisclosureRow(
                    title: "Attribution & licences",
                    value: "Kyutai",
                    isExpanded: $showAttribution
                ) {
                    attributionExpandedContent
                }
            }
        }
    }

    private func settingsDisclosureRow<Content: View>(
        title: String,
        value: String,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.wrappedValue.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(value)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                    Image(systemName: isExpanded.wrappedValue ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.textSecondary)
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(title), \(value)")
            .accessibilityValue(isExpanded.wrappedValue ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded.wrappedValue ? "Collapses section" : "Expands section")

            if isExpanded.wrappedValue {
                content()
                    .padding(.bottom, 12)
                    .transition(.opacity)
            }
        }
    }

    private var storageFooterLine: some View {
        Text("Model ~\(appState.engine.language.sizeLabel) · Library \(PocketFormatters.bytes(appState.libraryStore.downloadedBytes)) · Clones \(PocketFormatters.bytes(voicesBytes))")
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.top, 2)
    }

    // MARK: - Expanded Row Contents

    /// S12: Settings notifications row. Shows the real system
    /// authorisation state; the prompt is only offered from
    /// not-determined, and a denial routes to iOS Settings (the
    /// only place it can be reversed) instead of re-asking into a
    /// silent no-op.
    private var notificationsExpandedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Pocket Reader notifies you when long speech finishes generating in the background and when a share is ready to import.")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
            switch notificationState {
            case .enabled:
                Label("Notifications are on.", systemImage: "bell.badge")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                Button("Manage in iOS Settings") { openSystemSettings() }
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: Theme.minTouchTarget)
            case .denied:
                Label("Notifications are off for Pocket Reader.", systemImage: "bell.slash")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
                Button("Turn on in iOS Settings") { openSystemSettings() }
                    .font(.caption.weight(.semibold))
                    .frame(minHeight: Theme.minTouchTarget)
            case .notDetermined:
                Button("Allow notifications") {
                    Task {
                        notificationState = await BackgroundGeneration.shared
                            .requestNotificationPermissionAndReport()
                    }
                }
                .font(.caption.weight(.semibold))
                .frame(minHeight: Theme.minTouchTarget)
            case nil:
                Label("Checking notification permission…", systemImage: "bell")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
        .task { await refreshNotificationState() }
    }

    private func refreshNotificationState() async {
        notificationState = await BackgroundGeneration.shared
            .notificationPermissionState()
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString)
        else { return }
        UIApplication.shared.open(url)
    }

    private var safariShareExpandedContent: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let hasAppGroup = AppGroupResolver.defaults != nil
        return VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: Binding(
                get: { hasAppGroup ? autoCopySharedText : false },
                set: { newValue in
                    guard hasAppGroup else { return }
                    autoCopySharedText = newValue
                    Self.writeAutoCopyPreference(newValue)
                }
            )) {
                Text("Also copy shared webpage text to clipboard")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
            }
            .tint(accent)
            .disabled(!hasAppGroup)
            if !hasAppGroup {
                Label("Safari sharing works through a clipboard handoff on this install. Shared pages still open in Pocket Reader.",
                      systemImage: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
            Text("On iOS 18+, Share Extensions cannot force-open their app. Pocket Reader posts a tappable notification when allowed. For 1-tap Safari launch, build a Shortcut: Get Details of Safari Web Page (Body) → Pocket Reader: Read Text.")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
        }
    }

    private var pronunciationExpandedContent: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        let entries = appState.pronunciationStore.entries
        return VStack(alignment: .leading, spacing: 10) {
            LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(entries) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.word).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.textPrimary).lineLimit(2)
                        Text("sounds like “\(entry.spoken)”").font(.caption2).foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Button { preview(entry) } label: {
                        Group {
                            if previewingID == entry.id { ProgressView().controlSize(.small) } else { Image(systemName: "play.circle.fill") }
                        }
                        .foregroundStyle(accent)
                        .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Preview \(entry.word)")
                    Button(role: .destructive) { pronunciationToDelete = entry } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                            .foregroundStyle(Theme.danger)
                            .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete \(entry.word)")
                }
            }
            }

            if let previewError {
                ErrorBanner(message: previewError)
            }

            if entries.isEmpty {
                Text("No pronunciations yet. Add a word below and Pocket Reader will say it your way.")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
            if entries.isEmpty || showAddPronunciation {
                VStack(spacing: 8) {
                    TextField("Word or name", text: $newWord)
                        .focused($dictFocus, equals: .word)
                        .submitLabel(.next)
                        .onSubmit { dictFocus = .spoken }
                        .accessibilityLabel("Word or name")
                        .paperField()
                    TextField("Sounds like", text: $newSpoken)
                        .focused($dictFocus, equals: .spoken)
                        .accessibilityLabel("Sounds like")
                        .submitLabel(.done)
                        .onSubmit { addPronunciationVerified() }
                        .paperField()
                    PrimaryButton(
                        title: "Add pronunciation",
                        systemImage: "plus.circle.fill",
                        isEnabled: !newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !newSpoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) { addPronunciationVerified() }
                }
            } else {
                Button("+ Add pronunciation") {
                    withAnimation { showAddPronunciation = true }
                }
                .font(.caption.weight(.bold))
                .foregroundStyle(Theme.accentText)
                .frame(minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
            }
        }
    }

    private var iCloudExpandedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Effective binding (dead-as-shipped honesty): a stored
            // "on" from an entitled install must never display as On
            // when this install has no iCloud container. The stored
            // preference is preserved for a future entitled install;
            // only the displayed/effective state is forced off.
            Toggle("Back up to iCloud", isOn: Binding(
                get: { iCloudChecked && iCloudContainerURL != nil && iCloudSyncEnabled },
                set: { iCloudSyncEnabled = $0 }
            ))
                .font(.caption.weight(.medium))
                .disabled(!iCloudChecked || iCloudContainerURL == nil)
                .accessibilityHint(iCloudContainerURL == nil && iCloudChecked
                                   ? "Unavailable on this install" : "")
                .tint(Theme.accentColor)
                .onChange(of: iCloudSyncEnabled) { _, enabled in
                    if enabled {
                        iCloudEnablePendingConfirmation = true
                        showICloudBackupConfirm = true
                    }
                }
            if !iCloudChecked {
                Label("Checking iCloud availability…", systemImage: "icloud")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            } else if iCloudContainerURL == nil {
                Label(iCloudSyncEnabled
                      ? "iCloud backup isn't available on this install, so backup can't run here even though it was turned on. Your library stays on this iPhone."
                      : "iCloud backup isn't available on this install. Your library stays on this iPhone.",
                      systemImage: "icloud.slash")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Button {
                            showICloudBackupConfirm = true
                        } label: {
                            if iCloudSyncing {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Back up now", systemImage: "arrow.triangle.2.circlepath.icloud")
                            }
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: Theme.minTouchTarget)
                        .disabled(iCloudSyncing || !iCloudSyncEnabled)
                        Button {
                            showICloudRestoreConfirm = true
                        } label: {
                            Label("Restore missing", systemImage: "icloud.and.arrow.down")
                        }
                        .buttonStyle(.bordered)
                        .frame(minHeight: Theme.minTouchTarget)
                        .disabled(iCloudSyncing)
                        Spacer()
                    }
                    if iCloudLastSync > 0 {
                        Text("Last backed up \(Date(timeIntervalSince1970: iCloudLastSync).formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            Text("One-way backup, not merge sync. Restore only fills in missing items.")
                .font(.caption2)
                .foregroundStyle(Theme.textSecondary)
            if let iCloudStatus {
                Text(iCloudStatus)
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private var diagnosticsExpandedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(diagnosticsText)
                .font(.caption2.monospaced())
                .foregroundStyle(Theme.textSecondary)
                .textSelection(.enabled)
            ShareLink(item: diagnosticsText) {
                Label("Export diagnostics", systemImage: "square.and.arrow.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accentText)
                    .frame(minHeight: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
        }
    }

    private var attributionExpandedContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            attributionRow(
                title: "Private & on-device",
                detail: "No account, no backend, no analytics. Only the one-time model download and URLs you explicitly extract touch the network. Only clone voices you own or have permission to use."
            )
            attributionRow(
                title: "Pocket TTS by Kyutai",
                detail: "Model weights licensed CC BY 4.0 (kyutai.org). Preset voices and bundled preview clips are CC BY 4.0 or CC0 recordings."
            )
            attributionRow(
                title: "FluidAudio",
                detail: "On-device CoreML runtime by Fluid Inference, Apache License 2.0 (github.com/FluidInference/FluidAudio)."
            )
            attributionRow(
                title: "Your audio",
                detail: "Speech you generate with your own cloned voice is yours to use, subject to the licences above."
            )
            VStack(alignment: .leading, spacing: 4) {
                Text("Preset voice recordings")
                    .font(.subheadline.weight(.semibold))
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(PresetVoices.all) { voice in
                        Text("\(voice.name) — \(voice.presetID.flatMap { PresetVoices.licences[$0] } ?? "licence in docs")")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Designed voice seeds")
                    .font(.subheadline.weight(.semibold))
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(DesignedVoices.all) { recipe in
                        Text("\(recipe.name) — designed from \(recipe.seedName) (\(recipe.licence))")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                }
            }
        }
    }

    private func attributionRow(title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.subheadline.weight(.semibold))
            Text(detail).font(.caption).foregroundStyle(Theme.textSecondary)
        }
    }

    // MARK: - Helpers

    /// Returns true only if the stored entry matches intent; fields
    /// are cleared by callers only then (store rolls back silently).
    @discardableResult
    private func addPronunciationVerified() -> Bool {
        let word = newWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = newSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !spoken.isEmpty else { return false }
        appState.pronunciationStore.add(word: word, spoken: spoken)
        let stored = appState.pronunciationStore.entries.contains {
            $0.word.localizedCaseInsensitiveCompare(word) == .orderedSame
                && $0.spoken == spoken
        }
        if stored {
            clearVoicePreviewsCache()
            newWord = ""
            newSpoken = ""
            showAddPronunciation = false
            dictFocus = nil
        } else {
            previewError = "Pronunciation could not be saved. Your entry is kept; try again."
        }
        return stored
    }

    private func deletePronunciation(_ entry: PronunciationEntry) {
        if previewingID == entry.id {
            previewTask?.cancel()
            previewTask = nil
            previewingID = nil
        }
        let key = "pronunciation-preview-\(entry.id.uuidString)"
        if appState.player.playingKey == key {
            appState.player.stop(persistPosition: false)
        }
        appState.pronunciationStore.delete(entry)
        if appState.pronunciationStore.entries.contains(where: { $0.id == entry.id }) {
            previewError = "Pronunciation could not be deleted. Try again."
        } else {
            clearVoicePreviewsCache()
        }
    }

    private func preview(_ entry: PronunciationEntry) {
        // Tap again stops, like every other preview surface.
        if previewingID == entry.id
            || appState.player.playingKey == "pronunciation-preview-\(entry.id.uuidString)" {
            previewGeneration += 1
            previewTask?.cancel()
            previewTask = nil
            previewingID = nil
            if appState.player.playingKey == "pronunciation-preview-\(entry.id.uuidString)" {
                appState.player.stop(persistPosition: false)
            }
            return
        }
        previewGeneration += 1
        let generation = previewGeneration
        previewTask?.cancel()
        previewError = nil
        let targetID = entry.id
        let voice = appState.selectedVoice
        previewingID = targetID
        previewTask = Task {
            defer {
                if generation == previewGeneration, previewingID == targetID {
                    previewingID = nil
                }
            }
            do {
                let data = try await appState.engine.synthesize(text: entry.word, voice: voice)
                try Task.checkCancellation()
                guard generation == previewGeneration, previewingID == targetID,
                      appState.pronunciationStore.entries.contains(where: { $0.id == targetID })
                else { return }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("pron-preview-\(targetID.uuidString).wav")
                try data.write(to: url, options: .atomic)
                appState.player.play(
                    url: url,
                    key: "pronunciation-preview-\(targetID.uuidString)",
                    title: entry.word,
                    text: entry.spoken
                )
            } catch is CancellationError {
                return
            } catch {
                if generation == previewGeneration, previewingID == targetID {
                    previewError = TTSEngine.friendlyMessage(for: error)
                }
            }
        }
    }

    private var modelDetail: String {
        switch appState.engine.modelState {
        case .ready:
            return "\(appState.engine.precision.title) · ready offline"
        case .notPrepared:
            return appState.engine.isCachedOnDisk
                ? "\(appState.engine.precision.shortTitle) · cached on device"
                : "\(appState.engine.precision.shortTitle) · not downloaded"
        case .preparing:
            return appState.engine.downloadPhaseText.isEmpty
                ? "Downloading \(appState.engine.precision.shortTitle)…"
                : appState.engine.downloadPhaseText
        case .loading:
            return "Getting voice ready…"
        case .failed:
            return "Download failed — tap Retry"
        }
    }

    @ViewBuilder
    private var modelStorageAction: some View {
        switch appState.engine.modelState {
        case .ready:
            StatusPill(title: "Ready")
        case .notPrepared:
            Button(appState.engine.isCachedOnDisk ? "Load" : "Download") {
                Task { await appState.engine.prepare() }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(Theme.accentText)
            .padding(.horizontal, 12)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.accentColor.opacity(0.14), in: Capsule())
            .buttonStyle(PressableButtonStyle())
        case .preparing, .loading:
            Button("Cancel", role: .destructive) {
                appState.engine.cancelPrepare()
            }
            .font(.caption.weight(.semibold))
            .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
            .contentShape(Rectangle())
        case .failed:
            Button("Retry") {
                Task { await appState.engine.prepare() }
            }
            .font(.caption.weight(.bold))
            .foregroundStyle(Theme.accentText)
            .padding(.horizontal, 12)
            .frame(minHeight: Theme.minTouchTarget)
            .background(Theme.accentColor.opacity(0.14), in: Capsule())
            .buttonStyle(PressableButtonStyle())
        }
    }

    private var diagnosticsText: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let errors = UserDefaults.standard.stringArray(forKey: "recentErrors") ?? []
        let freeText = TTSEngine.freeStorageBytes().map { PocketFormatters.bytes($0) } ?? "Unknown"
        return [
            "Pocket Reader diagnostics",
            "App: \(version) (\(build))",
            "Theme: \(ThemeManager.shared.palette.rawValue)",
            "App group: \(AppGroupResolver.diagnosticDescription)",
            "Model state: \(String(describing: appState.engine.modelState))",
            "Model: \(appState.engine.precision.title)",
            "Compatibility mode: \(appState.engine.useCompatibilityComputeUnits ? "on" : "off")",
            "Free storage: \(freeText)",
            "Library: \(appState.libraryStore.clips.count) clips, \(PocketFormatters.bytes(appState.libraryStore.downloadedBytes)) downloaded",
            "Cloned voices: \(appState.voiceStore.clonedVoices.count), \(PocketFormatters.bytes(voicesBytes))",
            "Temporary files & cache: \(PocketFormatters.bytes(tempBytes + synthesisCacheBytes))",
            "Recent errors:",
            errors.isEmpty ? "None recorded" : errors.joined(separator: " | ")
        ].joined(separator: " | ")
    }

    private func refreshStorage() async {
        let voicesURL = AppDirectories.voices
        let tempURL = FileManager.default.temporaryDirectory
        let (vBytes, tBytes, cBytes) = await Task.detached(priority: .utility) {
            (directoryBytes(at: voicesURL), directoryBytes(at: tempURL), TTSEngine.synthesisCacheBytes())
        }.value
        voicesBytes = vBytes
        tempBytes = tBytes
        synthesisCacheBytes = cBytes
        if tBytes > 0 || cBytes > 0 {
            cacheCleared = false
        }
    }

    private func clearTemporaryFiles() async {
        cacheStatus = nil
        let temp = FileManager.default.temporaryDirectory
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: temp, includingPropertiesForKeys: nil)) ?? []
        // Re-read protected paths for every item, immediately before
        // deleting it, so work that starts during the clear is kept.
        for url in contents {
            let protectedPaths = appState.protectedTempURLs.map { $0.standardizedFileURL.path }
            let path = url.standardizedFileURL.path
            let isProtected = protectedPaths.contains {
                $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/")
            }
            if !isProtected {
                await Task.detached(priority: .utility) {
                    try? FileManager.default.removeItem(at: url)
                }.value
            }
        }
        // Synthesis cache via AppState, which excludes the current
        // protected set (playing/generating/referenced files incl.
        // timings). The previous all-or-nothing snapshot either
        // cleared nothing while any file was protected, or called
        // the unprotected TTSEngine clear in a detached task after
        // new work could have started.
        appState.clearSynthesisCache()
        let previewCaches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoicePreviews", isDirectory: true)
        let previewFiles = (try? FileManager.default.contentsOfDirectory(
            at: previewCaches, includingPropertiesForKeys: nil)) ?? []
        // Re-read protected paths for every preview file, immediately
        // before deleting it (same rule as the temp loop above).
        for file in previewFiles {
            let protectedPaths = appState.protectedTempURLs
                .map { $0.standardizedFileURL.path }
            guard !Self.isProtected(file, protectedPaths: protectedPaths)
            else { continue }
            await Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: file)
            }.value
        }
        let protectedNow = appState.protectedTempURLs.map { $0.standardizedFileURL.path }
        await Task.detached(priority: .utility) {
            LiveReaderDiskStore().pruneAdHocCaches(
                maxAgeDays: 0,
                maxTotalBytes: 0,
                excluding: protectedNow
            )
        }.value
        await refreshStorage()
        let remaining = tempBytes + synthesisCacheBytes
        cacheCleared = remaining == 0
        cacheStatus = remaining == 0
            ? "Temporary cache cleared."
            : "Cache partly cleared — \(PocketFormatters.bytes(remaining)) kept for active work."
    }
}

private func directoryBytes(at url: URL) -> Int64 {
    guard let enumerator = FileManager.default.enumerator(
        at: url,
        includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
    ) else { return 0 }
    var total: Int64 = 0
    for case let fileURL as URL in enumerator {
        if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
           values.isRegularFile == true {
            total += Int64(values.fileSize ?? 0)
        }
    }
    return total
}
