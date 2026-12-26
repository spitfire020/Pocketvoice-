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
    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 20
    @AppStorage("readerHintSeen") private var hintSeen = false
    /// Persisted reader appearance (JSON via RawRepresentable).
    @AppStorage("readerAppearance") private var appearance = ReaderAppearance()
    @State private var showHint = false
    @Namespace private var rotorNamespace

    let text: String
    let title: String
    let initialSettings: LiveReaderSettings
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
    @AppStorage("hapticTicks") private var hapticTicks = true
    @State private var showShareSentence = false
    private var listeningMode: ListeningMode {
        ListeningMode(rawValue: listeningModeRaw) ?? .focus
    }
    @State private var settings: LiveReaderSettings
    @State private var showSettings = false
    @State private var showAppearance = false
    @State private var showContents = false
    @State private var contentsTab: ContentsTab = .contents
    @State private var followPlayback = true
    @State private var scrubPreviewIndex: Int?
    @State private var saved = false

    // Search in text
    @State private var showSearch = false
    @State private var searchQuery = ""
    @State private var searchMatches: [ReaderSearchMatch] = []
    @State private var currentMatchOrdinal: Int?
    @FocusState private var searchFieldFocused: Bool
    @State private var scrollRequest: Int?

    // Contents / bookmarks
    @State private var chapters: [ReaderChapter] = []
    @State private var bookmarkStore = ReaderBookmarkStore()
    private let documentID: String

    // Pronunciation editing (reader settings)
    @State private var newPronunciationWord = ""
    @State private var newPronunciationSpoken = ""
    @State private var pronunciationNotice: String?

    enum ContentsTab: String, CaseIterable, Identifiable {
        case contents = "Contents"
        case bookmarks = "Bookmarks"
        case search = "Search"
        var id: String { rawValue }
    }

    init(text: String, title: String, initialSettings: LiveReaderSettings,
         onSave: ((URL) -> Void)? = nil) {
        self.text = text
        self.title = title
        self.initialSettings = initialSettings
        self.onSave = onSave
        _settings = State(initialValue: initialSettings)
        documentID = ReaderBookmarkStore.documentID(title: title, text: text)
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
        .system(size: renderedFontSize, design: appearance.fontDesign.swiftUIDesign)
    }
    private var sepiaText: Color { Color(red: 0.25, green: 0.18, blue: 0.12) }
    private var bookmarks: [ReaderBookmark] { bookmarkStore.bookmarks(for: documentID) }
    private var bookmarkedIndices: Set<Int> { Set(bookmarks.map(\.sentenceIndex)) }
    private var chapterBySentence: [Int: ReaderChapter] {
        Dictionary(chapters.map { ($0.sentenceIndex, $0) }, uniquingKeysWith: { first, _ in first })
    }
    private let rates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0, 4.0]

    var body: some View {
        GeometryReader { geo in
            readerRoot(height: geo.size.height)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
        }
        .preferredColorScheme(appearance.theme.forcedColorScheme)
        .accessibilityAction(.magicTap) {
            reader.togglePlayPause()
            AccessibilityAnnouncer.announce(reader.isPlaying ? "Playing" : "Paused")
        }
        .accessibilityAction(.escape) { dismiss() }
        .onAppear { handleAppear() }
        .onDisappear {
            // Minimise, not stop: playback continues in the mini-player
            // and lock-screen commands stay routed to this reader.
        }
        .onChange(of: searchQuery) { _, _ in recomputeSearchMatches() }
        .onChange(of: reader.currentIndex) { _, index in
            handleCurrentIndexChange(index)
        }
        .onChange(of: reader.isFinished) { _, finished in
            if finished { appState.clearLastDocument() }
        }
        .onChange(of: reader.isPlaying) { _, playing in
            if playing { scheduleChromeFade() } else { showChrome() }
        }
        .sheet(isPresented: $showSettings) {
            settingsSheet
                .presentationDetents([.large, .medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showAppearance) {
            appearanceSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showShareSentence) {
            shareSentenceSheet
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showContents) {
            contentsSheet
                .presentationDetents([.medium, .large])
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
            bottomControls
        }
    }

    @ViewBuilder
    private var readerBackground: some View {
        if isSepia {
            Color(red: 0.96, green: 0.91, blue: 0.82).ignoresSafeArea()
        } else {
            AppBackground()
        }
    }

    private func readerTextColumn(height: CGFloat) -> some View {
        VStack(spacing: 0) {
            header
                .opacity(chromeVisible ? 1 : 0)
                .allowsHitTesting(chromeVisible)
            // Text gets 82-88% of the height; dock floats over the rest.
            readerText(height: height)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func readerText(height: CGFloat) -> some View {
        if reader.sentences.isEmpty {
            emptyState.frame(height: height * 0.86)
        } else {
            sentenceList.frame(height: height * 0.86)
        }
    }

    private var bottomControls: some View {
        VStack(spacing: 8) {
            if showHint && !hintSeen { hintPill }
            if !followPlayback && chromeVisible { followPill }
            if showSearch { searchBar }
            dock
                .opacity(chromeVisible ? 1 : 0)
                .allowsHitTesting(chromeVisible)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        // Scoped to the pills they animate (hint / follow transitions);
        // these were previously chained onto `zeroChromeOverlay`,
        // whose subtree contains neither pill.
        .animation(reduceMotion ? nil : .spring(duration: 0.35), value: followPlayback)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: showHint)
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
            if !chromeVisible {
                ZeroChromeOverlay(
                    playedFraction: reader.playedFraction,
                    onShowControls: { showChrome() }
                )
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: chromeVisible)
    }

    private func handleAppear() {
        let isNewSession = reader.sentences.isEmpty || reader.isFinished
            || reader.sessionText != text
        if isNewSession {
            appState.player.stop()
            appState.liveStream.stop()
            reader.start(text: text, title: title, settings: settings, engine: appState.engine)
            if appState.liveReaderResumeSentence > 0 {
                reader.seek(toSentence: min(appState.liveReaderResumeSentence,
                                             max(0, reader.sentences.count - 1)),
                            autoplay: !appState.liveReaderResumePaused)
            }
            if appState.liveReaderResumePaused {
                reader.pause()
            }
            appState.liveReaderResumeSentence = 0
            appState.liveReaderResumePaused = false
        }
        chapters = ReaderContents.chapters(
            text: text, sentences: reader.sentences.map(\.text))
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
        // the onAppear transaction.
        // Listening mode is applied only when the user picks it in
        // settings; applying on appear mutated AppStorage + appearance
        // during presentation.
        if reader.isPlaying { scheduleChromeFade() }
        appState.markResumeAppeared()
    }

    private func handleCurrentIndexChange(_ index: Int) {
        appState.persistLastDocument(sentence: index)
        if hapticTicks && reader.isPlaying {
            #if canImport(UIKit)
            UISelectionFeedbackGenerator().selectionChanged()
            #endif
        }
    }

    private var header: some View {
        HStack(spacing: 4) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.down")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .background(Theme.surfaceColor, in: Circle())
                    .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 0.75))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Minimise reader")
            .accessibilityHint("Playback continues in the mini-player")

            // Ambient cover tile tinted from the document title.
            Text(String(title.prefix(1)).uppercased())
                .font(.system(.headline, design: .serif).weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(Theme.coverGradient(seed: title),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.75))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Theme.headlineFont)
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 5) {
                    if reader.isBuffering { ProgressView().controlSize(.mini) }
                    Text(statusLine)
                }
                .font(.caption)
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            Button { followPlayback.toggle() } label: {
                Image(systemName: followPlayback
                      ? "text.line.first.and.arrowtriangle.forward" : "hand.tap")
                    .foregroundStyle(followPlayback ? Theme.accentColor : Theme.textSecondary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(followPlayback ? "Following playback" : "Free scroll")
            .accessibilityHint("Toggles whether the text scrolls with playback")
            .accessibilityValue(followPlayback ? "On" : "Off")
            if reader.allGenerated, let onSave {
                Button(saved ? "Saved" : "Save") {
                    if let fileURL = reader.assembledWAVFileURL() {
                        onSave(fileURL)
                        saved = true
                    }
                }
                .disabled(saved)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(saved ? Theme.textSecondary : Theme.accentColor)
                .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
            }
            Menu {
                Button { showAppearance = true } label: {
                    Label("Appearance", systemImage: "textformat.size")
                }
                Button {
                    contentsTab = .contents
                    showContents = true
                } label: {
                    Label("Contents & bookmarks", systemImage: "list.bullet")
                }
                Divider()
                Button(role: .destructive) {
                    reader.stop()
                    appState.player.readerRemoteHandler = nil
                    dismiss()
                } label: {
                    Label("Stop and close", systemImage: "xmark.circle")
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.textPrimary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Reader options")
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    private var statusLine: String {
        if let error = reader.errorMessage { return error }
        if reader.isFinished { return "Finished · \(reader.sentences.count) sentences" }
        if reader.isBuffering {
            return "Generating sentence \(reader.currentIndex + 1) of \(reader.sentences.count)…"
        }
        var line = "Sentence \(reader.currentIndex + 1) of \(reader.sentences.count) · \(reader.generatedCount) generated"
        if reader.sleepStopAtSentence != nil {
            line += " · Sleep at chapter end"
        }
        return line
    }

    /// Original paragraphs, preserved: sentences flow inline inside their
    /// paragraph (no per-sentence chunk blocks); the spoken sentence is
    /// highlighted inline and each sentence is a tappable link.
    private var paragraphs: [(index: Int, sentences: [LiveReaderPlayer.Sentence])] {
        Dictionary(grouping: reader.sentences, by: \.paragraphIndex)
            .sorted { $0.key < $1.key }
            .map { (index: $0.key, sentences: $0.value) }
    }

    private var sentenceList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(paragraphs, id: \.index) { paragraph in
                        paragraphView(paragraph.sentences)
                            .id(paragraph.index)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 12)
                .padding(.bottom, 140)
            }
            .simultaneousGesture(TapGesture().onEnded {
                if !chromeVisible { showChrome() }
            })
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "pocketvoice-sentence",
                      let id = Int(url.host ?? "") else { return .systemAction }
                haptic(); hintSeen = true; showHint = false
                reader.seek(toSentence: id)
                return .handled
            })
            .onChange(of: reader.currentIndex) { _, index in
                guard followPlayback,
                      reader.sentences.indices.contains(index) else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
                    proxy.scrollTo(reader.sentences[index].paragraphIndex, anchor: .center)
                }
            }
            .onChange(of: scrollRequest) { _, target in
                guard let target, reader.sentences.indices.contains(target) else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.35)) {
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

    private func paragraphView(_ sentences: [LiveReaderPlayer.Sentence]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(sentences) { sentence in
                if let chapter = chapterBySentence[sentence.id] {
                    Text(chapter.title)
                        .font(.caption.weight(.bold))
                        .textCase(.uppercase)
                        .foregroundStyle(Theme.textSecondary)
                        .accessibilityHidden(true)
                }
            }
            Text(paragraphAttributed(sentences))
                .font(sentences.first?.blockKind == .heading
                      ? readerFont.weight(.bold) : readerFont)
                .lineSpacing(appearance.lineSpacing(forRenderedSize: renderedFontSize))
                .tracking(0.2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .tint(.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, sentences.first?.blockKind == .listItem
                 || sentences.first?.blockKind == .quote ? 18 : 0)
        .padding(.top, sentences.first?.blockKind == .heading ? 10 : 0)
        .contextMenu {
            if reader.sentences.indices.contains(reader.currentIndex) {
                let current = reader.sentences[reader.currentIndex]
                Button {
                    toggleBookmark(current)
                } label: {
                    Label(bookmarkedIndices.contains(current.id) ? "Remove bookmark" : "Bookmark current sentence",
                          systemImage: bookmarkedIndices.contains(current.id) ? "bookmark.slash" : "bookmark")
                }
            }
        }
    }

    /// One flowing paragraph: sentence ranges carry tap links, played
    /// dimming, inline current-sentence highlight, word karaoke, and
    /// search-match highlighting.
    private func paragraphAttributed(_ sentences: [LiveReaderPlayer.Sentence]) -> AttributedString {
        var result = AttributedString()
        if sentences.first?.blockKind == .listItem {
            result += AttributedString("•  ")
        }
        for (offset, sentence) in sentences.enumerated() {
            if offset > 0 { result += AttributedString(" ") }
            let isCurrent = sentence.id == reader.currentIndex && !reader.isFinished
            let isPlayed = sentence.id < reader.currentIndex || reader.isFinished
            var piece = AttributedString(sentence.text)
            let full = piece.startIndex..<piece.endIndex
            piece[full].link = URL(string: "pocketvoice-sentence://\(sentence.id)")
            piece[full].foregroundColor = sentenceForeground(isCurrent: isCurrent, isPlayed: isPlayed)
            if isCurrent && appearance.highlightMode != .off {
                piece[full].backgroundColor = Theme.highlightColor.opacity(0.5)
            }
            if bookmarkedIndices.contains(sentence.id) {
                piece[full].underlineStyle = .single
            }
            for match in searchMatches where match.sentenceIndex == sentence.id {
                if let range = attributedRange(in: piece, text: sentence.text,
                                               startOffset: match.startOffset, endOffset: match.endOffset) {
                    piece[range].backgroundColor = currentMatchOrdinal == match.id
                        ? Theme.accentColor.opacity(0.55)
                        : Theme.accentColor.opacity(0.22)
                }
            }
            if isCurrent && appearance.highlightMode == .word {
                let words = sentence.text.split(separator: " ", omittingEmptySubsequences: false)
                let totalChars = max(1, sentence.text.count)
                var cursor = 0
                for word in words {
                    let start = cursor
                    let end = cursor + word.count
                    cursor = end + 1
                    let fraction = reader.currentSentenceFraction
                    if fraction >= Double(start) / Double(totalChars),
                       fraction < Double(end) / Double(totalChars) + 0.02,
                       let range = attributedRange(in: piece, text: sentence.text,
                                                   startOffset: start, endOffset: end) {
                        piece[range].backgroundColor = accent.opacity(0.28)
                        piece[range].font = readerFont.weight(.semibold)
                        if !reduceMotion {
                            // Karaoke bounce: the spoken word lifts as
                            // it is read (Reduce Motion disables it).
                            let wordProgress = (fraction - Double(start) / Double(totalChars))
                                / max(0.01, Double(end - start) / Double(totalChars))
                            piece[range].baselineOffset =
                                CGFloat(sin(min(1, max(0, wordProgress)) * .pi) * 2.5)
                        }
                        break
                    }
                }
            }
            result += piece
        }
        return result
    }

    private func sentenceForeground(isCurrent: Bool, isPlayed: Bool) -> Color {
        if isSepia {
            if isCurrent { return sepiaText }
            return sepiaText.opacity(isPlayed && appearance.dimPlayedSentences ? 0.55 : 0.85)
        }
        if isCurrent { return Theme.textPrimary }
        if isPlayed {
            return appearance.dimPlayedSentences
                ? Theme.textSecondary
                : Theme.textPrimary.opacity(0.9)
        }
        return Theme.textPrimary.opacity(0.82)
    }

    private func sentenceAccessibilityLabel(
        _ sentence: LiveReaderPlayer.Sentence,
        chapter: ReaderChapter?,
        isBookmarked: Bool,
        matchCount: Int
    ) -> String {
        var label = "Sentence \(sentence.id + 1) of \(reader.sentences.count)."
        if let chapter { label += " Chapter: \(chapter.title)." }
        if isBookmarked { label += " Bookmarked." }
        if matchCount > 0 {
            label += " \(matchCount) search \(matchCount == 1 ? "match" : "matches")."
        }
        label += " \(sentence.text)"
        return label
    }

    private func toggleBookmark(_ sentence: LiveReaderPlayer.Sentence) {
        haptic()
        let added = bookmarkStore.toggle(
            documentID: documentID, sentenceIndex: sentence.id, snippet: sentence.text)
        AccessibilityAnnouncer.announce(
            added ? "Bookmarked sentence \(sentence.id + 1)"
                  : "Bookmark removed from sentence \(sentence.id + 1)")
    }

    private func attributedRange(
        in attributed: AttributedString,
        text: String,
        startOffset: Int,
        endOffset: Int
    ) -> Range<AttributedString.Index>? {
        guard startOffset >= 0, endOffset > startOffset, endOffset <= text.count,
              let start = text.index(text.startIndex, offsetBy: startOffset, limitedBy: text.endIndex),
              let end = text.index(text.startIndex, offsetBy: endOffset, limitedBy: text.endIndex)
        else { return nil }
        return Range(start..<end, in: attributed)
    }

    private var hintPill: some View {
        Label("Tap any sentence to play from there", systemImage: "hand.tap.fill")
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(Theme.elevatedColor, in: Capsule())
            .foregroundStyle(Theme.textPrimary)
            .shadow(radius: 8, y: 3)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .onTapGesture { hintSeen = true; showHint = false }
    }
    private var followPill: some View {
        Button { haptic(); followPlayback = true } label: {
            Label("Return to playing sentence", systemImage: "arrow.down.to.line")
                .font(.footnote.weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Theme.textPrimary, in: Capsule())
                .foregroundStyle(Theme.backgroundColor)
                .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }
    private var emptyState: some View {
        ContentUnavailableView("Nothing to read", systemImage: "text.book.closed",
            description: Text(reader.isBuffering ? "Preparing your text…" : "Add some text and tap Generate."))
    }
    private func showChrome() {
        chromeTask?.cancel()
        chromeTask = nil
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
            chromeVisible = true
        }
        if reader.isPlaying { scheduleChromeFade() }
        appState.markResumeAppeared()
    }

    private func scheduleChromeFade() {
        chromeTask?.cancel()
        chromeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, reader.isPlaying,
                  !showSettings, !showAppearance, !showContents, !showSearch,
                  scrubPreviewIndex == nil else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.4)) {
                chromeVisible = false
            }
        }
    }

    private func applyListeningMode(_ mode: ListeningMode, announce: Bool = true) {
        listeningModeRaw = mode.rawValue
        followPlayback = true
        switch mode {
        case .focus:
            appearance.highlightMode = .word
            appearance.dimPlayedSentences = true
            showChrome()
        case .flow:
            appearance.highlightMode = .sentence
            appearance.dimPlayedSentences = true
            if reader.isPlaying { scheduleChromeFade() }
        case .sleep:
            appearance.highlightMode = .sentence
            appearance.dimPlayedSentences = true
            reader.setSleepTimer(minutes: 15)
            if reader.isPlaying { scheduleChromeFade() }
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
        var rate = listeningMode.suggestedRate
        if averageChars > 180 { rate -= 0.15 }
        else if averageChars > 130 { rate -= 0.05 }
        else if averageChars < 70 { rate += 0.1 }
        return min(2.0, max(0.75, (rate * 20).rounded() / 20))
    }

    private func haptic() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    // MARK: - Floating dock

    /// Slim dock: scrubber + one transport row. Contents, search,
    /// appearance, bookmark and sleep live in the overflow menu.
    private var dock: some View {
        VStack(spacing: 6) {
            scrubber
            HStack(spacing: 4) {
                Button { haptic(); reader.previous() } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Previous sentence")

                Button { haptic(); reader.togglePlayPause() } label: {
                    ZStack {
                        Circle().fill(Theme.textPrimary).frame(width: 52, height: 52)
                        if reader.isBuffering {
                            ProgressView().tint(Theme.backgroundColor)
                        } else {
                            Image(systemName: reader.isPlaying ? "pause.fill" : "play.fill")
                                .font(.title2)
                                .foregroundStyle(Theme.backgroundColor)
                        }
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel(reader.isPlaying ? "Pause" : "Play")
                .accessibilityHint("Magic tap also toggles playback")
                .accessibilityAction(named: Text("Next sentence")) { reader.next() }
                .accessibilityAction(named: Text("Previous sentence")) { reader.previous() }
                .accessibilityAction(named: Text("Bookmark current sentence")) {
                    if reader.sentences.indices.contains(reader.currentIndex) {
                        toggleBookmark(reader.sentences[reader.currentIndex])
                    }
                }

                Button { haptic(); reader.next() } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Next sentence")

                Spacer(minLength: 0)

                Menu {
                    ForEach(rates, id: \.self) { rate in
                        Button { reader.playbackRate = rate } label: {
                            if reader.playbackRate == rate {
                                Label(PocketFormatters.speed(rate), systemImage: "checkmark")
                            } else {
                                Text(PocketFormatters.speed(rate))
                            }
                        }
                    }
                } label: {
                    Text(PocketFormatters.speed(reader.playbackRate))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary)
                        .frame(minWidth: 38, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Playback speed, applies immediately")
                .accessibilityValue(PocketFormatters.speed(reader.playbackRate))

                Button { haptic(); showSettings = true } label: {
                    HStack(spacing: 6) {
                        VoiceAvatar(name: settings.voice.name, size: 24,
                                    isCloned: settings.voice.isCloned)
                        Text(settings.voice.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 56)
                        Image(systemName: "chevron.up")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(.horizontal, 10)
                    .frame(minHeight: Theme.minTouchTarget)
                    .background(Theme.elevatedColor, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Voice and settings. Changes apply from sentence \(reader.appliesFromIndex + 1)")
                .accessibilityHint("Includes sleep timer and pronunciation dictionary")

                overflowMenu
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(Theme.elevatedColor,
                    in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 28, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.10), radius: 16, x: 0, y: 8)
    }

    private var overflowMenu: some View {
        Menu {
            ForEach(ListeningMode.allCases) { mode in
                    Button { applyListeningMode(mode) } label: {
                        if listeningMode == mode {
                            Label(mode.title, systemImage: "checkmark")
                        } else {
                            Label(mode.title, systemImage: mode.systemImage)
                        }
                    }
            }
            Divider()
            Button { showShareSentence = true } label: {
                Label("Share current sentence", systemImage: "square.and.arrow.up")
            }
            Button {
                hapticTicks.toggle()
            } label: {
                Label(hapticTicks ? "Haptic ticks on" : "Haptic ticks off",
                      systemImage: hapticTicks ? "checkmark" : "iphone.radiowaves.left.and.right")
            }
            Divider()
            Button {
                contentsTab = .contents
                showContents = true
            } label: { Label("Contents & bookmarks", systemImage: "list.bullet") }
            Button {
                showSearch.toggle()
                if showSearch { searchFieldFocused = true }
            } label: {
                Label(showSearch ? "Hide search" : "Search in text", systemImage: "magnifyingglass")
            }
            Button { showAppearance = true } label: {
                Label("Appearance", systemImage: "textformat.size")
            }
            Button {
                if reader.sentences.indices.contains(reader.currentIndex) {
                    toggleBookmark(reader.sentences[reader.currentIndex])
                }
            } label: {
                Label(bookmarkedIndices.contains(reader.currentIndex)
                      ? "Remove bookmark" : "Bookmark sentence",
                      systemImage: bookmarkedIndices.contains(reader.currentIndex)
                      ? "bookmark.fill" : "bookmark")
            }
            Divider()
            sleepMenu
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(reader.isSleepTimerActive ? Theme.accentColor : Theme.textPrimary)
                .frame(width: 38, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("More reader options")
        .accessibilityValue(reader.isSleepTimerActive ? "Sleep timer on" : "")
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
        if let ends = reader.sleepTimerEndsAt {
            return PocketFormatters.time(max(0, ends.timeIntervalSince(now)))
        }
        if reader.sleepStopAtSentence != nil { return "Chapter" }
        return "Sleep"
    }

    private var sleepAccessibilityValue: String {
        if let ends = reader.sleepTimerEndsAt {
            let remaining = max(0, ends.timeIntervalSinceNow)
            return "On, \(PocketFormatters.time(remaining)) remaining"
        }
        if reader.sleepStopAtSentence != nil { return "On, until end of chapter" }
        return "Off"
    }

    // MARK: - Search bar

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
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
                .foregroundStyle(.secondary)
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
            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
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

    private func recomputeSearchMatches() {
        searchMatches = ReaderSearch.matches(
            query: searchQuery, sentences: reader.sentences.map(\.text))
        if let currentMatchOrdinal, currentMatchOrdinal >= searchMatches.count {
            self.currentMatchOrdinal = nil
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
        haptic()
        followPlayback = true
        reader.seekPreservingPlayState(toSentence: match.sentenceIndex)
        scrollRequest = match.sentenceIndex
        AccessibilityAnnouncer.announce(
            "Match \(ordinal + 1) of \(searchMatches.count), sentence \(match.sentenceIndex + 1)")
    }

    /// Three zones: played (accent), generated-but-unplayed (accent 35%),
    /// ungenerated (grey). Dragging snaps to sentence boundaries; seeking
    /// beyond the frontier prioritises generation there.
    /// Fraction of total duration at a sentence boundary (document map).
    private func fraction(atSentence index: Int) -> Double {
        guard reader.totalDuration > 0, index > 0 else { return 0 }
        let elapsed = reader.sentences.indices.prefix(index)
            .reduce(0) { $0 + reader.duration(of: $1) }
        return min(1, elapsed / reader.totalDuration)
    }

    private var paragraphStartIndices: [Int] {
        var seen = Set<Int>()
        return reader.sentences.compactMap { sentence in
            seen.insert(sentence.paragraphIndex).inserted ? sentence.id : nil
        }
    }

    private var scrubber: some View {
        VStack(spacing: 4) {
            if let preview = scrubPreviewIndex, reader.sentences.indices.contains(preview) {
                // Document-map preview: where you will land.
                VStack(alignment: .leading, spacing: 1) {
                    Text(chapters.last(where: { $0.sentenceIndex <= preview })?.title
                         ?? "Sentence \(preview + 1) of \(reader.sentences.count)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.accentColor)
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
                .transition(.opacity)
                .accessibilityHidden(true)
            }
            GeometryReader { geo in
                let width = geo.size.width
                let played = reader.playedFraction
                let generated = max(played, reader.generatedFraction)
                let previewFraction = scrubPreviewIndex.map { idx in
                    reader.totalDuration > 0
                        ? reader.sentences.indices.prefix(idx).reduce(0) { $0 + reader.duration(of: $1) } / reader.totalDuration
                        : 0
                }
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.hairline)
                    // Document map: paragraph ticks, taller chapter ticks.
                    ForEach(paragraphStartIndices, id: \.self) { index in
                        Rectangle()
                            .fill(Theme.textHint.opacity(0.7))
                            .frame(width: 1.5, height: 8)
                            .offset(x: width * CGFloat(fraction(atSentence: index)))
                    }
                    ForEach(chapters) { chapter in
                        Rectangle()
                            .fill(Theme.textPrimary)
                            .frame(width: 2, height: 12)
                            .offset(x: width * CGFloat(fraction(atSentence: chapter.sentenceIndex)))
                    }
                    Capsule().fill(accent.opacity(0.35))
                        .frame(width: width * generated)
                    Capsule().fill(accent)
                        .frame(width: width * played)
                    Circle()
                        .fill(Color.white)
                        .shadow(radius: 2)
                        .frame(width: 16, height: 16)
                        .offset(x: max(0, min(width - 16, width * (previewFraction ?? played) - 8)))
                }
                .frame(height: scrubPreviewIndex == nil ? 4 : 8)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: scrubPreviewIndex == nil)
                .contentShape(Rectangle().inset(by: -12))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let fraction = min(1, max(0, value.location.x / max(1, width)))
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
                                reader.seek(toSentence: target)
                            }
                            scrubPreviewIndex = nil
                        }
                )
            }
            .frame(height: 8)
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
                Text("−\(PocketFormatters.time(max(0, reader.totalDuration - reader.elapsedDuration)))")
                    .lineLimit(1).fixedSize()
            }
            .padding(.horizontal, 2)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(Theme.secondaryText(for: colorScheme))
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
        let cardText = "\u{201C}\(sentence)\u{201D}\n— \(title), via PocketVoice"
        return NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Card(style: .hero, padding: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 10) {
                            Text(String(title.prefix(1)).uppercased())
                                .font(.system(.headline, design: .serif).weight(.bold))
                                .foregroundStyle(.white)
                                .frame(width: 40, height: 40)
                                .background(Theme.coverGradient(seed: title),
                                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            VStack(alignment: .leading, spacing: 1) {
                                Text(title).font(Theme.headlineFont)
                                    .foregroundStyle(Theme.textPrimary).lineLimit(1)
                                Text("Sentence \(reader.currentIndex + 1) of \(reader.sentences.count) · \(settings.voice.name)")
                                    .font(.caption).foregroundStyle(Theme.textSecondary)
                            }
                        }
                        Text(sentence)
                            .font(.system(.title3, design: .serif))
                            .foregroundStyle(Theme.textPrimary)
                    }
                }
                ShareLink(item: cardText) {
                    Label("Share text card", systemImage: "text.quote")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .background(Theme.accentColor,
                                    in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                }
                .accessibilityLabel("Share current sentence as text")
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
                Spacer()
            }
            .padding(Theme.screenMargin)
            .background(Theme.backgroundColor)
            .navigationTitle("Share sentence")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showShareSentence = false }
                }
            }
        }
    }

    // MARK: - Settings half-sheet

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("Listening mode") {
                    Picker("Mode", selection: Binding(
                        get: { listeningMode },
                        set: { applyListeningMode($0) }
                    )) {
                        ForEach(ListeningMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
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
                            .foregroundStyle(Theme.accentColor)
                            .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Theme.accentColor)
                                .accessibilityLabel("Suggested speed applied")
                        }
                    }
                }
                Section {
                    Label(
                        "Applies from sentence \(min(reader.sentences.count, reader.appliesFromIndex + 1)) — the current sentence keeps playing uninterrupted.",
                        systemImage: "arrow.turn.down.right"
                    )
                    .font(.subheadline)
                    .foregroundStyle(accent)
                }
                Section {
                    VoicePickerGrid(
                        selected: settings.voice,
                        onSelect: { voice in
                            // One tap: applies from the next unplayed
                            // sentence, sheet closes, playback resumes.
                            settings.voice = voice
                            appState.select(voice)
                            reader.applySettings(settings)
                            showSettings = false
                            if wasPlayingBeforeVoicePreview {
                                wasPlayingBeforeVoicePreview = false
                                reader.resume()
                            }
                        },
                        onAddCustom: {
                            showSettings = false
                            dismiss()
                            appState.selectedTab = .clone
                        },
                        onPreviewStart: {
                            if reader.isPlaying {
                                wasPlayingBeforeVoicePreview = true
                                reader.pause()
                            }
                        }
                    )
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    .listRowBackground(Color.clear)
                }
                Section("Delivery") {
                    Picker("Expressiveness", selection: Binding(
                        get: { settings.expressiveness },
                        set: { settings.expressiveness = $0; reader.applySettings(settings) }
                    )) {
                        ForEach(TTSEngine.Expressiveness.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    Toggle("Dialogue mode (two voices)", isOn: Binding(
                        get: { settings.dialogue },
                        set: { settings.dialogue = $0; reader.applySettings(settings) }
                    ))
                }
                Section("Generation speed & pitch") {
                    HStack {
                        Text("Speed")
                        Slider(value: Binding(
                            get: { settings.controls.speed },
                            set: { settings.controls.speed = $0 }
                        ), in: 0.5...2, step: 0.05) { editing in
                            if !editing { reader.applySettings(settings) }
                        }
                        Text(PocketFormatters.speed(Float(settings.controls.speed)))
                            .font(.caption.monospacedDigit())
                            .frame(width: 48, alignment: .trailing)
                    }
                    HStack {
                        Text("Pitch")
                        Slider(value: Binding(
                            get: { settings.controls.pitchSemitones },
                            set: { settings.controls.pitchSemitones = $0 }
                        ), in: -6...6, step: 1) { editing in
                            if !editing { reader.applySettings(settings) }
                        }
                        Text(settings.controls.pitchSemitones == 0
                             ? "Normal"
                             : String(format: "%+.0f st", settings.controls.pitchSemitones))
                            .font(.caption.monospacedDigit())
                            .frame(width: 48, alignment: .trailing)
                    }
                    Text("Generation speed/pitch reshape unplayed sentences. Dock playback speed is instant and separate.")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                }
                Section("Sleep timer") {
                    HStack {
                        Label("Sleep timer", systemImage: "moon.zzz.fill")
                        Spacer()
                        Text(sleepAccessibilityValue)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    ForEach([5, 10, 15, 30, 45, 60], id: \.self) { minutes in
                        Button("\(minutes) minutes") {
                            reader.setSleepTimer(minutes: minutes)
                            AccessibilityAnnouncer.announce("Sleep timer set for \(minutes) minutes")
                        }
                    }
                    Button("End of chapter") {
                        let target = ReaderContents.nextChapterStart(
                            after: reader.currentIndex, chapters: chapters)
                            ?? reader.sentences.count
                        reader.setSleepTimer(stopAtSentence: target)
                        AccessibilityAnnouncer.announce("Sleep timer set for end of chapter")
                    }
                    if reader.isSleepTimerActive {
                        Button("Turn sleep timer off", role: .destructive) {
                            reader.cancelSleepTimer()
                            AccessibilityAnnouncer.announce("Sleep timer off")
                        }
                    }
                    Text("Volume fades over the last 30 seconds, then playback pauses.")
                        .font(.caption)
                        .foregroundStyle(Theme.secondaryText(for: colorScheme))
                }
                pronunciationSection
            }
            .navigationTitle("Voice & settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        showSettings = false
                        if wasPlayingBeforeVoicePreview {
                            wasPlayingBeforeVoicePreview = false
                            reader.resume()
                        }
                    }
                }
            }
        }
    }

    // MARK: - Pronunciation dictionary (reader settings)

    private var pronunciationSection: some View {
        Section("Pronunciation dictionary") {
            Text("Custom spoken spellings. Editing a word regenerates only the unplayed sentences that contain it — playback is never interrupted.")
                .font(.caption)
                .foregroundStyle(Theme.secondaryText(for: colorScheme))
            ForEach(appState.pronunciationStore.entries) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(entry.word).font(.subheadline.weight(.semibold))
                        Text("sounds like \u{201C}\(entry.spoken)\u{201D}")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        deletePronunciation(entry)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .accessibilityLabel("Delete pronunciation for \(entry.word)")
                }
            }
            TextField("Word or name", text: $newPronunciationWord)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityLabel("Word or name")
            TextField("Sounds like", text: $newPronunciationSpoken)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .onSubmit { addPronunciation() }
                .accessibilityLabel("Sounds like")
            Button("Add pronunciation") { addPronunciation() }
                .disabled(newPronunciationWord.trimmingCharacters(in: .whitespaces).isEmpty
                          || newPronunciationSpoken.trimmingCharacters(in: .whitespaces).isEmpty)
            if let pronunciationNotice {
                Label(pronunciationNotice, systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(accent)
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
        let affected = reader.invalidateUnplayedSentences(containingWords: [word])
        pronunciationNotice = affected.isEmpty
            ? "\u{201C}\(word)\u{201D} saved. No unplayed sentences contain it."
            : "\u{201C}\(word)\u{201D} saved. Regenerating \(affected.count) unplayed \(affected.count == 1 ? "sentence" : "sentences") containing it."
        AccessibilityAnnouncer.announce(pronunciationNotice ?? "")
        newPronunciationWord = ""
        newPronunciationSpoken = ""
    }

    private func deletePronunciation(_ entry: PronunciationEntry) {
        appState.pronunciationStore.delete(entry)
        let affected = reader.invalidateUnplayedSentences(containingWords: [entry.word])
        pronunciationNotice = affected.isEmpty
            ? "Removed \u{201C}\(entry.word)\u{201D}. No unplayed sentences contain it."
            : "Removed \u{201C}\(entry.word)\u{201D}. Regenerating \(affected.count) unplayed \(affected.count == 1 ? "sentence" : "sentences") containing it."
        AccessibilityAnnouncer.announce(pronunciationNotice ?? "")
    }

    // MARK: - Appearance sheet (persisted)

    private var appearanceSheet: some View {
        NavigationStack {
            Form {
                Section("Preview") {
                    Text(reader.sentences.indices.contains(reader.currentIndex)
                         ? reader.sentences[reader.currentIndex].text
                         : "The quick brown fox jumps over the lazy dog.")
                        .font(readerFont)
                        .lineSpacing(appearance.lineSpacing(forRenderedSize: renderedFontSize))
                        .foregroundStyle(isSepia ? sepiaText : Color.primary)
                        .listRowBackground(isSepia
                            ? Color(red: 0.96, green: 0.91, blue: 0.82)
                            : Color.clear)
                }
                Section("Text") {
                    HStack {
                        Text("Font size")
                        Slider(value: $appearance.fontSize, in: 16...30, step: 1)
                            .accessibilityLabel("Font size")
                            .accessibilityValue("\(Int(appearance.fontSize)) points")
                        Text("\(Int(appearance.fontSize))")
                            .font(.caption.monospacedDigit())
                            .frame(width: 28, alignment: .trailing)
                    }
                    HStack {
                        Text("Line spacing")
                        Slider(value: $appearance.lineSpacingFactor, in: 1.1...2.0, step: 0.02)
                            .accessibilityLabel("Line spacing")
                            .accessibilityValue(String(format: "%.2f", appearance.lineSpacingFactor))
                        Text(String(format: "%.2f", appearance.lineSpacingFactor))
                            .font(.caption.monospacedDigit())
                            .frame(width: 36, alignment: .trailing)
                    }
                    Picker("Font", selection: $appearance.fontDesign) {
                        ForEach(ReaderAppearance.FontDesign.allCases) { design in
                            Text(design.title).tag(design)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Font design")
                }
                Section("Theme & highlighting") {
                    Picker("Theme", selection: $appearance.theme) {
                        ForEach(ReaderAppearance.ReaderTheme.allCases) { theme in
                            Text(theme.title).tag(theme)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Reader theme")
                    Picker("Highlight", selection: $appearance.highlightMode) {
                        ForEach(ReaderAppearance.HighlightMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("Highlight mode")
                    Toggle("Dim played sentences", isOn: $appearance.dimPlayedSentences)
                        .accessibilityHint("Played sentences appear fainter than upcoming ones")
                }
                Section {
                    Button("Reset appearance") {
                        appearance = ReaderAppearance()
                        AccessibilityAnnouncer.announce("Appearance reset")
                    }
                }
            }
            .navigationTitle("Appearance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showAppearance = false }
                }
            }
        }
        .preferredColorScheme(appearance.theme.forcedColorScheme)
    }

    // MARK: - Contents | Bookmarks | Search sheet

    private var contentsSheet: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Section", selection: $contentsTab) {
                    ForEach(ContentsTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .accessibilityLabel("Contents, bookmarks or search")

                switch contentsTab {
                case .contents:
                    contentsList
                case .bookmarks:
                    bookmarksList
                case .search:
                    contentsSearchList
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showContents = false }
                }
            }
        }
    }

    private func jumpAndDismiss(toSentence index: Int, announcement: String) {
        haptic()
        followPlayback = true
        reader.seekPreservingPlayState(toSentence: index)
        scrollRequest = index
        showContents = false
        AccessibilityAnnouncer.announce(announcement)
    }

    private var contentsList: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                chapterCard(title: "Beginning", sentenceIndex: 0, isFirst: true)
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
                    .foregroundStyle(.white)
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
                            .font(.caption.weight(.bold)).foregroundStyle(Theme.accentColor)
                    } else if isPlayed {
                        Text("Finished")
                            .font(.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: isPlayed ? "checkmark.circle.fill" : "play.circle")
                    .font(.title3)
                    .foregroundStyle(isCurrent ? Theme.accentColor : Theme.textSecondary)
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
                ContentUnavailableView(
                    "No bookmarks yet",
                    systemImage: "bookmark",
                    description: Text("Tap Bookmark in the reader dock, or use a sentence\u{2019}s custom action, to save your place. Bookmarks are kept for this document.")
                )
            } else {
                List {
                    ForEach(bookmarks) { bookmark in
                        Button {
                            jumpAndDismiss(
                                toSentence: bookmark.sentenceIndex,
                                announcement: "Bookmark, sentence \(bookmark.sentenceIndex + 1)")
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Sentence \(bookmark.sentenceIndex + 1)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(accent)
                                Text(bookmark.snippet)
                                    .font(.subheadline)
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(2)
                            }
                        }
                        .accessibilityLabel(
                            "Bookmark at sentence \(bookmark.sentenceIndex + 1). \(bookmark.snippet)")
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                bookmarkStore.remove(
                                    documentID: documentID, bookmarkID: bookmark.id)
                                AccessibilityAnnouncer.announce(
                                    "Bookmark removed from sentence \(bookmark.sentenceIndex + 1)")
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private var contentsSearchList: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search in text", text: $searchQuery)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .accessibilityLabel("Search in text")
                Text(searchCountLabel)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(searchCountAccessibilityLabel)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            if searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView(
                    "Search this document",
                    systemImage: "magnifyingglass",
                    description: Text("Matches jump to their sentence without changing whether playback is running.")
                )
            } else if searchMatches.isEmpty {
                ContentUnavailableView(
                    "No matches",
                    systemImage: "magnifyingglass",
                    description: Text("Nothing in this document matches \u{201C}\(searchQuery)\u{201D}.")
                )
            } else {
                List {
                    ForEach(searchMatches) { match in
                        Button {
                            selectMatch(ordinal: match.id)
                            showContents = false
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Match \(match.id + 1) · Sentence \(match.sentenceIndex + 1)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(currentMatchOrdinal == match.id
                                                     ? Theme.accentColor : accent)
                                if reader.sentences.indices.contains(match.sentenceIndex) {
                                    Text(reader.sentences[match.sentenceIndex].text)
                                        .font(.subheadline)
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(2)
                                }
                            }
                        }
                        .accessibilityLabel(
                            "Match \(match.id + 1) of \(searchMatches.count), sentence \(match.sentenceIndex + 1)")
                    }
                }
                .listStyle(.plain)
            }
        }
    }
}

/// Zero-chrome residue: progress hairline + one thumb-reachable button
/// to restore controls. Standalone subview (explicit inputs) so it
/// type-checks independently of `LiveReaderView.body`.
private struct ZeroChromeOverlay: View {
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
                            .frame(width: geo.size.width * CGFloat(playedFraction))
                    }
                }
                .frame(height: 3)
                .accessibilityHidden(true)
                Button { onShowControls() } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                        .background(Theme.surfaceColor.opacity(0.85), in: Circle())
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
