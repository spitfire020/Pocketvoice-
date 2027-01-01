import AVFoundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Text-first live reader: ~86% of the screen is the text, controls float
/// in a bottom dock. Tap any sentence to play from there; the current
/// sentence (and word) highlight from the actual played position; the
/// scrubber shows played / generated / ungenerated zones and snaps to
/// sentences; voice & settings live in a half-sheet and apply from the
/// next unplayed sentence.
///
/// Sprint B adds: sleep timer with fade (dock + settings), search in
/// text with match count and prev/next jumps that preserve play state,
/// a persisted appearance sheet (size/spacing/design/theme/highlight/
/// dim-played), a pronunciation dictionary in reader settings that
/// selectively regenerates unplayed sentences containing the changed
/// word, a Contents | Bookmarks | Search sheet with persisted sentence
/// bookmarks and chapter/heading detection, lock-screen remote commands
/// (routed through `AudioPlayer`), and VoiceOver rotors, custom actions
/// and magic tap.
struct LiveReaderView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 20
    @AppStorage("readerHintSeen") private var hintSeen = false
    /// Persisted reader appearance (JSON via RawRepresentable).
    @AppStorage("readerAppearance") private var appearance = ReaderAppearance()
    @AppStorage(PaperTextureMode.storageKey) private var paperTextureModeRaw = PaperTextureMode.page.rawValue
    @AppStorage(SpeechTextNormalizer.skipBoilerplateDefaultsKey) private var skipBoilerplate = true
    @AppStorage(ReaderProsodySettings.sleepSpeedRampDefaultsKey) private var sleepSpeedRampEnabled = true
    @State private var prosodyDraft = ReaderProsodySettings.load()
    @State private var chapterGapTask: Task<Void, Never>?
    @State private var showHint = false
    @State private var showStopConfirm = false
    @State private var pronunciationToDelete: PronunciationEntry?
    @State private var highlightToDelete: ReaderHighlight?
    @State private var bookmarkToDelete: ReaderBookmark?
    @Namespace private var rotorNamespace

    let text: String
    let title: String
    let initialSettings: LiveReaderSettings
    let bookClipID: UUID?
    let initialChapterIndex: Int?
    /// Called with a streamed WAV file when the user taps Save (all generated).
    var onSave: ((URL) -> Void)? = nil

    /// Hoisted in AppState: minimising keeps this session playing in
    /// the mini-player; only Stop (header menu / mini-player) ends it.
    private var reader: LiveReaderPlayer { appState.liveReader }
    @State private var wasPlayingBeforeVoicePreview = false
    /// Zero-chrome: header/dock fade while playing; tap text or the
    /// floating button to bring them back. Pausing always shows them.
    @State private var chromeVisible = true
    @State private var chromeTask: Task<Void, Never>?
    @AppStorage("listeningMode") private var listeningModeRaw = ListeningMode.focus.rawValue
    @AppStorage("listeningModePendingApply") private var listeningModePendingApply = false
    @AppStorage("hapticTicks") private var hapticTicks = true
    private var listeningMode: ListeningMode {
        ListeningModeTransition.resolvedMode(rawValue: listeningModeRaw)
    }
    private enum ActiveSheet: Identifiable {
        case settings, quickVoice, appearance, shareSentence, contents, highlightNote
        var id: Self { self }
    }
    private enum SettingsSheetTab: String, CaseIterable, Identifiable {
        case narrator = "Narrator"
        case pacing = "Pacing & Sleep"
        case dictionary = "Dictionary"
        var id: String { rawValue }
    }
    @AppStorage("readerCompactDock") private var compactDock = false
    @AppStorage("playerShowsRemaining") private var showRemainingTime = true
    @State private var settings: LiveReaderSettings
    @State private var activeSheet: ActiveSheet?
    @State private var settingsTab: SettingsSheetTab = .narrator
    @State private var offlineNotice: String?
    @State private var isAudioDisplayMode = false
    @State private var contentsTab: ContentsTab = .contents
    @State private var followPlayback = true
    @State private var scrubPreviewIndex: Int?
    @GestureState private var isScrubbing = false
    @State private var routeMonitor = AudioRouteMonitor()
    @State private var bookmarkUndoToast: (message: String, sentenceIndex: Int, snippet: String, chapterIndex: Int?, wasAdded: Bool)?
    @State private var bookmarkUndoTask: Task<Void, Never>?
    @State private var snapBackTarget: (sentenceIndex: Int, elapsedSeconds: Double)?
    @State private var snapBackTask: Task<Void, Never>?
    @State private var quickVoiceRememberForBook = true
    @State private var quickVoicePreviewFileURL: URL?
    @State private var quickVoicePreviewTask: Task<Void, Never>?
    @State private var quickVoicePreviewToken = 0
    @State private var quickVoicePreviewError: String?
    @State private var previewingVoiceID: UUID?
    /// Identity of the document this view state was last synced to
    /// (clip + chapter + text fingerprint). The cover's `.id` is
    /// coarser, so a reused view re-syncs when this changes.
    @State private var lastSyncedIdentity: String?
    /// Cross-chapter jump waiting for its chapter session to start
    /// (lazy-OCR chapters load asynchronously): scroll/announce are
    /// deferred until then instead of acting on the old chapter.
    @State private var pendingChapterJump: (chapter: Int, sentence: Int, announcement: String)?
    @State private var saved = false
    @State private var isSavingAudio = false
    @State private var cachedParagraphs: [(index: Int, sentences: [LiveReaderPlayer.Sentence])] = []
    @State private var cachedParagraphStarts: [Int] = []
    @State private var cachedStartFractions: [Double] = []
    /// Derived reader marks, cached instead of rebuilt on every
    /// body evaluation: `chapterBySentence` used to rebuild its
    /// dictionary per paragraph per word tick, and the bookmark/
    /// highlight index sets were re-derived from their stores on
    /// every access (header, scrubber, every paragraph). Refreshed
    /// by `refreshReaderMarkCaches()` at every mutation point in
    /// this file (chapter load, bookmark toggle/remove, highlight
    /// upsert/remove, session/identity change).
    @State private var cachedChapterBySentence: [Int: ReaderChapter] = [:]
    @State private var cachedBookmarkedIndices: Set<Int> = []
    @State private var cachedChapterMarkIndices: Set<Int> = []
    @State private var cachedHighlightedIndices: Set<Int> = []
    /// Per-sentence base AttributedString (text + tap link),
    /// built once per session in `rebuildCachedParagraphs`.
    /// Highlight/search segmentation still runs exactly as before
    /// for the current/searched sentences; unmarked sentences copy
    /// this base and set the foreground, producing the identical
    /// single attributed run without re-scanning the text.
    @State private var cachedSentenceBaseText: [Int: AttributedString] = [:]
    /// Cover image cached per clip so audio-mode body evaluations
    /// (position ticks) do not re-enter CoverArt lookup/decode.
    @State private var cachedCoverImage: UIImage?
    @State private var cachedCoverClipID: UUID?

    // Search in text
    @State private var showSearch = false
    @State private var searchQuery = ""
    @State private var searchMatches: [ReaderSearchMatch] = []
    @State private var searchMatchesBySentence: [Int: [ReaderSearchMatch]] = [:]
    @State private var currentMatchOrdinal: Int?
    @State private var searchTask: Task<Void, Never>?
    /// Whole-book search corpus (chapter sentences), loaded once off
    /// the main actor and reused across keystrokes. Previously every
    /// keystroke re-read every chapter file and re-split the whole
    /// book into sentences synchronously on the main actor.
    private struct SearchCorpusChapter: Sendable {
        var index: Int
        var fileStamp: String
        var sentences: [String]
    }
    @State private var bookSearchCorpus: [SearchCorpusChapter]?
    @State private var bookSearchCorpusClipID: UUID?
    @FocusState private var searchFieldFocused: Bool
    @State private var scrollRequest: Int?

    // Contents / bookmarks
    @State private var chapters: [ReaderChapter] = []
    @State private var bookmarkStore = ReaderBookmarkStore()
    /// Fingerprint of the *current* title/text inputs, recomputed on
    /// every access so a reused view never reads/writes bookmarks
    /// under the previous document's identity.
    private var baseDocumentID: String {
        ReaderBookmarkStore.documentID(title: title, text: text)
    }

    // Multi-chapter book state
    @State private var currentChapterIndex: Int
    @State private var activeChapterText: String
    @State private var isRunningLazyOCR = false
    @State private var lazyOCRError: String?
    @State private var lazyOCRTask: Task<Void, Never>?
    @State private var modelDownloadStartedAt: Date?

    // Pronunciation editing (reader settings)
    @State private var newPronunciationWord = ""
    @State private var newPronunciationSpoken = ""
    @State private var pronunciationNotice: String?

    enum ContentsTab: String, CaseIterable, Identifiable {
        case contents = "Contents"
        case bookmarks = "Bookmarks"
        case highlights = "Highlights"
        case search = "Search"
        var id: String { rawValue }
    }

    init(text: String, title: String, initialSettings: LiveReaderSettings,
         bookClipID: UUID? = nil,
         initialChapterIndex: Int? = nil,
         onSave: ((URL) -> Void)? = nil) {
        self.text = text
        self.title = title
        self.initialSettings = initialSettings
        self.bookClipID = bookClipID
        self.initialChapterIndex = initialChapterIndex
        self.onSave = onSave
        _settings = State(initialValue: initialSettings)
        _currentChapterIndex = State(initialValue: max(0, initialChapterIndex ?? 0))
        _activeChapterText = State(initialValue: text)
    }

    private var bookClip: LibraryClip? {
        guard let bookClipID else { return nil }
        return appState.libraryStore.clips.first(where: { $0.id == bookClipID })
    }
    private var bookChapters: [BookChapter] {
        bookClip?.chapters ?? []
    }
    private var isBookMode: Bool {
        !bookChapters.isEmpty
    }
    /// `currentChapterIndex` is chapter IDENTITY (`BookChapter.index`,
    /// also the file name), not array position: sparse books (deleted
    /// chapters) made position arithmetic load the wrong chapter,
    /// strand advance, and mislabel "Ch n of m" (F18).
    private var currentChapterPosition: Int? {
        bookChapters.firstIndex { $0.index == currentChapterIndex }
    }
    private var currentBookChapter: BookChapter? {
        bookChapters.first { $0.index == currentChapterIndex }
    }
    private var nextChapterIdentity: Int? {
        LiveReaderPlayer.nextChapterIdentity(
            after: currentChapterIndex, in: bookChapters.map(\.index))
    }
    private var previousChapterIdentity: Int? {
        LiveReaderPlayer.previousChapterIdentity(
            before: currentChapterIndex, in: bookChapters.map(\.index))
    }
    private var documentID: String {
        // Clip/book annotations key by UUID (ReaderBookmarkStore
        // .documentID(for:)), so a rename or text edit cannot
        // orphan them; only ad-hoc text uses the title+text hash.
        // Legacy hash-keyed annotations migrate in handleAppear.
        if let bookClipID {
            return isBookMode
                ? "book-\(bookClipID.uuidString)"
                : "clip-\(bookClipID.uuidString)"
        }
        return baseDocumentID
    }

    /// Display number (1-based position) for a chapter identity;
    /// identities can be sparse, so `identity + 1` mislabels.
    private func chapterDisplayNumber(_ identity: Int) -> Int {
        (bookChapters.firstIndex { $0.index == identity } ?? identity) + 1
    }

    private var effectiveColorScheme: ColorScheme {
        appearance.theme.forcedColorScheme ?? colorScheme
    }
    private var isSepia: Bool { appearance.theme == .sepia }
    private var accent: Color { Theme.adaptiveAccent(for: effectiveColorScheme) }
    /// Appearance size scaled by Dynamic Type (bodySize is 20 at default).
    private var renderedFontSize: CGFloat {
        CGFloat(appearance.clamped.fontSize) * bodySize / 20
    }
    private var readerFont: Font {
        appearance.readerFont(size: renderedFontSize)
    }
    private var pageMargin: CGFloat { CGFloat(appearance.clamped.sideMargin) }
    private var readerMeasure: CGFloat? {
        horizontalSizeClass == .regular ? 680 : nil
    }
    private var sepiaText: Color { PaperPalette.sepiaInk.color }
    @State private var highlightStore = ReaderHighlightStore()
    @State private var noteDraft = ""
    @State private var noteSentenceIndex: Int?
    private var bookmarks: [ReaderBookmark] { bookmarkStore.bookmarks(for: documentID) }
    private var bookmarkedIndices: Set<Int> { cachedBookmarkedIndices }
    private var highlightedIndices: Set<Int> { cachedHighlightedIndices }

    /// Re-derive the cached mark sets/dictionary from their
    /// stores, with exactly the filtering the computed properties
    /// used to apply on every access.
    private func refreshReaderMarkCaches() {
        cachedChapterBySentence = Dictionary(
            chapters.map { ($0.sentenceIndex, $0) },
            uniquingKeysWith: { first, _ in first })
        cachedChapterMarkIndices = Set(chapters.map(\.sentenceIndex))
        cachedBookmarkedIndices = Set(bookmarks.compactMap { bookmark in
            if isBookMode {
                return bookmark.chapterIndex == currentChapterIndex ? bookmark.sentenceIndex : nil
            }
            return bookmark.sentenceIndex
        })
        cachedHighlightedIndices = Set(
            highlightStore.highlights(for: documentID).compactMap { highlight in
                if isBookMode {
                    return highlight.chapterIndex == currentChapterIndex ? highlight.sentenceIndex : nil
                }
                return highlight.sentenceIndex
            })
    }

    private func refreshCoverCache() {
        cachedCoverClipID = bookClipID
        cachedCoverImage = bookClip.flatMap { CoverArt.image(for: $0) }
    }
    /// Settings the session is actually using (live changes win
    /// over the open-time snapshot).
    private var effectiveReaderSettings: LiveReaderSettings {
        reader.settings ?? settings
    }

    /// Saved audio only plays offline when its fingerprint matches
    /// this session's voice/text/language; wrong-voice or
    /// stale-text audio falls through to live generation in the
    /// chosen voice instead of silently playing the old render.
    private var offlineAudioURL: URL? {
        let session = effectiveReaderSettings
        if isBookMode, let bookClipID {
            return appState.libraryStore.savedChapterAudioURL(
                clipID: bookClipID, chapterIndex: currentChapterIndex,
                expectedVoice: session.voice,
                expectedText: activeChapterText,
                expectedSecondVoice: session.secondVoice,
                expectedDialogue: session.dialogue,
                expectedLanguageRaw: appState.engine.language.rawValue)
        }
        if let clip = matchingOfflineClip {
            return appState.libraryStore.validatedClipAudioURL(
                for: clip,
                expectedVoice: session.voice,
                expectedText: text,
                expectedSecondVoice: session.secondVoice,
                expectedDialogue: session.dialogue,
                expectedLanguageRaw: appState.engine.language.rawValue)
        }
        return nil
    }
    private var chapterBySentence: [Int: ReaderChapter] {
        cachedChapterBySentence
    }
    private let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 3.5, 4.0]

    var body: some View {
        GeometryReader { geo in
            readerRoot(height: geo.size.height)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
        }
        .preferredColorScheme(appearance.theme.forcedColorScheme)
        .accessibilityAction(.magicTap) {
            reader.togglePlayPause()
            AccessibilityAnnouncer.announce(reader.isBuffering ? "Buffering" : (reader.showsPauseAffordance ? "Playing" : "Paused"))
        }
        .accessibilityAction(.escape) { dismiss() }
        .onAppear {
            prosodyDraft = ReaderProsodySettings.load()
            handleAppear()
            if !appState.engine.isReady { modelDownloadStartedAt = Date() }
        }
        .onDisappear {
            reader.persistResumeState()
            chromeTask?.cancel()
            chromeTask = nil
            // Minimising during a pending chapter advance (chapter
            // gap / lazy OCR) must not cancel it: the pending state
            // lives on the player, the gap/OCR task keeps running,
            // and the next chapter starts (or loads paused, if the
            // user paused) while minimised. Cancelling here stranded
            // the reader at the finished chapter's end. A manual
            // OCR jump with no pending advance still cancels, and
            // reopening re-runs it via handleAppear's recovery.
            if reader.pendingChapterAdvance == nil {
                lazyOCRTask?.cancel()
                lazyOCRTask = nil
                chapterGapTask?.cancel()
                chapterGapTask = nil
            }
            bookmarkUndoTask?.cancel()
            bookmarkUndoTask = nil
            snapBackTask?.cancel()
            snapBackTask = nil
            searchTask?.cancel()
            searchTask = nil
            // Minimising/closing during a quick preview stops the
            // preview and clears the resume flag: the reader stays
            // paused, and a later preview cannot resurrect play
            // intent the user has since superseded.
            finishQuickVoicePreview(resumeReader: false)
        }
        .onChange(of: searchQuery) { _, _ in recomputeSearchMatches(debounced: true) }
        .onChange(of: skipBoilerplate) { _, _ in
            // Generation input changed: regenerate unplayed sentences
            // so it applies from the next sentence, like pronunciation.
            handleExternalGenerationSettingChange()
        }
        .onChange(of: listeningModeRaw) { _, _ in
            // Changed from Speak controls while this reader exists:
            // apply now instead of waiting for a new session.
            if listeningModePendingApply {
                listeningModePendingApply = false
                applyListeningMode(listeningMode, announce: false)
            }
        }
        .onChange(of: reader.currentIndex) { _, index in
            handleCurrentIndexChange(index)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                reader.persistResumeStateForBackground()
            }
        }
        .onChange(of: reader.sentences.count) { _, _ in
            rebuildCachedParagraphs()
        }
        .onChange(of: reader.generatedCount) { _, _ in
            cachedStartFractions = cumulativeSentenceStartFractions()
        }
        .onChange(of: reader.sessionText) { _, _ in
            rebuildCachedParagraphs()
        }
        .onChange(of: reader.isFinished) { _, finished in
            if finished {
                if let bookClipID, isBookMode {
                    appState.libraryStore.updateChapterProgress(
                        clipID: bookClipID,
                        chapterIndex: currentChapterIndex,
                        sentence: max(0, reader.sentences.count - 1),
                        completed: true,
                        forceSave: true
                    )
                    if nextChapterIdentity == nil {
                        appState.clearLastDocument()
                    }
                } else {
                    if let clipID = bookClipID {
                        appState.libraryStore.updatePosition(
                            clipID: clipID,
                            position: 0,
                            completed: true
                        )
                    }
                    appState.clearLastDocument()
                    _ = appState.advanceReaderQueueIfNeeded(finishedClipID: bookClipID)
                }
            }
        }
        .confirmationDialog(
            "Stop and close reader?",
            isPresented: $showStopConfirm,
            titleVisibility: .visible
        ) {
            Button("Stop and close", role: .destructive) {
                reader.stop()
                appState.player.readerRemoteHandler = nil
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Playback stops and the reader closes. Your place is saved.")
        }
        .onChange(of: reader.isPlaying) { _, playing in
            if playing && listeningMode != .focus && !isAudioDisplayMode { scheduleChromeFade() } else { showChrome() }
        }
        .onChange(of: isAudioDisplayMode) { _, isAudio in
            if isAudio {
                showChrome()
            } else if reader.isPlaying && listeningMode != .focus {
                scheduleChromeFade()
            }
        }
        .onChange(of: isScrubbing) { _, active in
            if !active && scrubPreviewIndex != nil {
                scrubPreviewIndex = nil
            }
        }
        .sheet(item: $activeSheet, onDismiss: {
            // Swipe-dismiss included: never leave a voice preview
            // playing over the resumed reader. No-op when Done /
            // onSelect already ended the preview.
            stopQuickVoicePreview()
            endVoicePreview(resumeReader: true)
        }) { sheet in
            sheetContent(for: sheet)
                .preferredColorScheme(appearance.theme.forcedColorScheme)
        }
    }

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .settings:
            settingsSheet
                .presentationBackground(Theme.backgroundColor)
                .presentationCornerRadius(28)
                .presentationDetents([.large, .medium])
                .presentationDragIndicator(.visible)
        case .quickVoice:
            quickVoiceSheet
                .presentationBackground(Theme.backgroundColor)
                .presentationCornerRadius(28)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .appearance:
            appearanceSheet
                .presentationBackground(Theme.backgroundColor)
                .presentationCornerRadius(28)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .shareSentence:
            shareSentenceSheet
                .presentationBackground(Theme.backgroundColor)
                .presentationCornerRadius(28)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .contents:
            contentsSheet
                .presentationBackground(Theme.backgroundColor)
                .presentationCornerRadius(28)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .highlightNote:
            highlightNoteSheet
                .presentationBackground(Theme.backgroundColor)
                .presentationCornerRadius(28)
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: - Body sections
    // Split out of `body` so the background, text column, bottom
    // controls and zero-chrome overlay each type-check as their own
    // expression instead of one large `ZStack` (type-checker timeout /
    // exit 65).

    private func readerRoot(height: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            readerBackground
            readerTextColumn(height: height)
            lazyOCROverlay
            bottomControls
            zeroChromeOverlay
        }
    }

    @ViewBuilder
    private var lazyOCROverlay: some View {
        if isRunningLazyOCR {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Recognising scanned pages…")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Theme.textPrimary)
            }
            .padding(24)
            .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.75))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let lazyOCRError {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(Theme.danger)
                Text(lazyOCRError)
                    .font(.subheadline)
                    .foregroundStyle(Theme.textSecondary)
                    .multilineTextAlignment(.center)
                Button("Retry") {
                    loadAndStartBookChapter(currentChapterIndex, autoplay: true)
                }
                .buttonStyle(PressableButtonStyle())
                .foregroundStyle(Theme.accentText)
            }
            .padding(24)
            .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 0.75))
            .padding(.horizontal, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var ambientGlowColor: Color {
        let hash = abs(title.lowercased().utf8.reduce(5381) { (($0 << 5) &+ $0) &+ Int($1) })
        let hues: [Color] = [
            Color(red: 0.14, green: 0.42, blue: 0.46),
            Color(red: 0.56, green: 0.34, blue: 0.18),
            Color(red: 0.24, green: 0.34, blue: 0.50),
            Color(red: 0.44, green: 0.26, blue: 0.22),
            Color(red: 0.26, green: 0.40, blue: 0.30),
        ]
        return hues[hash % hues.count]
    }

    @ViewBuilder
    private var readerBackground: some View {
        ZStack {
            if isSepia {
                AppBackground(baseColor: Theme.sepiaBackground)
            } else {
                AppBackground()
            }
            if isAudioDisplayMode {
                RadialGradient(
                    colors: [
                        ambientGlowColor.opacity(effectiveColorScheme == .dark ? 0.56 : 0.20),
                        Color.clear
                    ],
                    center: UnitPoint(x: 0.36, y: 0.30),
                    startRadius: 20,
                    endRadius: 310
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)

                RadialGradient(
                    colors: [
                        Color(red: 0.86, green: 0.56, blue: 0.18).opacity(effectiveColorScheme == .dark ? 0.26 : 0.08),
                        Color.clear
                    ],
                    center: UnitPoint(x: 0.68, y: 0.32),
                    startRadius: 16,
                    endRadius: 260
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
        }
    }

    private func readerTextColumn(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            header
                .opacity(chromeVisible ? 1 : 0)
                .allowsHitTesting(chromeVisible)
                .accessibilityHidden(!chromeVisible)
            readerText(height: height)
                .frame(maxWidth: readerMeasure ?? .infinity, maxHeight: .infinity)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func readerText(height: CGFloat) -> some View {
        if reader.sentences.isEmpty {
            emptyState
        } else if isAudioDisplayMode {
            liveAudioModeView
        } else {
            sentenceList
        }
    }

    private var matchingOfflineClip: LibraryClip? {
        let session = effectiveReaderSettings
        guard let clip = appState.libraryStore.clip(withID: bookClipID),
              !clip.isBook,
              appState.libraryStore.validatedClipAudioURL(
                  for: clip,
                  expectedVoice: session.voice,
                  expectedText: text,
                  expectedSecondVoice: session.secondVoice,
                  expectedDialogue: session.dialogue,
                  expectedLanguageRaw: appState.engine.language.rawValue) != nil
        else { return nil }
        return clip
    }

    private var matchingSavedChapterAudioURL: URL? {
        let session = effectiveReaderSettings
        guard let clipID = bookClipID,
              let chapterIndex = reader.chapterContext?.chapterIndex else { return nil }
        return appState.libraryStore.savedChapterAudioURL(
            clipID: clipID, chapterIndex: chapterIndex,
            expectedVoice: session.voice,
            expectedText: reader.sessionText.isEmpty ? activeChapterText : reader.sessionText,
            expectedSecondVoice: session.secondVoice,
            expectedDialogue: session.dialogue,
            expectedLanguageRaw: appState.engine.language.rawValue)
    }

    private var liveAudioModeView: some View {
        let count = max(1, reader.sentences.count)
        let currentIdx = min(max(0, reader.currentIndex), count - 1)
        let currentSentence = reader.sentences.indices.contains(currentIdx)
            ? reader.sentences[currentIdx].text
            : ""
        let generatedUpTo = reader.generatedCount
        let rate = max(0.5, Double(reader.playbackRate))
        let rawRemaining = max(0, reader.totalDuration - reader.elapsedDuration)
        let scaledRemaining = rawRemaining / rate
        let isOffline = matchingSavedChapterAudioURL != nil || reader.isOfflinePlayback
        let chapterLabel: String = {
            if isBookMode {
                let chTitle = currentBookChapter?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let position = (currentChapterPosition ?? 0) + 1
                return chTitle.isEmpty
                    ? "Ch \(position) of \(max(1, bookChapters.count))"
                    : "Ch \(position) of \(max(1, bookChapters.count)) · \(chTitle)"
            }
            return "Sentence \(currentIdx + 1) of \(count)"
        }()

        return VStack(spacing: 0) {
            Spacer(minLength: 8)
            BookCoverArtwork(
                title: title,
                badge: nil,
                durationLabel: nil,
                width: 174,
                height: 238,
                cornerRadius: 12,
                progress: nil,
                image: cachedCoverClipID == bookClipID
                    ? cachedCoverImage
                    : bookClip.flatMap { CoverArt.image(for: $0) },
                author: bookClip?.author,
                coverStyle: .classic
            )
            .shadow(color: .black.opacity(effectiveColorScheme == .dark ? 0.60 : 0.22),
                    radius: 26, x: 0, y: 16)

            Spacer(minLength: 14)

            VStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 22, weight: .semibold, design: .serif))
                    .foregroundStyle(isSepia ? sepiaText : Theme.textPrimary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                Button {
                    haptic()
                    contentsTab = .contents
                    activeSheet = .contents
                } label: {
                    HStack(spacing: 6) {
                        if isOffline {
                            Circle()
                                .fill(Theme.success(for: effectiveColorScheme))
                                .frame(width: 6, height: 6)
                        }
                        Text(chapterLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                        if isOffline {
                            Text("· Offline")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.success(for: effectiveColorScheme))
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Theme.accentText)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Theme.surfaceColor.opacity(0.92), in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(chapterLabel)\(isOffline ? ", offline audio" : ""). Opens contents")
            }
            .padding(.horizontal, 24)

            if !currentSentence.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        isAudioDisplayMode = false
                    }
                } label: {
                    VStack(spacing: 4) {
                        Text("“\(currentSentence)”")
                            .font(.system(.subheadline, design: .serif))
                            .foregroundStyle((isSepia ? sepiaText : Theme.textPrimary).opacity(0.94))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                        Text("Tap for full page ›")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.surfaceColor.opacity(0.86),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Theme.hairline, lineWidth: 0.65))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 22)
                .padding(.top, 12)
                .accessibilityHint("Switches to Page mode")
            }

            Spacer(minLength: 10)

            VStack(spacing: 6) {
                if scrubPreviewIndex != nil {
                    scrubberPreview
                        .padding(.bottom, 2)
                }
                unifiedWaveformScrubber(count: count, currentIndex: currentIdx, generatedCount: generatedUpTo)
                    .frame(height: 50)
                HStack {
                    Text(PocketFormatters.time(reader.elapsedDuration))
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button {
                        showRemainingTime.toggle()
                    } label: {
                        let remText = abs(rate - 1.0) > 0.01
                            ? "−\(PocketFormatters.time(scaledRemaining)) at \(PocketFormatters.speed(reader.playbackRate))"
                            : "−\(PocketFormatters.time(scaledRemaining)) left"
                        Text(showRemainingTime ? remText : PocketFormatters.time(reader.totalDuration / rate))
                            .foregroundStyle(showRemainingTime ? Theme.accentText : Theme.textSecondary)
                            .frame(minWidth: Theme.minTouchTarget, minHeight: 28, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showRemainingTime ? "Remaining time \(PocketFormatters.time(scaledRemaining))" : "Total duration \(PocketFormatters.time(reader.totalDuration / rate))")
                    .accessibilityHint("Tap to toggle between remaining and total time")
                }
                .font(.caption.monospacedDigit())
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 10)

            audioBottomDeck
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var audioBottomDeck: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        let hasPrevChapter = isBookMode && previousChapterIdentity != nil && !isRunningLazyOCR
        let hasNextChapter = isBookMode && nextChapterIdentity != nil && !isRunningLazyOCR

        return VStack(spacing: 0) {
            // Row 1: Clean 5-button thumb transport (no duplicate "15s" labels)
            HStack(spacing: 0) {
                Button {
                    haptic()
                    if hasPrevChapter {
                        if let previousChapterIdentity { loadAndStartBookChapter(previousChapterIdentity, autoplay: reader.isPlaybackRequested) }
                    } else {
                        reader.previous()
                    }
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isSepia ? sepiaText : Theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(hasPrevChapter ? "Previous chapter" : "Previous sentence")

                Button {
                    haptic()
                    reader.skip(bySeconds: -15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(isSepia ? sepiaText : Theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back 15 seconds")

                Button {
                    haptic()
                    reader.togglePlayPause()
                } label: {
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.99, green: 0.76, blue: 0.24),
                                        Color(red: 0.94, green: 0.59, blue: 0.08)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: 58, height: 58)
                            .shadow(color: Color(red: 0.96, green: 0.65, blue: 0.14).opacity(0.40), radius: 14, x: 0, y: 5)
                        if reader.isBuffering {
                            ProgressView().tint(Color(red: 0.14, green: 0.10, blue: 0.06))
                        } else {
                            Image(systemName: reader.showsPauseAffordance ? "pause.fill" : "play.fill")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(Color(red: 0.14, green: 0.10, blue: 0.06))
                                .offset(x: reader.showsPauseAffordance ? 0 : 1.5)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(reader.isBuffering ? "Pause buffering" : (reader.showsPauseAffordance ? "Pause" : "Play"))

                Button {
                    haptic()
                    reader.skip(bySeconds: 15)
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.system(size: 24, weight: .regular))
                        .foregroundStyle(isSepia ? sepiaText : Theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Forward 15 seconds")

                Button {
                    haptic()
                    if hasNextChapter {
                        if let nextChapterIdentity { loadAndStartBookChapter(nextChapterIdentity, autoplay: reader.isPlaybackRequested) }
                    } else {
                        reader.next()
                    }
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(isSepia ? sepiaText : Theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(hasNextChapter ? "Next chapter" : "Next sentence")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 10)

            Divider().overlay(Theme.hairline)

            // Row 2: Unified Utility Row (Speed · Voice · Sleep · Mark · AirPlay)
            HStack(spacing: 0) {
                Menu {
                    ForEach(reader.isOfflinePlayback ? rates.filter { $0 <= 2.0 } : rates, id: \.self) { rate in
                        Button {
                            reader.playbackRate = rate
                            if let bookClipID {
                                appState.libraryStore.setPreferredRate(clipID: bookClipID, rate: rate)
                            }
                        } label: {
                            if reader.playbackRate == rate {
                                Label(PocketFormatters.speed(rate), systemImage: "checkmark")
                            } else {
                                Text(PocketFormatters.speed(rate))
                            }
                        }
                    }
                } label: {
                    audioDockItem(
                        icon: nil,
                        title: PocketFormatters.speed(reader.playbackRate),
                        subtitle: "Speed",
                        tint: abs(reader.playbackRate - 1.0) > 0.01 ? Theme.accentText : Theme.textPrimary
                    )
                }

                sharedUtilityItems
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 6)
        }
        .background(Theme.surfaceColor.opacity(0.96), in: shape)
        .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(effectiveColorScheme == .dark ? 0.36 : 0.12), radius: 18, x: 0, y: 8)
    }

    /// Shared bottom utility buttons (`Voice · Sleep · Mark · AirPlay`) used in
    /// identical order in both Page Mode and Audio Mode for muscle memory.
    @ViewBuilder
    private var sharedUtilityItems: some View {
        let isBookmarked = bookmarkedIndices.contains(reader.currentIndex)
        let airPlayActive = routeMonitor.isAirPlayActive

        Button {
            haptic()
            quickVoiceRememberForBook = (bookClipID != nil)
            activeSheet = .quickVoice
        } label: {
            audioDockItem(
                icon: "person.wave.2",
                title: effectiveReaderSettings.voice.name,
                subtitle: nil,
                tint: Theme.textPrimary
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Voice: \(effectiveReaderSettings.voice.name). Opens quick voice picker")

        Menu {
            Button("Off") {
                reader.cancelSleepTimer()
            }
            ForEach([5, 10, 15, 30, 45, 60], id: \.self) { minutes in
                Button("\(minutes) minutes") {
                    reader.setSleepTimer(minutes: minutes)
                }
            }
            Button("End of chapter") {
                let target = ReaderContents.nextChapterStart(
                    after: reader.currentIndex, chapters: chapters)
                    ?? reader.sentences.count
                reader.setSleepTimer(stopAtSentence: target)
            }
        } label: {
            audioDockItem(
                icon: reader.isSleepTimerActive ? "moon.fill" : "moon",
                title: reader.isSleepTimerActive ? sleepLabel(now: Date()) : "Sleep",
                subtitle: nil,
                tint: reader.isSleepTimerActive ? Theme.accentText : Theme.textSecondary
            )
        }
        .accessibilityLabel("Sleep timer")

        Button {
            if reader.sentences.indices.contains(reader.currentIndex) {
                toggleBookmark(reader.sentences[reader.currentIndex])
            }
        } label: {
            audioDockItem(
                icon: isBookmarked ? "bookmark.fill" : "bookmark",
                title: "Mark",
                subtitle: nil,
                tint: isBookmarked ? Theme.accentText : Theme.textSecondary
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onLongPressGesture(minimumDuration: 0.45) {
            haptic()
            if reader.sentences.indices.contains(reader.currentIndex) {
                noteSentenceIndex = reader.currentIndex
                noteDraft = highlightStore.highlight(
                    documentID: documentID,
                    sentenceIndex: reader.currentIndex,
                    chapterIndex: isBookMode ? currentChapterIndex : nil
                )?.note ?? ""
                activeSheet = .highlightNote
            }
        }
        .accessibilityLabel(isBookmarked ? "Remove bookmark" : "Bookmark sentence")
        .accessibilityHint("Long press to add a note")
        .accessibilityAction(named: "Add note") {
            if reader.sentences.indices.contains(reader.currentIndex) {
                noteSentenceIndex = reader.currentIndex
                noteDraft = highlightStore.highlight(
                    documentID: documentID,
                    sentenceIndex: reader.currentIndex,
                    chapterIndex: isBookMode ? currentChapterIndex : nil
                )?.note ?? ""
                activeSheet = .highlightNote
            }
        }

        VStack(spacing: 3) {
            AirPlayButton(accentColor: UIColor(airPlayActive ? Theme.accentColor : Theme.textSecondary))
                .frame(width: 44, height: 21)
            Text("AirPlay")
                .font(.caption.weight(.medium))
                .foregroundStyle(airPlayActive ? Theme.accentText : Theme.textSecondary)
                .lineLimit(1)
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(airPlayActive ? "AirPlay, connected" : "AirPlay")
    }

    private func audioDockItem(icon: String?, title: String, subtitle: String?, tint: Color = Theme.textSecondary) -> some View {
        VStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .regular))
                    .frame(height: 21)
                Text(title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            } else {
                Text(title)
                    .font(.subheadline.weight(.bold).monospacedDigit())
                    .foregroundStyle(tint)
                    .frame(height: 21)
                Text(subtitle ?? "")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
        }
        .foregroundStyle(tint)
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }

    private func unifiedWaveformScrubber(count: Int, currentIndex: Int, generatedCount: Int) -> some View {
        let barCount = 44
        let displayIndex = scrubPreviewIndex ?? currentIndex
        let playedFrac = Double(displayIndex + 1) / Double(max(1, count))
        let generatedFrac = Double(generatedCount) / Double(max(1, count))
        let chapterMarks = cachedChapterMarkIndices
        let bmMarks = bookmarkedIndices

        return GeometryReader { geo in
            let width = max(1, geo.size.width)
            let playheadX = max(1.5, min(width - 1.5, width * CGFloat(min(1, max(0, playedFrac)))))
            ZStack(alignment: .leading) {
                HStack(alignment: .center, spacing: 2.5) {
                    ForEach(0..<barCount, id: \.self) { idx in
                        let barFrac = (Double(idx) + 0.5) / Double(barCount)
                        let sampled = reader.waveformAmplitudes
                        let amp: Double = {
                            if sampled.indices.contains(idx) { return Double(sampled[idx]) }
                            let sIdx = min(count - 1, Int(barFrac * Double(count)))
                            if reader.sentences.indices.contains(sIdx) {
                                let wave = abs(sin(Double(idx) * 0.72 + Double(sIdx % 7) * 0.4))
                                let env = 0.42 + 0.58 * sin(barFrac * .pi)
                                return min(1.0, max(0.18, (0.28 + 0.72 * wave) * env))
                            }
                            return 0.28
                        }()
                        let isPlayed = barFrac <= playedFrac
                        let fill: Color = isPlayed
                            ? Color(red: 0.98, green: 0.68, blue: 0.14)
                            : (barFrac <= generatedFrac ? Theme.textSecondary.opacity(0.46) : Theme.textSecondary.opacity(0.22))
                        Capsule()
                            .fill(fill)
                            .frame(maxWidth: .infinity)
                            .frame(height: max(6, CGFloat(amp) * 42))
                    }
                }
                .frame(maxHeight: .infinity)

                // Chapter ticks and bookmark dots along the bottom edge
                ForEach(Array(chapterMarks.union(bmMarks)), id: \.self) { idx in
                    let frac = CGFloat(min(0.98, max(0.02, Double(idx) / Double(max(1, count - 1)))))
                    let isBookmark = bmMarks.contains(idx)
                    Group {
                        if isBookmark {
                            Circle()
                                .fill(Theme.accentColor)
                                .frame(width: 6, height: 6)
                        } else {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(Theme.textPrimary.opacity(0.45))
                                .frame(width: 2, height: 7)
                        }
                    }
                    .offset(x: width * frac - (isBookmark ? 3 : 1), y: 21)
                }

                // Crisp vertical playhead
                Capsule()
                    .fill(isSepia ? sepiaText : Theme.textPrimary)
                    .frame(width: 3, height: 48)
                    .shadow(color: .black.opacity(0.35), radius: 2, x: 0, y: 0)
                    .offset(x: playheadX - 1.5)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isScrubbing) { _, state, _ in state = true }
                    .onChanged { value in
                        let frac = max(0, min(1, Double(value.location.x / width)))
                        let target = min(count - 1, max(0, Int((frac * Double(count - 1)).rounded())))
                        if target != scrubPreviewIndex {
                            scrubPreviewIndex = target
                            if hapticTicks {
                                #if canImport(UIKit)
                                UISelectionFeedbackGenerator().selectionChanged()
                                #endif
                            }
                        }
                    }
                    .onEnded { value in
                        let frac = max(0, min(1, Double(value.location.x / width)))
                        let fallback = min(count - 1, max(0, Int((frac * Double(count - 1)).rounded())))
                        let target = scrubPreviewIndex ?? fallback
                        if target != reader.currentIndex {
                            recordSnapBack(fromSentence: reader.currentIndex, elapsed: reader.elapsedDuration)
                        }
                        reader.seekPreservingPlayState(toSentence: target)
                        scrubPreviewIndex = nil
                    }
            )
        }
        .frame(height: 50)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sentence progress scrubber")
        .accessibilityValue("Sentence \(currentIndex + 1) of \(count)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: reader.skip(bySeconds: 15)
            case .decrement: reader.skip(bySeconds: -15)
            @unknown default: break
            }
        }
    }

    private func recordSnapBack(fromSentence index: Int, elapsed: Double) {
        snapBackTarget = (sentenceIndex: index, elapsedSeconds: elapsed)
        snapBackTask?.cancel()
        snapBackTask = Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    snapBackTarget = nil
                }
            }
        }
    }

    private var bottomControls: some View {
        let fadeBase: Color = isSepia ? Theme.sepiaBackground : Theme.backgroundColor
        return VStack(spacing: 8) {
            if let error = reader.errorMessage, chromeVisible {
                ErrorBanner(message: error)
            }
            if let error = bookmarkStore.errorMessage, chromeVisible {
                ErrorBanner(message: error, actionTitle: "Dismiss") {
                    bookmarkStore.errorMessage = nil
                }
            }
            if let error = highlightStore.errorMessage, chromeVisible {
                ErrorBanner(message: error, actionTitle: "Dismiss") {
                    highlightStore.errorMessage = nil
                }
            }
            if let toast = bookmarkUndoToast {
                HStack(spacing: 10) {
                    Image(systemName: toast.wasAdded ? "bookmark.fill" : "bookmark.slash")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                    Text(toast.message)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Undo") {
                        bookmarkUndoTask?.cancel()
                        bookmarkUndoTask = nil
                        _ = bookmarkStore.toggle(
                            documentID: documentID,
                            sentenceIndex: toast.sentenceIndex,
                            snippet: toast.snippet,
                            chapterIndex: toast.chapterIndex
                        )
                        refreshReaderMarkCaches()
                        if let error = bookmarkStore.errorMessage {
                            AccessibilityAnnouncer.announce(error)
                        }
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                            bookmarkUndoToast = nil
                        }
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accentText)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(Theme.surfaceColor, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                .shadow(color: .black.opacity(0.24), radius: 10, y: 4)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let snap = snapBackTarget {
                Button {
                    haptic()
                    snapBackTask?.cancel()
                    snapBackTask = nil
                    snapBackTarget = nil
                    followPlayback = true
                    reader.seekPreservingPlayState(toSentence: snap.sentenceIndex)
                    scrollRequest = snap.sentenceIndex
                } label: {
                    Label("Back to \(PocketFormatters.time(snap.elapsedSeconds))", systemImage: "arrow.uturn.backward")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.accentText)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Theme.surfaceColor, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.accentColor.opacity(0.6), lineWidth: 1))
                        .shadow(color: .black.opacity(0.26), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Jump back to \(PocketFormatters.time(snap.elapsedSeconds))")
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let offlineNotice, chromeVisible {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                    Text(offlineNotice)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button {
                        self.offlineNotice = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss offline notice")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .floatingGlass(isCapsule: false)
            }
            if !isAudioDisplayMode {
                if !followPlayback {
                    Button {
                        haptic()
                        followPlayback = true
                        scrollRequest = reader.currentIndex
                    } label: {
                        let destLabel = isBookMode
                            ? "Jump to playing · Ch \((currentChapterPosition ?? 0) + 1)"
                            : "Jump to playing"
                        Label(destLabel, systemImage: "arrow.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Theme.surfaceColor, in: Capsule())
                            .overlay(Capsule().strokeBorder(Theme.accentColor.opacity(0.65), lineWidth: 1))
                            .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Return to playing sentence")
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if showHint && !hintSeen && chromeVisible { hintPill }
                if showSearch && chromeVisible { searchBar }
                dock
                    .opacity(chromeVisible ? 1 : 0)
                    .allowsHitTesting(chromeVisible)
                    .accessibilityHidden(!chromeVisible)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 14)
        .padding(.top, isAudioDisplayMode ? 0 : 28)
        .padding(.bottom, isAudioDisplayMode ? 148 : 8)
        .background {
            if !isAudioDisplayMode && (chromeVisible || !followPlayback || snapBackTarget != nil || bookmarkUndoToast != nil) {
                LinearGradient(
                    stops: [
                        .init(color: fadeBase.opacity(0), location: 0),
                        .init(color: fadeBase.opacity(0.88), location: 0.36),
                        .init(color: fadeBase, location: 0.68),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .spring(duration: 0.32), value: followPlayback)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showHint)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: bookmarkUndoToast?.message)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: snapBackTarget?.sentenceIndex)
    }

    // `Group` gives the if-without-else a single view to attach the
    // modifier to; chaining `.animation` straight onto the `if`
    // inside a `@ViewBuilder` is not a valid modifier chain.
    // Only the chrome fade belongs here: header/dock opacity is
    // animated by the `withAnimation` in `showChrome()` /
    // `scheduleChromeFade()`, and the hint/follow animations live
    // on `bottomControls` with the pills they animate.
    private var zeroChromeOverlay: some View {
        Group {
            if !chromeVisible && !isAudioDisplayMode {
                ZeroChromeOverlay(
                    playedFraction: reader.playedFraction,
                    onShowControls: { showChrome() }
                )
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: chromeVisible)
    }

    private func rebuildCachedParagraphs() {
        var groups: [(index: Int, sentences: [LiveReaderPlayer.Sentence])] = []
        var starts: [Int] = []
        for sentence in reader.sentences {
            if let lastIdx = groups.indices.last,
               groups[lastIdx].index == sentence.paragraphIndex {
                groups[lastIdx].sentences.append(sentence)
            } else {
                groups.append((index: sentence.paragraphIndex, sentences: [sentence]))
                starts.append(sentence.id)
            }
        }
        cachedParagraphs = groups
        cachedParagraphStarts = starts
        cachedStartFractions = cumulativeSentenceStartFractions()
        var baseText: [Int: AttributedString] = [:]
        baseText.reserveCapacity(reader.sentences.count)
        for sentence in reader.sentences {
            var piece = AttributedString(sentence.text)
            if !sentence.text.isEmpty {
                piece[piece.startIndex..<piece.endIndex].link =
                    URL(string: "pocketvoice-sentence://\(sentence.id)")
            }
            baseText[sentence.id] = piece
        }
        cachedSentenceBaseText = baseText
        refreshReaderMarkCaches()
    }

    private func applyReaderSettings(_ updated: LiveReaderSettings) {
        let wasOffline = reader.isOfflinePlayback
        settings = updated
        appState.liveReaderSettings = updated
        reader.applySettings(updated)
        if wasOffline && !reader.isOfflinePlayback {
            installReaderRemoteHandler()
            offlineNotice = "Switched to live voice so your changes apply right away."
        }
    }

    /// Durable resume record for a session, if one was saved.
    private func resumeRecord(
        clipID: UUID?, chapterIndex: Int?, text: String
    ) -> ReaderResumeRecord? {
        ReaderResumeStore().record(for: GenerationStorage.liveReaderIdentity(
            clipID: clipID, chapterIndex: chapterIndex, text: text))
    }

    /// Applies a saved record's exact voice/settings (when both
    /// voices still exist) to this view + AppState, returning the
    /// saved playback rate. A deleted voice invalidates the whole
    /// snapshot: the caller's settings stand instead of synthesis
    /// failing on missing voice data.
    @discardableResult
    private func applyResumeSettings(_ record: ReaderResumeRecord?) -> Float? {
        guard let record,
              let resolved = record.settings.resolvedSettings(
                presetVoices: PresetVoices.all,
                clonedVoices: appState.voiceStore.clonedVoices)
        else { return nil }
        settings = resolved.settings
        appState.liveReaderSettings = resolved.settings
        return resolved.playbackRate
    }

    /// Chooses the fresh-session resume position. The durable
    /// record (written on every sentence change) beats the
    /// throttled chapter progress / last-document sentence the
    /// caller derived, except that an explicit autoplay jump
    /// ahead of the saved position (library search hit) is
    /// honoured. A changed text invalidates the saved position
    /// (settings may still apply) via `validatedPosition`.
    private func resolvedResumePosition(
        record: ReaderResumeRecord?,
        text: String,
        explicitSentence: Int,
        autoplay: Bool
    ) -> (sentence: Int, offset: Double) {
        let sentenceCount = LiveReaderPlayer.sentences(for: text).count
        guard let record,
              let saved = record.validatedPosition(
                textHash: GenerationStorage.textHash(text),
                sentenceCount: sentenceCount)
        else { return (max(0, explicitSentence), 0) }
        if autoplay, explicitSentence > saved.sentenceIndex {
            return (explicitSentence, 0)
        }
        return (sentence: saved.sentenceIndex, offset: saved.offsetSeconds)
    }

    private func startReaderSession(
        text: String, title: String, resumeSentence: Int, autoplay: Bool,
        resumeOffset: Double = 0, resumePlaybackRate: Float? = nil
    ) {
        reader.nowPlayingArtwork = bookClip.flatMap { CoverArt.image(for: $0) }
        reader.nowPlayingAuthor = bookClip?.author ?? matchingOfflineClip?.author
        if let url = offlineAudioURL {
            let clip = matchingOfflineClip ?? bookClip
            let resolvedTimings: [ParagraphTiming]? = {
                if isBookMode, let bookClipID {
                    return appState.libraryStore.savedChapterTimings(clipID: bookClipID, chapterIndex: currentChapterIndex)
                }
                return clip?.paragraphTimings
            }()
            let startAt: Double = {
                if resumeSentence > 0 || resumeOffset > 0,
                   let duration = clip?.durationSeconds, duration > 0 {
                    let sentences = LiveReaderPlayer.sentences(for: text)
                    let frac = LiveReaderPlayer.audioFraction(
                        forSentenceIndex: resumeSentence,
                        in: sentences,
                        paragraphTimings: resolvedTimings
                    )
                    return frac * duration + resumeOffset
                }
                return isBookMode ? 0 : (clip?.lastPosition ?? 0)
            }()
            reader.startOffline(
                url: url,
                text: text,
                title: title,
                settings: settings,
                paragraphTimings: resolvedTimings,
                startAt: startAt,
                autoplay: autoplay,
                engine: appState.engine,
                persistenceIdentity: GenerationStorage.liveReaderIdentity(
                    clipID: appState.liveReaderClipID,
                    chapterIndex: appState.liveReaderChapterIndex,
                    text: text
                )
            )
            // Always land exactly (sentence + offset, paused when
            // reopening), including sentence 0: the old
            // `resumeSentence > 0` guard let a reopen autoplay
            // from the start or sit at a stale offline position.
            if !reader.sentences.isEmpty {
                reader.seek(
                    toSentence: min(max(0, resumeSentence),
                                    max(0, reader.sentences.count - 1)),
                    offset: resumeOffset,
                    autoplay: autoplay
                )
            }
            if let resumePlaybackRate {
                reader.playbackRate = resumePlaybackRate
            }
            reader.persistResumeState()
            installReaderRemoteHandler()
            return
        }
        reader.start(
            text: text,
            title: title,
            settings: settings,
            engine: appState.engine,
            persistenceIdentity: GenerationStorage.liveReaderIdentity(
                clipID: appState.liveReaderClipID,
                chapterIndex: appState.liveReaderChapterIndex,
                text: text
            ),
            autoplay: autoplay
        )
        if resumeSentence == 0 && resumeOffset == 0 {
            // Already at the start from `start`; just honour a
            // paused reopen without restarting generation.
            if !autoplay { reader.pause() }
        } else if !reader.sentences.isEmpty {
            reader.seek(
                toSentence: min(max(0, resumeSentence),
                                max(0, reader.sentences.count - 1)),
                offset: resumeOffset,
                autoplay: autoplay
            )
        } else if !autoplay {
            reader.pause()
        }
        if let resumePlaybackRate {
            reader.playbackRate = resumePlaybackRate
        }
        reader.persistResumeState()
        installReaderRemoteHandler()
    }

    private func installReaderRemoteHandler() {
        let readerRef = reader
        appState.player.readerRemoteHandler = { action in
            readerRef.handleRemoteCommand(action)
        }
    }

    /// Identity of the inputs this view is currently showing. The
    /// cover's `.id` (clip ID or title) is coarser: reopening the
    /// same clip at another chapter, or another document with the
    /// same title, reuses this view and its `@State`.
    private var viewIdentity: String {
        "\(bookClipID?.uuidString ?? "-")|\(initialChapterIndex ?? -1)|\(baseDocumentID)"
    }

    /// Re-syncs view state when the inputs changed under a reused
    /// view. Internal chapter advances update `lastSyncedIdentity`
    /// in `startChapterSession`, so they never trigger this.
    private func syncViewStateIfIdentityChanged() {
        let identity = viewIdentity
        guard let last = lastSyncedIdentity else {
            lastSyncedIdentity = identity
            return
        }
        guard last != identity else { return }
        lastSyncedIdentity = identity
        settings = initialSettings
        currentChapterIndex = max(0, initialChapterIndex ?? 0)
        activeChapterText = text
        searchQuery = ""
        searchMatches = []
        searchMatchesBySentence = [:]
        currentMatchOrdinal = nil
        bookSearchCorpus = nil
        bookSearchCorpusClipID = nil
        scrubPreviewIndex = nil
        snapBackTarget = nil
        bookmarkUndoToast = nil
        pendingChapterJump = nil
        saved = false
        followPlayback = true
        cachedChapterBySentence = [:]
        cachedBookmarkedIndices = []
        cachedChapterMarkIndices = []
        cachedHighlightedIndices = []
        cachedSentenceBaseText = [:]
        cachedCoverImage = nil
        cachedCoverClipID = nil
    }

    /// A generation input outside `LiveReaderSettings` changed
    /// (language, skip-URLs/page-noise): regenerate unplayed
    /// sentences, switching offline playback to live if needed.
    private func handleExternalGenerationSettingChange() {
        guard !reader.sentences.isEmpty else { return }
        let wasOffline = reader.isOfflinePlayback
        reader.invalidateAllUnplayedSentences()
        if wasOffline && !reader.isOfflinePlayback {
            installReaderRemoteHandler()
            offlineNotice = "Switched to live voice so your changes apply right away."
        }
    }

    /// Listening-mode change made outside the reader (Speak
    /// controls) applies to the existing session on appear, not
    /// only to the next new session.
    private func applyPendingListeningModeIfNeeded() {
        guard listeningModePendingApply else { return }
        listeningModePendingApply = false
        let pendingMode = listeningMode
        Task { @MainActor in
            await Task.yield()
            guard !reader.sentences.isEmpty else { return }
            applyListeningMode(pendingMode, announce: false)
        }
    }

    /// Settings handed in from outside (e.g. Speak "Listen live"
    /// reopening the same text with a new voice) apply to the
    /// existing session's unplayed sentences instead of being
    /// overwritten by the session's old settings.
    private func applyExternalSettingsIfNeeded() {
        guard let live = reader.settings, live != initialSettings,
              !reader.sentences.isEmpty else { return }
        applyReaderSettings(initialSettings)
    }

    private func handleAppear() {
        syncViewStateIfIdentityChanged()
        if bookClipID != nil, !isBookMode, documentID != baseDocumentID {
            bookmarkStore.migrate(documentID: baseDocumentID, to: documentID)
            highlightStore.migrate(documentID: baseDocumentID, to: documentID)
        }
        refreshCoverCache()
        if reader.sentences.isEmpty || reader.isFinished {
            // Fresh session will be built from these settings.
            settings = initialSettings
        }
        if isBookMode, let bookClipID {
            reader.onChapterFinished = { [self] in
                advanceToNextChapter(autoplay: true)
            }
            // Recovery: a pending chapter advance whose gap/OCR
            // task died with a previous view (minimise before this
            // state existed on the player, or task cancellation)
            // resumes here instead of stranding at the finished
            // chapter's end. Autoplay reflects any explicit pause
            // tapped during the wait.
            if let pending = reader.pendingChapterAdvance,
               pending.clipID == bookClipID,
               bookChapters.contains(where: { $0.index == pending.toChapterIndex }),
               reader.chapterContext?.chapterIndex != pending.toChapterIndex {
                currentChapterIndex = pending.fromChapterIndex
                loadAndStartBookChapter(
                    pending.toChapterIndex,
                    resumeSentence: 0,
                    autoplay: pending.autoplay)
                let readerRef = reader
                reader.onRemoteNextChapter = { [self] autoplay in
                    let idx = readerRef.chapterContext?.chapterIndex ?? currentChapterIndex
                    if let next = LiveReaderPlayer.nextChapterIdentity(
                        after: idx, in: bookChapters.map(\.index)) {
                        loadAndStartBookChapter(next, autoplay: autoplay)
                    }
                }
                reader.onRemotePreviousChapter = { [self] autoplay in
                    let idx = readerRef.chapterContext?.chapterIndex ?? currentChapterIndex
                    if let previous = LiveReaderPlayer.previousChapterIdentity(
                        before: idx, in: bookChapters.map(\.index)) {
                        loadAndStartBookChapter(previous, autoplay: autoplay)
                    }
                }
                reader.nowPlayingArtwork = bookClip.flatMap { CoverArt.image(for: $0) }
                reader.nowPlayingAuthor = bookClip?.author
                appState.player.readerRemoteHandler = { action in
                    readerRef.handleRemoteCommand(action)
                }
                appState.markResumeAppeared()
                return
            }
            let requestedIndex = initialChapterIndex ?? currentChapterIndex
            let targetIndex = bookChapters.contains(where: { $0.index == requestedIndex })
                ? requestedIndex
                : (bookChapters.first?.index ?? requestedIndex)
            let hadExistingSession = !reader.sentences.isEmpty && !reader.isFinished
                && reader.chapterContext?.clipID == bookClipID
                && reader.chapterContext?.chapterIndex == targetIndex
            let resumeSentence = appState.liveReaderResumeSentence
            let resumePaused = appState.liveReaderResumePaused
            appState.liveReaderResumeSentence = 0
            appState.liveReaderResumePaused = false
            loadAndStartBookChapter(
                targetIndex,
                resumeSentence: resumeSentence > 0 ? resumeSentence : nil,
                autoplay: !resumePaused,
                onlyIfNewSession: true
            )
            // Reopening an existing session at a requested sentence:
            // onlyIfNewSession left it where it was, so honour the
            // requested position/play state explicitly. (A fresh
            // session already seeked there in startReaderSession.)
            if resumeSentence == 0, resumePaused, reader.isPlaybackRequested {
                reader.pause()
            }
            if resumeSentence > 0, !reader.sentences.isEmpty,
               reader.chapterContext?.chapterIndex == targetIndex {
                let clamped = min(resumeSentence, reader.sentences.count - 1)
                if reader.currentIndex != clamped {
                    reader.seek(toSentence: clamped, autoplay: !resumePaused)
                } else if resumePaused && reader.isPlaybackRequested {
                    reader.pause()
                } else if !resumePaused && !reader.isPlaybackRequested && !reader.isFinished {
                    reader.resume()
                }
            }
            // Only a pre-existing session takes outside settings;
            // a fresh session just restored its exact saved
            // voice/settings and must not be overwritten by the
            // (possibly stale) initial settings.
            if hadExistingSession {
                applyExternalSettingsIfNeeded()
            }
            applyPendingListeningModeIfNeeded()
            let readerRef = reader
            // Remote chapter jumps preserve play state (paused stays
            // paused, buffering/playing keeps playing), like
            // next/previous sentence.
            reader.onRemoteNextChapter = { [self] autoplay in
                let idx = readerRef.chapterContext?.chapterIndex ?? currentChapterIndex
                if let next = LiveReaderPlayer.nextChapterIdentity(
                    after: idx, in: bookChapters.map(\.index)) {
                    loadAndStartBookChapter(next, autoplay: autoplay)
                }
            }
            reader.onRemotePreviousChapter = { [self] autoplay in
                let idx = readerRef.chapterContext?.chapterIndex ?? currentChapterIndex
                if let previous = LiveReaderPlayer.previousChapterIdentity(
                    before: idx, in: bookChapters.map(\.index)) {
                    loadAndStartBookChapter(previous, autoplay: autoplay)
                }
            }
            reader.nowPlayingArtwork = bookClip.flatMap { CoverArt.image(for: $0) }
            reader.nowPlayingAuthor = bookClip?.author
            // Keep remote command & chrome setup below.
            appState.player.readerRemoteHandler = { action in
                readerRef.handleRemoteCommand(action)
            }
            if !hintSeen { showHint = true; DispatchQueue.main.asyncAfter(deadline: .now() + 4) { showHint = false; hintSeen = true } }
            if listeningMode != .focus && reader.isPlaying { scheduleChromeFade() }
            appState.markResumeAppeared()
            _ = bookClipID
            return
        }

        reader.setChapterContext(nil)
        reader.onChapterFinished = nil
        let isNewSession = reader.sentences.isEmpty || reader.isFinished
            || reader.sessionText != text
        if isNewSession {
            appState.player.stop(supersedingPreview: true)
            appState.liveStream.stop()
            // Fresh session (incl. relaunch after force-close):
            // restore the exact last played sentence/offset and
            // voice/settings for this document, paused when the
            // caller asked for a paused reopen.
            let record = resumeRecord(
                clipID: appState.liveReaderClipID ?? bookClipID,
                chapterIndex: appState.liveReaderChapterIndex,
                text: text)
            let resumeRate = applyResumeSettings(record)
            let position = resolvedResumePosition(
                record: record,
                text: text,
                explicitSentence: appState.liveReaderResumeSentence,
                autoplay: !appState.liveReaderResumePaused)
            startReaderSession(
                text: text,
                title: title,
                resumeSentence: position.sentence,
                autoplay: !appState.liveReaderResumePaused,
                resumeOffset: position.offset,
                resumePlaybackRate: resumeRate
            )
            appState.liveReaderResumeSentence = 0
            appState.liveReaderResumePaused = false
        } else {
            if let liveSettings = reader.settings {
                settings = liveSettings
            }
            let resumeSentence = appState.liveReaderResumeSentence
            let resumePaused = appState.liveReaderResumePaused
            appState.liveReaderResumeSentence = 0
            appState.liveReaderResumePaused = false
            if resumeSentence == 0, resumePaused, reader.isPlaybackRequested {
                reader.pause()
            }
            if resumeSentence > 0, !reader.sentences.isEmpty {
                let clamped = min(resumeSentence, reader.sentences.count - 1)
                if reader.currentIndex != clamped {
                    reader.seek(toSentence: clamped, autoplay: !resumePaused)
                } else if resumePaused && reader.isPlaybackRequested {
                    reader.pause()
                } else if !resumePaused && !reader.isPlaybackRequested && !reader.isFinished {
                    reader.resume()
                }
            }
            applyExternalSettingsIfNeeded()
        }
        rebuildCachedParagraphs()
        chapters = ReaderContents.chapters(
            text: text, sentences: reader.sentences.map(\.text))
        refreshReaderMarkCaches()
        recomputeSearchMatches()
        // Lock-screen / headset commands route to the reader while
        // it is open (AudioPlayer owns the MPRemoteCommandCenter
        // targets; see AudioPlayer.ReaderRemoteAction).
        let readerRef = reader
        appState.player.readerRemoteHandler = { action in
            readerRef.handleRemoteCommand(action)
        }
        if !hintSeen { showHint = true; DispatchQueue.main.asyncAfter(deadline: .now() + 4) { showHint = false; hintSeen = true } }
        // Defer mode application (AppStorage writes + animation) out of
        // the onAppear transaction. A pending mode applies to an
        // existing session too, not only a new one.
        if listeningModePendingApply {
            applyPendingListeningModeIfNeeded()
        } else if isNewSession && listeningMode == .sleep && !reader.isSleepTimerActive {
            reader.setSleepTimer(minutes: 15)
        }
        if listeningMode != .focus && reader.isPlaying { scheduleChromeFade() }
        appState.markResumeAppeared()
    }

    /// End a settings-sheet voice preview: stop the preview clip
    /// (it plays through `appState.player`), clear the suppression
    /// flag so future clip playback stops the reader again, and
    /// resume the reader if the preview had paused it. Idempotent —
    /// Done/onSelect call it, then the sheet's onDismiss calls it
    /// again as a no-op. `resumeReader: false` is for leaving the
    /// reader entirely (Add custom voice), where playback must not
    /// restart in the background.
    private func endVoicePreview(resumeReader: Bool) {
        // Stop only an actual preview: if a clip superseded it, the
        // flag alone must not stop that clip. Stopping the preview
        // restores the interrupted owner via the coordinator.
        if AudioPlayer.isPreviewKey(appState.player.playingKey) {
            appState.player.stop()
        }
        appState.isReaderVoicePreviewActive = false
        let shouldResume = resumeReader && wasPlayingBeforeVoicePreview
        wasPlayingBeforeVoicePreview = false
        if shouldResume {
            reader.resume()
        }
    }

    private func handleCurrentIndexChange(_ index: Int) {
        appState.persistLastDocument(sentence: index)
        // After persistLastDocument, so the mirrored voice key is
        // the reader's exact voice, not the global Speak voice
        // persistLastDocument writes.
        reader.persistResumeState()
        if let bookClipID, isBookMode {
            appState.libraryStore.updateChapterProgress(
                clipID: bookClipID,
                chapterIndex: currentChapterIndex,
                sentence: index
            )
        } else if let clipID = bookClipID, reader.isOfflinePlayback {
            appState.libraryStore.updatePosition(
                clipID: clipID,
                position: reader.elapsedDuration
            )
        }
        if hapticTicks && reader.isPlaying {
            #if canImport(UIKit)
            UISelectionFeedbackGenerator().selectionChanged()
            #endif
        }
    }

    private func advanceToNextChapter(autoplay: Bool) {
        guard let bookClipID, isBookMode else { return }
        appState.libraryStore.updateChapterProgress(
            clipID: bookClipID,
            chapterIndex: currentChapterIndex,
            sentence: max(0, reader.sentences.count - 1),
            completed: true,
            forceSave: true
        )
        guard let nextIndex = nextChapterIdentity else {
            appState.clearLastDocument()
            _ = appState.advanceReaderQueueIfNeeded(finishedClipID: bookClipID)
            return
        }
        let chapterGap = autoplay ? ReaderProsodySettings.preferred.chapterGapSeconds : 0
        chapterGapTask?.cancel()
        if chapterGap >= 0.05 {
            chapterGapTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(chapterGap * 1_000_000_000))
                guard !Task.isCancelled else { return }
                chapterGapTask = nil
                // The pending advance is the authority: an explicit
                // pause during the gap loads the next chapter
                // paused; a seek back into this chapter cleared the
                // pending state and wins over auto-advance. (The old
                // `!isPlaybackRequested` guard inverted this: pause
                // was ignored because intent was already cleared,
                // and resume during the gap cancelled the advance.)
                guard let pending = reader.pendingChapterAdvance,
                      pending.toChapterIndex == nextIndex else { return }
                loadAndStartBookChapter(
                    nextIndex, resumeSentence: 0, autoplay: pending.autoplay)
            }
        } else {
            loadAndStartBookChapter(
                nextIndex, resumeSentence: 0,
                autoplay: reader.pendingChapterAdvance?.autoplay ?? autoplay)
        }
    }

    private func loadAndStartBookChapter(
        _ index: Int,
        resumeSentence: Int? = nil,
        autoplay: Bool = true,
        onlyIfNewSession: Bool = false
    ) {
        guard let bookClipID,
              let chapterMeta = bookChapters.first(where: { $0.index == index })
        else { return }
        // A manual jump to a different chapter supersedes a pending
        // advance; loading the pending target consumes it in
        // startChapterSession/reader.start.
        if let pending = reader.pendingChapterAdvance,
           pending.toChapterIndex != index {
            reader.clearPendingChapterAdvance()
        }
        chapterGapTask?.cancel()
        chapterGapTask = nil
        lazyOCRTask?.cancel()
        lazyOCRTask = nil
        lazyOCRError = nil

        if index != currentChapterIndex && !reader.sentences.isEmpty {
            appState.libraryStore.updateChapterProgress(
                clipID: bookClipID,
                chapterIndex: currentChapterIndex,
                sentence: reader.currentIndex,
                forceSave: true
            )
        }

        let targetSentence = resumeSentence ?? chapterMeta.lastSentence

        if chapterMeta.needsOCR, let sourceRef = chapterMeta.sourceRef {
            let pdfURL = appState.libraryStore.bookSourcePDFURL(for: bookClipID)
            if FileManager.default.fileExists(atPath: pdfURL.path) {
                isRunningLazyOCR = true
                let intentVersionAtStart = reader.playIntentVersion
                lazyOCRTask = Task { @MainActor in
                    defer { isRunningLazyOCR = false }
                    do {
                        let ocrText = try await AdvancedImporter.ocrPDFChapter(
                            sourcePDFURL: pdfURL,
                            sourceRef: sourceRef
                        )
                        try Task.checkCancellation()
                        try appState.libraryStore.saveChapterText(
                            ocrText,
                            clipID: bookClipID,
                            chapterIndex: index,
                            clearNeedsOCR: true
                        )
                        startChapterSession(
                            clipID: bookClipID,
                            chapterIndex: index,
                            chapterText: ocrText,
                            targetSentence: targetSentence,
                            // Explicit pause during OCR wins over the
                            // autoplay captured when the jump began;
                            // a natural chapter finish (no intent
                            // change) still auto-advances.
                            // Pending advance (chapter finish) is
                            // authoritative when present; otherwise
                            // the intent-version comparison covers
                            // manual OCR jumps.
                            autoplay: reader.pendingChapterAdvance.map {
                                $0.toChapterIndex == index && $0.autoplay
                            } ?? (autoplay && (reader.isPlaybackRequested
                                || reader.playIntentVersion == intentVersionAtStart)),
                            onlyIfNewSession: onlyIfNewSession
                        )
                    } catch is CancellationError {
                        return
                    } catch {
                        if pendingChapterJump?.chapter == index {
                            pendingChapterJump = nil
                        }
                        // A failed OCR advance must not leave the
                        // reader buffering forever on a pending
                        // state nothing will consume.
                        if reader.pendingChapterAdvance?.toChapterIndex == index {
                            reader.clearPendingChapterAdvance()
                            if reader.isPlaybackRequested { reader.pause() }
                        }
                        lazyOCRError = "Couldn't recognise scanned pages: \(error.localizedDescription)"
                    }
                }
                return
            }
        }

        let loadedText = (try? appState.libraryStore.chapterText(clipID: bookClipID, chapterIndex: index)) ?? ""
        guard !loadedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if pendingChapterJump?.chapter == index {
                pendingChapterJump = nil
            }
            if reader.pendingChapterAdvance?.toChapterIndex == index {
                reader.clearPendingChapterAdvance()
                if reader.isPlaybackRequested { reader.pause() }
            }
            lazyOCRError = "Chapter \((bookChapters.firstIndex { $0.index == index } ?? 0) + 1) has no readable text."
            return
        }
        startChapterSession(
            clipID: bookClipID,
            chapterIndex: index,
            chapterText: loadedText,
            targetSentence: targetSentence,
            autoplay: autoplay,
            onlyIfNewSession: onlyIfNewSession
        )
    }

    private func startChapterSession(
        clipID: UUID,
        chapterIndex: Int,
        chapterText: String,
        targetSentence: Int,
        autoplay: Bool,
        onlyIfNewSession: Bool
    ) {
        currentChapterIndex = chapterIndex
        appState.liveReaderClipID = clipID
        appState.liveReaderChapterIndex = chapterIndex
        activeChapterText = chapterText
        appState.liveReaderText = chapterText
        let chapterTitle = bookChapters.first(where: { $0.index == chapterIndex })?.title
            ?? "Chapter \(chapterIndex + 1)"
        let sessionTitle = "\(title) — \(chapterTitle)"
        let ctx = LiveReaderPlayer.ChapterContext(
            clipID: clipID,
            chapterIndex: chapterIndex,
            chapterCount: bookChapters.count,
            chapterIndices: bookChapters.map(\.index)
        )
        let isNewSession = !onlyIfNewSession
            || reader.sentences.isEmpty
            || reader.isFinished
            || reader.sessionText != chapterText
            || reader.chapterContext != ctx

        reader.setChapterContext(ctx)
        reader.onChapterFinished = { [self] in
            advanceToNextChapter(autoplay: true)
        }

        if isNewSession {
            appState.player.stop(supersedingPreview: true)
            appState.liveStream.stop()
            // Reopening the book (not an internal chapter advance,
            // which passes onlyIfNewSession: false and must keep
            // the current voice): restore this chapter's exact
            // last played sentence/offset and voice/settings.
            var resumeSentence = targetSentence
            var resumeOffset = 0.0
            var resumeRate: Float?
            if onlyIfNewSession {
                let record = resumeRecord(
                    clipID: clipID, chapterIndex: chapterIndex, text: chapterText)
                resumeRate = applyResumeSettings(record)
                let position = resolvedResumePosition(
                    record: record,
                    text: chapterText,
                    explicitSentence: targetSentence,
                    autoplay: autoplay)
                resumeSentence = position.sentence
                resumeOffset = position.offset
            }
            startReaderSession(
                text: chapterText,
                title: sessionTitle,
                resumeSentence: resumeSentence,
                autoplay: autoplay,
                resumeOffset: resumeOffset,
                resumePlaybackRate: resumeRate
            )
            let clampedSentence = min(max(0, resumeSentence), max(0, reader.sentences.count - 1))
            appState.persistLastDocument(sentence: clampedSentence)
            appState.libraryStore.updateChapterProgress(
                clipID: clipID,
                chapterIndex: chapterIndex,
                sentence: clampedSentence,
                forceSave: true
            )
            saved = false
        } else if let liveSettings = reader.settings {
            settings = liveSettings
        }
        // Internal chapter change: keep the identity tracker in step
        // so handleAppear does not mistake it for a new document.
        lastSyncedIdentity = "\(clipID.uuidString)|\(chapterIndex)|\(baseDocumentID)"

        rebuildCachedParagraphs()
        chapters = ReaderContents.chapters(
            text: chapterText, sentences: reader.sentences.map(\.text))
        refreshReaderMarkCaches()
        recomputeSearchMatches()
        regroupSearchMatchesForCurrentChapter()
        if let pending = pendingChapterJump, pending.chapter == chapterIndex {
            pendingChapterJump = nil
            scrollRequest = pending.sentence
            AccessibilityAnnouncer.announce(pending.announcement)
        }
    }

    private var header: some View {
        let isBookmarked = bookmarkedIndices.contains(reader.currentIndex)
        return VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 6) {
                PaperChromeButton(
                    systemImage: isAudioDisplayMode ? "chevron.down" : "chevron.left",
                    label: "Minimise reader",
                    isBare: true
                ) {
                    dismiss()
                }
                .frame(minWidth: isAudioDisplayMode ? 44 : 70, alignment: .leading)

                Spacer(minLength: 4)

                readerModeToggle
                    .layoutPriority(1)

                Spacer(minLength: 4)

                HStack(alignment: .center, spacing: 2) {
                    if !isAudioDisplayMode {
                        Button {
                            haptic()
                            activeSheet = .appearance
                        } label: {
                            Text("Aa")
                                .font(.system(size: 19, weight: .regular, design: .serif))
                                .foregroundStyle(isSepia ? sepiaText : Theme.textPrimary)
                                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("Appearance")
                    }

                    Menu {
                        if let clip = bookClip {
                            if isBookMode {
                                let missing = appState.libraryStore.missingOfflineChapters(for: clip).count
                                if missing > 0 {
                                    Button {
                                        let r = appState.enqueueBookDownload(clip)
                                        offlineNotice = r.error ?? (r.added > 0 ? "Queued \(r.added) chapter\(r.added == 1 ? "" : "s") for offline audio." : "Chapters are already queued.")
                                    } label: {
                                        Label("Generate offline audio (\(missing) ch)", systemImage: "arrow.down.circle")
                                    }
                                }
                            } else if !appState.libraryStore.isClipAudioDownloaded(
                                clip, expectedVoice: effectiveReaderSettings.voice) {
                                Button {
                                    let r = appState.enqueueClipDownload(clip)
                                    offlineNotice = r.error ?? (r.added > 0 ? "Queued for offline audio." : "Already queued for offline audio.")
                                } label: {
                                    Label("Generate offline audio", systemImage: "arrow.down.circle")
                                }
                            }
                        }
                        Button {
                            haptic()
                            if isAudioDisplayMode {
                                withAnimation(.easeInOut(duration: 0.22)) {
                                    isAudioDisplayMode = false
                                }
                            }
                            showSearch = true
                            searchFieldFocused = true
                            showChrome()
                        } label: {
                            Label("Search in text", systemImage: "magnifyingglass")
                        }
                        Button { followPlayback.toggle() } label: {
                            Label(followPlayback ? "Stop auto-scroll" : "Follow playback",
                                  systemImage: followPlayback ? "hand.tap" : "arrow.down.to.line")
                        }
                        Menu {
                            ForEach(ListeningMode.allCases, id: \.self) { mode in
                                Button {
                                    applyListeningMode(mode)
                                } label: {
                                    if listeningMode == mode {
                                        Label(mode.title, systemImage: "checkmark")
                                    } else {
                                        Text(mode.title)
                                    }
                                }
                            }
                        } label: {
                            Label("Listening mode: \(listeningMode.title)",
                                  systemImage: listeningMode == .sleep ? "moon.zzz" : "sun.max")
                        }
                        if isAudioDisplayMode {
                            Button { activeSheet = .appearance } label: {
                                Label("Appearance", systemImage: "textformat.size")
                            }
                        }
                        Button { activeSheet = .settings } label: {
                            Label("Voice & settings", systemImage: "slider.horizontal.3")
                        }
                        Button {
                            contentsTab = .contents
                            activeSheet = .contents
                        } label: {
                            Label("Contents & bookmarks", systemImage: "list.bullet")
                        }
                        Button {
                            contentsTab = .highlights
                            activeSheet = .contents
                        } label: {
                            Label("Highlights & notes", systemImage: "highlighter")
                        }
                        Divider()
                        Button { activeSheet = .shareSentence } label: {
                            Label("Share current sentence", systemImage: "square.and.arrow.up")
                        }
                        if reader.allGeneratedWithCurrentSettings, let onSave {
                            Button(saved ? "Saved" : (isSavingAudio ? "Saving…" : "Save audio")) {
                                guard !saved, !isSavingAudio else { return }
                                isSavingAudio = true
                                Task {
                                    let fileURL = await reader.assembledWAVFileURLAsync()
                                    isSavingAudio = false
                                    if let fileURL {
                                        onSave(fileURL)
                                        saved = true
                                    }
                                }
                            }
                            .disabled(saved || isSavingAudio)
                        }
                        Button { hapticTicks.toggle() } label: {
                            Label(hapticTicks ? "Haptic ticks on" : "Haptic ticks off",
                                  systemImage: hapticTicks ? "checkmark" : "iphone.radiowaves.left.and.right")
                        }
                        Divider()
                        Button(role: .destructive) {
                            showStopConfirm = true
                        } label: {
                            Label("Stop and close", systemImage: "xmark.circle")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(isSepia ? sepiaText : Theme.textPrimary)
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Reader options")
                }
                .frame(minWidth: isAudioDisplayMode ? 44 : 70, alignment: .trailing)
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
            .padding(.bottom, 6)

            if !isAudioDisplayMode {
                Divider().overlay(Theme.hairline)
                if reader.isBuffering || reader.errorMessage != nil || !appState.engine.isReady {
                    HStack(spacing: 6) {
                        if reader.isBuffering {
                            ProgressView().controlSize(.mini)
                        } else if reader.errorMessage == nil && !appState.engine.isReady {
                            Circle()
                                .fill(Theme.accentColor)
                                .frame(width: 6, height: 6)
                        }
                        Text(statusLine)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(reader.errorMessage != nil ? Theme.accentText : Theme.textSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Theme.surfaceColor.opacity(0.92), in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.6))
                    .padding(.vertical, 6)
                }
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if value.translation.height > 64,
                       abs(value.translation.height) > abs(value.translation.width) * 1.4 {
                        dismiss()
                    }
                }
        )
    }

    private var readerModeToggle: some View {
        let isDarkAudio = isAudioDisplayMode && effectiveColorScheme == .dark
        let outerShape = RoundedRectangle(cornerRadius: isAudioDisplayMode ? 999 : 11, style: .continuous)
        return HStack(spacing: 2) {
            readerModeSegment(title: "Page", isSelected: !isAudioDisplayMode, isDarkAudio: isDarkAudio) {
                guard isAudioDisplayMode else { return }
                haptic()
                withAnimation(.easeInOut(duration: 0.22)) {
                    isAudioDisplayMode = false
                }
            }
            readerModeSegment(title: "Audio", isSelected: isAudioDisplayMode, isDarkAudio: isDarkAudio) {
                guard !isAudioDisplayMode else { return }
                haptic()
                withAnimation(.easeInOut(duration: 0.22)) {
                    isAudioDisplayMode = true
                }
            }
        }
        .padding(3)
        .background(
            isDarkAudio ? Color.white.opacity(0.10) : Theme.elevatedColor.opacity(0.88),
            in: outerShape
        )
        .overlay(
            outerShape.strokeBorder(
                isDarkAudio ? Color.white.opacity(0.12) : Theme.hairline.opacity(0.7),
                lineWidth: 0.65
            )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Reader display mode")
    }

    private func readerModeSegment(title: String, isSelected: Bool, isDarkAudio: Bool, action: @escaping () -> Void) -> some View {
        let innerShape = RoundedRectangle(cornerRadius: isAudioDisplayMode ? 999 : 8.5, style: .continuous)
        return Button(action: action) {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                .foregroundStyle(
                    isSelected
                        ? (isDarkAudio ? Color(red: 0.12, green: 0.10, blue: 0.08) : Theme.textPrimary)
                        : Theme.textSecondary
                )
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .background {
                    if isSelected {
                        innerShape
                            .fill(isDarkAudio ? Color(red: 0.96, green: 0.94, blue: 0.90) : Theme.surfaceColor)
                            .shadow(color: .black.opacity(isDarkAudio ? 0.25 : 0.08), radius: 3, x: 0, y: 1)
                    }
                }
                .contentShape(innerShape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var statusLine: String {
        if reader.errorMessage != nil { return "Something went wrong — see below" }
        if !appState.engine.isReady && !reader.isOfflinePlayback {
            return modelDownloadStatus
        }
        if reader.isFinished { return "Finished · \(reader.sentences.count) sentences" }
        if reader.isOfflinePlayback {
            return reader.isPlaying ? "Playing saved audio · \(effectiveReaderSettings.voice.name)" : "Saved audio · \(effectiveReaderSettings.voice.name)"
        }
        if reader.isBuffering {
            return "Buffering — generating \(reader.currentIndex + 1)/\(reader.sentences.count) · \(effectiveReaderSettings.voice.name)"
        }
        var line = "Generating \(reader.generatedCount)/\(reader.sentences.count) · \(effectiveReaderSettings.voice.name)"
        if reader.allGenerated {
            line = "\(reader.currentIndex + 1)/\(reader.sentences.count) · \(effectiveReaderSettings.voice.name)"
        }
        if reader.sleepStopAtSentence != nil {
            line += " · Ch. end"
        }
        return line
    }

    private var modelDownloadStatus: String {
        let lang = appState.engine.language
        let totalMB = lang.approximateMB
        if let progress = appState.engine.downloadProgress {
            let done = Int((progress * Double(totalMB)).rounded())
            var line = "Downloading \(lang.displayName) model · \(done) of \(totalMB) MB"
            if progress > 0.02, let started = modelDownloadStartedAt {
                let elapsed = Date().timeIntervalSince(started)
                let remaining = elapsed * (1 - progress) / progress
                if remaining.isFinite, remaining > 1 {
                    line += " · \(PocketFormatters.eta(remaining))"
                }
            }
            if !appState.engine.downloadPhaseText.isEmpty {
                line += " · \(appState.engine.downloadPhaseText)"
            }
            return line
        }
        if !appState.engine.downloadPhaseText.isEmpty {
            return appState.engine.downloadPhaseText
        }
        return "Preparing the \(lang.displayName) voice model…"
    }

    private var sentenceList: some View {
        let headingText: String = {
            if isBookMode {
                let chTitle = currentBookChapter?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !chTitle.isEmpty {
                    return "CHAPTER \((currentChapterPosition ?? currentChapterIndex) + 1) · \(chTitle.uppercased())"
                }
                return "CHAPTER \((currentChapterPosition ?? currentChapterIndex) + 1) · \(title.uppercased())"
            }
            return title.uppercased()
        }()
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Text(headingText)
                        .font(.caption.weight(.semibold))
                        .tracking(1.5)
                        .foregroundStyle(Theme.accentText)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.top, 12)
                        .padding(.bottom, 8)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(cachedParagraphs, id: \.index) { paragraph in
                        paragraphView(paragraph.sentences)
                            .id(paragraph.index)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, pageMargin)
                .padding(.vertical, 12)
                .padding(.bottom, compactDock ? 128 : 216)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 14).onChanged { _ in
                    if followPlayback {
                        followPlayback = false
                    }
                }
            )
            .simultaneousGesture(TapGesture().onEnded {
                if !chromeVisible { showChrome() }
            })
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "pocketvoice-sentence",
                      let id = Int(url.host ?? "") else { return .systemAction }
                if !chromeVisible {
                    showChrome()
                    return .handled
                }
                haptic(); hintSeen = true; showHint = false
                reader.seek(toSentence: id)
                return .handled
            })
            .onAppear {
                if followPlayback, reader.currentIndex > 0,
                   reader.sentences.indices.contains(reader.currentIndex) {
                    proxy.scrollTo(reader.sentences[reader.currentIndex].paragraphIndex, anchor: .center)
                }
            }
            .onChange(of: reader.currentIndex) { _, index in
                guard followPlayback,
                      reader.sentences.indices.contains(index) else { return }
                withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)) {
                    proxy.scrollTo(reader.sentences[index].paragraphIndex, anchor: .center)
                }
            }
            .onChange(of: scrollRequest) { _, target in
                guard let target, reader.sentences.indices.contains(target) else { return }
                withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.86)) {
                    proxy.scrollTo(reader.sentences[target].paragraphIndex, anchor: .center)
                }
                scrollRequest = nil
            }
            .accessibilityRotor("Chapters") {
                ForEach(chapters) { chapter in
                    AccessibilityRotorEntry(
                        Text(chapter.title),
                        id: chapter.sentenceIndex,
                        in: rotorNamespace
                    )
                }
            }
            .accessibilityRotor("Bookmarks") {
                ForEach(bookmarks) { bookmark in
                    AccessibilityRotorEntry(
                        Text("Sentence \(bookmark.sentenceIndex + 1). \(bookmark.snippet)"),
                        id: bookmark.sentenceIndex,
                        in: rotorNamespace
                    )
                }
            }
        }
    }

    /// Builds one paragraph with only the inputs that can change
    /// its rendering. `ReaderParagraphView` is Equatable, so on a
    /// word-highlight tick only the paragraph containing the
    /// current sentence rebuilds its attributed text; every other
    /// visible paragraph compares equal and is skipped by
    /// SwiftUI. Previously every visible paragraph rebuilt its
    /// chapter dictionary lookup, bookmark/highlight sets, and
    /// full AttributedString segmentation on every tick.
    private func paragraphView(_ sentences: [LiveReaderPlayer.Sentence]) -> some View {
        let currentID = sentences.contains(where: { $0.id == reader.currentIndex })
            ? reader.currentIndex : nil
        let target = sentences.first(where: { $0.id == reader.currentIndex })
            ?? sentences.first
        return ReaderParagraphView(
            sentences: sentences,
            playedFlags: sentences.map {
                $0.id < reader.currentIndex || reader.isFinished
            },
            currentSentenceID: currentID,
            highlightSentenceID: (!reader.isFinished && currentID != nil)
                ? currentID : nil,
            currentSentenceFraction: (currentID != nil && !reader.isFinished)
                ? reader.currentSentenceFraction : 0,
            appearance: appearance,
            renderedFontSize: renderedFontSize,
            colorScheme: effectiveColorScheme,
            chapterHeadings: sentences.compactMap { sentence in
                chapterBySentence[sentence.id].map {
                    ReaderParagraphView.ChapterHeading(
                        sentenceID: sentence.id, title: $0.title)
                }
            },
            chapterRotorID: sentences.first(
                where: { chapterBySentence[$0.id] != nil })?.id,
            bookmarkRotorID: sentences.first(
                where: { bookmarkedIndices.contains($0.id) })?.id,
            isBookmarked: sentences.contains(
                where: { bookmarkedIndices.contains($0.id) }),
            isHighlighted: sentences.contains(
                where: { highlightedIndices.contains($0.id) }),
            targetIsBookmarked: target.map {
                bookmarkedIndices.contains($0.id)
            } ?? false,
            searchSpans: sentences.flatMap { sentence in
                (searchMatchesBySentence[sentence.id] ?? []).map {
                    ReaderParagraphView.SearchSpan(
                        sentenceID: sentence.id,
                        start: $0.startOffset, end: $0.endOffset)
                }
            },
            title: title,
            contextKey: "\(documentID)|\(currentChapterIndex)|\(isBookMode)",
            baseAttributedStrings: cachedSentenceBaseText,
            rotorNamespace: rotorNamespace,
            onPlayFromHere: { id in
                haptic()
                followPlayback = true
                reader.seek(toSentence: id)
            },
            onToggleBookmark: { toggleBookmark($0) },
            onHighlightNote: { id in
                noteSentenceIndex = id
                noteDraft = highlightStore.highlight(
                    documentID: documentID,
                    sentenceIndex: id,
                    chapterIndex: isBookMode ? currentChapterIndex : nil
                )?.note ?? ""
                activeSheet = .highlightNote
            }
        )
        .equatable()
    }

    private func toggleBookmark(_ sentence: LiveReaderPlayer.Sentence) {
        haptic()
        let chIdx: Int? = isBookMode ? currentChapterIndex : nil
        let added = bookmarkStore.toggle(
            documentID: documentID,
            sentenceIndex: sentence.id,
            snippet: sentence.text,
            chapterIndex: chIdx
        )
        refreshReaderMarkCaches()
        if let error = bookmarkStore.errorMessage {
            AccessibilityAnnouncer.announce(error)
            return
        }
        let timeStr = PocketFormatters.time(reader.elapsedDuration)
        let msg = added
            ? (isBookMode ? "Saved Ch \(chapterDisplayNumber(currentChapterIndex)) · \(timeStr)" : "Bookmarked · \(timeStr)")
            : "Bookmark removed"
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            bookmarkUndoToast = (
                message: msg,
                sentenceIndex: sentence.id,
                snippet: sentence.text,
                chapterIndex: chIdx,
                wasAdded: added
            )
        }
        bookmarkUndoTask?.cancel()
        bookmarkUndoTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    bookmarkUndoToast = nil
                }
            }
        }
        AccessibilityAnnouncer.announce(
            added ? "Bookmarked sentence \(sentence.id + 1)"
                  : "Bookmark removed from sentence \(sentence.id + 1)")
    }

    private var hintPill: some View {
        Button { hintSeen = true; showHint = false } label: {
            Label("Tap any sentence to play from there", systemImage: "hand.tap.fill")
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Theme.elevatedColor, in: Capsule())
            .foregroundStyle(Theme.textPrimary)
            .shadow(radius: 8, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Tap any sentence to play from there. Dismiss hint")
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
    private var emptyState: some View {
        EmptyStateView(
            systemImage: "text.book.closed",
            title: "Nothing to read",
            message: reader.isBuffering ? "Preparing your text…" : "Add some text and tap Generate."
        )
    }
    private func showChrome() {
        chromeTask?.cancel()
        chromeTask = nil
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            chromeVisible = true
        }
        if listeningMode != .focus && reader.isPlaying { scheduleChromeFade() }
        appState.markResumeAppeared()
    }

    private func scheduleChromeFade() {
        guard listeningMode != .focus, !isAudioDisplayMode else { return }
        chromeTask?.cancel()
        chromeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, listeningMode != .focus, !isAudioDisplayMode, reader.isPlaying,
                  activeSheet == nil, !showSearch,
                  scrubPreviewIndex == nil else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.4)) {
                chromeVisible = false
            }
        }
    }

    private func applyListeningMode(_ mode: ListeningMode, announce: Bool = true) {
        let plan = ListeningModeTransition.plan(from: listeningMode, to: mode)
        listeningModeRaw = mode.rawValue
        followPlayback = plan.followsPlayback
        if plan.cancelsSleepTimer {
            reader.cancelSleepTimer()
        }
        appearance.highlightMode = plan.usesWordHighlight ? .word : .sentence
        appearance.dimPlayedSentences = plan.dimsPlayedSentences
        if let minutes = plan.sleepTimerMinutes {
            reader.setSleepTimer(minutes: minutes)
        }
        if plan.showsChromeImmediately {
            showChrome()
        } else if reader.isPlaying {
            scheduleChromeFade()
        }
        if announce {
            AccessibilityAnnouncer.announce("\(mode.title) mode. \(mode.detail)")
        }
    }

    /// Speed coach: dense, long sentences suggest slower; light text
    /// and Flow mode suggest brisker. Always a suggestion, never forced.
    private var coachedRate: Float {
        guard !reader.sentences.isEmpty else { return listeningMode.suggestedRate }
        let averageChars = Double(reader.sentences.map(\.text.count).reduce(0, +))
            / Double(reader.sentences.count)
        return listeningMode.coachedRate(
            averageSentenceCharacters: averageChars)
    }

    private func haptic() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    // MARK: - Editorial 2-Row Floating Dock (matches v2_g6_players.png)

    @ViewBuilder
    private var bookChapterBar: some View {
        HStack(spacing: 8) {
            Button {
                haptic()
                if isBookMode {
                    if previousChapterIdentity != nil {
                        if let previousChapterIdentity { loadAndStartBookChapter(previousChapterIdentity, autoplay: reader.isPlaybackRequested) }
                    }
                } else {
                    reader.previous()
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isBookMode ? (previousChapterIdentity == nil || isRunningLazyOCR) : reader.currentIndex <= 0)
            .accessibilityLabel(isBookMode ? "Previous chapter" : "Previous sentence")

            Button {
                haptic()
                contentsTab = .contents
                activeSheet = .contents
            } label: {
                Text(chapterBarTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Choose chapter")

            Button {
                haptic()
                if isBookMode {
                    if nextChapterIdentity != nil {
                        if let nextChapterIdentity { loadAndStartBookChapter(nextChapterIdentity, autoplay: reader.isPlaybackRequested) }
                    }
                } else {
                    reader.next()
                }
            } label: {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isBookMode
                      ? (nextChapterIdentity == nil || isRunningLazyOCR)
                      : reader.currentIndex >= max(0, reader.sentences.count - 1))
            .accessibilityLabel(isBookMode ? "Next chapter" : "Next sentence")
        }
    }

    private var chapterBarTitle: String {
        if isBookMode {
            return "Ch \((currentChapterPosition ?? 0) + 1)/\(bookChapters.count) · \(currentBookChapter?.title ?? title)"
        }
        return "Sentence \(reader.currentIndex + 1)/\(max(1, reader.sentences.count)) · \(title)"
    }

    private var dock: some View {
        let played = min(1, max(0, reader.playedFraction))
        let shape = RoundedRectangle(cornerRadius: compactDock ? 999 : 24, style: .continuous)
        return VStack(spacing: 0) {
            if !compactDock {
                scrubber
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 2)
            }

            HStack(spacing: 0) {
                Button {
                    haptic()
                    contentsTab = .contents
                    activeSheet = .contents
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Contents and bookmarks")

                Spacer(minLength: 4)

                HStack(spacing: 20) {
                    Button { haptic(); reader.skip(bySeconds: -15) } label: {
                        Image(systemName: "gobackward.15")
                            .font(.system(size: 22, weight: .regular))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Back 15 seconds")

                    Button { haptic(); reader.togglePlayPause() } label: {
                        ZStack {
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 0.96, green: 0.68, blue: 0.18),
                                            Color(red: 0.90, green: 0.56, blue: 0.10)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                                .frame(width: compactDock ? 50 : 48, height: compactDock ? 50 : 48)
                                .shadow(color: Color(red: 0.92, green: 0.58, blue: 0.10).opacity(0.38), radius: 12, x: 0, y: 4)
                            if reader.isBuffering {
                                ProgressView().tint(Color.white)
                            } else {
                                Image(systemName: reader.showsPauseAffordance ? "pause.fill" : "play.fill")
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundStyle(Color.white)
                                    .offset(x: reader.showsPauseAffordance ? 0 : 1.5)
                            }
                        }
                        .contentShape(Circle())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel(reader.isBuffering ? "Pause buffering" : (reader.showsPauseAffordance ? "Pause" : "Play"))
                    .accessibilityHint("Magic tap also toggles playback")
                    .accessibilityAction(named: Text("Next sentence")) { reader.next() }
                    .accessibilityAction(named: Text("Previous sentence")) { reader.previous() }
                    .accessibilityAction(named: Text("Bookmark current sentence")) {
                        if reader.sentences.indices.contains(reader.currentIndex) {
                            toggleBookmark(reader.sentences[reader.currentIndex])
                        }
                    }

                    Button { haptic(); reader.skip(bySeconds: 15) } label: {
                        Image(systemName: "goforward.15")
                            .font(.system(size: 22, weight: .regular))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Forward 15 seconds")
                }

                Spacer(minLength: 4)

                Menu {
                    ForEach(reader.isOfflinePlayback ? rates.filter { $0 <= 2.0 } : rates, id: \.self) { rate in
                        Button {
                            reader.playbackRate = rate
                            if let bookClipID {
                                appState.libraryStore.setPreferredRate(clipID: bookClipID, rate: rate)
                            }
                        } label: {
                            if reader.playbackRate == rate {
                                Label(PocketFormatters.speed(rate), systemImage: "checkmark")
                            } else {
                                Text(PocketFormatters.speed(rate))
                            }
                        }
                    }
                } label: {
                    Text(PocketFormatters.speed(reader.playbackRate))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(abs(reader.playbackRate - 1.0) > 0.01 ? Theme.accentText : Theme.textPrimary)
                        .padding(.horizontal, 12)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(Theme.elevatedColor.opacity(0.95), in: Capsule())
                }
                .accessibilityLabel("Playback speed, applies immediately")
                .accessibilityValue(PocketFormatters.speed(reader.playbackRate))
            }
            .padding(.horizontal, 14)
            .frame(height: compactDock ? 68 : 62)

            if !compactDock {
                Divider().overlay(Theme.hairline)
                HStack(spacing: 0) {
                    sharedUtilityItems
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
        }
        .clipShape(shape)
        .background(Theme.surfaceColor.opacity(0.96), in: shape)
        .overlay(shape.strokeBorder(Theme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(effectiveColorScheme == .dark ? 0.36 : 0.14), radius: 18, x: 0, y: 8)
        .overlay(alignment: .bottom) {
            if compactDock {
                GeometryReader { geo in
                    ZStack(alignment: .bottomLeading) {
                        Color.clear
                        Capsule()
                            .fill(Theme.accentColor.opacity(0.75))
                            .frame(width: max(0, geo.size.width * played), height: 2.5)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onEnded { value in
                                guard geo.size.width > 0, !reader.sentences.isEmpty else { return }
                                let fraction = min(1, max(0, Double(value.location.x / geo.size.width)))
                                let target = reader.sentenceIndex(forFraction: fraction)
                                reader.seekPreservingPlayState(toSentence: target)
                                haptic()
                            }
                    )
                }
                .frame(height: 16)
                .padding(.horizontal, 34)
                .padding(.bottom, 1)
                .accessibilityLabel("Reading progress scrubber")
                .accessibilityValue("\(Int((played * 100).rounded())) percent")
            }
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .contain)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: reader.next()
            case .decrement: reader.previous()
            @unknown default: break
            }
        }
    }

    @ViewBuilder
    private var scrubberPreview: some View {
        if let preview = scrubPreviewIndex, reader.sentences.indices.contains(preview) {
            VStack(alignment: .leading, spacing: 1) {
                Text(chapters.last(where: { $0.sentenceIndex <= preview })?.title
                     ?? "Sentence \(preview + 1) of \(reader.sentences.count)")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accentText)
                    .lineLimit(1)
                Text(reader.sentences[preview].text)
                    .font(.system(.caption, design: .serif))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Theme.elevatedColor,
                        in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        }
    }

    private var sleepMenu: some View {
        Menu {
            Button {
                reader.cancelSleepTimer()
                AccessibilityAnnouncer.announce("Sleep timer off")
            } label: {
                if !reader.isSleepTimerActive {
                    Label("Off", systemImage: "checkmark")
                } else {
                    Text("Off")
                }
            }
            ForEach([5, 10, 15, 30, 45, 60], id: \.self) { minutes in
                Button("\(minutes) minutes") {
                    reader.setSleepTimer(minutes: minutes)
                    AccessibilityAnnouncer.announce(
                        "Sleep timer set for \(minutes) minutes. Volume fades in the last 30 seconds.")
                }
            }
            Button("End of chapter") {
                let target = ReaderContents.nextChapterStart(
                    after: reader.currentIndex, chapters: chapters)
                    ?? reader.sentences.count
                reader.setSleepTimer(stopAtSentence: target)
                AccessibilityAnnouncer.announce("Sleep timer set for end of chapter")
            }
        } label: {
            Label(reader.isSleepTimerActive ? "Sleep timer · \(sleepLabel(now: Date()))" : "Sleep timer",
                  systemImage: reader.isSleepTimerActive ? "moon.zzz.fill" : "moon.zzz")
        }
        .accessibilityLabel("Sleep timer")
        .accessibilityValue(sleepAccessibilityValue)
    }

    private func sleepLabel(now: Date) -> String {
        if let remaining = reader.sleepRemainingSeconds {
            return PocketFormatters.time(remaining)
        }
        if reader.sleepStopAtSentence != nil { return "Chapter" }
        return "Sleep"
    }

    private var sleepAccessibilityValue: String {
        if let remaining = reader.sleepRemainingSeconds {
            return "On, \(PocketFormatters.time(remaining)) remaining"
        }
        if reader.sleepStopAtSentence != nil { return "On, until end of chapter" }
        return "Off"
    }

    // MARK: - Search bar

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)
            TextField("Search in text", text: $searchQuery)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFieldFocused)
                .onSubmit { jumpToMatch(forward: true) }
                .accessibilityLabel("Search in text")
            Text(searchCountLabel)
                .font(.caption.monospacedDigit())
                .foregroundStyle(Theme.textSecondary)
                .accessibilityLabel(searchCountAccessibilityLabel)
            Button { jumpToMatch(forward: false) } label: {
                Image(systemName: "chevron.up")
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .disabled(searchMatches.isEmpty)
            .accessibilityLabel("Previous match")
            Button { jumpToMatch(forward: true) } label: {
                Image(systemName: "chevron.down")
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .disabled(searchMatches.isEmpty)
            .accessibilityLabel("Next match")
            Button {
                showSearch = false
                searchFieldFocused = false
                searchQuery = ""
                searchMatches = []
                searchMatchesBySentence = [:]
                currentMatchOrdinal = nil
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Close search")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 14, y: 6)
    }

    private var searchCountLabel: String {
        guard !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty else { return "" }
        guard !searchMatches.isEmpty else { return "0" }
        if let currentMatchOrdinal {
            return "\(currentMatchOrdinal + 1)/\(searchMatches.count)"
        }
        return "\(searchMatches.count)"
    }

    private var searchCountAccessibilityLabel: String {
        guard !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty else {
            return "No search yet"
        }
        guard !searchMatches.isEmpty else { return "No matches" }
        if let currentMatchOrdinal {
            return "Match \(currentMatchOrdinal + 1) of \(searchMatches.count)"
        }
        return "\(searchMatches.count) matches"
    }

    /// Debounced (while typing), cancellable, off-main search. The
    /// book corpus is built once per book; matching itself is a pure
    /// function over sentence strings. Results are applied only if
    /// the query/book/chapter they were computed for is still current.
    private func recomputeSearchMatches(debounced: Bool = false) {
        searchTask?.cancel()
        let query = searchQuery
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            searchMatches = []
            searchMatchesBySentence = [:]
            currentMatchOrdinal = nil
            return
        }
        let bookMode = isBookMode
        let clipID = bookClipID
        let chapterIndices = bookChapters.map(\.index)
        let sentenceTexts = reader.sentences.map(\.text)
        let cachedCorpus = (bookSearchCorpusClipID == clipID) ? bookSearchCorpus : nil
        searchTask = Task { @MainActor in
            if debounced {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard !Task.isCancelled else { return }
            }
            let outcome = await Task.detached(priority: .userInitiated) {
                () -> (matches: [ReaderSearchMatch], corpus: [SearchCorpusChapter]?) in
                if bookMode, let clipID {
                    let cachedByIndex = Dictionary(
                        (cachedCorpus ?? []).map { ($0.index, $0) },
                        uniquingKeysWith: { _, latest in latest }
                    )
                    let corpus: [SearchCorpusChapter] = chapterIndices.map { index in
                        let url = AppDirectories.chapterTextURL(clipID: clipID, index: index)
                        let attrs = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                        let size = attrs?.fileSize ?? -1
                        let mtime = attrs?.contentModificationDate?.timeIntervalSinceReferenceDate ?? -1
                        let stamp = "\(size)|\(mtime)"
                        if let existing = cachedByIndex[index], existing.fileStamp == stamp {
                            return existing
                        }
                        let text = (try? Data(contentsOf: url))
                            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        return SearchCorpusChapter(
                            index: index,
                            fileStamp: stamp,
                            sentences: LiveReaderPlayer.sentences(for: text).map(\.text))
                    }
                    let matches = ReaderSearch.matches(
                        query: query,
                        chapters: corpus.map { (index: $0.index, sentences: $0.sentences) })
                    return (matches, corpus)
                }
                return (ReaderSearch.matches(query: query, sentences: sentenceTexts), nil)
            }.value
            guard !Task.isCancelled, query == searchQuery else { return }
            if let corpus = outcome.corpus {
                bookSearchCorpus = corpus
                bookSearchCorpusClipID = clipID
            }
            searchMatches = outcome.matches
            regroupSearchMatchesForCurrentChapter()
            if let currentMatchOrdinal, currentMatchOrdinal >= searchMatches.count {
                self.currentMatchOrdinal = nil
            }
        }
    }

    /// In-text search highlights belong to the loaded chapter only;
    /// regroup whenever the chapter or the match set changes.
    private func regroupSearchMatchesForCurrentChapter() {
        searchMatchesBySentence = Dictionary(
            grouping: searchMatches.filter { match in
                !isBookMode || match.chapterIndex == currentChapterIndex
            },
            by: \.sentenceIndex
        )
    }

    /// Single cross-chapter jump path: same-chapter jumps seek/scroll
    /// immediately; other chapters load first (possibly async OCR)
    /// and scroll/announce only once that chapter's session starts,
    /// never against the previous chapter's sentences. Play state is
    /// preserved either way.
    private func jump(toChapter chapter: Int?, sentence: Int, announcement: String) {
        haptic()
        followPlayback = true
        if let chapter, isBookMode, chapter != currentChapterIndex {
            pendingChapterJump = (chapter: chapter, sentence: sentence, announcement: announcement)
            loadAndStartBookChapter(
                chapter,
                resumeSentence: sentence,
                autoplay: reader.isPlaybackRequested,
                onlyIfNewSession: false
            )
        } else {
            reader.seekPreservingPlayState(toSentence: sentence)
            scrollRequest = sentence
            AccessibilityAnnouncer.announce(announcement)
        }
    }

    /// Prev/next match: jumps to the match's sentence while preserving
    /// whether playback is running.
    private func jumpToMatch(forward: Bool) {
        guard let ordinal = ReaderSearch.steppedIndex(
            current: currentMatchOrdinal, count: searchMatches.count, forward: forward)
        else {
            AccessibilityAnnouncer.announce("No matches")
            return
        }
        selectMatch(ordinal: ordinal)
    }

    private func selectMatch(ordinal: Int) {
        guard searchMatches.indices.contains(ordinal) else { return }
        let match = searchMatches[ordinal]
        currentMatchOrdinal = ordinal
        jump(
            toChapter: match.chapterIndex,
            sentence: match.sentenceIndex,
            announcement: "Match \(ordinal + 1) of \(searchMatches.count), sentence \(match.sentenceIndex + 1)"
        )
    }

    /// Three zones: played (accent), generated-but-unplayed (accent 35%),
    /// ungenerated (grey). Dragging snaps to sentence boundaries; seeking
    /// beyond the frontier prioritises generation there.
    private func cumulativeSentenceStartFractions() -> [Double] {
        // Player-cached prefix-sum fractions (identical values);
        // this used to rescan every sentence duration on each
        // generated-count change.
        reader.sentenceStartFractions()
    }

    private var scrubber: some View {
        let fractions = cachedStartFractions.count == reader.sentences.count
            ? cachedStartFractions
            : cumulativeSentenceStartFractions()
        let markIndices = cachedChapterMarkIndices.union(bookmarkedIndices)
        return VStack(spacing: 4) {
            if let preview = scrubPreviewIndex, reader.sentences.indices.contains(preview) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(chapters.last(where: { $0.sentenceIndex <= preview })?.title
                         ?? "Sentence \(preview + 1) of \(reader.sentences.count)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.accentText)
                        .lineLimit(1)
                    Text(reader.sentences[preview].text)
                        .font(.system(.caption, design: .serif))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.surfaceColor,
                            in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.75))
                .transition(.opacity)
                .accessibilityHidden(true)
            }
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let played = min(1, max(0, reader.playedFraction))
                let generated = min(1, max(played, reader.generatedFraction))
                let previewFraction = scrubPreviewIndex.flatMap { idx in
                    fractions.indices.contains(idx) ? fractions[idx] : nil
                }
                let thumbX = max(0, min(width - 16, width * (previewFraction ?? played) - 8))
                let trackHeight: CGFloat = scrubPreviewIndex == nil ? 5 : 7
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.hairline).frame(height: trackHeight)
                    Capsule().fill(accent.opacity(0.32))
                        .frame(width: max(0, width * generated), height: trackHeight)
                    Capsule().fill(accent)
                        .frame(width: max(0, width * played), height: trackHeight)
                    if !markIndices.isEmpty && !fractions.isEmpty {
                        Canvas { context, size in
                            let midY = size.height / 2
                            for idx in markIndices where fractions.indices.contains(idx) {
                                let frac = fractions[idx]
                                guard frac > 0.02 && frac < 0.98 else { continue }
                                let x = size.width * frac
                                let isBook = bookmarkedIndices.contains(idx)
                                let r: CGFloat = isBook ? 2.5 : 1.75
                                let rect = CGRect(x: x - r, y: midY - r, width: r * 2, height: r * 2)
                                context.fill(Path(ellipseIn: rect),
                                             with: .color(isBook ? accent : Theme.textSecondary.opacity(0.65)))
                            }
                        }
                        .frame(height: 12)
                        .allowsHitTesting(false)
                    }
                    Circle()
                        .fill(accent)
                        .overlay(Circle().strokeBorder(Theme.elevatedColor, lineWidth: 2))
                        .frame(width: 16, height: 16)
                        .offset(x: thumbX)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle().inset(by: -16))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($isScrubbing) { _, state, _ in state = true }
                        .onChanged { value in
                            let fraction = min(1, max(0, value.location.x / width))
                            let target = reader.sentenceIndex(forFraction: fraction)
                            if target != scrubPreviewIndex {
                                scrubPreviewIndex = target
                                if hapticTicks {
                                    #if canImport(UIKit)
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    #endif
                                }
                            }
                        }
                        .onEnded { _ in
                            if let target = scrubPreviewIndex {
                                reader.seekPreservingPlayState(toSentence: target)
                            }
                            scrubPreviewIndex = nil
                        }
                )
            }
            .frame(height: 14)
            HStack(spacing: 8) {
                Text(PocketFormatters.time(reader.elapsedDuration))
                    .lineLimit(1).fixedSize()
                Spacer(minLength: 0)
                if let preview = scrubPreviewIndex {
                    Text("Sentence \(preview + 1)")
                        .lineLimit(1)
                        .foregroundStyle(accent)
                } else if !reader.allGenerated {
                    Text("\(reader.generatedCount)/\(reader.sentences.count) generated").lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 0)
                Text("−\(PocketFormatters.time(max(0, reader.totalDuration - reader.elapsedDuration) / max(0.5, Double(reader.playbackRate))))")
                    .lineLimit(1).fixedSize()
            }
            .padding(.horizontal, 2)
            .font(.caption.monospacedDigit())
            .foregroundStyle(isSepia ? sepiaText.opacity(0.72) : Theme.textSecondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress")
        .accessibilityValue(
            "Sentence \(reader.currentIndex + 1) of \(reader.sentences.count), "
            + "\(Int((reader.playedFraction * 100).rounded())) percent played. "
            + "Swipe up or down to change sentence.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: reader.next()
            case .decrement: reader.previous()
            @unknown default: break
            }
        }
    }

    private var shareSentenceSheet: some View {
        let sentence = reader.sentences.indices.contains(reader.currentIndex)
            ? reader.sentences[reader.currentIndex].text : ""
        let card = QuoteShareCard(sentence: sentence, title: title)
        return NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Card(style: .hero, padding: 18) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 10) {
                                    Text(card?.initial ?? "P")
                                        .font(.system(.headline, design: .serif).weight(.bold))
                                        .foregroundStyle(.white)
                                        .frame(width: 40, height: 40)
                                        .background(Theme.coverGradient(seed: title),
                                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(title).font(Theme.headlineFont)
                                            .foregroundStyle(Theme.textPrimary).lineLimit(1)
                                        Text(QuoteShareCard.positionCaption(currentIndex: reader.currentIndex, sentenceCount: reader.sentences.count, voiceName: effectiveReaderSettings.voice.name))
                                            .font(.caption).foregroundStyle(Theme.textSecondary)
                                    }
                                }
                                Text(card?.sentence ?? sentence)
                                    .font(.system(.title3, design: .serif))
                                    .foregroundStyle(Theme.textPrimary)
                            }
                        }
                        if let card {
                        ShareLink(item: card.shareText) {
                            Label("Share text card", systemImage: "text.quote")
                                .font(.headline.weight(.semibold))
                                .foregroundStyle(Theme.onAccent)
                                .frame(maxWidth: .infinity, minHeight: 52)
                                .background(Theme.accentColor,
                                            in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                        }
                        .accessibilityLabel("Share current sentence as text")
                        } else {
                            Text("This sentence has no shareable text yet.")
                                .font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                        if let audioURL = reader.currentSentenceAudioURL() {
                            ShareLink(item: audioURL) {
                                Label("Share sentence audio", systemImage: "waveform")
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(Theme.textPrimary)
                                    .frame(maxWidth: .infinity, minHeight: 52)
                                    .background(Theme.elevatedColor,
                                                in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
                                        .strokeBorder(Theme.hairline, lineWidth: 0.75))
                            }
                            .accessibilityLabel("Share current sentence audio file")
                        } else {
                            Text("Sentence audio is still generating — text card is ready now.")
                                .font(.caption).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .padding(Theme.screenMargin)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Share sentence")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { activeSheet = nil }
                }
            }
        }
    }

    // MARK: - Settings half-sheet

    private var settingsSheet: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        PaperSegmentedPicker(
                            options: SettingsSheetTab.allCases.map {
                                (value: $0, title: $0.rawValue, systemImage: String?.none)
                            },
                            selection: $settingsTab
                        )
                        .accessibilityLabel("Reader settings section")

                        if settingsTab == .narrator {
                        PaperSheetSection(title: "Listening mode") {
                        PaperSegmentedPicker(
                            options: ListeningMode.allCases.map {
                                (value: $0, title: $0.title, systemImage: String?.some($0.systemImage))
                            },
                            selection: Binding(
                                get: { listeningMode },
                                set: { applyListeningMode($0) }))
                        Text(listeningMode.detail)
                            .font(.caption).foregroundStyle(Theme.textSecondary)
                        HStack {
                            Label("Speed coach suggests \(PocketFormatters.speed(coachedRate))",
                                  systemImage: "gauge.with.dots.needle.50percent")
                                .font(.subheadline)
                            Spacer()
                            if reader.playbackRate != coachedRate {
                                Button("Apply") {
                                    reader.playbackRate = coachedRate
                                    AccessibilityAnnouncer.announce(
                                        "Playback speed \(PocketFormatters.speed(coachedRate))")
                                }
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.accentText)
                                .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                            } else {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Theme.accentText)
                                    .accessibilityLabel("Suggested speed applied")
                            }
                        }
                    }
                    PaperSheetSection {
                        Label(
                            reader.isOfflinePlayback
                                ? "Playing saved offline audio — changing voice, delivery, pitch, or pronunciation switches seamlessly to live speech."
                                : "Applies from sentence \(min(reader.sentences.count, reader.appliesFromIndex + 1)) — the current sentence keeps playing uninterrupted.",
                            systemImage: reader.isOfflinePlayback ? "waveform" : "arrow.turn.down.right"
                        )
                        .font(.subheadline)
                        .foregroundStyle(accent)
                    }
                    PaperSheetSection(title: "Narrator") {
                        VoicePickerGrid(
                            selected: settings.voice,
                            onSelect: { voice in
                                var updated = settings
                                updated.voice = voice
                                if let bookClipID {
                                    appState.libraryStore.setPreferredVoice(clipID: bookClipID, voice: voice)
                                } else {
                                    appState.select(voice)
                                }
                                applyReaderSettings(updated)
                                activeSheet = nil
                                endVoicePreview(resumeReader: true)
                            },
                            onAddCustom: {
                                endVoicePreview(resumeReader: false)
                                activeSheet = nil
                                dismiss()
                                appState.selectedTab = .clone
                            },
                            onPreviewStart: {
                                appState.isReaderVoicePreviewActive = true
                                if reader.isPlaying || reader.isBuffering {
                                    wasPlayingBeforeVoicePreview = true
                                    reader.pause()
                                }
                            }
                        )
                    }
                    PaperSheetSection(title: "Delivery") {
                        PaperSegmentedPicker(
                            options: TTSEngine.Expressiveness.allCases.map {
                                (value: $0, title: $0.title, systemImage: String?.none)
                            },
                            selection: Binding(
                                get: { settings.expressiveness },
                                set: {
                                    var updated = settings
                                    updated.expressiveness = $0
                                    applyReaderSettings(updated)
                                }))
                        Toggle("Dialogue mode (two voices)", isOn: Binding(
                            get: { settings.dialogue },
                            set: {
                                var updated = settings
                                updated.dialogue = $0
                                applyReaderSettings(updated)
                            }
                        ))
                        .tint(Theme.accentColor)
                        Toggle("Skip URLs & page noise", isOn: $skipBoilerplate)
                            .tint(Theme.accentColor)
                            .accessibilityHint("Drops bare links, page numbers, and repeated headers from speech")
                        let availableLanguages = SpeechLanguage.allCases.filter {
                            $0 == .english || appState.engine.downloadedLanguages.contains($0)
                        }
                        if availableLanguages.count > 1 {
                            HStack(spacing: 8) {
                                Text("Language")
                                    .foregroundStyle(Theme.textPrimary)
                                Spacer()
                                Menu {
                                    ForEach(availableLanguages) { lang in
                                        Button {
                                            if let bookClipID {
                                                appState.libraryStore.setPreferredLanguage(clipID: bookClipID, language: lang)
                                            }
                                            Task { @MainActor in
                                                await appState.engine.setLanguage(lang, userInitiated: true)
                                                // Regenerate unplayed sentences in
                                                // the new language; already-played
                                                // and current sentences are untouched.
                                                if appState.engine.language == lang {
                                                    handleExternalGenerationSettingChange()
                                                }
                                            }
                                        } label: {
                                            if appState.engine.language == lang {
                                                Label(lang.displayName, systemImage: "checkmark")
                                            } else {
                                                Text("\(lang.displayName) (\(lang.nativeName))")
                                            }
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(appState.engine.language.displayName)
                                            .fontWeight(.semibold)
                                            .foregroundStyle(Theme.accentText)
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Theme.textSecondary)
                                    }
                                }
                            }
                            .accessibilityLabel("Speech language, \(appState.engine.language.displayName)")
                        }
                        if settings.dialogue {
                            Picker("Second voice", selection: Binding(
                                get: { VoiceStore.favouriteKey(for: settings.secondVoice) },
                                set: { key in
                                    var updated = settings
                                    if let preset = PresetVoices.all.first(where: { $0.presetID == key }) {
                                        updated.secondVoice = preset
                                    } else if let uuid = UUID(uuidString: key),
                                              let cloned = appState.voiceStore.clonedVoices.first(where: { $0.id == uuid }) {
                                        updated.secondVoice = cloned
                                    }
                                    applyReaderSettings(updated)
                                }
                            )) {
                                ForEach(PresetVoices.all.filter {
                                    VoiceStore.favouriteKey(for: $0) != VoiceStore.favouriteKey(for: settings.voice)
                                }) { voice in
                                    Text(voice.name).tag(VoiceStore.favouriteKey(for: voice))
                                }
                                ForEach(appState.voiceStore.clonedVoices.filter { $0.id != settings.voice.id }) { voice in
                                    Text(voice.name).tag(VoiceStore.favouriteKey(for: voice))
                                }
                            }
                            .pickerStyle(.menu)
                        }
                    }
                    } else if settingsTab == .pacing {
                    PaperSheetSection(title: "Pacing & pauses") {
                        PaperSegmentedPicker(
                            options: ReaderProsodyPreset.selectableCases.map {
                                (value: $0, title: $0.title, systemImage: String?.none)
                            },
                            selection: Binding(
                                get: {
                                    let p = prosodyDraft.preset
                                    return p == .custom ? .natural : p
                                },
                                set: { preset in
                                    prosodyDraft = ReaderProsodySettings.settings(for: preset)
                                    prosodyDraft.save()
                                    GenerationSettingsEpoch.bump()
                                }
                            )
                        )
                        HStack {
                            Text("Sentence gap")
                            Slider(value: Binding(
                                get: { prosodyDraft.sentenceGapSeconds },
                                set: {
                                    prosodyDraft.sentenceGapSeconds = $0
                                    prosodyDraft.save()
                                    GenerationSettingsEpoch.bump()
                                }
                            ), in: 0.0...0.8, step: 0.05)
                            .tint(Theme.accentColor)
                            Text(String(format: "%.2fs", prosodyDraft.sentenceGapSeconds))
                                .font(.caption.monospacedDigit())
                                .frame(width: 48, alignment: .trailing)
                        }
                        HStack {
                            Text("Paragraph gap")
                            Slider(value: Binding(
                                get: { prosodyDraft.paragraphGapSeconds },
                                set: {
                                    prosodyDraft.paragraphGapSeconds = $0
                                    prosodyDraft.save()
                                    GenerationSettingsEpoch.bump()
                                }
                            ), in: 0.15...1.5, step: 0.05)
                            .tint(Theme.accentColor)
                            Text(String(format: "%.2fs", prosodyDraft.paragraphGapSeconds))
                                .font(.caption.monospacedDigit())
                                .frame(width: 48, alignment: .trailing)
                        }
                        HStack {
                            Text("Chapter gap")
                            Slider(value: Binding(
                                get: { prosodyDraft.chapterGapSeconds },
                                set: {
                                    prosodyDraft.chapterGapSeconds = $0
                                    prosodyDraft.save()
                                    GenerationSettingsEpoch.bump()
                                }
                            ), in: 0.5...2.5, step: 0.1)
                            .tint(Theme.accentColor)
                            Text(String(format: "%.1fs", prosodyDraft.chapterGapSeconds))
                                .font(.caption.monospacedDigit())
                                .frame(width: 48, alignment: .trailing)
                        }
                        Text(reader.isOfflinePlayback
                             ? "Sentence, paragraph, and chapter pauses apply immediately in live speech. Saved offline audio keeps its recorded pauses until you switch voice or settings."
                             : "Sentence, paragraph, and chapter pauses apply immediately without re-generating audio.")
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    }
                    PaperSheetSection(title: "Voice pitch") {
                        HStack {
                            Text("Pitch")
                            Slider(value: Binding(
                                get: { settings.controls.pitchSemitones },
                                set: { settings.controls.pitchSemitones = $0 }
                            ), in: -6...6, step: 1) { editing in
                                if !editing { applyReaderSettings(settings) }
                            }
                            .tint(Theme.accentColor)
                            Text(settings.controls.pitchSemitones == 0
                                 ? "Normal"
                                 : String(format: "%+.0f st", settings.controls.pitchSemitones))
                                .font(.caption.monospacedDigit())
                                .frame(width: 48, alignment: .trailing)
                        }
                        Text("Pitch reshapes unplayed sentences. Use the dock speed control for instant playback rate.")
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    }
                    PaperSheetSection(title: "Sleep timer") {
                        HStack {
                            Label("Sleep timer", systemImage: "moon.zzz.fill")
                            Spacer()
                            Text(sleepAccessibilityValue)
                                .foregroundStyle(Theme.textSecondary)
                        }
                        .accessibilityElement(children: .combine)
                        Toggle("Slow down before sleep", isOn: $sleepSpeedRampEnabled)
                            .tint(Theme.accentColor)
                            .accessibilityHint("Gently slows playback rate over the last 60 seconds before pausing")
                        ForEach([5, 10, 15, 30, 45, 60], id: \.self) { minutes in
                            Button("\(minutes) minutes") {
                                reader.setSleepTimer(minutes: minutes)
                                AccessibilityAnnouncer.announce("Sleep timer set for \(minutes) minutes")
                            }
                            .foregroundStyle(Theme.textPrimary)
                            .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget, alignment: .leading)
                        }
                        Button("End of chapter") {
                            let target = ReaderContents.nextChapterStart(
                                after: reader.currentIndex, chapters: chapters)
                                ?? reader.sentences.count
                            reader.setSleepTimer(stopAtSentence: target)
                            AccessibilityAnnouncer.announce("Sleep timer set for end of chapter")
                        }
                        .foregroundStyle(Theme.textPrimary)
                        .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget, alignment: .leading)
                        if reader.isSleepTimerActive {
                            Button("Turn sleep timer off", role: .destructive) {
                                reader.cancelSleepTimer()
                                AccessibilityAnnouncer.announce("Sleep timer off")
                            }
                        }
                        Text("Gently slows speed over the final 60 seconds and fades volume over the last 30 seconds before pausing.")
                            .font(.caption)
                            .foregroundStyle(Theme.secondaryText(for: colorScheme))
                    }
                    } else {
                    pronunciationSection
                    }
                    }
                    .padding(Theme.screenMargin)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Voice & settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        activeSheet = nil
                        endVoicePreview(resumeReader: true)
                    }
                }
            }
        }
    }

    // MARK: - Pronunciation dictionary (reader settings)

    private var pronunciationSection: some View {
        PaperSheetSection(title: "Pronunciation dictionary") {
            Text("Custom spoken spellings. Editing a word regenerates only the unplayed sentences that contain it — playback is never interrupted.")
                .font(.caption)
                .foregroundStyle(Theme.secondaryText(for: colorScheme))
            ForEach(appState.pronunciationStore.entries) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.word).font(.subheadline.weight(.semibold))
                        Text("sounds like \u{201C}\(entry.spoken)\u{201D}")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        pronunciationToDelete = entry
                    } label: {
                        Image(systemName: "trash")
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Delete pronunciation for \(entry.word)")
                }
            }
            TextField("Word or name", text: $newPronunciationWord)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .paperField()
                .accessibilityLabel("Word or name")
            TextField("Sounds like", text: $newPronunciationSpoken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { addPronunciation() }
                .paperField()
                .accessibilityLabel("Sounds like")
            Button("Add pronunciation") { addPronunciation() }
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
                        "\($0.word) will no longer be spoken as \u{201C}\($0.spoken)\u{201D}."
                    } ?? "")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.accentText)
                .disabled(newPronunciationWord.trimmingCharacters(in: .whitespaces).isEmpty
                          || newPronunciationSpoken.trimmingCharacters(in: .whitespaces).isEmpty)
            if let pronunciationNotice {
                Label(pronunciationNotice, systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(Theme.accentText)
                    .accessibilityLabel(pronunciationNotice)
            }
        }
    }

    private func addPronunciation() {
        let word = newPronunciationWord.trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken = newPronunciationSpoken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !word.isEmpty, !spoken.isEmpty else { return }
        // Adding an existing word replaces its spoken form (store
        // behaviour), so the changed word is the same either way.
        appState.pronunciationStore.add(word: word, spoken: spoken)
        // Verify the stored state (as Settings does): a failed
        // save rolls the entry back, and regenerating sentences
        // for a pronunciation that was never stored would churn
        // audio for nothing. On rollback keep the fields so the
        // user can retry, and do not invalidate anything.
        let stored = appState.pronunciationStore.entries.contains {
            $0.word.caseInsensitiveCompare(word) == .orderedSame
                && $0.spoken == spoken
        }
        guard stored else {
            pronunciationNotice = "Couldn't save \u{201C}\(word)\u{201D}. Your entry is still here — try again."
            AccessibilityAnnouncer.announce(pronunciationNotice ?? "")
            return
        }
        let wasOffline = reader.isOfflinePlayback
        let affected = reader.invalidateUnplayedSentences(containingWords: [word])
        if wasOffline && !reader.isOfflinePlayback {
            installReaderRemoteHandler()
        }
        pronunciationNotice = affected.isEmpty
            ? "\u{201C}\(word)\u{201D} saved. No unplayed sentences contain it."
            : "\u{201C}\(word)\u{201D} saved. Regenerating \(affected.count) unplayed \(affected.count == 1 ? "sentence" : "sentences") containing it."
        AccessibilityAnnouncer.announce(pronunciationNotice ?? "")
        newPronunciationWord = ""
        newPronunciationSpoken = ""
    }

    private func deletePronunciation(_ entry: PronunciationEntry) {
        appState.pronunciationStore.delete(entry)
        // Verify the stored state (as Settings does): if the
        // delete rolled back, the entry is still stored, so
        // regenerating sentences would churn audio for a
        // pronunciation that still applies. Report and keep the
        // current audio untouched.
        guard !appState.pronunciationStore.entries.contains(where: { $0.id == entry.id }) else {
            pronunciationNotice = "Couldn't remove \u{201C}\(entry.word)\u{201D}. It is still saved — try again."
            AccessibilityAnnouncer.announce(pronunciationNotice ?? "")
            return
        }
        let wasOffline = reader.isOfflinePlayback
        let affected = reader.invalidateUnplayedSentences(containingWords: [entry.word])
        if wasOffline && !reader.isOfflinePlayback {
            installReaderRemoteHandler()
        }
        pronunciationNotice = affected.isEmpty
            ? "Removed \u{201C}\(entry.word)\u{201D}. No unplayed sentences contain it."
            : "Removed \u{201C}\(entry.word)\u{201D}. Regenerating \(affected.count) unplayed \(affected.count == 1 ? "sentence" : "sentences") containing it."
        AccessibilityAnnouncer.announce(pronunciationNotice ?? "")
    }

    // MARK: - Appearance sheet (persisted)

    private var appearanceSheet: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    PaperSheetSection(title: "Preview") {
                        Text(reader.sentences.indices.contains(reader.currentIndex)
                             ? reader.sentences[reader.currentIndex].text
                             : "The quick brown fox jumps over the lazy dog.")
                            .font(readerFont)
                            .foregroundColor(isSepia ? sepiaText : Theme.textPrimary)
                            .customAttribute(SentenceHighlightAttribute())
                            .textRenderer(RoundedHighlightRenderer())
                            .lineSpacing(appearance.lineSpacing(forRenderedSize: renderedFontSize))
                    }
                    PaperSheetSection(title: "Text") {
                        HStack {
                            Text("Font size")
                            Slider(value: $appearance.fontSize, in: 16...30, step: 1)
                                .tint(Theme.accentColor)
                                .accessibilityLabel("Font size")
                                .accessibilityValue("\(Int(appearance.fontSize)) points")
                            Text("\(Int(appearance.fontSize))")
                                .font(.caption.monospacedDigit())
                                .frame(width: 28, alignment: .trailing)
                        }
                        HStack {
                            Text("Side margins")
                            Slider(value: $appearance.sideMargin, in: 12...48, step: 2)
                                .tint(Theme.accentColor)
                                .accessibilityLabel("Side margins")
                                .accessibilityValue("\(Int(appearance.sideMargin)) points")
                            Text("\(Int(appearance.sideMargin))")
                                .font(.caption.monospacedDigit())
                                .frame(width: 28, alignment: .trailing)
                        }
                        HStack {
                            Text("Line spacing")
                            Slider(value: $appearance.lineSpacingFactor, in: 1.1...2.0, step: 0.02)
                                .tint(Theme.accentColor)
                                .accessibilityLabel("Line spacing")
                                .accessibilityValue(String(format: "%.2f", appearance.lineSpacingFactor))
                            Text(String(format: "%.2f", appearance.lineSpacingFactor))
                                .font(.caption.monospacedDigit())
                                .frame(width: 36, alignment: .trailing)
                        }
                        PaperSegmentedPicker(
                            options: ReaderAppearance.FontDesign.allCases.map {
                                (value: $0, title: $0.title, systemImage: String?.none)
                            },
                            selection: $appearance.fontDesign)
                        .accessibilityLabel("Font design")
                    }
                    PaperSheetSection(title: "Theme & highlighting") {
                        PaperSegmentedPicker(
                            options: ReaderAppearance.ReaderTheme.allCases.map {
                                (value: $0, title: $0.title, systemImage: String?.none)
                            },
                            selection: $appearance.theme)
                        .accessibilityLabel("Reader theme")
                        PaperSegmentedPicker(
                            options: ReaderAppearance.HighlightMode.allCases.map {
                                (value: $0, title: $0.title, systemImage: String?.none)
                            },
                            selection: $appearance.highlightMode)
                        .accessibilityLabel("Highlight mode")
                        Toggle("Dim played sentences", isOn: $appearance.dimPlayedSentences)
                            .tint(Theme.accentColor)
                            .accessibilityHint("Played sentences appear fainter than upcoming ones")
                        Toggle("Compact single-row dock", isOn: $compactDock)
                            .tint(Theme.accentColor)
                            .accessibilityHint("Hides the Voice, Sleep, Bookmark, and AirPlay row in Page mode")
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Page texture")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.textSecondary)
                            PaperSegmentedPicker(
                                options: PaperTextureMode.allCases.map {
                                    (value: $0.rawValue, title: $0.title, systemImage: String?.none)
                                },
                                selection: $paperTextureModeRaw)
                            .accessibilityLabel("Page texture")
                        }
                    }
                    Button("Reset appearance") {
                        appearance = ReaderAppearance()
                        paperTextureModeRaw = PaperTextureMode.page.rawValue
                        AccessibilityAnnouncer.announce("Appearance reset")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accentText)
                    .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                }
                .padding(Theme.screenMargin)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { activeSheet = nil }
                }
            }
        }
        .preferredColorScheme(appearance.theme.forcedColorScheme)
    }

    // MARK: - Quick Voice Picker Sheet

    private var quickVoiceSheet: some View {
        let voices = appState.voiceStore.allVoices
        let selectedVoice = settings.voice
        return NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if bookClipID != nil {
                            PaperSheetSection {
                                Toggle("Remember for this book", isOn: $quickVoiceRememberForBook)
                                    .tint(Theme.accentColor)
                            }
                        }

                        if reader.isOfflinePlayback {
                            PaperSheetSection {
                                Label(
                                    "Switching voices changes to live speech for instant playback.",
                                    systemImage: "waveform"
                                )
                                .font(.caption)
                                .foregroundStyle(Theme.accentText)
                            }
                        }

                        if let quickVoicePreviewError {
                            ErrorBanner(message: quickVoicePreviewError, actionTitle: "Dismiss") {
                                self.quickVoicePreviewError = nil
                            }
                        }

                        PaperSheetSection(title: "Voices") {
                            VStack(spacing: 0) {
                                ForEach(Array(voices.enumerated()), id: \.element.id) { idx, voice in
                                    if idx > 0 { Divider().overlay(Theme.hairline) }
                                    quickVoiceRow(voice: voice, isSelected: VoiceStore.favouriteKey(for: voice) == VoiceStore.favouriteKey(for: selectedVoice))
                                }
                            }
                        }

                        Button {
                            stopQuickVoicePreview()
                            settingsTab = .narrator
                            activeSheet = .settings
                        } label: {
                            Label("More voice & pacing settings…", systemImage: "slider.horizontal.3")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.accentText)
                                .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(Theme.screenMargin)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { activeSheet = nil }
                }
            }
        }
        .preferredColorScheme(appearance.theme.forcedColorScheme)
        .onDisappear { stopQuickVoicePreview() }
    }

    private func quickVoiceRow(voice: VoiceProfile, isSelected: Bool) -> some View {
        let isPreviewing = previewingVoiceID == voice.id
        return HStack(spacing: 12) {
            Button {
                haptic()
                stopQuickVoicePreview()
                var updated = settings
                updated.voice = voice
                if let bookClipID, quickVoiceRememberForBook {
                    appState.libraryStore.setPreferredVoice(clipID: bookClipID, voice: voice)
                } else {
                    appState.select(voice)
                }
                applyReaderSettings(updated)
                activeSheet = nil
            } label: {
                HStack(spacing: 12) {
                    VoiceAvatar(name: voice.name, size: 34, isCloned: voice.isCloned)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(voice.name)
                            .font(.subheadline.weight(isSelected ? .bold : .semibold))
                            .foregroundStyle(isSelected ? Theme.accentText : Theme.textPrimary)
                        Text(voice.toneDescription)
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(Theme.accentText)
                    }
                }
                .contentShape(Rectangle())
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(voice.name), \(voice.toneDescription)\(isSelected ? ", selected" : "")")

            Button {
                haptic()
                toggleQuickVoicePreview(voice: voice)
            } label: {
                Image(systemName: isPreviewing ? "stop.fill" : "play.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isPreviewing ? Theme.onAccent : Theme.accentText)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .background(isPreviewing ? Theme.accentColor : Theme.accentColor.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPreviewing ? "Stop preview of \(voice.name)" : "Preview \(voice.name)")
        }
    }

    /// Quick-voice preview: bundled clip when available, otherwise
    /// synthesised (cloned/designed voices) like the settings grid.
    /// The reader resumes when the preview finishes, is stopped, or
    /// fails — not only when the sheet is dismissed.
    private func toggleQuickVoicePreview(voice: VoiceProfile) {
        if previewingVoiceID == voice.id {
            finishQuickVoicePreview(resumeReader: true)
            return
        }
        stopQuickVoicePreview()
        quickVoicePreviewError = nil
        if (reader.isPlaying || reader.isBuffering) && !wasPlayingBeforeVoicePreview {
            wasPlayingBeforeVoicePreview = true
            reader.pause()
        }
        previewingVoiceID = voice.id
        quickVoicePreviewToken += 1
        let token = quickVoicePreviewToken
        if let bundledURL = PresetVoices.bundledPreviewURL(for: voice) {
            playQuickVoicePreview(url: bundledURL, voiceID: voice.id, token: token)
            return
        }
        let engine = appState.engine
        quickVoicePreviewTask = Task { @MainActor in
            do {
                let wav = try await engine.synthesize(
                    text: "Hello! This is how I sound reading your text aloud.",
                    voice: voice
                )
                guard !Task.isCancelled, quickVoicePreviewToken == token,
                      previewingVoiceID == voice.id else { return }
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("quick-voice-preview-\(voice.id.uuidString).wav")
                try wav.write(to: url, options: .atomic)
                quickVoicePreviewFileURL = url
                playQuickVoicePreview(url: url, voiceID: voice.id, token: token)
            } catch is CancellationError {
                return
            } catch {
                guard quickVoicePreviewToken == token else { return }
                quickVoicePreviewError = "Couldn't preview \(voice.name): \(TTSEngine.friendlyMessage(for: error))"
                AccessibilityAnnouncer.announce(quickVoicePreviewError ?? "")
                finishQuickVoicePreview(resumeReader: true)
            }
        }
    }

    private func playQuickVoicePreview(url: URL, voiceID: UUID, token: Int) {
        do {
            // Through AudioPlayer's preview coordinator, not a
            // private AVAudioPlayer: ownership, Now Playing, remote
            // commands, and restore of the interrupted reader/clip
            // all route through the one preview path.
            let key = "voice-preview-quick-\(voiceID.uuidString)"
            appState.player.play(url: url, key: key, title: "Voice preview")
            guard appState.player.playingKey == key,
                  appState.player.isPlaying else {
                throw NSError(domain: "PocketVoice.QuickPreview", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Preview could not start."])
            }
            previewingVoiceID = voiceID
            let duration = max(0.5, appState.player.duration)
            quickVoicePreviewTask?.cancel()
            quickVoicePreviewTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64((duration + 0.15) * 1_000_000_000))
                // Token guard: a stop-then-replay of the same voice
                // must not be cut off by the first preview's timer.
                guard !Task.isCancelled, quickVoicePreviewToken == token,
                      previewingVoiceID == voiceID else { return }
                finishQuickVoicePreview(resumeReader: true)
            }
        } catch {
            quickVoicePreviewError = "Couldn't preview that voice: \(error.localizedDescription)"
            AccessibilityAnnouncer.announce(quickVoicePreviewError ?? "")
            finishQuickVoicePreview(resumeReader: true)
        }
    }

    /// Stops preview audio/task only; `wasPlayingBeforeVoicePreview`
    /// is left for `endVoicePreview` (sheet dismiss / voice select).
    private func stopQuickVoicePreview() {
        quickVoicePreviewToken += 1
        quickVoicePreviewTask?.cancel()
        quickVoicePreviewTask = nil
        if let previewingVoiceID,
           appState.player.playingKey
               == "voice-preview-quick-\(previewingVoiceID.uuidString)" {
            appState.player.stop()
        }
        previewingVoiceID = nil
        if let quickVoicePreviewFileURL {
            try? FileManager.default.removeItem(at: quickVoicePreviewFileURL)
            self.quickVoicePreviewFileURL = nil
        }
    }

    private func finishQuickVoicePreview(resumeReader: Bool) {
        stopQuickVoicePreview()
        let shouldResume = resumeReader && wasPlayingBeforeVoicePreview
        wasPlayingBeforeVoicePreview = false
        if shouldResume {
            reader.resume()
        }
    }

    private var highlightNoteSheet: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(alignment: .leading, spacing: 16) {
                    if let index = noteSentenceIndex, reader.sentences.indices.contains(index) {
                        Text(reader.sentences[index].text)
                            .font(.system(.body, design: .serif))
                            .foregroundStyle(Theme.textPrimary)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.highlightColor.opacity(0.35),
                                        in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                    }
                    TextField("Optional note", text: $noteDraft, axis: .vertical)
                        .lineLimit(3...6)
                        .paperField()
                    if let error = highlightStore.errorMessage {
                        ErrorBanner(message: error)
                    }
                    PrimaryButton(title: "Save highlight") {
                        if let index = noteSentenceIndex,
                           reader.sentences.indices.contains(index) {
                            highlightStore.upsert(
                                documentID: documentID,
                                sentenceIndex: index,
                                snippet: reader.sentences[index].text,
                                note: noteDraft,
                                chapterIndex: isBookMode ? currentChapterIndex : nil
                            )
                            refreshReaderMarkCaches()
                            if let error = highlightStore.errorMessage {
                                AccessibilityAnnouncer.announce(error)
                                return
                            }
                        }
                        noteSentenceIndex = nil
                        activeSheet = nil
                    }
                    Spacer()
                }
                .padding(Theme.screenMargin)
            }
            .navigationTitle("Highlight")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        noteSentenceIndex = nil
                        activeSheet = nil
                    }
                    .foregroundStyle(Theme.textSecondary)
                }
            }
        }
    }

    private var highlightsList: some View {
        let items = highlightStore.highlights(for: documentID)
        return Group {
            if items.isEmpty {
                EmptyStateView(
                    systemImage: "highlighter",
                    title: "No highlights yet",
                    message: "Long-press a paragraph and choose Highlight with note."
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(items) { highlight in
                            HStack(alignment: .top, spacing: 10) {
                                Button {
                                    jump(
                                        toChapter: highlight.chapterIndex,
                                        sentence: highlight.sentenceIndex,
                                        announcement: "Highlight, sentence \(highlight.sentenceIndex + 1)")
                                    activeSheet = nil
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(highlight.chapterIndex.map { "Chapter \(chapterDisplayNumber($0)) · Sentence \(highlight.sentenceIndex + 1)" }
                                             ?? "Sentence \(highlight.sentenceIndex + 1)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Theme.accentText)
                                        Text(highlight.snippet)
                                            .font(.system(.subheadline, design: .serif))
                                            .foregroundStyle(Theme.textPrimary)
                                            .lineLimit(2)
                                        if !highlight.note.isEmpty {
                                            Text(highlight.note)
                                                .font(.caption)
                                                .foregroundStyle(Theme.textSecondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                Button(role: .destructive) {
                                    highlightToDelete = highlight
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(Theme.danger)
                                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                }
                                .accessibilityLabel("Delete highlight")
                            }
                            .padding(14)
                            .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.75))
                        }
                    }
                    .padding(16)
                }
            }
        }
        .confirmationDialog(
            "Delete highlight?",
            isPresented: Binding(
                get: { highlightToDelete != nil },
                set: { if !$0 { highlightToDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let highlight = highlightToDelete {
                    highlightStore.remove(documentID: documentID, highlightID: highlight.id)
                    refreshReaderMarkCaches()
                    if let error = highlightStore.errorMessage {
                        AccessibilityAnnouncer.announce(error)
                    }
                }
                highlightToDelete = nil
            }
            Button("Cancel", role: .cancel) { highlightToDelete = nil }
        } message: {
            Text(highlightToDelete.map { "“\($0.snippet)” and its note will be removed." } ?? "")
        }
    }

    // MARK: - Contents | Bookmarks | Search sheet

    private var contentsSheet: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                VStack(spacing: 0) {
                    PaperSegmentedPicker(
                        options: ContentsTab.allCases.map {
                            (value: $0, title: $0.rawValue, systemImage: String?.none)
                        },
                        selection: $contentsTab)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .accessibilityLabel("Contents, bookmarks or search")

                    switch contentsTab {
                    case .contents:
                        contentsList
                    case .bookmarks:
                        bookmarksList
                    case .highlights:
                        highlightsList
                    case .search:
                        contentsSearchList
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !bookmarks.isEmpty || !highlightStore.highlights(for: documentID).isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        ShareLink(
                            item: ReaderMarkdownExporter.export(
                                title: title,
                                author: bookClip?.author,
                                sourceURL: bookClip?.sourceURL,
                                chapters: bookClip?.chapters,
                                bookmarks: bookmarks,
                                highlights: highlightStore.highlights(for: documentID)
                            ),
                            subject: Text(title)
                        ) {
                            Label("Export Markdown", systemImage: "square.and.arrow.up")
                        }
                        .accessibilityLabel("Export highlights and bookmarks as Markdown")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { activeSheet = nil }
                }
            }
        }
    }

    private func jumpAndDismiss(toSentence index: Int, announcement: String) {
        haptic()
        followPlayback = true
        reader.seekPreservingPlayState(toSentence: index)
        scrollRequest = index
        activeSheet = nil
        AccessibilityAnnouncer.announce(announcement)
    }

    @ViewBuilder
    private var bookChaptersSection: some View {
        if isBookMode {
            let missingCount: Int = {
                guard let clip = bookClip else { return 0 }
                return appState.libraryStore.missingOfflineChapters(for: clip).count
            }()
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    Text("BOOK CHAPTERS (\(bookChapters.count))")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    if let clip = bookClip, missingCount > 0 {
                        Button {
                            let r = appState.enqueueBookDownload(clip)
                            offlineNotice = r.error ?? (r.added > 0 ? "Queued \(r.added) chapter\(r.added == 1 ? "" : "s") for offline audio." : "Chapters are already queued.")
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.down")
                                    .font(.caption2.weight(.bold))
                                Text("Generate all offline")
                                    .font(.caption2.weight(.bold))
                            }
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 10)
                            .frame(minHeight: Theme.minTouchTarget)
                            .background(Theme.accentColor, in: Capsule())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .accessibilityLabel("Generate offline audio for all \(missingCount) remaining chapters")
                    }
                }
                .padding(.horizontal, 4)

                ForEach(bookChapters) { ch in
                    let isCurrent = ch.index == currentChapterIndex
                    let isSaved = bookClip.map {
                        appState.libraryStore.hasDownloadedChapterAudioForExistence(
                            clipID: $0.id, chapterIndex: ch.index,
                            expectedVoice: effectiveReaderSettings.voice)
                    } ?? false
                    let isQueued = bookClip.map { appState.offlineQueue.hasActiveJob(forClipID: $0.id, chapterIndex: ch.index) } ?? false
                    HStack(spacing: 8) {
                        Button {
                            activeSheet = nil
                            if ch.index != currentChapterIndex {
                                jump(
                                    toChapter: ch.index,
                                    sentence: ch.lastSentence,
                                    announcement: "Chapter \(chapterDisplayNumber(ch.index)), sentence \(ch.lastSentence + 1)")
                            } else {
                                haptic()
                                followPlayback = true
                                scrollRequest = reader.currentIndex
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Text("\(chapterDisplayNumber(ch.index))")
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(isCurrent ? Theme.backgroundColor : Theme.textSecondary)
                                    .frame(width: 26, height: 26)
                                    .background(
                                        isCurrent ? accent : Theme.elevatedColor,
                                        in: Circle()
                                    )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(ch.title)
                                        .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    HStack(spacing: 6) {
                                        if ch.needsOCR {
                                            Text("Scanned · OCR on open")
                                                .font(.caption2)
                                                .foregroundStyle(Theme.accentText)
                                        } else {
                                            Text(CoverArt.readingTimeLabel(characterCount: ch.characterCount))
                                                .font(.caption2)
                                                .foregroundStyle(Theme.textSecondary)
                                        }
                                        if ch.isCompleted {
                                            Label("Done", systemImage: "checkmark.circle.fill")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(Theme.success(for: effectiveColorScheme))
                                        } else if isCurrent {
                                            Text("Reading now")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(Theme.accentText)
                                        } else if isSaved {
                                            Text("Offline")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(Theme.success(for: effectiveColorScheme))
                                        }
                                    }
                                }
                                Spacer(minLength: 4)
                                if isCurrent {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .font(.caption)
                                        .foregroundStyle(accent)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if let clip = bookClip {
                            if isQueued {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(accent)
                                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                    .accessibilityLabel("Chapter \(ch.index + 1) queued. \(appState.offlineQueueWaitingReason)")
                            } else if isSaved {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.body)
                                    .foregroundStyle(Theme.success(for: effectiveColorScheme))
                                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                    .accessibilityLabel("Chapter \(ch.index + 1) ready offline")
                            } else if !ch.needsOCR {
                                Button {
                                    let r = appState.enqueueChapterDownload(clip, chapterIndex: ch.index)
                                    offlineNotice = r.error ?? (r.added ? "Queued Ch. \(ch.index + 1) for offline audio." : "Chapter already queued.")
                                } label: {
                                    Image(systemName: "arrow.down.circle")
                                        .font(.body)
                                        .foregroundStyle(Theme.accentText)
                                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                        .contentShape(Circle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Generate offline audio for chapter \(ch.index + 1)")
                            }
                        }
                    }
                    .padding(12)
                    .background(
                        isCurrent ? accent.opacity(0.1) : Theme.surfaceColor,
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isCurrent ? accent.opacity(0.4) : Theme.hairline, lineWidth: 0.75)
                    )
                }

                if !chapters.isEmpty {
                    Text("IN THIS CHAPTER")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 4)
                        .padding(.top, 8)
                }
            }
        }
    }

    private var contentsList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                bookChaptersSection
                if !isBookMode && chapters.first?.sentenceIndex != 0 {
                    chapterCard(
                        title: "Beginning",
                        sentenceIndex: 0,
                        endSentence: max(0, (chapters.first?.sentenceIndex ?? reader.sentences.count) - 1),
                        isFirst: true)
                }
                if chapters.isEmpty {
                    EmptyStateView(
                        systemImage: "list.bullet",
                        title: "No chapters detected",
                        message: "Headings like “Chapter 2”, Markdown # headings and short ALL-CAPS lines become chapter cards here.")
                } else {
                    ForEach(chapters.indices, id: \.self) { offset in
                        chapterCard(title: chapters[offset].title,
                                    sentenceIndex: chapters[offset].sentenceIndex,
                                    endSentence: offset + 1 < chapters.count
                                        ? chapters[offset + 1].sentenceIndex - 1
                                        : reader.sentences.count - 1)
                    }
                }
            }
            .padding(.horizontal, Theme.screenMargin)
            .padding(.vertical, 12)
        }
        .background(Theme.backgroundColor)
    }

    private func chapterCard(title: String, sentenceIndex: Int,
                             endSentence: Int? = nil, isFirst: Bool = false) -> some View {
        let isCurrent = reader.currentIndex >= sentenceIndex
            && (endSentence.map { reader.currentIndex <= $0 } ?? true)
        let isPlayed = endSentence.map { reader.currentIndex > $0 } ?? false
        let sentenceCount = max(1, (endSentence ?? sentenceIndex) - sentenceIndex + 1)
        let minutes = max(1, Int((Double(sentenceCount) * 7 / 60).rounded()))
        return Button {
            jumpAndDismiss(toSentence: sentenceIndex,
                           announcement: "\(title), sentence \(sentenceIndex + 1)")
        } label: {
            HStack(spacing: 14) {
                Text(String(title.prefix(1)).uppercased())
                    .font(.system(.title3, design: .serif).weight(.bold))
                    .foregroundStyle(Theme.onCover)
                    .frame(width: 52, height: 52)
                    .background(Theme.coverGradient(seed: title),
                                in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(isCurrent ? Theme.accentColor : Theme.hairline,
                                      lineWidth: isCurrent ? 2 : 0.75))
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(Theme.headlineFont)
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(isFirst
                         ? "Sentence 1"
                         : "Sentences \(sentenceIndex + 1)–\((endSentence ?? sentenceIndex) + 1) · ~\(minutes) min")
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                    if isCurrent {
                        Text("Now reading")
                            .font(.caption.weight(.bold)).foregroundStyle(Theme.accentText)
                    } else if isPlayed {
                        Text("Finished")
                            .font(.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: isPlayed ? "checkmark.circle.fill" : "play.circle")
                    .font(.title3)
                    .foregroundStyle(isCurrent ? Theme.accentText : Theme.textSecondary)
            }
            .padding(14)
            .frame(minHeight: 80)
            .background(isCurrent ? Theme.elevatedColor : Theme.surfaceColor,
                        in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(isCurrent ? Theme.accentColor.opacity(0.5) : Theme.hairline,
                              lineWidth: isCurrent ? 1.25 : 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("\(title), sentence \(sentenceIndex + 1)\(isCurrent ? ", now reading" : isPlayed ? ", finished" : "")")
        .accessibilityHint("Jumps to this chapter")
    }

    private var bookmarksList: some View {
        Group {
            if bookmarks.isEmpty {
                EmptyStateView(
                    systemImage: "bookmark",
                    title: "No bookmarks yet",
                    message: "Tap Bookmark in the reader dock, or use a sentence’s custom action, to save your place. Bookmarks are kept for this document."
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(bookmarks) { bookmark in
                            HStack(alignment: .top, spacing: 10) {
                                Button {
                                    jump(
                                        toChapter: bookmark.chapterIndex,
                                        sentence: bookmark.sentenceIndex,
                                        announcement: "Bookmark, sentence \(bookmark.sentenceIndex + 1)")
                                    activeSheet = nil
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(bookmark.chapterIndex.map { "Chapter \(chapterDisplayNumber($0)) · Sentence \(bookmark.sentenceIndex + 1)" }
                                             ?? "Sentence \(bookmark.sentenceIndex + 1)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(accent)
                                        Text(bookmark.snippet)
                                            .font(.system(.subheadline, design: .serif))
                                            .foregroundStyle(Theme.textPrimary)
                                            .lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(
                                    "Bookmark at sentence \(bookmark.sentenceIndex + 1). \(bookmark.snippet)")
                                Button(role: .destructive) {
                                    bookmarkToDelete = bookmark
                                } label: {
                                    Image(systemName: "trash")
                                        .foregroundStyle(Theme.danger)
                                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                }
                                .accessibilityLabel("Delete bookmark")
                            }
                            .padding(14)
                            .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.75))
                        }
                    }
                    .padding(16)
                }
            }
        }
        .confirmationDialog(
            "Delete bookmark?",
            isPresented: Binding(
                get: { bookmarkToDelete != nil },
                set: { if !$0 { bookmarkToDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let bookmark = bookmarkToDelete {
                    bookmarkStore.remove(
                        documentID: documentID, bookmarkID: bookmark.id)
                    refreshReaderMarkCaches()
                    if let error = bookmarkStore.errorMessage {
                        AccessibilityAnnouncer.announce(error)
                    } else {
                        AccessibilityAnnouncer.announce(
                            "Bookmark removed from sentence \(bookmark.sentenceIndex + 1)")
                    }
                }
                bookmarkToDelete = nil
            }
            Button("Cancel", role: .cancel) { bookmarkToDelete = nil }
        } message: {
            Text(bookmarkToDelete.map { "Sentence \($0.sentenceIndex + 1): “\($0.snippet)”" } ?? "")
        }
    }

    private var contentsSearchList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityHidden(true)
                TextField("Search in text", text: $searchQuery)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .accessibilityLabel("Search in text")
                Text(searchCountLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
                    .accessibilityLabel(searchCountAccessibilityLabel)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            if searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                EmptyStateView(
                    systemImage: "magnifyingglass",
                    title: "Search this document",
                    message: isBookMode
                        ? "Search looks through every chapter. Matches jump without changing playback."
                        : "Matches jump to their sentence without changing whether playback is running."
                )
            } else if searchMatches.isEmpty {
                EmptyStateView(
                    systemImage: "magnifyingglass",
                    title: "No matches",
                    message: "Nothing in this document matches “\(searchQuery)”."
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(searchMatches) { match in
                            Button {
                                selectMatch(ordinal: match.id)
                                activeSheet = nil
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(match.chapterIndex.map { "Ch \(chapterDisplayNumber($0)) · Sentence \(match.sentenceIndex + 1)" }
                                         ?? "Match \(match.id + 1) · Sentence \(match.sentenceIndex + 1)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(currentMatchOrdinal == match.id
                                                         ? Theme.accentText : accent)
                                    if !match.snippet.isEmpty {
                                        Text(match.snippet)
                                            .font(.system(.subheadline, design: .serif))
                                            .foregroundStyle(Theme.textPrimary)
                                            .lineLimit(2)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                                .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                                    .strokeBorder(Theme.hairline, lineWidth: 0.75))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                "Match \(match.id + 1) of \(searchMatches.count), sentence \(match.sentenceIndex + 1)")
                        }
                    }
                    .padding(16)
                }
            }
        }
    }
}

/// Zero-chrome residue: progress hairline + one thumb-reachable button
/// to restore controls. Standalone subview (explicit inputs) so it
/// type-checks independently of `LiveReaderView.body`.
private struct ZeroChromeOverlay: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let playedFraction: Double
    let onShowControls: () -> Void

    var body: some View {
        // Zero-chrome residue: progress hairline + one
        // thumb-reachable button to restore controls.
        VStack {
            Spacer()
            HStack {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.hairline)
                        Capsule().fill(Theme.accentColor)
                            .frame(width: geo.size.width * CGFloat(min(max(playedFraction.isFinite ? playedFraction : 0, 0), 1)))
                    }
                }
                .frame(height: 3)
                .accessibilityHidden(true)
                Button { onShowControls() } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                        .background(Theme.surfaceColor.opacity(reduceTransparency ? 1 : 0.85), in: Circle())
                        .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show reader controls")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .transition(.opacity)
    }
}

/// One reader paragraph, extracted as an Equatable view so
/// word-highlight ticks rebuild only the current paragraph (plan
/// P2-16). Rendering is byte-for-byte the previous inline
/// `paragraphView`: same text pieces, links, foreground colours,
/// rounded sentence/word/search highlight attributes, chapter
/// headings, bookmark marker, rotor entries, and context menu.
///
/// Equality covers every input that can change the rendering or
/// the context-menu actions. Excluded, with reason:
/// - `baseAttributedStrings`: derived deterministically from
///   `sentences` (id + text + tap link) once per session, so equal
///   sentences imply identical bases;
/// - `rotorNamespace`: stable for the parent view's lifetime;
/// - the action closures: everything they capture that can change
///   (document/chapter via `contextKey`, title, target bookmark
///   state, current sentence) is itself a compared input, and
///   the rest is reference state (reader, stores, @State storage)
///   that stays live through the captured wrappers.
private struct ReaderParagraphView: View, Equatable {
    struct SearchSpan: Equatable {
        var sentenceID: Int
        var start: Int
        var end: Int
    }
    struct ChapterHeading: Equatable {
        var sentenceID: Int
        var title: String
    }

    let sentences: [LiveReaderPlayer.Sentence]
    let playedFlags: [Bool]
    /// Current sentence id when it is in this paragraph.
    let currentSentenceID: Int?
    /// Sentence to highlight (nil when finished / not here).
    let highlightSentenceID: Int?
    let currentSentenceFraction: Double
    let appearance: ReaderAppearance
    let renderedFontSize: CGFloat
    let colorScheme: ColorScheme
    let chapterHeadings: [ChapterHeading]
    let chapterRotorID: Int?
    let bookmarkRotorID: Int?
    let isBookmarked: Bool
    let isHighlighted: Bool
    let targetIsBookmarked: Bool
    let searchSpans: [SearchSpan]
    let title: String
    let contextKey: String
    let baseAttributedStrings: [Int: AttributedString]
    let rotorNamespace: Namespace.ID
    let onPlayFromHere: (Int) -> Void
    let onToggleBookmark: (LiveReaderPlayer.Sentence) -> Void
    let onHighlightNote: (Int) -> Void

    static func == (lhs: ReaderParagraphView, rhs: ReaderParagraphView) -> Bool {
        lhs.sentences == rhs.sentences
            && lhs.playedFlags == rhs.playedFlags
            && lhs.currentSentenceID == rhs.currentSentenceID
            && lhs.highlightSentenceID == rhs.highlightSentenceID
            && lhs.currentSentenceFraction == rhs.currentSentenceFraction
            && lhs.appearance == rhs.appearance
            && lhs.renderedFontSize == rhs.renderedFontSize
            && lhs.colorScheme == rhs.colorScheme
            && lhs.chapterHeadings == rhs.chapterHeadings
            && lhs.chapterRotorID == rhs.chapterRotorID
            && lhs.bookmarkRotorID == rhs.bookmarkRotorID
            && lhs.isBookmarked == rhs.isBookmarked
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.targetIsBookmarked == rhs.targetIsBookmarked
            && lhs.searchSpans == rhs.searchSpans
            && lhs.title == rhs.title
            && lhs.contextKey == rhs.contextKey
    }

    private var isSepia: Bool { appearance.theme == .sepia }
    private var sepiaText: Color { PaperPalette.sepiaInk.color }
    private var accent: Color { Theme.adaptiveAccent(for: colorScheme) }
    private var readerFont: Font {
        appearance.readerFont(size: renderedFontSize)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(sentences) { sentence in
                if let heading = chapterHeadings.first(
                        where: { $0.sentenceID == sentence.id }),
                   sentence.blockKind != .heading,
                   !sentence.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                    .hasPrefix(heading.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                    Text(heading.title)
                        .font(.caption.weight(.bold))
                        .textCase(.uppercase)
                        .foregroundStyle(Theme.accentText)
                        .accessibilityHidden(true)
                }
            }
            paragraphText
                .font(paragraphFont(for: sentences.first?.blockKind ?? .paragraph))
                .padding(.horizontal, 4)
                .padding(.vertical, sentences.first?.blockKind == .code ? 8 : 0)
                .background(
                    paragraphBackground,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .textRenderer(RoundedHighlightRenderer(
                    sentenceColor: colorScheme == .dark
                        ? Theme.highlightColor.opacity(0.42)
                        : Color(red: 0.99, green: 0.91, blue: 0.65).opacity(0.92),
                    wordColor: Theme.accentColor.opacity(colorScheme == .dark ? 0.48 : 0.30),
                    searchColor: accent.opacity(0.22)))
                .lineSpacing(appearance.lineSpacing(forRenderedSize: renderedFontSize))
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .tint(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, sentences.first?.blockKind == .listItem
                 || sentences.first?.blockKind == .quote ? 18 : 0)
        .overlay(alignment: .leading) {
            if sentences.first?.blockKind == .quote {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Theme.accentColor)
                    .frame(width: 3)
            }
        }
        .padding(.top, sentences.first?.blockKind == .heading ? 14 : 0)
        .overlay(alignment: .topTrailing) {
            if isBookmarked {
                Image(systemName: "bookmark.fill")
                    .font(.caption2)
                    .foregroundStyle(Theme.accentColor)
                    .offset(x: 14, y: 3)
                    .accessibilityHidden(true)
            }
        }
        .modifier(OptionalRotorEntryModifier(id: chapterRotorID, namespace: rotorNamespace))
        .modifier(OptionalRotorEntryModifier(id: bookmarkRotorID, namespace: rotorNamespace))
        .contextMenu {
            if let target = sentences.first(where: { $0.id == currentSentenceID })
                ?? sentences.first {
                if currentSentenceID == nil {
                    Button {
                        onPlayFromHere(target.id)
                    } label: {
                        Label("Play from here", systemImage: "play.fill")
                    }
                }
                Button {
                    onToggleBookmark(target)
                } label: {
                    Label(targetIsBookmarked ? "Remove bookmark" : "Bookmark this paragraph",
                          systemImage: targetIsBookmarked ? "bookmark.slash" : "bookmark")
                }
                Button {
                    onHighlightNote(target.id)
                } label: {
                    Label("Highlight with note", systemImage: "highlighter")
                }
                Divider()
                Button {
                    #if canImport(UIKit)
                    UIPasteboard.general.string = sentences.map(\.text).joined(separator: " ")
                    #endif
                } label: {
                    Label("Copy paragraph", systemImage: "doc.on.doc")
                }
                if let card = QuoteShareCard(sentence: target.text, title: title) {
                    ShareLink(item: card.shareText) {
                        Label("Share quote", systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
    }

    private func paragraphFont(for kind: BlockKind) -> Font {
        switch kind {
        case .heading:
            return appearance.readerFont(size: renderedFontSize * 1.2).weight(.bold)
        case .code:
            return .system(size: max(14, renderedFontSize - 2), design: .monospaced)
        case .quote:
            return readerFont.italic()
        default:
            return readerFont
        }
    }

    private var paragraphBackground: Color {
        if sentences.first?.blockKind == .code {
            return Theme.elevatedColor
        }
        if isHighlighted {
            return Theme.highlightColor.opacity(colorScheme == .dark ? 0.22 : 0.35)
        }
        return .clear
    }

    /// One flowing paragraph: sentences carry tap links, played
    /// dimming, and rounded sentence/word/search highlights drawn by
    /// `RoundedHighlightRenderer` behind marked Text pieces. Word
    /// weight stays constant so line breaks never reflow mid-sentence.
    private var paragraphText: Text {
        var spansBySentence: [Int: [SearchSpan]] = [:]
        for span in searchSpans {
            spansBySentence[span.sentenceID, default: []].append(span)
        }
        var result = Text(verbatim: "")
        if sentences.first?.blockKind == .listItem {
            result = result + Text(verbatim: "•  ")
        }
        for (offset, sentence) in sentences.enumerated() {
            if offset > 0 { result = result + Text(verbatim: " ") }
            result = result + sentenceText(
                sentence,
                isPlayed: playedFlags.indices.contains(offset)
                    ? playedFlags[offset] : false,
                matches: spansBySentence[sentence.id] ?? [])
        }
        return result
    }

    private func sentenceText(
        _ sentence: LiveReaderPlayer.Sentence,
        isPlayed: Bool,
        matches: [SearchSpan]
    ) -> Text {
        let isCurrent = sentence.id == highlightSentenceID
        // Unmarked sentence: copy the cached base (text + link)
        // and set the foreground — the identical single attributed
        // run the segmentation below produced, without re-scanning
        // the text into a character array on every rebuild.
        if matches.isEmpty,
           !isCurrent || appearance.highlightMode == .off,
           !sentence.text.isEmpty,
           var piece = baseAttributedStrings[sentence.id] {
            piece[piece.startIndex..<piece.endIndex].foregroundColor =
                sentenceForeground(isCurrent: isCurrent, isPlayed: isPlayed)
            return Text(piece)
        }
        let chars = Array(sentence.text)
        let length = chars.count

        // Current word range (character offsets), keeping the active word
        // highlighted smoothly across inter-word whitespace.
        var wordRange: Range<Int>?
        if isCurrent && appearance.highlightMode == .word && length > 0 {
            let targetChar = min(max(0, Int(currentSentenceFraction * Double(length))), length - 1)
            var i = 0
            var lastWord: Range<Int>?
            while i < length {
                while i < length && chars[i].isWhitespace { i += 1 }
                guard i < length else { break }
                let start = i
                while i < length && !chars[i].isWhitespace { i += 1 }
                let span = start..<i
                if span.contains(targetChar) {
                    wordRange = span
                    break
                }
                if start <= targetChar {
                    lastWord = span
                } else {
                    break
                }
            }
            if wordRange == nil { wordRange = lastWord }
        }

        // Segment at every highlight boundary so each piece carries
        // exactly the marks that apply to it.
        var bounds: Set<Int> = [0, length]
        if let wordRange { bounds.insert(wordRange.lowerBound); bounds.insert(wordRange.upperBound) }
        for match in matches {
            bounds.insert(max(0, min(length, match.start)))
            bounds.insert(max(0, min(length, match.end)))
        }
        let sorted = bounds.sorted()
        var result = Text(verbatim: "")
        for (a, b) in zip(sorted, sorted.dropFirst()) where b > a {
            var piece = AttributedString(String(chars[a..<b]))
            let full = piece.startIndex..<piece.endIndex
            piece[full].link = URL(string: "pocketvoice-sentence://\(sentence.id)")
            piece[full].foregroundColor =
                sentenceForeground(isCurrent: isCurrent, isPlayed: isPlayed)
            var text = Text(piece)
            if isCurrent && appearance.highlightMode != .off {
                text = text.customAttribute(SentenceHighlightAttribute())
            }
            if matches.contains(where: { a >= $0.start && a < $0.end }) {
                text = text.customAttribute(SearchHighlightAttribute())
            }
            if let wordRange, a >= wordRange.lowerBound, a < wordRange.upperBound {
                text = text.customAttribute(WordHighlightAttribute())
            }
            result = result + text
        }
        return result
    }

    private func sentenceForeground(isCurrent: Bool, isPlayed: Bool) -> Color {
        if isSepia {
            if isCurrent { return sepiaText }
            return sepiaText.opacity(isPlayed && appearance.dimPlayedSentences ? 0.68 : 0.92)
        }
        if isCurrent { return Theme.textPrimary }
        if isPlayed {
            return appearance.dimPlayedSentences
                ? Theme.textSecondary
                : Theme.textPrimary
        }
        return Theme.textPrimary
    }
}

/// Attaches an accessibility rotor entry only when a paragraph owns one,
/// keeping rotor IDs optional without branching view identities unnecessarily.
private struct OptionalRotorEntryModifier: ViewModifier {
    let id: Int?
    let namespace: Namespace.ID

    @ViewBuilder
    func body(content: Content) -> some View {
        if let id {
            content.accessibilityRotorEntry(id: id, in: namespace)
        } else {
            content
        }
    }
}
