import SwiftUI
import UniformTypeIdentifiers

/// Saved clips for offline listening: Continue hero, bookshelf grid,
/// full list with context-menu actions, and an inline storage summary.
struct LibraryView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    enum Filter: String, CaseIterable {
        case all = "All"
        case books = "Books"
        case articles = "Articles"
        case offline = "Offline"
        case inProgress = "In progress"
        case unplayed = "Unplayed"
        case finished = "Finished"
        case favourites = "Favourites"
    }

    enum SortOrder: String, CaseIterable {
        case newest = "Newest first"
        case oldest = "Oldest first"
        case title = "Title"
        case longest = "Longest first"
    }

    /// Store mutators roll back silently on persistence failure, so
    /// callers verify stored state before claiming success (matrix
    /// storage-integrity precedence). Pure checks, unit-tested.
    static func renameVerified(clips: [LibraryClip], id: UUID, title: String) -> Bool {
        clips.first(where: { $0.id == id })?.title == title
    }
    static func deletionVerified(clips: [LibraryClip], id: UUID) -> Bool {
        !clips.contains(where: { $0.id == id })
    }
    static func collectionMoveVerified(
        clips: [LibraryClip], id: UUID, collectionID: UUID?
    ) -> Bool {
        guard let clip = clips.first(where: { $0.id == id }) else { return false }
        return clip.collectionID == collectionID
    }
    static func collectionDeletionVerified(
        collections: [LibraryCollection], id: UUID
    ) -> Bool {
        !collections.contains(where: { $0.id == id })
    }

    @State private var filter: Filter = .all
    @State private var sortOrder: SortOrder = .newest
    @State private var searchText = ""
    @State private var showSearchField = false
    @State private var clipToRename: LibraryClip?
    @State private var showClearFailedConfirm = false
    @State private var showClearFailedConfirmInSheet = false
    @State private var showClearCompletedConfirm = false
    @State private var renameText = ""
    private enum ActiveFileExport {
        case clip(LibraryClip)
        case audiobook(url: URL, title: String)
    }

    private enum ActiveLibrarySheet: String, Identifiable {
        case offlineQueue
        case collection
        var id: String { rawValue }
    }

    @State private var activeFileExport: ActiveFileExport?
    @State private var exportingBookID: UUID?
    @State private var compressingBookID: UUID?
    @State private var regeneratingID: UUID?

    private var downloadProgress: LibraryDownloadProgress? {
        appState.libraryStore.downloadProgress
    }
    @State private var clipToDelete: LibraryClip?
    @State private var clipDownloadToDelete: LibraryClip?
    @State private var collectionToDelete: LibraryCollection?
    @State private var selectedCollectionID: UUID?
    @State private var editingCollection: LibraryCollection?
    @State private var collectionNameDraft = ""
    @State private var collectionIconDraft = "folder.fill"
    @State private var collectionDomainsDraft = ""
    @State private var collectionVoiceKeyDraft = ""
    @State private var collectionRateDraft: Float? = nil
    @State private var errorMessage: String?
    @State private var bookmarkStore = ReaderBookmarkStore()
    @State private var highlightStore = ReaderHighlightStore()
    @State private var noteHits: [NoteSearchHit] = []
    @State private var noteSearchTask: Task<Void, Never>?
    @State private var lastNoteSearchClipCount = -1
    @State private var chapterSearchHits: [ChapterSearchHit] = []
    @State private var isSearchingChapters = false
    @State private var chapterSearchTask: Task<Void, Never>?
    @State private var chapterSearchGeneration = 0
    @State private var chapterSearchCompletedQuery: String?
    @State private var articleSearchHits: [ArticleSearchHit] = []
    @State private var isSearchingArticles = false
    @State private var articleSearchTask: Task<Void, Never>?
    @State private var articleSearchGeneration = 0
    @State private var articleSearchCompletedQuery: String?

    /// Search hits carry IDs + display snapshots only; the live clip is
    /// resolved at tap time so a renamed/deleted clip cannot be opened
    /// from a stale snapshot.
    private struct ChapterSearchHit: Identifiable, Sendable {
        let id = UUID()
        let clipID: UUID
        let clipTitle: String
        let chapterIndex: Int
        let chapterTitle: String
        let sentenceIndex: Int
        let snippet: String
    }

    private struct ArticleSearchHit: Identifiable, Sendable {
        let id = UUID()
        let clipID: UUID
        let clipTitle: String
        let sentenceIndex: Int
        let snippet: String
    }

    private struct NoteSearchHit: Identifiable {
        let id: String
        let clipID: UUID
        let clipTitle: String
        let isBook: Bool
        let kind: String
        let chapterIndex: Int?
        let sentenceIndex: Int
        let snippet: String
        let note: String?
    }
    @State private var noticeMessage: String?
    @State private var activeLibrarySheet: ActiveLibrarySheet?
    private struct NotesSharePayload: Identifiable {
        let id = UUID()
        let title: String
        let text: String
    }
    @State private var notesSharePayload: NotesSharePayload?
    @AppStorage(OfflineGenerationQueue.skipFrontMatterDefaultsKey) private var skipFrontMatter = true

    /// Filtered/sorted library for the current body pass, memoised
    /// by store revision + filter/sort/search/collection inputs.
    /// Download-progress ticks re-render the body without touching
    /// any of those inputs, so they no longer re-filter, re-sort
    /// and re-validate the whole library. Reference box in @State
    /// so filling it during body does not invalidate the view.
    private final class VisibleClipsCache {
        var key: String?
        var clips: [LibraryClip] = []
    }
    @State private var visibleClipsCache = VisibleClipsCache()

    private var visibleClips: [LibraryClip] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let store = appState.libraryStore
        let cacheKey = "\(store.clipsRevision)|\(store.chapterAudioRevision)|\(store.validationEpoch)|\(filter.rawValue)|\(sortOrder.rawValue)|\(selectedCollectionID?.uuidString ?? "")|\(skipFrontMatter)|\(UserDefaults.standard.string(forKey: SpeechLanguage.defaultsKey) ?? "")|\(query)"
        if visibleClipsCache.key == cacheKey {
            return visibleClipsCache.clips
        }
        // Compute-on-miss only; cache hits emit nothing.
        let perfToken = PerfSignpost.begin(
            .librarySearch, count: store.clips.count)
        defer { PerfSignpost.end(perfToken) }
        var clips = appState.libraryStore.clips
        if let selectedCollectionID {
            clips = clips.filter { $0.collectionID == selectedCollectionID }
        }
        switch filter {
        case .all: break
        case .books:
            clips = clips.filter(\.isBook)
        case .articles:
            clips = clips.filter { !$0.isBook }
        case .unplayed:
            clips = clips.filter(\.isClipUnplayed)
        case .inProgress:
            clips = clips.filter(\.isClipInProgress)
        case .offline:
            clips = clips.filter { isClipOfflineReady($0) }
        case .finished:
            clips = clips.filter(\.isClipFinished)
        case .favourites: clips = clips.filter(\.isFavourite)
        }
        if !query.isEmpty {
            clips = clips.filter { Self.matchesMetadataSearch($0, query: query) }
        }
        switch sortOrder {
        case .newest: clips.sort { $0.createdAt > $1.createdAt }
        case .oldest: clips.sort { $0.createdAt < $1.createdAt }
        case .title: clips.sort { $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending }
        case .longest: clips.sort { ($0.durationSeconds ?? 0) > ($1.durationSeconds ?? 0) }
        }
        visibleClipsCache.key = cacheKey
        visibleClipsCache.clips = clips
        return clips
    }

    /// Render-path search: metadata and chapter titles only — never a
    /// full-text scan and no disk reads, so typing/rendering stays
    /// snappy with a large library. Searching inside bodies is the
    /// explicit "Search chapters / articles" action, off the main actor.
    static func matchesMetadataSearch(_ clip: LibraryClip, query: String) -> Bool {
        if clip.displayTitle.localizedCaseInsensitiveContains(query)
            || (clip.title?.localizedCaseInsensitiveContains(query) ?? false)
            || (clip.sourceTitle?.localizedCaseInsensitiveContains(query) ?? false)
            || (clip.sourceURL?.localizedCaseInsensitiveContains(query) ?? false)
            || clip.voiceName.localizedCaseInsensitiveContains(query)
            || (clip.author?.localizedCaseInsensitiveContains(query) ?? false) {
            return true
        }
        return clip.chapters?.contains {
            $0.title.localizedCaseInsensitiveContains(query)
        } ?? false
    }

    /// Cached offline readiness / on-disk size. `fileSize(of:)` stats
    /// the filesystem; calling it per clip per render (offline filter,
    /// badges, Studio rows) is exactly the per-render scan to avoid.
    /// Invalidated by the store's chapter-audio revision + download flag.
    private final class OfflineFileCache {
        var entries: [UUID: (key: String, ready: Bool, bytes: Int64)] = [:]
    }
    @State private var offlineFileCache = OfflineFileCache()

    private func offlineFileInfo(for clip: LibraryClip) -> (ready: Bool, bytes: Int64) {
        // Narrator identity is part of the key: changing the
        // recorded/collection voice revalidates saved audio.
        let narrator = appState.libraryStore.recordedNarratorIdentity(for: clip).key
        let key = "\(appState.libraryStore.chapterAudioRevision)|\(appState.libraryStore.validationEpoch)|\(clip.isDownloaded)|\(skipFrontMatter)|\(clip.filename)|\(narrator)|\(clip.preferredLanguageRaw ?? "")|\(UserDefaults.standard.string(forKey: SpeechLanguage.defaultsKey) ?? "")"
        if let hit = offlineFileCache.entries[clip.id], hit.key == key {
            return (hit.ready, hit.bytes)
        }
        let bytes = appState.libraryStore.fileSize(of: clip) ?? 0
        // A partially downloaded book (some chapter audio on disk,
        // bytes > 0) is not offline-ready: every relevant chapter
        // must be saved (missing == 0).
        let stats = clip.isBook
            ? chapterAudioStats(for: clip, skipFrontMatter: skipFrontMatter)
            : nil
        let ready = Self.isOfflineReady(
            isBook: clip.isBook,
            // Fingerprint-validated, not the stored flag: stale
            // wrong-voice/text audio is not offline-ready.
            isDownloaded: appState.libraryStore.hasDownloadedClipAudioForExistence(clip),
            relevantChapters: stats?.relevant ?? 0,
            missingChapters: stats?.missing ?? 0,
            savedChapters: stats?.saved ?? 0)
        offlineFileCache.entries[clip.id] = (key, ready, bytes)
        return (ready, bytes)
    }

    /// Offline-ready means the whole item can play offline. For a
    /// book that is every relevant chapter saved (missing == 0 and
    /// at least one relevant/saved chapter); a partial book must
    /// not pass the Offline filter. Pure, unit-tested.
    static func isOfflineReady(
        isBook: Bool, isDownloaded: Bool,
        relevantChapters: Int, missingChapters: Int, savedChapters: Int
    ) -> Bool {
        if isBook {
            return relevantChapters > 0
                && missingChapters == 0
                && savedChapters > 0
        }
        return isDownloaded
    }

    /// Offline readiness through the memoised `offlineFileInfo`
    /// (identical result: for books it is the same chapter-stats
    /// formula, for clips the same fingerprint-validated existence
    /// check). Filter, grid/accessibility labels and Studio rows
    /// previously bypassed the cache and re-validated — full-text
    /// hash, settings tag, audio content hash — per row per render.
    private func isClipOfflineReady(_ clip: LibraryClip) -> Bool {
        offlineFileInfo(for: clip).ready
    }

    /// Per-book offline-chapter tallies. Computing these stats every
    /// relevant chapter file (two `fileExists` calls each); rows, badges
    /// and the offline studio previously recomputed them on every
    /// render. Cached per book and invalidated by the store's
    /// `chapterAudioRevision` (bumped whenever chapter audio is saved
    /// or removed), the skip-front-matter setting, and a cheap chapter
    /// fingerprint. Reference-type box in @State so filling it during
    /// body does not invalidate the view.
    private struct ChapterAudioStats {
        var missing: Int
        var saved: Int
        var relevant: Int
        var missingCharacterCount: Int
    }
    private final class ChapterStatsCache {
        var entries: [UUID: (key: String, stats: ChapterAudioStats)] = [:]
    }
    @State private var chapterStatsCache = ChapterStatsCache()

    private func chapterAudioStats(for clip: LibraryClip, skipFrontMatter skipFM: Bool) -> ChapterAudioStats {
        if clip.isBook, (clip.chapters ?? []).isEmpty {
            // No chapters to generate: matches queueableChapters == [].
            return ChapterAudioStats(missing: 0, saved: 0, relevant: 0, missingCharacterCount: 0)
        }
        guard clip.isBook, let chapters = clip.chapters, !chapters.isEmpty else {
            let downloaded = appState.libraryStore.hasDownloadedClipAudioForExistence(clip)
            return ChapterAudioStats(
                missing: downloaded ? 0 : 1,
                saved: downloaded ? 1 : 0,
                relevant: 1,
                missingCharacterCount: downloaded ? 0 : clip.text.count)
        }
        var fingerprint = Hasher()
        for chapter in chapters {
            fingerprint.combine(chapter.index)
            fingerprint.combine(chapter.needsOCR)
            fingerprint.combine(chapter.characterCount)
        }
        let narrator = appState.libraryStore.recordedNarratorIdentity(for: clip).key
        let key = "\(appState.libraryStore.chapterAudioRevision)|\(appState.libraryStore.validationEpoch)|\(skipFM)|\(fingerprint.finalize())|\(narrator)|\(clip.preferredLanguageRaw ?? "")|\(UserDefaults.standard.string(forKey: SpeechLanguage.defaultsKey) ?? "")"
        if let hit = chapterStatsCache.entries[clip.id], hit.key == key {
            return hit.stats
        }
        let relevant = appState.libraryStore.queueableChapters(for: clip, skipFrontMatter: skipFM)
        var saved = 0
        var missingCharacters = 0
        for chapter in relevant {
            if appState.libraryStore.hasDownloadedChapterAudioForExistence(clipID: clip.id, chapterIndex: chapter.index) {
                saved += 1
            } else {
                missingCharacters += max(0, chapter.characterCount)
            }
        }
        let stats = ChapterAudioStats(
            missing: relevant.count - saved,
            saved: saved,
            relevant: relevant.count,
            missingCharacterCount: missingCharacters)
        chapterStatsCache.entries[clip.id] = (key, stats)
        return stats
    }

    private func missingChapterCount(for clip: LibraryClip) -> Int {
        chapterAudioStats(for: clip, skipFrontMatter: skipFrontMatter).missing
    }

    private var undownloadedLibraryClips: [LibraryClip] {
        appState.libraryStore.clips.filter { missingChapterCount(for: $0) > 0 }
    }

    private func toggleFavouriteVerified(_ clip: LibraryClip) {
        let wasFavourite = appState.libraryStore.clip(withID: clip.id)?.isFavourite ?? clip.isFavourite
        appState.libraryStore.toggleFavourite(clip)
        if appState.libraryStore.clip(withID: clip.id)?.isFavourite == wasFavourite {
            errorMessage = "Favourite could not be saved. Try again."
        }
    }

    private func moveClip(_ clip: LibraryClip, to collectionID: UUID?) {
        appState.libraryStore.setCollection(collectionID, for: clip)
        if !Self.collectionMoveVerified(
            clips: appState.libraryStore.clips, id: clip.id, collectionID: collectionID) {
            errorMessage = "\"\(clip.displayTitle)\" could not be moved. Try again."
        }
    }

    private func enqueueOffline(_ clip: LibraryClip) {
        errorMessage = nil
        noticeMessage = nil
        let result = appState.enqueueClipDownload(clip)
        if let err = result.error {
            errorMessage = err
        } else if result.added == 0 {
            noticeMessage = "Already queued or downloaded for offline listening."
        }
    }

    private func enqueueAllOffline() {
        errorMessage = nil
        let targets = undownloadedLibraryClips
        var itemCharCounts: [Int] = []
        for clip in targets {
            if clip.isBook {
                let missingCounts = appState.libraryStore
                    .missingOfflineChapters(for: clip, skipFrontMatter: skipFrontMatter)
                    .map { max(0, $0.characterCount) }
                itemCharCounts.append(contentsOf: missingCounts)
            } else {
                let trimmed = clip.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    itemCharCounts.append(clip.text.count)
                }
            }
        }
        if !itemCharCounts.isEmpty, let freeBytes = TTSEngine.freeStorageBytes() {
            let requiredBytes = GenerationStorage.estimatedBatchQueueRequiredBytes(itemCharacterCounts: itemCharCounts)
            if freeBytes < requiredBytes {
                errorMessage = "Not enough free storage to queue everything (needs about \(requiredBytes / 1_000_000) MB free including headroom; \(freeBytes / 1_000_000) MB available)."
                return
            }
        }
        var totalAdded = 0
        for clip in targets {
            let result = appState.enqueueClipDownload(clip)
            if let err = result.error {
                errorMessage = err
                break
            }
            totalAdded += result.added
        }
        if totalAdded > 0 {
            noticeMessage = "Queued \(totalAdded) item\(totalAdded == 1 ? "" : "s") for offline audio."
        } else if errorMessage == nil {
            noticeMessage = "All items are already queued or ready offline."
        }
    }



    private var libraryMenu: some View {
        Menu {
            Section("Collections") {
                Button {
                    selectedCollectionID = nil
                } label: {
                    Label("All shelves", systemImage: selectedCollectionID == nil ? "checkmark" : "tray.full")
                }
                ForEach(appState.libraryStore.collections) { col in
                    Button {
                        selectedCollectionID = (selectedCollectionID == col.id) ? nil : col.id
                    } label: {
                        Label(col.name, systemImage: selectedCollectionID == col.id ? "checkmark" : col.icon)
                    }
                }
                Button {
                    editingCollection = nil
                    collectionNameDraft = ""
                    collectionIconDraft = "folder.fill"
                    collectionDomainsDraft = ""
                    collectionVoiceKeyDraft = ""
                    collectionRateDraft = nil
                    activeLibrarySheet = .collection
                } label: {
                    Label("New collection…", systemImage: "folder.badge.plus")
                }
                if let active = selectedCollection {
                    Divider()
                    Button {
                        beginEditCollection(active)
                    } label: {
                        Label("Edit \"\(active.name)\"…", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        collectionToDelete = active
                    } label: {
                        Label("Delete \"\(active.name)\"", systemImage: "trash")
                    }
                }
                if !appState.libraryStore.collections.isEmpty {
                    Menu {
                        ForEach(appState.libraryStore.collections) { col in
                            Button {
                                beginEditCollection(col)
                            } label: {
                                Label("Edit \(col.name)", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                collectionToDelete = col
                            } label: {
                                Label("Delete \(col.name)", systemImage: "trash")
                            }
                        }
                    } label: {
                        Label("Manage collections", systemImage: "folder.badge.gearshape")
                    }
                }
            }
            if !playableVisibleClips.isEmpty {
                Section("Queue") {
                    Button { playAll(playableVisibleClips) } label: {
                        Label("Play all (\(playableVisibleClips.count))", systemImage: "play.circle")
                    }
                    Button { queueAll(playableVisibleClips) } label: {
                        Label("Add all to Up Next (\(playableVisibleClips.count))", systemImage: "text.badge.plus")
                    }
                }
            }
            Section("Offline generation") {
                Button {
                    filter = .offline
                } label: {
                    Label("View offline & downloads", systemImage: "arrow.down.circle")
                }
                if !undownloadedLibraryClips.isEmpty {
                    Button {
                        enqueueAllOffline()
                    } label: {
                        Label("Generate all offline (\(undownloadedLibraryClips.count))", systemImage: "arrow.down.circle.fill")
                    }
                }
            }
            Picker("Sort by", selection: $sortOrder) {
                ForEach(SortOrder.allCases, id: \.self) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            Section("View") {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { showAllClips.toggle() }
                } label: {
                    Label(showAllClips ? "Editorial shelf view" : "Compact list view",
                          systemImage: showAllClips ? "books.vertical" : "list.bullet")
                }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(selectedCollectionID != nil ? Theme.accentText : Theme.textPrimary)
                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Collections, sort, and view options")
    }

    @ScaledMetric(relativeTo: .largeTitle) private var headerTitleSize: CGFloat = 36
    @State private var showAllClips = false
    @State private var hasSavedDraft = false





    var body: some View {
        let accent = Theme.adaptiveAccent(for: colorScheme)
        // Derived once per body pass. visibleClips filters + sorts the
        // whole library; the sections below previously recomputed it
        // (and book/article subsets) five to seven times per render.
        let visible = visibleClips
        let books = visible.filter(\.isBook)
        let articles = visible.filter { !$0.isBook }
        // Split into content/lifecycle/presentation helpers: one
        // 380-line body expression exceeded the type-checker budget
        // (CI LibraryView.swift:840).
        return libraryPresentations(accent: accent,
            libraryLifecycle(
                NavigationStack {
                    libraryContent(accent: accent, visible: visible, books: books, articles: articles)
                }
            )
        )
    }

    @ViewBuilder
    private func libraryContent(accent: Color, visible: [LibraryClip], books: [LibraryClip], articles: [LibraryClip]) -> some View {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        HStack(alignment: .center, spacing: 6) {
                            Text("Library")
                                .font(.system(size: headerTitleSize, weight: .semibold, design: .serif))
                                .foregroundStyle(Theme.textPrimary)
                                .accessibilityAddTraits(.isHeader)
                            Spacer(minLength: 4)
                            Button {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showSearchField.toggle()
                                    if !showSearchField { searchText = "" }
                                }
                            } label: {
                                Image(systemName: showSearchField ? "xmark" : "magnifyingglass")
                                    .font(.system(size: 19, weight: .medium))
                                    .foregroundStyle(Theme.textPrimary)
                                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(PressableButtonStyle())
                            .accessibilityLabel(showSearchField ? "Close search" : "Search library")
                            libraryMenu
                        }

                        if showSearchField || !searchText.isEmpty {
                            searchField
                                .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        filterChips

                        if !appState.libraryStore.collections.isEmpty {
                            collectionsShelf
                        }

                        if appState.importCoordinator.isWorking {
                            importProgressBanner(accent: accent)
                        }
                        if downloadProgress != nil
                            || appState.offlineQueue.hasActiveOrPausedJobs
                            || appState.offlineQueue.failedCount > 0 {
                            unifiedOfflineQueueCard(accent: accent)
                        }
                        if let recovery = appState.offlineQueue.lastRecoveryNotice {
                            noticeBanner(recovery, accent: accent) {
                                appState.offlineQueue.lastRecoveryNotice = nil
                            }
                        }
                        if let libRecovery = appState.libraryStore.recoveryNotice {
                            noticeBanner(libRecovery, accent: accent) {
                                appState.libraryStore.recoveryNotice = nil
                            }
                        }
                        if let voiceRecovery = appState.voiceStore.recoveryNotice {
                            noticeBanner(voiceRecovery, accent: accent) {
                                appState.voiceStore.recoveryNotice = nil
                            }
                        }
                        if hasSavedDraft {
                            draftContinueBanner(accent: accent)
                        }
                        if let coordNotice = appState.importCoordinator.notice {
                            noticeBanner(coordNotice, accent: accent) {
                                appState.importCoordinator.notice = nil
                            }
                        }
                        if let noticeMessage {
                            noticeBanner(noticeMessage, accent: accent) {
                                self.noticeMessage = nil
                            }
                        }
                        if let coordError = appState.importCoordinator.errorMessage {
                            ErrorBanner(
                                message: coordError,
                                actionTitle: appState.importCoordinator.retryAction == nil ? nil : "Try again",
                                action: appState.importCoordinator.retryAction
                            )
                        }
                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }

                        if filter == .offline {
                            offlineStudioSection(accent: accent)
                        } else if visible.isEmpty {
                            if filter != .all || !searchText.isEmpty || selectedCollectionID != nil {
                                EmptyStateView(
                                    systemImage: !searchText.isEmpty ? "magnifyingglass" : (filter == .favourites ? "heart" : "books.vertical"),
                                    title: emptyTitle,
                                    message: emptyMessage,
                                    actionTitle: "Show all clips"
                                ) {
                                    filter = .all
                                    searchText = ""
                                    selectedCollectionID = nil
                                }
                                .padding(.vertical, 28)
                            } else {
                                VStack(spacing: 16) {
                                    EmptyStateView(
                                        systemImage: "books.vertical",
                                        title: emptyTitle,
                                        message: emptyMessage
                                    )
                                    VStack(spacing: 10) {
                                        PrimaryButton(title: "Import EPUB or PDF", systemImage: "book.closed") {
                                            appState.importCoordinator.request(.file(subtitlesOnly: false))
                                        }
                                        Button {
                                            appState.importCoordinator.request(.paste)
                                        } label: {
                                            Label("Paste link or text", systemImage: "link")
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(Theme.textPrimary)
                                                .frame(maxWidth: .infinity)
                                                .frame(minHeight: Theme.minTouchTarget)
                                                .background(Theme.elevatedColor, in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
                                                .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 0.75))
                                        }
                                        .buttonStyle(PressableButtonStyle())
                                    }
                                    .padding(.horizontal, 12)
                                }
                                .padding(.vertical, 32)
                            }
                        } else if showAllClips {
                            editorialArticlesList(visible, title: "ALL SAVED · \(visible.count)", accent: accent, visible: visible)
                        } else if filter == .books {
                            editorialBooksGrid(books)
                        } else if filter == .articles {
                            editorialArticlesList(articles, title: "ARTICLES · \(articles.count)", accent: accent, visible: visible)
                        } else {
                            if !books.isEmpty {
                                editorialBooksShelf(books, showHeader: true)
                            }
                            if !articles.isEmpty {
                                editorialArticlesList(articles, title: "ARTICLES", accent: accent, visible: visible)
                            }
                        }
                        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            unifiedSearchSection(accent: accent)
                        }
                    }
                    .padding(.horizontal, Theme.screenMargin)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
                .scrollDismissesKeyboard(.interactively)
            }
    }

    private func libraryLifecycle<Content: View>(_ content: Content) -> some View {
        content
            .onAppear {
                consumePendingFilter()
                bookmarkStore = ReaderBookmarkStore()
                highlightStore = ReaderHighlightStore()
                refreshNoteHits()
            }
            .onChange(of: searchText) { _, _ in
                cancelBodySearches()
                scheduleNoteSearch()
            }
            .onChange(of: appState.selectedTab) { _, tab in
                // Keep-alive tab: onDisappear does not fire on switch.
                if tab != .library { cancelBodySearches() }
            }
            .onChange(of: appState.libraryStore.clipsRevision) { _, _ in
                guard !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                // Revision also moves for progress/favourite edits
                // that cannot change note hits; only a clip-set
                // change or a displayed hit's title/book change can.
                guard noteSearchNeedsRefresh() else { return }
                refreshNoteHits()
            }
            .onDisappear {
                cancelBodySearches()
            }
            .onChange(of: appState.pendingLibraryFilter) { _, _ in consumePendingFilter() }
            .onAppear {
                hasSavedDraft = SpeakDraftStore().load() != nil
                consumePendingFilter()
            }
            .onChange(of: appState.importCoordinator.activeSheet) { _, newSheet in
                if newSheet == nil {
                    hasSavedDraft = SpeakDraftStore().load() != nil
                    bookmarkStore = ReaderBookmarkStore()
                    highlightStore = ReaderHighlightStore()
                    refreshNoteHits()
                }
            }
            .navigationTitle("Library")
            .toolbar(.hidden, for: .navigationBar)
    }

    private func libraryPresentations<Content: View>(accent: Color, _ content: Content) -> some View {
        content
            .sheet(item: $notesSharePayload) { payload in
                VStack(alignment: .leading, spacing: 14) {
                    Text(payload.title)
                        .font(.headline)
                        .foregroundStyle(Theme.textPrimary)
                    ShareLink(item: payload.text, subject: Text(payload.title)) {
                        Label("Share notes (Markdown)", systemImage: "square.and.arrow.up")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accentText)
                            .frame(minHeight: Theme.minTouchTarget)
                    }
                    Spacer(minLength: 0)
                }
                .padding(Theme.screenMargin)
                .presentationDetents([.medium])
                .presentationBackground(Theme.backgroundColor)
            }
            .sheet(item: $activeLibrarySheet) { sheet in
                switch sheet {
                case .offlineQueue:
                    offlineQueueSheet(accent: accent)
                        .presentationBackground(Theme.backgroundColor)
                        .presentationCornerRadius(28)
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                case .collection:
                    collectionEditorSheet
                        .paperSheet()
                }
            }
            .alert(clipToRename?.isBook == true ? "Rename book" : "Rename clip", isPresented: Binding(
                get: { clipToRename != nil },
                set: { if !$0 { clipToRename = nil } }
            )) {
                TextField("Title", text: $renameText)
                Button("Save") {
                    let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let clipToRename, !trimmed.isEmpty {
                        appState.libraryStore.rename(clipToRename, to: trimmed)
                        if !Self.renameVerified(
                            clips: appState.libraryStore.clips,
                            id: clipToRename.id, title: trimmed) {
                            errorMessage = "Rename could not be saved. Try again."
                        }
                    }
                    clipToRename = nil
                }
                .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("Cancel", role: .cancel) { clipToRename = nil }
            }
            .confirmationDialog(
                "Clear failed downloads?",
                isPresented: $showClearFailedConfirm,
                titleVisibility: .visible
            ) {
                Button("Clear failed", role: .destructive) {
                    appState.clearFailedOfflineJobs()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Failed jobs are removed from the queue. Downloaded audio is kept.")
            }
            .confirmationDialog(
                clipToDelete.map { "Delete \($0.isBook ? "book" : "clip") \"\($0.displayTitle)\"?" }
                    ?? "Delete this item?",
                isPresented: Binding(
                    get: { clipToDelete != nil },
                    set: { if !$0 { clipToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button(clipToDelete?.isBook == true ? "Delete book" : "Delete clip",
                       role: .destructive) {
                    if let clipToDelete {
                        appState.deleteClip(clipToDelete)
                        if !Self.deletionVerified(
                            clips: appState.libraryStore.clips, id: clipToDelete.id) {
                            errorMessage = "\"\(clipToDelete.displayTitle)\" could not be deleted. It is still in your library; try again."
                        }
                    }
                    clipToDelete = nil
                }
                Button("Cancel", role: .cancel) { clipToDelete = nil }
            } message: {
                Text("This removes the saved text and offline audio from your library.")
            }
            .confirmationDialog(
                collectionToDelete.map { "Delete collection \"\($0.name)\"?" }
                    ?? "Delete collection?",
                isPresented: Binding(
                    get: { collectionToDelete != nil },
                    set: { if !$0 { collectionToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete collection", role: .destructive) {
                    if let collectionToDelete {
                        appState.libraryStore.deleteCollection(collectionToDelete)
                        if Self.collectionDeletionVerified(
                            collections: appState.libraryStore.collections,
                            id: collectionToDelete.id) {
                            if selectedCollectionID == collectionToDelete.id {
                                selectedCollectionID = nil
                            }
                        } else {
                            errorMessage = "Collection \"\(collectionToDelete.name)\" could not be deleted. Try again."
                        }
                    }
                    collectionToDelete = nil
                }
                Button("Cancel", role: .cancel) { collectionToDelete = nil }
            } message: {
                Text("Books and clips in it are kept; they just leave the collection.")
            }
            .confirmationDialog(
                clipDownloadToDelete.map { "Delete downloaded copy of \"\($0.displayTitle)\"?" }
                    ?? "Delete downloaded copy?",
                isPresented: Binding(
                    get: { clipDownloadToDelete != nil },
                    set: { if !$0 { clipDownloadToDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("Delete downloaded copy", role: .destructive) {
                    if let clipDownloadToDelete {
                        appState.deleteClipDownload(clipDownloadToDelete)
                        // Verify books too, not only clips: a book's
                        // downloaded copy is its saved chapter audio,
                        // checked directly on disk (all chapters, not
                        // only queueable ones) so a stale stats cache
                        // cannot mask a failed delete.
                        // Validated audio, not the stored flag: a
                        // committed tombstone already stops the
                        // audio counting/serving as downloaded even
                        // while file cleanup retries.
                        let stillDownloaded = appState.libraryStore
                            .clip(withID: clipDownloadToDelete.id)
                            .map { appState.libraryStore.hasDownloadedClipAudioForExistence($0) } == true
                        let savedChaptersRemain = clipDownloadToDelete.isBook
                            && (clipDownloadToDelete.chapters ?? []).contains {
                                appState.libraryStore.hasDownloadedChapterAudioForExistence(
                                    clipID: clipDownloadToDelete.id,
                                    chapterIndex: $0.index)
                            }
                        if stillDownloaded || savedChaptersRemain {
                            errorMessage = "Downloaded copy of \"\(clipDownloadToDelete.displayTitle)\" could not be deleted. Try again."
                        }
                    }
                    clipDownloadToDelete = nil
                }
                Button("Cancel", role: .cancel) { clipDownloadToDelete = nil }
            } message: {
                Text("The text stays in your library and the audio can be generated again.")
            }
            .fileExporter(
                isPresented: Binding(
                    get: { activeFileExport != nil },
                    set: { presented in
                        if !presented {
                            if case .audiobook(let url, _) = activeFileExport {
                                try? FileManager.default.removeItem(at: url)
                            }
                            activeFileExport = nil
                        }
                    }
                ),
                document: {
                    switch activeFileExport {
                    case .clip(let clip):
                        return WAVFileDocument(url: appState.libraryStore.url(for: clip))
                    case .audiobook(let url, _):
                        return WAVFileDocument(url: url)
                    case nil:
                        return nil
                    }
                }(),
                contentType: {
                    switch activeFileExport {
                    case .clip(let clip):
                        return clip.filename.lowercased().hasSuffix(".m4a") ? .mpeg4Audio : .wav
                    case .audiobook:
                        return UTType(filenameExtension: "m4b") ?? .mpeg4Audio
                    case nil:
                        return .wav
                    }
                }(),
                defaultFilename: {
                    switch activeFileExport {
                    case .clip(let clip):
                        return sanitizedFilename(clip.displayTitle)
                    case .audiobook(_, let title):
                        return sanitizedFilename(title)
                    case nil:
                        return "Pocket Reader"
                    }
                }()
            ) { result in
                if case .failure(let error) = result {
                    switch activeFileExport {
                    case .audiobook:
                        errorMessage = "Could not export audiobook: \(error.localizedDescription)"
                    case .clip, nil:
                        errorMessage = "Could not save file: \(error.localizedDescription)"
                    }
                }
                if case .audiobook(let url, _) = activeFileExport {
                    try? FileManager.default.removeItem(at: url)
                }
                activeFileExport = nil
            }
    }

    private func cancelBodySearches() {
        chapterSearchGeneration += 1
        chapterSearchTask?.cancel()
        chapterSearchTask = nil
        isSearchingChapters = false
        chapterSearchHits = []
        chapterSearchCompletedQuery = nil
        articleSearchGeneration += 1
        articleSearchTask?.cancel()
        articleSearchTask = nil
        isSearchingArticles = false
        articleSearchHits = []
        articleSearchCompletedQuery = nil
    }

    private func consumePendingFilter() {
        guard let raw = appState.pendingLibraryFilter,
              let option = Filter(rawValue: raw) else { return }
        filter = option
        if option == .offline {
            searchText = ""
            showSearchField = false
            selectedCollectionID = nil
        }
        appState.pendingLibraryFilter = nil
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
                .accessibilityHidden(true)
            TextField("Search titles, authors…", text: $searchText)
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .autocorrectionDisabled()
                .accessibilityLabel("Search library")
            if !searchText.isEmpty {
                Button { searchText = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 46)
        .background(Theme.surfaceColor, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    private var filterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Filter.allCases, id: \.self) { option in
                    let selected = filter == option
                    Button {
                        filter = option
                    } label: {
                        Group {
                            if option == .favourites {
                                HStack(spacing: 4) {
                                    Image(systemName: "heart.fill")
                                        .font(.caption2.weight(.bold))
                                    Text(option.rawValue)
                                        .font(.subheadline.weight(selected ? .semibold : .regular))
                                }
                            } else {
                                Text(option.rawValue)
                                    .font(.subheadline.weight(selected ? .semibold : .regular))
                            }
                        }
                        .foregroundStyle(selected ? Theme.backgroundColor : Theme.textSecondary)
                        .padding(.horizontal, selected ? 16 : 12)
                        .frame(minHeight: 36)
                        .background {
                            if selected {
                                Capsule().fill(Theme.textPrimary)
                            }
                        }
                        .frame(minHeight: Theme.minTouchTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel(option.rawValue)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
            // Trailing room + fixed-size labels: last chip ("In
            // progress"/Favourites) must scroll fully clear of the
            // screen edge instead of clipping mid-word.
            .padding(.trailing, 28)
        }
        .contentMargins(.horizontal, 2, for: .scrollContent)
        .sensoryFeedback(.selection, trigger: filter)
    }

    private var selectedCollection: LibraryCollection? {
        guard let id = selectedCollectionID else { return nil }
        return appState.libraryStore.collections.first { $0.id == id }
    }

    private var collectionsShelf: some View {
        let countByCollection: [UUID: Int] = Dictionary(
            grouping: appState.libraryStore.clips.compactMap(\.collectionID),
            by: { $0 }
        ).mapValues(\.count)
        let shelfCount: Int = selectedCollection.map { countByCollection[$0.id] ?? 0 } ?? appState.libraryStore.clips.count
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("COLLECTIONS")
                    .font(.caption2.weight(.bold)).tracking(1.1)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                Button {
                    editingCollection = nil
                    collectionNameDraft = ""
                    collectionIconDraft = "folder.fill"
                    collectionDomainsDraft = ""
                    collectionVoiceKeyDraft = ""
                    collectionRateDraft = nil
                    activeLibrarySheet = .collection
                } label: {
                    Label("New", systemImage: "plus")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .padding(.horizontal, 12)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(Theme.surfaceColor, in: Capsule())
                        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New collection")
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    collectionChip(
                        title: "All shelves",
                        icon: "books.vertical",
                        count: appState.libraryStore.clips.count,
                        selected: selectedCollectionID == nil
                    ) {
                        selectedCollectionID = nil
                    }
                    ForEach(appState.libraryStore.collections) { col in
                        collectionChip(
                            title: col.name,
                            icon: col.icon,
                            count: countByCollection[col.id] ?? 0,
                            selected: selectedCollectionID == col.id
                        ) {
                            selectedCollectionID = (selectedCollectionID == col.id) ? nil : col.id
                        }
                        .contextMenu {
                            Button { beginEditCollection(col) } label: {
                                Label("Edit collection", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                collectionToDelete = col
                            } label: {
                                Label("Delete collection", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            if selectedCollection != nil {
                Text("Showing \(shelfCount) in this collection")
                    .font(.caption2)
                    .foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func collectionChip(
        title: String,
        icon: String,
        count: Int,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text("\(count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(selected ? Theme.onAccent.opacity(0.86) : Theme.textSecondary)
            }
            .foregroundStyle(selected ? Theme.onAccent : Theme.textPrimary)
            .padding(.horizontal, 12)
            .frame(minHeight: Theme.minTouchTarget)
            .background(selected ? Theme.accentColor : Theme.surfaceColor, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? Color.clear : Theme.hairline, lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(count) items")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private static func collectionIconLabel(_ icon: String) -> String {
        switch icon {
        case "folder.fill": return "Folder icon"
        case "newspaper.fill": return "Newspaper icon"
        case "graduationcap.fill": return "Graduation cap icon"
        case "sparkles": return "Sparkles icon"
        case "briefcase.fill": return "Briefcase icon"
        case "book.closed.fill": return "Book icon"
        default: return "Collection icon"
        }
    }

    private func beginEditCollection(_ col: LibraryCollection) {
        editingCollection = col
        collectionNameDraft = col.name
        collectionIconDraft = col.icon
        collectionDomainsDraft = col.autoAddDomains.joined(separator: ", ")
        collectionVoiceKeyDraft = col.preferredVoicePresetID ?? col.preferredVoiceID?.uuidString ?? ""
        collectionRateDraft = col.preferredRate
        activeLibrarySheet = .collection
    }

    private var collectionEditorSheet: some View {
        let icons = ["folder.fill", "newspaper.fill", "graduationcap.fill", "sparkles", "briefcase.fill", "book.closed.fill"]
        let speedOptions: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]
        let selectedVoiceName: String = {
            if let preset = PresetVoices.all.first(where: { $0.presetID == collectionVoiceKeyDraft }) {
                return preset.name
            }
            if let uuid = UUID(uuidString: collectionVoiceKeyDraft),
               let cloned = appState.voiceStore.clonedVoices.first(where: { $0.id == uuid }) {
                return cloned.name
            }
            return "App default"
        }()
        return NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if let errorMessage {
                            ErrorBanner(message: errorMessage)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text("COLLECTION NAME")
                                .font(.caption2.weight(.bold)).tracking(1.1)
                                .foregroundStyle(Theme.accentText)
                            TextField("Morning Brief", text: $collectionNameDraft)
                                .paperField()
                        }

                        HStack(spacing: 10) {
                            ForEach(icons, id: \.self) { icon in
                                let selected = collectionIconDraft == icon
                                Button {
                                    collectionIconDraft = icon
                                } label: {
                                    Image(systemName: icon)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(selected ? Theme.onAccent : Theme.textPrimary)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 44)
                                        .background(
                                            selected ? Theme.accentColor : Theme.elevatedColor,
                                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .strokeBorder(selected ? Color.clear : Theme.hairline, lineWidth: 0.75)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(Self.collectionIconLabel(icon))
                                .accessibilityAddTraits(selected ? [.isSelected] : [])
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Auto-add domain rules")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Theme.textPrimary)
                            TextField("nytimes.com, substack.com", text: $collectionDomainsDraft)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .paperField()
                            Text("Articles imported from these domains are automatically filed into this collection.")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }

                        VStack(alignment: .leading, spacing: 8) {
                            Text("PLAYBACK DEFAULTS")
                                .font(.caption2.weight(.bold)).tracking(1.1)
                                .foregroundStyle(Theme.accentText)
                            HStack(spacing: 12) {
                                Text("Default narrator")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Theme.textPrimary)
                                Spacer()
                                Menu {
                                    Button { collectionVoiceKeyDraft = "" } label: {
                                        if collectionVoiceKeyDraft.isEmpty {
                                            Label("App default", systemImage: "checkmark")
                                        } else {
                                            Text("App default")
                                        }
                                    }
                                    Divider()
                                    ForEach(PresetVoices.all) { voice in
                                        let key = voice.presetID ?? voice.id.uuidString
                                        Button { collectionVoiceKeyDraft = key } label: {
                                            if collectionVoiceKeyDraft == key {
                                                Label(voice.name, systemImage: "checkmark")
                                            } else {
                                                Text(voice.name)
                                            }
                                        }
                                    }
                                    if !appState.voiceStore.clonedVoices.isEmpty {
                                        Divider()
                                        ForEach(appState.voiceStore.clonedVoices) { voice in
                                            let key = voice.id.uuidString
                                            Button { collectionVoiceKeyDraft = key } label: {
                                                if collectionVoiceKeyDraft == key {
                                                    Label(voice.name, systemImage: "checkmark")
                                                } else {
                                                    Text(voice.name)
                                                }
                                            }
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(selectedVoiceName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Theme.accentText)
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Theme.textSecondary)
                                    }
                                    .frame(minHeight: Theme.minTouchTarget)
                                    .contentShape(Rectangle())
                                }
                            }
                            .padding(.vertical, 6)

                            HStack(spacing: 12) {
                                Text("Default speed")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Theme.textPrimary)
                                Spacer()
                                Menu {
                                    Button { collectionRateDraft = nil } label: {
                                        if collectionRateDraft == nil {
                                            Label("App default", systemImage: "checkmark")
                                        } else {
                                            Text("App default")
                                        }
                                    }
                                    Divider()
                                    ForEach(speedOptions, id: \.self) { rate in
                                        Button { collectionRateDraft = rate } label: {
                                            if collectionRateDraft == rate {
                                                Label(PocketFormatters.speed(rate), systemImage: "checkmark")
                                            } else {
                                                Text(PocketFormatters.speed(rate))
                                            }
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(collectionRateDraft.map(PocketFormatters.speed) ?? "App default")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(Theme.accentText)
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Theme.textSecondary)
                                    }
                                    .frame(minHeight: Theme.minTouchTarget)
                                    .contentShape(Rectangle())
                                }
                            }
                            .padding(.vertical, 6)

                            Text("Applied when opening clips in this collection unless overridden inside the reader.")
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                        }

                        Text("Each clip’s menu includes Share, Convert to M4A, Save to Files, Move, Rename, and Delete.")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    .padding(Theme.screenMargin)
                }
            }
            .navigationTitle(editingCollection != nil ? "Edit collection" : "New collection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { activeLibrarySheet = nil }
                        .foregroundStyle(Theme.textSecondary)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let chosenVoice: VoiceProfile? = {
                            if let preset = PresetVoices.all.first(where: { $0.presetID == collectionVoiceKeyDraft }) {
                                return preset
                            }
                            if let uuid = UUID(uuidString: collectionVoiceKeyDraft) {
                                return appState.voiceStore.clonedVoices.first(where: { $0.id == uuid })
                            }
                            return nil
                        }()
                        let saved = appState.libraryStore.saveCollection(
                            id: editingCollection?.id,
                            name: collectionNameDraft.trimmingCharacters(in: .whitespacesAndNewlines),
                            icon: collectionIconDraft,
                            rawDomains: collectionDomainsDraft,
                            preferredVoicePresetID: chosenVoice?.presetID,
                            preferredVoiceID: chosenVoice.flatMap { $0.isCloned ? $0.id : nil },
                            preferredVoiceName: chosenVoice?.name,
                            preferredRate: collectionRateDraft
                        )
                        if saved == nil {
                            // Keep the editor (and the user's draft) open
                            // instead of dismissing as if it saved.
                            errorMessage = "Collection could not be saved. Try again."
                        } else {
                            activeLibrarySheet = nil
                        }
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(Theme.accentText)
                    .disabled(collectionNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .paperSheet()
    }

    private func noticeBanner(_ message: String, accent: Color, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill").foregroundStyle(accent)
            Text(message).font(.subheadline).foregroundStyle(Theme.textPrimary)
            Spacer()
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notice")
        }
        .padding(12)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    private func importProgressBanner(accent: Color) -> some View {
        HStack(spacing: 10) {
            ProgressView()
                .tint(accent)
            Text(appState.importCoordinator.progressMessage ?? "Importing…")
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
                .lineLimit(1)
            Spacer()
            Button("Cancel") {
                appState.importCoordinator.cancel()
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.textSecondary)
            .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
            .contentShape(Rectangle())
        }
        .padding(12)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    private func unifiedOfflineQueueCard(accent: Color) -> some View {
        let queue = appState.offlineQueue
        let activeProgress = downloadProgress
        let activeJob = queue.runningJob ?? queue.jobs.first(where: { $0.status == .pending }) ?? queue.jobs.first(where: { $0.status == .paused })
        let activeClip: LibraryClip? = {
            if let pid = activeProgress?.clipID, let c = appState.libraryStore.clip(withID: pid) { return c }
            if let jid = activeJob?.clipID, let c = appState.libraryStore.clip(withID: jid) { return c }
            return nil
        }()
        let bookStats: (saved: Int, total: Int, fraction: Double)? = {
            guard let clip = activeClip, clip.isBook, let chapters = clip.chapters, !chapters.isEmpty else { return nil }
            let stats = chapterAudioStats(
                for: clip,
                skipFrontMatter: OfflineGenerationQueue.isSkipFrontMatterEnabled())
            let total = max(1, stats.relevant)
            return (stats.saved, total, Double(stats.saved) / Double(total))
        }()
        let ringFraction: Double = {
            if let bookStats { return bookStats.fraction }
            if let activeProgress { return min(1, max(0, activeProgress.progress.fraction)) }
            return 0
        }()
        let titleText: String = {
            if let clip = activeClip { return clip.displayTitle }
            if queue.isPaused { return "Offline queue paused" }
            if queue.failedCount > 0 && !queue.hasActiveOrPausedJobs { return "Offline queue" }
            return "Offline queue"
        }()
        let subtitleText: String = {
            if let bookStats {
                return "\(bookStats.saved) of \(bookStats.total) chapters saved"
            }
            if queue.isPaused { return "Paused · \(queue.statusSummary)" }
            if !queue.statusSummary.isEmpty { return queue.statusSummary }
            return activeProgress?.isResuming == true ? "Resuming download" : "Preparing offline audio"
        }()
        let activeChapterTitle: String? = {
            if let job = activeJob {
                if let prefix = activeClip?.displayTitle, job.title.hasPrefix("\(prefix) — ") {
                    let stripped = String(job.title.dropFirst(prefix.count + 3))
                    if let chIdx = job.chapterIndex {
                        return "Ch \(chIdx + 1) · \(stripped)"
                    }
                    return stripped
                }
                return job.title
            }
            return nil
        }()
        // Why pending jobs are waiting (paused / model / thermal /
        // Low Power Mode / live reading), never a bare "Waiting…".
        let waitingReason = appState.offlineQueueWaitingReason
        let pausedReason: String? = queue.isPaused ? waitingReason : nil
        let etaText: String = {
            if let activeProgress {
                if activeProgress.progress.fraction >= 0.96 { return "Finishing up…" }
                if let eta = activeProgress.progress.etaSeconds { return PocketFormatters.eta(eta) }
                return "Estimating time…"
            }
            if queue.runningJob != nil { return "Generating…" }
            return waitingReason
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .stroke(Theme.elevatedColor, lineWidth: 3)
                        .frame(width: 36, height: 36)
                    Circle()
                        .trim(from: 0, to: CGFloat(min(1, max(0, ringFraction))))
                        .stroke(accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 36, height: 36)
                    Image(systemName: queue.isPaused ? "pause.fill" : (queue.failedCount > 0 && !queue.hasActiveOrPausedJobs ? "exclamationmark" : "arrow.down"))
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(queue.failedCount > 0 && !queue.hasActiveOrPausedJobs ? Theme.danger : Theme.accentText)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(titleText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.textPrimary)
                        .lineLimit(1)
                    Text(subtitleText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if queue.hasActiveOrPausedJobs {
                    Button(queue.isPaused ? "Resume" : "Pause") {
                        if queue.isPaused {
                            appState.resumeOfflineQueue()
                        } else {
                            appState.pauseOfflineQueue()
                        }
                    }
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accentText)
                    .padding(.horizontal, 12)
                    .frame(minHeight: Theme.minTouchTarget)
                    .background(accent.opacity(0.14), in: Capsule())
                    .buttonStyle(PressableButtonStyle())
                } else if queue.failedCount > 0 {
                    HStack(spacing: 6) {
                        Button("Retry") {
                            appState.retryFailedOfflineJobs()
                        }
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.accentText)
                        .padding(.horizontal, 10)
                        .frame(minHeight: Theme.minTouchTarget)
                        .background(accent.opacity(0.14), in: Capsule())
                        .buttonStyle(PressableButtonStyle())

                        Button("Clear") {
                            showClearFailedConfirm = true
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.danger)
                        .padding(.horizontal, 10)
                        .frame(minHeight: Theme.minTouchTarget)
                        .buttonStyle(.plain)
                    }
                }
            }

            if activeProgress != nil || activeChapterTitle != nil || pausedReason != nil || queue.failedCount > 0 {
                Divider().overlay(Theme.hairline)
                if let pausedReason {
                    Text(pausedReason)
                        .font(.caption)
                        .foregroundStyle(Theme.textSecondary)
                        .lineLimit(3)
                } else if let failed = queue.jobs.first(where: { $0.status == .failed }),
                          activeProgress == nil,
                          !queue.hasActiveOrPausedJobs,
                          let err = failed.lastError {
                    Text("\(failed.title): \(err)")
                        .font(.caption)
                        .foregroundStyle(Theme.danger)
                        .lineLimit(2)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            Text(activeChapterTitle ?? activeClip?.displayTitle ?? "Preparing chapter…")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Theme.textPrimary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let activeProgress {
                                Text("\(activeProgress.percent)%")
                                    .font(.caption.weight(.bold).monospacedDigit())
                                    .foregroundStyle(Theme.accentText)
                            }
                        }
                        if let activeProgress {
                            ProgressView(value: min(1, max(0, activeProgress.progress.fraction)), total: 1)
                                .tint(accent)
                        }
                        HStack {
                            Text(etaText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Theme.textSecondary)
                            Spacer()
                            Button {
                                activeLibrarySheet = .offlineQueue
                            } label: {
                                HStack(spacing: 3) {
                                    Text("Queue")
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .bold))
                                }
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.accentText)
                                .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Open offline queue details")
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(titleText), \(subtitleText), \(waitingReason)")
    }

    private func offlineQueueSheet(accent: Color) -> some View {
        let queue = appState.offlineQueue
        let activeBook: LibraryClip? = {
            if let pid = downloadProgress?.clipID, let c = appState.libraryStore.clip(withID: pid), c.isBook { return c }
            if let jid = queue.jobs.first(where: { $0.chapterIndex != nil && ($0.status == .running || $0.status == .pending || $0.status == .paused) })?.clipID,
               let c = appState.libraryStore.clip(withID: jid), c.isBook {
                return c
            }
            return nil
        }()
        let fmCount = activeBook.map { appState.frontMatterChapters(for: $0).count } ?? 0
        let visibleJobs = queue.jobs.filter { $0.status != .completed }
        let completedJobs = queue.completedCount

        return NavigationStack {
            ZStack {
                AppBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let book = activeBook, let chapters = book.chapters, !chapters.isEmpty {
                            // Cached chapter stats, not a per-render
                            // filesystem scan of every chapter.
                            let stats = chapterAudioStats(for: book, skipFrontMatter: skipFrontMatter)
                            Card(style: .standard, padding: 14) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(book.displayTitle)
                                        .font(.system(.headline, design: .serif))
                                        .foregroundStyle(Theme.textPrimary)
                                    Text("\(stats.saved) of \(stats.relevant) speakable chapters saved · \(queue.statusSummary)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(Theme.textSecondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }

                        if queue.pendingCount > 0 || queue.isPaused {
                            Text(appState.offlineQueueWaitingReason)
                                .font(.caption)
                                .foregroundStyle(Theme.textSecondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Card(style: .standard, padding: 14) {
                            Toggle(isOn: Binding(
                                get: { skipFrontMatter },
                                set: { newValue in
                                    skipFrontMatter = newValue
                                    appState.setOfflineQueueSkipFrontMatter(newValue)
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(fmCount > 0 ? "Skip front matter (\(fmCount))" : "Skip front matter")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.textPrimary)
                                    Text("Skips Copyright, Dedication, Contents, and similar pages")
                                        .font(.caption)
                                        .foregroundStyle(Theme.textSecondary)
                                }
                            }
                            .tint(accent)
                        }

                        HStack(spacing: 10) {
                            if queue.hasActiveOrPausedJobs {
                                Button {
                                    if queue.isPaused {
                                        appState.resumeOfflineQueue()
                                    } else {
                                        appState.pauseOfflineQueue()
                                    }
                                } label: {
                                    Label(queue.isPaused ? "Resume all" : "Pause all",
                                          systemImage: queue.isPaused ? "play.fill" : "pause.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.onAccent)
                                        .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                                        .background(accent, in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            if queue.failedCount > 0 {
                                Button {
                                    appState.retryFailedOfflineJobs()
                                } label: {
                                    Text("Retry failed (\(queue.failedCount))")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.onAccent)
                                        .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                                        .background(accent, in: Capsule())
                                }
                                .buttonStyle(.plain)

                                Button {
                                    showClearFailedConfirmInSheet = true
                                } label: {
                                    Text("Clear (\(queue.failedCount))")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(Theme.danger)
                                        .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                                        .background(Theme.surfaceColor, in: Capsule())
                                        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 0.75))
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        if visibleJobs.isEmpty {
                            Card(style: .standard, padding: 16) {
                                Text(completedJobs > 0 ? "All queued audio is finished (\(completedJobs) completed)." : "No chapters or clips are queued right now.")
                                    .font(.subheadline)
                                    .foregroundStyle(Theme.textSecondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } else {
                            Card(style: .standard, padding: 0) {
                                VStack(spacing: 0) {
                                    ForEach(Array(visibleJobs.prefix(40).enumerated()), id: \.element.id) { idx, job in
                                        if idx > 0 { Divider().overlay(Theme.hairline) }
                                        HStack(spacing: 10) {
                                            Circle()
                                                .fill(job.status == .running ? accent : (job.status == .failed ? Theme.danger : Theme.textSecondary.opacity(0.35)))
                                                .frame(width: 8, height: 8)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(job.title)
                                                    .font(.subheadline)
                                                    .foregroundStyle(Theme.textPrimary)
                                                    .lineLimit(1)
                                                Text(jobStatusLabel(job))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(job.status == .failed ? Theme.danger : Theme.textSecondary)
                                                    .lineLimit(2)
                                            }
                                            Spacer(minLength: 4)
                                            if job.status != .running {
                                                Button {
                                                    // Re-check at tap time: the
                                                    // job may have started since
                                                    // render; running jobs are
                                                    // cancelled via delete/pause,
                                                    // never silently removed.
                                                    if let current = queue.jobs.first(where: { $0.id == job.id }),
                                                       current.status != .running {
                                                        queue.removeJob(id: job.id)
                                                    }
                                                } label: {
                                                    Image(systemName: "xmark.circle.fill")
                                                        .font(.body)
                                                        .foregroundStyle(Theme.textSecondary.opacity(0.7))
                                                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                                                        .contentShape(Circle())
                                                }
                                                .buttonStyle(.plain)
                                                .accessibilityLabel("Remove \(job.title) from queue")
                                            }
                                        }
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 10)
                                    }
                                    if visibleJobs.count > 40 {
                                        Divider().overlay(Theme.hairline)
                                        Text("And \(visibleJobs.count - 40) more pending in queue")
                                            .font(.caption)
                                            .foregroundStyle(Theme.textSecondary)
                                            .frame(maxWidth: .infinity, alignment: .center)
                                            .padding(.vertical, 10)
                                    }
                                }
                            }
                        }

                        if completedJobs > 0 {
                            Button("Clear \(completedJobs) completed history items") {
                                showClearCompletedConfirm = true
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, minHeight: Theme.minTouchTarget)
                        }
                    }
                    .padding(Theme.screenMargin)
                }
            }
            .confirmationDialog(
                "Clear failed downloads?",
                isPresented: $showClearFailedConfirmInSheet,
                titleVisibility: .visible
            ) {
                Button("Clear failed", role: .destructive) {
                    appState.clearFailedOfflineJobs()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Failed jobs are removed from the queue. Downloaded audio is kept.")
            }
            .confirmationDialog(
                "Clear completed history?",
                isPresented: $showClearCompletedConfirm,
                titleVisibility: .visible
            ) {
                Button("Clear history", role: .destructive) {
                    appState.offlineQueue.clearCompleted()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Only the history list is cleared. Downloaded audio is kept.")
            }
            .navigationTitle("Offline Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { activeLibrarySheet = nil }
                }
            }
        }
    }

    private func jobStatusLabel(_ job: GenerationQueueJob) -> String {
        switch job.status {
        case .running:
            if let dp = downloadProgress, dp.clipID == job.clipID {
                return "Generating · \(dp.percent)%"
            }
            return "Generating…"
        case .pending:
            if let next = job.nextAttemptAt, next > Date() {
                return job.lastError.map { "Retrying soon · \($0)" } ?? "Retrying soon…"
            }
            // Reason, not a bare "Queued": paused / model /
            // thermal / Low Power Mode / live reading / behind
            // the chapter generating now.
            return appState.offlineQueueWaitingReason
        case .paused:
            return job.lastError ?? appState.offlineQueueWaitingReason
        case .failed:
            return job.lastError ?? "Failed"
        case .completed:
            return "Saved"
        }
    }

    private func draftContinueBanner(accent: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            Text("You have an unfinished draft.")
                .font(.subheadline)
                .foregroundStyle(Theme.textPrimary)
            Spacer()
            Button("Continue") {
                appState.importCoordinator.request(.write)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.accentText)
            .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
            .contentShape(Rectangle())
        }
        .padding(12)
        .background(Theme.surfaceColor,
                    in: RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous)
            .strokeBorder(Theme.hairline, lineWidth: 0.75))
    }

    private func fraction(of clip: LibraryClip) -> Double {
        if clip.isBook { return clip.bookProgressFraction }
        guard let duration = clip.durationSeconds, duration > 0 else { return 0 }
        return min(max(clip.lastPosition / duration, 0), 1)
    }

    private func openClip(_ clip: LibraryClip) {
        guard !isBusy(clip) else {
            noticeMessage = "\(clip.displayTitle) is still processing — try again in a moment."
            return
        }
        appState.openLibraryClip(clip)
    }

    private func isBusy(_ clip: LibraryClip) -> Bool {
        regeneratingID == clip.id
            || appState.libraryStore.isDownloading(clip)
            || appState.libraryStore.convertingIDs.contains(clip.id)
    }

    private func downloadStatusText(for clip: LibraryClip) -> String? {
        guard let downloadProgress, downloadProgress.clipID == clip.id else { return nil }
        var parts: [String] = []
        if downloadProgress.isResuming {
            parts.append("Resuming")
        }
        parts.append("\(downloadProgress.percent)%")
        if downloadProgress.progress.fraction >= 0.96 {
            parts.append("Finishing up…")
        } else if let eta = downloadProgress.progress.etaSeconds {
            parts.append(PocketFormatters.eta(eta))
        } else {
            parts.append("Estimating time…")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func offlineStudioSection(accent: Color) -> some View {
        // Ready = nothing missing AND audio actually on disk. Pending =
        // anything not ready, including books with no speakable chapters
        // (relevant == 0), which previously vanished from both lists.
        let all = appState.libraryStore.clips
        let ready = all.filter { clip in
            let stats = chapterAudioStats(for: clip, skipFrontMatter: skipFrontMatter)
            return stats.missing == 0 && stats.relevant > 0 && isClipOfflineReady(clip)
        }
        let readyIDs = Set(ready.map(\.id))
        let pending = all.filter { !readyIDs.contains($0.id) }
        if ready.isEmpty && pending.isEmpty {
            EmptyStateView(
                systemImage: "arrow.down.circle",
                title: emptyTitle,
                message: emptyMessage,
                actionTitle: "Show all clips"
            ) {
                filter = .all
            }
            .padding(.vertical, 28)
        } else {
            VStack(alignment: .leading, spacing: 18) {
                if !searchText.isEmpty || selectedCollectionID != nil {
                    HStack(spacing: 8) {
                        Text("Offline Studio shows the whole library; search and collection filters are paused here.")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                        Spacer(minLength: 4)
                        Button("Clear filters") {
                            searchText = ""
                            selectedCollectionID = nil
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.accentText)
                        .frame(minHeight: Theme.minTouchTarget)
                    }
                }
                if !ready.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("READY OFFLINE · \(ready.count)")
                            .font(.caption2.weight(.bold)).tracking(1.3)
                            .foregroundStyle(Theme.textSecondary)
                        Card(style: .standard, padding: 6) {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(ready.enumerated()), id: \.element.id) { index, clip in
                                    offlineStudioRow(clip: clip, isReady: true, accent: accent)
                                    if index < ready.count - 1 {
                                        Divider().overlay(Theme.hairline).padding(.leading, 56)
                                    }
                                }
                            }
                        }
                    }
                }
                if !pending.isEmpty {
                    // Only items with missing audio can be generated;
                    // no-speakable books stay listed but are not counted.
                    let generatableCount = pending.filter {
                        chapterAudioStats(for: $0, skipFrontMatter: skipFrontMatter).missing > 0
                    }.count
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center) {
                            Text("READY TO GENERATE")
                                .font(.caption2.weight(.bold)).tracking(1.3)
                                .foregroundStyle(Theme.textSecondary)
                            Spacer()
                            if generatableCount > 0 {
                            Button {
                                enqueueAllOffline()
                            } label: {
                                Text("Generate all (\(generatableCount))")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(Theme.onAccent)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: Theme.minTouchTarget)
                                    .background(Theme.accentColor, in: Capsule())
                            }
                            .buttonStyle(PressableButtonStyle())
                            .accessibilityLabel("Generate offline audio for all \(generatableCount) items")
                            }
                        }
                        Card(style: .standard, padding: 6) {
                            LazyVStack(spacing: 0) {
                                ForEach(Array(pending.enumerated()), id: \.element.id) { index, clip in
                                    offlineStudioRow(clip: clip, isReady: false, accent: accent)
                                    if index < pending.count - 1 {
                                        Divider().overlay(Theme.hairline).padding(.leading, 56)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func offlineStudioRow(clip: LibraryClip, isReady: Bool, accent: Color) -> some View {
        let stats = chapterAudioStats(for: clip, skipFrontMatter: skipFrontMatter)
        let missing = stats.missing
        let speakableCount = stats.relevant
        let savedCount = stats.saved
        let isDownloading = downloadProgress?.clipID == clip.id
        let isQueued = appState.offlineQueue.hasActiveJob(forClipID: clip.id)
        let subtitle: String = {
            if isReady {
                let bytes = offlineFileInfo(for: clip).bytes
                let sizeStr = bytes > 0 ? PocketFormatters.bytes(bytes) : "Saved"
                if clip.isBook {
                    return speakableCount > 0 && savedCount >= speakableCount
                        ? "\(sizeStr) · \(savedCount)/\(speakableCount) chapters"
                        : "\(sizeStr) · Book audio"
                }
                return "\(sizeStr) · Offline"
            }
            if speakableCount == 0 {
                return "No speakable chapters · open to read"
            }
            let chars = clip.isBook
                ? stats.missingCharacterCount
                : clip.text.count
            let estMB = max(1, Int((Double(GenerationStorage.estimatedCompressedAudioBytes(characterCount: chars)) / 1_000_000.0).rounded()))
            if clip.isBook {
                return savedCount > 0
                    ? "Saved \(savedCount)/\(speakableCount) ch · ~\(estMB) MB left"
                    : "~\(estMB) MB · \(missing) ch left"
            }
            return "~\(estMB) MB · \(CoverArt.readingTimeLabel(characterCount: chars))"
        }()
        return HStack(spacing: 12) {
            Button { openClip(clip) } label: {
                HStack(spacing: 12) {
                    BookCoverArtwork(
                        title: clip.displayTitle,
                        width: 34,
                        height: clip.isBook ? 44 : 34,
                        cornerRadius: clip.isBook ? 6 : 9,
                        image: CoverArt.cachedImage(for: clip),
                        coverStyle: clip.isBook ? .cloth : .monogram,
                        coverClip: clip
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(clip.displayTitle)
                            .font(.system(.subheadline, design: .serif).weight(.semibold))
                            .foregroundStyle(Theme.textPrimary)
                            .lineLimit(1)
                        Text(isDownloading ? (downloadStatusText(for: clip) ?? "Generating…") : subtitle)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(isDownloading ? Theme.accentText : Theme.textSecondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: Theme.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isDownloading || isQueued {
                ProgressView()
                    .controlSize(.small)
                    .tint(accent)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
            } else if speakableCount == 0 && !isReady {
                Image(systemName: "book.closed")
                    .font(.body)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .accessibilityLabel("No speakable chapters")
            } else if isReady && missing == 0 {
                Image(systemName: "checkmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(Theme.success(for: colorScheme))
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .accessibilityLabel("Ready offline")
            } else {
                Button {
                    enqueueOffline(clip)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.down")
                            .font(.caption2.weight(.bold))
                        Text((clip.isBook && savedCount > 0) ? "Finish" : "Generate")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(Theme.accentText)
                    .padding(.horizontal, 10)
                    .frame(minHeight: Theme.minTouchTarget)
                    .background(Theme.accentColor.opacity(0.13), in: Capsule())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("Generate offline audio for \(clip.displayTitle)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func bookOfflineBadge(for clip: LibraryClip) -> some View {
        let missing = missingChapterCount(for: clip)
        if downloadProgress?.clipID == clip.id || appState.offlineQueue.hasActiveJob(forClipID: clip.id) {
            // Active chapter progress lives in the unified queue card and below the cover
            // so the book cover's author typography stays unobstructed.
            EmptyView()
        } else if missing > 0 {
            Button {
                guard !isBusy(clip) else {
                    noticeMessage = "\(clip.displayTitle) is still processing — try again in a moment."
                    return
                }
                enqueueOffline(clip)
            } label: {
                Image(systemName: "arrow.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.95))
                    .frame(width: 22, height: 22)
                    .background(Color.black.opacity(0.36), in: Circle())
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.30), lineWidth: 0.6))
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget, alignment: .topTrailing)
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Generate offline audio for \(clip.displayTitle)")
        } else if isClipOfflineReady(clip) {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(Color.white)
                .frame(width: 22, height: 22)
                .background(Theme.success(for: colorScheme), in: Circle())
                .padding(6)
                .accessibilityLabel("Ready offline")
        }
    }

    private func bookChapterProgressLabel(for clip: LibraryClip) -> String? {
        guard clip.isBook, let chapters = clip.chapters, !chapters.isEmpty else { return nil }
        let stats = chapterAudioStats(
            for: clip,
            skipFrontMatter: OfflineGenerationQueue.isSkipFrontMatterEnabled())
        guard stats.relevant > 0 else { return nil }
        guard stats.saved > 0 || downloadProgress?.clipID == clip.id || appState.offlineQueue.hasActiveJob(forClipID: clip.id) else {
            return nil
        }
        return "\(stats.saved)/\(stats.relevant) ch"
    }

    private func editorialBooksGrid(_ books: [LibraryClip]) -> some View {
        let columns = [
            GridItem(.adaptive(minimum: horizontalSizeClass == .regular ? 140 : 104), spacing: 14)
        ]
        return VStack(alignment: .leading, spacing: 10) {
            Text("BOOKS · \(books.count)")
                .font(.caption2.weight(.bold)).tracking(1.3)
                .foregroundStyle(Theme.textSecondary)
            LazyVGrid(columns: columns, alignment: .leading, spacing: 16) {
                ForEach(books) { clip in
                    let frac = fraction(of: clip)
                    let shortDur = clip.durationSeconds.flatMap { d in
                        d >= 60 ? "\(Int((d / 60).rounded()))m" : (d > 0 ? "\(Int(d.rounded()))s" : nil)
                    } ?? (appState.libraryStore.hasDownloadedClipAudioForExistence(clip) ? "Audio" : "Read")
                    let chapterLabel = bookChapterProgressLabel(for: clip)
                    ZStack(alignment: .topTrailing) {
                        Button { openClip(clip) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                GeometryReader { geo in
                                    BookCoverArtwork(
                                        title: clip.displayTitle,
                                        badge: nil,
                                        width: geo.size.width,
                                        height: 152,
                                        cornerRadius: 8,
                                        progress: frac > 0.01 ? frac : nil,
                                        image: CoverArt.cachedImage(for: clip),
                                        author: clip.author,
                                        coverStyle: .cloth,
                                        coverClip: clip
                                    )
                                    .shadow(
                                        color: .black.opacity(colorScheme == .dark ? 0.45 : 0.16),
                                        radius: 8, x: 0, y: 6
                                    )
                                }
                                .frame(height: 152)
                                HStack(spacing: 4) {
                                    if clip.isFavourite {
                                        Image(systemName: "heart.fill")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(Theme.accentText)
                                    }
                                    Text(clip.displayTitle)
                                        .font(.system(.caption, design: .serif).weight(.semibold))
                                        .foregroundStyle(Theme.textPrimary)
                                        .lineLimit(2)
                                }
                                Text(chapterLabel
                                     ?? (downloadProgress?.clipID == clip.id
                                         ? (downloadStatusText(for: clip) ?? "Downloading…")
                                         : (clip.author.flatMap { $0.isEmpty ? nil : $0 } ?? shortDur)))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(
                                        chapterLabel != nil
                                            && (downloadProgress?.clipID == clip.id || appState.offlineQueue.hasActiveJob(forClipID: clip.id))
                                            ? Theme.accentText
                                            : Theme.textSecondary
                                    )
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressableButtonStyle())
                        .disabled(isBusy(clip))
                        .opacity(isBusy(clip) ? 0.55 : 1)
                        .accessibilityLabel("\(clip.displayTitle), \(clipMeta(clip))\(isClipOfflineReady(clip) ? ", offline ready" : ", not downloaded")\(isBusy(clip) ? ", processing" : "")")
                        .accessibilityHint(isBusy(clip) ? "Wait until processing finishes" : "Opens in the reader")
                        .contextMenu {
                            clipMenuContent(
                                clip: clip,
                                url: appState.libraryStore.url(for: clip),
                                isBusy: isBusy(clip),
                                isConverting: appState.libraryStore.convertingIDs.contains(clip.id)
                            )
                        }

                        bookOfflineBadge(for: clip)
                    }
                }
            }
        }
    }

    private func editorialBooksShelf(_ books: [LibraryClip], showHeader: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if showHeader {
                HStack {
                    Text("BOOKS")
                        .font(.caption2.weight(.bold)).tracking(1.3)
                        .foregroundStyle(Theme.textSecondary)
                    Spacer()
                    Button("See all") { filter = .books }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                        .contentShape(Rectangle())
                }
            }
            VStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .bottom, spacing: 14) {
                        ForEach(books) { clip in
                            let frac = fraction(of: clip)
                            VStack(spacing: 4) {
                                ZStack(alignment: .topTrailing) {
                                    Button { openClip(clip) } label: {
                                        BookCoverArtwork(
                                            title: clip.displayTitle,
                                            badge: nil,
                                            durationLabel: nil,
                                            width: 106,
                                            height: 152,
                                            cornerRadius: 6,
                                            progress: frac > 0.01 ? frac : nil,
                                            image: CoverArt.cachedImage(for: clip),
                                            author: clip.author,
                                            coverStyle: .cloth,
                                            coverClip: clip
                                        )
                                        .shadow(
                                            color: .black.opacity(colorScheme == .dark ? 0.55 : 0.22),
                                            radius: 8, x: 0, y: 4
                                        )
                                    }
                                    .buttonStyle(PressableButtonStyle())
                                    .disabled(isBusy(clip))
                                    .opacity(isBusy(clip) ? 0.55 : 1)
                                    .contextMenu {
                                        clipMenuContent(
                                            clip: clip,
                                            url: appState.libraryStore.url(for: clip),
                                            isBusy: isBusy(clip),
                                            isConverting: appState.libraryStore.convertingIDs.contains(clip.id)
                                        )
                                    }
                                    .accessibilityLabel(isBusy(clip) ? "\(clip.displayTitle), processing" : clip.displayTitle)

                                    bookOfflineBadge(for: clip)
                                }
                                if let chLabel = bookChapterProgressLabel(for: clip) {
                                    Text(chLabel)
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(Theme.accentText)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 6)
                }
                // Tactile 3D bookshelf top plane + front lip matching Mockup 2
                VStack(spacing: 0) {
                    bookshelfTopPlane
                        .frame(height: 11)
                    Rectangle()
                        .fill(
                            LinearGradient(
                                colors: colorScheme == .dark
                                    ? [Color(red: 0.20, green: 0.18, blue: 0.15), Color(red: 0.13, green: 0.11, blue: 0.09)]
                                    : [Color(red: 0.91, green: 0.89, blue: 0.85), Color(red: 0.84, green: 0.81, blue: 0.76)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .frame(height: 7)
                }
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.36 : 0.10), radius: 7, x: 0, y: 5)
            }
        }
    }

    private var bookshelfTopPlane: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width
                let h = geo.size.height
                path.move(to: CGPoint(x: 8, y: 0))
                path.addLine(to: CGPoint(x: w - 8, y: 0))
                path.addLine(to: CGPoint(x: w, y: h))
                path.addLine(to: CGPoint(x: 0, y: h))
                path.closeSubpath()
            }
            .fill(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color(red: 0.26, green: 0.23, blue: 0.20), Color(red: 0.18, green: 0.16, blue: 0.13)]
                        : [Color(red: 0.96, green: 0.94, blue: 0.90), Color(red: 0.91, green: 0.88, blue: 0.84)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }

    private func editorialArticlesList(_ items: [LibraryClip], title: String, accent: Color, visible: [LibraryClip]) -> some View {
        let playable = playableClips(from: visible)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption2.weight(.bold)).tracking(1.3)
                    .foregroundStyle(Theme.textSecondary)
                Spacer()
                if filter != .articles {
                    Button("See all") { filter = .articles }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                        .contentShape(Rectangle())
                } else if playable.count > 1 {
                    Button("Play all") { playAll(playable) }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(accent)
                        .frame(minWidth: Theme.minTouchTarget, minHeight: Theme.minTouchTarget)
                        .contentShape(Rectangle())
                }
            }
            // Lazy: rows (cover, menus, swipe actions) are only built
            // near the viewport instead of for the whole library.
            LazyVStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, clip in
                    SwipeableClipRow(
                        onPlayNext: {
                            queueClipNext(clip)
                        },
                        onToggleFavourite: {
                            toggleFavouriteVerified(clip)
                        },
                        onDelete: {
                            clipToDelete = clip
                        }
                    ) {
                        editorialArticleRow(clip, accent: accent)
                            .contextMenu {
                                clipMenuContent(
                                    clip: clip,
                                    url: appState.libraryStore.url(for: clip),
                                    isBusy: isBusy(clip),
                                    isConverting: appState.libraryStore.convertingIDs.contains(clip.id)
                                )
                            }
                    }
                    if index < items.count - 1 {
                        Divider().overlay(Theme.hairline)
                    }
                }
            }
        }
    }

    private func editorialArticleRow(_ clip: LibraryClip, accent: Color) -> some View {
        let isPlayingThis = (appState.liveReaderClipID == clip.id && appState.liveReader.isPlaying)
            || (appState.player.playingKey == clip.id.uuidString && appState.player.isPlaying)
        let isConverting = appState.libraryStore.convertingIDs.contains(clip.id)
        let busy = isBusy(clip)
        let ringProgress = clip.isCompleted ? 1.0 : fraction(of: clip)
        let sourceLabel: String = {
            if let sourceURL = clip.sourceURL, let host = URL(string: sourceURL)?.host {
                return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            }
            return clip.isBook ? (clip.bookSourceKind?.rawValue.uppercased() ?? "Book") : clip.voiceName
        }()
        let readOrDur = clip.durationSeconds.flatMap { d in
            d >= 60 ? "\(Int((d / 60).rounded())) min" : (d > 0 ? "\(Int(d.rounded()))s" : nil)
        } ?? CoverArt.readingTimeLabel(characterCount: clip.text.count)
        let progressText: String? = clip.isCompleted
            ? "Completed"
            : (ringProgress > 0.02 ? "\(Int((ringProgress * 100).rounded()))%" : nil)
        // Fingerprint-validated offline readiness (cached), not
        // the stored download flag.
        let offlineReady = offlineFileInfo(for: clip).ready
        let offlineTag: String? = offlineReady ? "Offline" : nil
        let isDownloadingThis = downloadProgress?.clipID == clip.id
        let isQueuedThis = appState.offlineQueue.hasActiveJob(forClipID: clip.id)
        let meta = [sourceLabel, readOrDur, offlineTag, progressText].compactMap { $0 }.joined(separator: " · ")

        return HStack(spacing: 8) {
            Button {
                guard !busy else { return }
                openClip(clip)
            } label: {
                HStack(spacing: 12) {
                    BookCoverArtwork(
                        title: sourceLabel.isEmpty ? clip.displayTitle : sourceLabel,
                        width: 44,
                        height: 44,
                        cornerRadius: 10,
                        image: CoverArt.cachedImage(for: clip),
                        coverStyle: .monogram,
                        coverClip: clip
                    )
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            if clip.isFavourite {
                                Image(systemName: "heart.fill")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(Theme.accentText)
                                    .accessibilityLabel("Favourite")
                            }
                            Text(clip.displayTitle)
                                .font(.system(.subheadline, design: .serif).weight(.semibold))
                                .foregroundStyle(isPlayingThis ? Theme.accentText : Theme.textPrimary)
                                .lineLimit(2)
                        }
                        HStack(spacing: 4) {
                            if offlineReady {
                                Circle()
                                    .fill(Theme.success(for: colorScheme))
                                    .frame(width: 5.5, height: 5.5)
                                    .accessibilityHidden(true)
                            }
                            Text(meta)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Theme.textSecondary)
                                .lineLimit(1)
                        }
                        if let downloadProgress, downloadProgress.clipID == clip.id {
                            ProgressView(value: min(1, max(0, downloadProgress.progress.fraction)), total: 1)
                                .tint(accent)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)

            if !clip.isBook && !offlineReady {
                if isDownloadingThis || isQueuedThis {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(accent)
                        .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                        .accessibilityLabel("Generating offline audio for \(clip.displayTitle)")
                } else {
                    Button {
                        enqueueOffline(clip)
                    } label: {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundStyle(Theme.textSecondary.opacity(0.85))
                            .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Generate offline audio for \(clip.displayTitle)")
                }
            }

            Button {
                guard !busy else { return }
                if isPlayingThis {
                    if appState.liveReaderClipID == clip.id && appState.liveReader.isPlaying {
                        appState.liveReader.togglePlayPause()
                    } else if appState.player.playingKey == clip.id.uuidString && appState.player.isPlaying {
                        appState.player.pause()
                    }
                } else {
                    openClip(clip)
                }
            } label: {
                ZStack {
                    Circle()
                        .stroke(Theme.hairline, lineWidth: 1.75)
                        .frame(width: 34, height: 34)
                    if ringProgress > 0.01 {
                        Circle()
                            .trim(from: 0, to: CGFloat(min(1, max(0, ringProgress))))
                            .stroke(
                                clip.isClipFinished ? Theme.textSecondary : Theme.accentColor.opacity(0.85),
                                style: StrokeStyle(lineWidth: 2, lineCap: .round)
                            )
                            .rotationEffect(.degrees(-90))
                            .frame(width: 34, height: 34)
                    }
                    if busy {
                        ProgressView().controlSize(.mini).tint(accent)
                    } else if clip.isCompleted {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Theme.textSecondary)
                    } else {
                        Image(systemName: isPlayingThis ? "pause.fill" : "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(isPlayingThis ? Theme.accentText : Theme.textSecondary)
                            .offset(x: isPlayingThis ? 0 : 1)
                    }
                }
                .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                .contentShape(Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(busy)
            .accessibilityLabel(
                isPlayingThis ? "Pause \(clip.displayTitle)"
                    : (clip.isCompleted ? "Open completed \(clip.displayTitle)"
                       : "Play \(clip.displayTitle)"))

            Menu {
                clipMenuContent(
                    clip: clip,
                    url: appState.libraryStore.url(for: clip),
                    isBusy: busy,
                    isConverting: isConverting
                )
            } label: {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary.opacity(0.65))
                    .frame(width: Theme.minTouchTarget, height: Theme.minTouchTarget)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("More actions for \(clip.displayTitle)")
        }
        .padding(.vertical, 10)
    }

    private var emptyTitle: String {
        if !searchText.isEmpty { return "No matching clips" }
        if selectedCollectionID != nil && filter == .all { return "Collection is empty" }
        switch filter {
        case .all: return "Your shelf is ready"
        case .books: return "No books yet"
        case .articles: return "No articles yet"
        case .unplayed: return "All caught up"
        case .inProgress: return "Nothing in progress"
        case .offline: return "No offline audio yet"
        case .finished: return "Nothing finished yet"
        case .favourites: return "No favourites yet"
        }
    }

    private var emptyMessage: String {
        if !searchText.isEmpty { return "Try a different search term or clear your filter." }
        if selectedCollectionID != nil && filter == .all {
            return "Assign clips from the ••• menu or add matching domains to auto-file them here."
        }
        switch filter {
        case .all: return "Everything you paste, scan, or import appears here automatically for offline listening."
        case .books: return "Tap + to import an EPUB or PDF book onto your shelf."
        case .articles: return "Tap + to save a web link, paste text, or scan a page."
        case .unplayed: return "Unstarted clips will appear here."
        case .inProgress: return "Clips you have started but not finished appear here."
        case .offline: return "Downloaded WAV and M4A clips ready for airplane mode appear here."
        case .finished: return "Clips you listen to the end appear here."
        case .favourites: return "Long-press a clip and choose Favourite to keep it close."
        }
    }


    private var playableVisibleClips: [LibraryClip] {
        playableClips(from: visibleClips)
    }

    private func playableClips(from clips: [LibraryClip]) -> [LibraryClip] {
        clips.filter { clip in
            !isBusy(clip)
                && (clip.isBook || !clip.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func applyQueueOutcome(_ outcome: AppState.LibraryQueueOutcome, for clip: LibraryClip) {
        switch outcome {
        case .started:
            noticeMessage = "Playing \(clip.displayTitle)"
        case .queuedNext:
            noticeMessage = "Queued next: \(clip.displayTitle)"
        case .addedToEnd:
            noticeMessage = "Added to Up Next: \(clip.displayTitle)"
        case .alreadyPlaying:
            noticeMessage = "Already playing: \(clip.displayTitle)"
        case .alreadyQueued:
            noticeMessage = "Already in Up Next: \(clip.displayTitle)"
        case .failed(let message):
            errorMessage = message
        }
    }

    private func queueClipNext(_ clip: LibraryClip) {
        guard !isBusy(clip) else {
            noticeMessage = "Wait until \(clip.displayTitle) finishes processing."
            return
        }
        let outcome = appState.queueLibraryClip(clip, placement: .next)
        applyQueueOutcome(outcome, for: clip)
    }

    private func appendClipToQueue(_ clip: LibraryClip) {
        guard !isBusy(clip) else {
            noticeMessage = "Wait until \(clip.displayTitle) finishes processing."
            return
        }
        let outcome = appState.queueLibraryClip(clip, placement: .end)
        applyQueueOutcome(outcome, for: clip)
    }


    private func playAll(_ clips: [LibraryClip]) {
        errorMessage = nil
        // Play-all opens the first non-busy clip in the live reader and queues the rest.
        let playable = clips.filter {
            !isBusy($0) && ($0.isBook || !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        guard let first = playable.first else {
            noticeMessage = nil
            errorMessage = "None of these clips could be opened."
            return
        }
        appState.playLibraryQueue(playable)
        noticeMessage = playable.count == 1
            ? "Reading \(first.displayTitle)."
            : "Reading \(first.displayTitle). \(playable.count - 1) more in Up Next."
    }

    private func queueAll(_ clips: [LibraryClip]) {
        let targets = clips.filter {
            !isBusy($0) && ($0.isBook || !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        guard !targets.isEmpty else {
            noticeMessage = "Nothing here can be queued right now."
            return
        }
        errorMessage = nil
        // Live stream is a session queue-all must not hijack or park
        // items behind: reject with a reason instead of play-all over it.
        if appState.liveStream.isActive
            && !appState.hasLiveReaderSession
            && appState.player.playingKey == nil {
            noticeMessage = "Stop the live stream first, then add these to Up Next."
            return
        }
        // Idle: play-all starts the first item in the reader, which is
        // the consumer for the rest of the queue.
        if !appState.hasLiveReaderSession && appState.player.playingKey == nil {
            playAll(targets)
            return
        }
        // Clip player active with no reader: only downloaded non-books
        // have a consumer (the player queue). Books/text would sit in
        // readerQueue unconsumed, so report them as skipped instead of
        // silently parking them.
        var queueable = targets
        var skippedNoConsumer = 0
        if appState.player.playingKey != nil && !appState.hasLiveReaderSession {
            queueable = targets.filter {
                !$0.isBook && appState.libraryStore.isClipAudioDownloaded($0)
            }
            skippedNoConsumer = targets.count - queueable.count
        }
        var added = 0
        var already = 0
        var failed = 0
        for clip in queueable {
            switch appState.queueLibraryClip(clip, placement: .end) {
            case .started, .queuedNext, .addedToEnd:
                added += 1
            case .alreadyPlaying, .alreadyQueued:
                already += 1
            case .failed:
                failed += 1
            }
        }
        var parts: [String] = []
        if added > 0 { parts.append("Added \(added) item\(added == 1 ? "" : "s") to Up Next.") }
        if already > 0 { parts.append("\(already) already playing or queued.") }
        if skippedNoConsumer > 0 {
            parts.append("\(skippedNoConsumer) book/text item\(skippedNoConsumer == 1 ? "" : "s") skipped while a clip is playing — open one to start a reader queue.")
        }
        if failed > 0 { parts.append("\(failed) could not be queued.") }
        noticeMessage = parts.isEmpty ? "All visible items are already in Up Next." : parts.joined(separator: " ")
    }

    @ViewBuilder
    private func clipMenuContent(clip: LibraryClip, url: URL, isBusy: Bool, isConverting: Bool) -> some View {
        Button {
            toggleFavouriteVerified(clip)
        } label: {
            Label(clip.isFavourite ? "Unfavourite" : "Favourite", systemImage: clip.isFavourite ? "heart.slash" : "heart")
        }
        if clip.isBook || !clip.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Button {
                queueClipNext(clip)
            } label: {
                Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            .disabled(isBusy)
            Button {
                appendClipToQueue(clip)
            } label: {
                Label("Add to Up Next", systemImage: "list.bullet")
            }
            .disabled(isBusy)
        }
        if !clip.isBook,
           let validatedURL = appState.libraryStore.validatedClipAudioURL(for: clip) {
            // Fingerprint-validated at menu-build time; the stored
            // flag alone can be stale (missing file, wrong voice,
            // edited text), and stale audio must not be shared or
            // exported as the current download.
            if FileManager.default.fileExists(atPath: validatedURL.path) {
                ShareLink(item: validatedURL) {
                    Label("Share audio", systemImage: "square.and.arrow.up")
                }
                .disabled(isBusy)
            } else {
                Button {
                    errorMessage = "The downloaded audio for \"\(clip.displayTitle)\" is missing. Generate it again to restore it."
                } label: {
                    Label("Share audio (file missing)", systemImage: "exclamationmark.triangle")
                }
            }
            if !clip.isBook {
                Button {
                    appState.importCoordinator.request(.edit(clipID: clip.id, text: clip.text))
                } label: {
                    Label("Edit text", systemImage: "square.and.pencil")
                }
                .disabled(isBusy)
                Button {
                    Task { await regenerate(clip) }
                } label: {
                    Label(regeneratingID == clip.id ? "Regenerating…" : "Regenerate audio",
                          systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(isBusy || regeneratingID != nil)
            }
            if clip.filename.lowercased().hasSuffix(".wav") {
                Button {
                    errorMessage = nil
                    noticeMessage = nil
                    Task {
                        do {
                            try await appState.convertClipToM4A(clip)
                            noticeMessage = "Converted to compact M4A."
                        } catch {
                            errorMessage = "M4A conversion failed: \(error.localizedDescription)"
                        }
                    }
                } label: {
                    Label(isConverting ? "Converting…" : "Convert to M4A", systemImage: "arrow.down.circle")
                }
                .disabled(isBusy)
            }
            Button {
                activeFileExport = .clip(clip)
            } label: {
                Label("Save to Files", systemImage: "folder")
            }
            .disabled(isBusy)
        } else if clip.isBook {
            // Visibility from cached chapter stats only; WAV/downloaded
            // chapter scans run inside the chosen action, not while the
            // menu is being built.
            let stats = chapterAudioStats(for: clip, skipFrontMatter: skipFrontMatter)
            let downloadableCount = stats.missing
            if downloadableCount > 0 {
                Button {
                    errorMessage = nil
                    noticeMessage = nil
                    let result = appState.enqueueBookDownload(clip)
                    if let err = result.error {
                        errorMessage = err
                    } else if result.added > 0 {
                        if ProcessInfo.processInfo.isLowPowerModeEnabled {
                            noticeMessage = "Low Power Mode is on, so offline generation may run slower."
                        }
                    } else {
                        noticeMessage = "Those chapters are already queued."
                    }
                } label: {
                    Label(
                        stats.saved == 0
                            ? "Download all chapters (\(downloadableCount))"
                            : "Download remaining \(downloadableCount) chapter\(downloadableCount == 1 ? "" : "s")",
                        systemImage: "arrow.down.circle"
                    )
                }
                .disabled(isBusy)
            }
            if stats.saved > 0 {
                Button {
                    guard compressingBookID == nil else { return }
                    guard !appState.libraryStore.wavChapterAudioURLs(for: clip.id).isEmpty else {
                        noticeMessage = "No WAV chapters to compress — saved chapters are already compact."
                        return
                    }
                    errorMessage = nil
                    noticeMessage = nil
                    compressingBookID = clip.id
                    Task {
                        let result = await appState.libraryStore.compressBookChaptersToM4A(
                            clipID: clip.id,
                            disclosureVoiceName: clip.voiceID != nil ? clip.voiceName : nil
                        )
                        compressingBookID = nil
                        if result.converted > 0 {
                            noticeMessage = "Compressed \(result.converted) chapter\(result.converted == 1 ? "" : "s") to M4A (saved \(PocketFormatters.bytes(result.savedBytes)))."
                        } else {
                            errorMessage = "Could not compress chapter audio to M4A."
                        }
                    }
                } label: {
                    Label(
                        compressingBookID == clip.id
                            ? "Compressing chapters…"
                            : "Compress offline chapters to M4A",
                        systemImage: "arrow.down.circle"
                    )
                }
                .disabled(isBusy || compressingBookID != nil)
            }
            if stats.saved > 0 {
                Button {
                    guard exportingBookID == nil else { return }
                    errorMessage = nil
                    noticeMessage = nil
                    exportingBookID = clip.id
                    Task {
                        let downloadedChapters = appState.libraryStore.downloadedChapterAudio(for: clip)
                        guard !downloadedChapters.isEmpty else {
                            exportingBookID = nil
                            errorMessage = "No downloaded chapters to export yet."
                            return
                        }
                        let outURL = FileManager.default.temporaryDirectory
                            .appendingPathComponent("audiobook-\(UUID().uuidString).m4b")
                        let inputs = downloadedChapters.map {
                            AudioProcessing.AudioChapterInput(title: $0.chapter.title, url: $0.url)
                        }
                        let artworkData = CoverArt.coverURL(for: clip).flatMap { try? Data(contentsOf: $0) }
                        do {
                            try await AudioProcessing.exportM4B(
                                chapters: inputs,
                                title: clip.displayTitle,
                                author: clip.author,
                                artworkData: artworkData,
                                to: outURL
                            )
                            exportingBookID = nil
                            activeFileExport = .audiobook(url: outURL, title: clip.displayTitle)
                        } catch {
                            exportingBookID = nil
                            try? FileManager.default.removeItem(at: outURL)
                            errorMessage = "Audiobook export failed: \(error.localizedDescription)"
                        }
                    }
                } label: {
                    Label(
                        exportingBookID == clip.id
                            ? "Exporting audiobook…"
                            : "Export Audiobook (.m4b) (\(stats.saved)/\(stats.relevant) ch)",
                        systemImage: "headphones"
                    )
                }
                .disabled(isBusy || exportingBookID != nil)
            }
        } else if !clip.isBook {
            Button {
                appState.importCoordinator.request(.edit(clipID: clip.id, text: clip.text))
            } label: {
                Label("Edit text", systemImage: "square.and.pencil")
            }
            .disabled(isBusy)
            Button {
                enqueueOffline(clip)
            } label: {
                let isQueuedOrBusy = regeneratingID == clip.id || downloadProgress?.clipID == clip.id || appState.offlineQueue.hasActiveJob(forClipID: clip.id)
                Label(
                    isQueuedOrBusy
                        ? (downloadStatusText(for: clip) ?? appState.offlineQueueWaitingReason)
                        : "Generate offline audio",
                    systemImage: "arrow.down.circle"
                )
            }
            .disabled(isBusy)
        }
        // Markdown is generated only when chosen, not on menu build.
        Button {
            let docID = ReaderBookmarkStore.documentID(for: clip)
            let savedBookmarks = bookmarkStore.bookmarks(for: docID)
            let savedHighlights = highlightStore.highlights(for: docID)
            guard !savedBookmarks.isEmpty || !savedHighlights.isEmpty else {
                noticeMessage = "No bookmarks or highlights to export for \"\(clip.displayTitle)\"."
                return
            }
            notesSharePayload = NotesSharePayload(
                title: "\(clip.displayTitle) — Notes",
                text: ReaderMarkdownExporter.export(
                    title: clip.displayTitle,
                    author: clip.author,
                    sourceURL: clip.sourceURL,
                    chapters: clip.chapters,
                    bookmarks: savedBookmarks,
                    highlights: savedHighlights
                ))
        } label: {
            Label("Export notes (Markdown)", systemImage: "doc.richtext")
        }
        if !appState.libraryStore.collections.isEmpty {
            Menu {
                Button {
                    moveClip(clip, to: nil)
                } label: {
                    if clip.collectionID == nil {
                        Label("None", systemImage: "checkmark")
                    } else {
                        Text("None")
                    }
                }
                ForEach(appState.libraryStore.collections) { col in
                    Button {
                        moveClip(clip, to: col.id)
                    } label: {
                        if clip.collectionID == col.id {
                            Label(col.name, systemImage: "checkmark")
                        } else {
                            Label(col.name, systemImage: col.icon)
                        }
                    }
                }
            } label: {
                Label("Move to collection", systemImage: "folder")
            }
        }
        Button {
            renameText = clip.displayTitle
            clipToRename = clip
        } label: {
            Label("Rename", systemImage: "pencil")
        }
        // Books store their downloaded copy as saved chapter audio
        // and may have isDownloaded == false with chapters on disk;
        // the delete action must still be reachable whenever any
        // chapter is saved.
        if appState.libraryStore.hasSavedAudioFiles(for: clip)
            || (clip.isBook
                && chapterAudioStats(for: clip, skipFrontMatter: skipFrontMatter).saved > 0) {
            Button(role: .destructive) {
                clipDownloadToDelete = clip
            } label: {
                Label("Delete downloaded copy", systemImage: "arrow.down.circle.dotted")
            }
            .disabled(isBusy)
        }
        Button(role: .destructive) {
            clipToDelete = clip
        } label: {
            Label(clip.isBook ? "Delete book" : "Delete clip", systemImage: "trash")
        }
        .disabled(isBusy)
    }

    private func clipMeta(_ clip: LibraryClip) -> String {
        var parts = [clip.voiceName]
        if let duration = clip.durationSeconds {
            parts.append(PocketFormatters.time(duration))
        }
        if let domain = PocketFormatters.cleanDomain(from: clip.sourceURL) {
            parts.append(domain)
        } else {
            parts.append(clip.createdAt.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.joined(separator: " · ")
    }


    private func resolveVoice(for clip: LibraryClip) -> (voice: VoiceProfile, usedFallback: Bool) {
        appState.resolveVoice(for: clip)
    }

    private func regenerate(_ clip: LibraryClip) async {
        guard regeneratingID == nil, downloadProgress == nil, !clip.isBook else { return }
        errorMessage = nil
        regeneratingID = clip.id
        let resolved = resolveVoice(for: clip)
        let checkpointID = GenerationStorage.checkpointIdentity(clipID: clip.id, chapterIndex: nil, text: clip.text)
        let checkpointInfo = appState.engine.preparedCheckpointInfo(for: clip.text)
        let isResuming = GenerationCheckpointStore().hasResumableProgress(
            identity: checkpointID,
            textHash: checkpointInfo.textHash,
            chunkTotal: checkpointInfo.chunkTotal
        )
        appState.libraryStore.beginDownload(clipID: clip.id, isResuming: isResuming)
        defer {
            regeneratingID = nil
            appState.libraryStore.endDownload(clipID: clip.id)
        }
        let startSelected = appState.selectedVoice
        let startVoice = resolved.voice
        do {
            let synthesis = try await appState.engine.synthesizeLong(
                text: clip.text,
                voice: resolved.voice,
                progress: { _, _ in },
                onDetailedProgress: { progress in
                    appState.libraryStore.updateDownloadProgress(clipID: clip.id, progress: progress)
                },
                checkpointID: checkpointID,
                voiceProvider: {
                    if appState.selectedVoice != startSelected {
                        return appState.selectedVoice
                    }
                    return startVoice
                },
                discardCheckpointOnSuccess: false
            )
            defer {
                if !synthesis.fromCache {
                    try? FileManager.default.removeItem(at: synthesis.url)
                }
            }
            let restored = try await appState.libraryStore.restoreDownloadAsync(
                clip, wavFileURL: synthesis.url,
                voice: resolved.voice, expectedText: clip.text,
                languageRaw: clip.preferredLanguageRaw ?? appState.engine.language.rawValue)
            if restored {
                appState.engine.discardCheckpoint(identity: checkpointID)
            }
            if restored {
                try await appState.convertClipToM4A(clip)
            }
            if restored && resolved.usedFallback {
                noticeMessage = "The original voice “\(clip.voiceName)” is no longer available, so this clip was regenerated with \(resolved.voice.name)."
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "Couldn't regenerate this clip: \(error.localizedDescription)"
        }
    }

    /// Debounced note search: rapid keystrokes coalesce into one
    /// bookmark/highlight scan 200 ms after typing pauses. Final
    /// hits are identical to computing on every keystroke.
    private func scheduleNoteSearch() {
        noteSearchTask?.cancel()
        noteSearchTask = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            refreshNoteHits()
        }
    }

    private func refreshNoteHits() {
        noteSearchTask?.cancel()
        noteSearchTask = nil
        noteHits = computeNoteSearchHits()
        lastNoteSearchClipCount = appState.libraryStore.clips.count
    }

    private func noteSearchNeedsRefresh() -> Bool {
        if appState.libraryStore.clips.count != lastNoteSearchClipCount {
            return true
        }
        return noteHits.contains { hit in
            guard let clip = appState.libraryStore.clip(withID: hit.clipID) else {
                return true
            }
            return clip.displayTitle != hit.clipTitle || clip.isBook != hit.isBook
        }
    }

    /// Computed on search-text change / appear and stored in @State;
    /// as a computed property it rebuilt the clip dictionary and
    /// rescanned every bookmark/highlight on every render while
    /// searching.
    private func computeNoteSearchHits() -> [NoteSearchHit] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let clipsByDocID: [String: LibraryClip] = Dictionary(
            appState.libraryStore.clips.map { (ReaderBookmarkStore.documentID(for: $0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var hits: [NoteSearchHit] = []
        for entry in highlightStore.allHighlights() {
            guard let clip = clipsByDocID[entry.documentID] else { continue }
            let h = entry.highlight
            let matches = h.snippet.localizedCaseInsensitiveContains(query)
                || h.note.localizedCaseInsensitiveContains(query)
            guard matches else { continue }
            hits.append(NoteSearchHit(
                id: "h-\(h.id.uuidString)",
                clipID: clip.id,
                clipTitle: clip.displayTitle,
                isBook: clip.isBook,
                kind: "Highlight",
                chapterIndex: h.chapterIndex,
                sentenceIndex: h.sentenceIndex,
                snippet: h.snippet,
                note: h.note.isEmpty ? nil : h.note
            ))
        }
        for entry in bookmarkStore.allBookmarks() {
            guard let clip = clipsByDocID[entry.documentID] else { continue }
            let b = entry.bookmark
            let noteText = b.note ?? ""
            let matches = b.snippet.localizedCaseInsensitiveContains(query)
                || noteText.localizedCaseInsensitiveContains(query)
            guard matches else { continue }
            hits.append(NoteSearchHit(
                id: "b-\(b.id.uuidString)",
                clipID: clip.id,
                clipTitle: clip.displayTitle,
                isBook: clip.isBook,
                kind: "Bookmark",
                chapterIndex: b.chapterIndex,
                sentenceIndex: b.sentenceIndex,
                snippet: b.snippet,
                note: noteText.isEmpty ? nil : noteText
            ))
        }
        return Array(hits.prefix(20))
    }

    private func openSearchHit(clipID: UUID, chapterIndex: Int?, sentenceIndex: Int) {
        guard let clip = appState.libraryStore.clip(withID: clipID) else {
            noticeMessage = "That item is no longer in your library."
            return
        }
        if let chapterIndex, clip.isBook {
            appState.openLibraryBook(clip, chapter: chapterIndex, sentence: sentenceIndex)
        } else {
            appState.openLibraryClip(clip, sentence: sentenceIndex)
        }
    }

    @ViewBuilder
    private func unifiedSearchSection(accent: Color) -> some View {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let notes = noteHits
        let hasBooks = appState.libraryStore.clips.contains(where: \.isBook)
        let hasArticles = appState.libraryStore.clips.contains(where: { !$0.isBook })
        VStack(alignment: .leading, spacing: 12) {
            if !notes.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("IN NOTES & HIGHLIGHTS")
                        .font(.caption2.weight(.bold)).tracking(1.1)
                        .foregroundStyle(Theme.textSecondary)
                    ForEach(notes) { hit in
                        Button {
                            openSearchHit(clipID: hit.clipID,
                                          chapterIndex: hit.chapterIndex,
                                          sentenceIndex: hit.sentenceIndex)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(hit.clipTitle) · \(hit.kind)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(accent)
                                    .lineLimit(1)
                                Text(hit.snippet)
                                    .font(.system(.subheadline, design: .serif))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(2)
                                if let note = hit.note {
                                    Text(note)
                                        .font(.caption)
                                        .foregroundStyle(Theme.textSecondary)
                                        .lineLimit(2)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if hasBooks && query.count >= 3 {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("INSIDE BOOK CHAPTERS")
                            .font(.caption2.weight(.bold)).tracking(1.1)
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        if isSearchingChapters {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel("Searching chapters")
                        } else {
                            Button(chapterSearchCompletedQuery == query ? "Search again" : "Search chapters") {
                                runChapterSearch(query: query)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                            .frame(minHeight: Theme.minTouchTarget)
                            .buttonStyle(.plain)
                        }
                    }
                    if chapterSearchCompletedQuery == query && chapterSearchHits.isEmpty
                        && !isSearchingChapters {
                        Text("No chapter matches for “\(query)”.")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(chapterSearchHits) { hit in
                        Button {
                            openSearchHit(clipID: hit.clipID,
                                          chapterIndex: hit.chapterIndex,
                                          sentenceIndex: hit.sentenceIndex)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(hit.clipTitle) · \(hit.chapterTitle)")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(accent)
                                    .lineLimit(1)
                                Text(hit.snippet)
                                    .font(.system(.subheadline, design: .serif))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if hasArticles && query.count >= 3 {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("INSIDE ARTICLES")
                            .font(.caption2.weight(.bold)).tracking(1.1)
                            .foregroundStyle(Theme.textSecondary)
                        Spacer()
                        if isSearchingArticles {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel("Searching articles")
                        } else {
                            Button(articleSearchCompletedQuery == query ? "Search again" : "Search articles") {
                                runArticleSearch(query: query)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                            .frame(minHeight: Theme.minTouchTarget)
                            .buttonStyle(.plain)
                        }
                    }
                    if articleSearchCompletedQuery == query && articleSearchHits.isEmpty
                        && !isSearchingArticles {
                        Text("No article matches for “\(query)”.")
                            .font(.caption)
                            .foregroundStyle(Theme.textSecondary)
                    }
                    ForEach(articleSearchHits) { hit in
                        Button {
                            openSearchHit(clipID: hit.clipID,
                                          chapterIndex: nil,
                                          sentenceIndex: hit.sentenceIndex)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(hit.clipTitle)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(accent)
                                    .lineLimit(1)
                                Text(hit.snippet)
                                    .font(.system(.subheadline, design: .serif))
                                    .foregroundStyle(Theme.textPrimary)
                                    .lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(Theme.surfaceColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(Theme.hairline, lineWidth: 0.75))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.top, 8)
    }

    /// Structured (not detached) search: cancelling the outer task
    /// propagates into the loop, and a generation token stops a stale
    /// result landing after the query/tab changed.
    private func runChapterSearch(query: String) {
        chapterSearchTask?.cancel()
        chapterSearchGeneration += 1
        let generation = chapterSearchGeneration
        let books = appState.libraryStore.clips.filter(\.isBook)
        guard !books.isEmpty else {
            chapterSearchCompletedQuery = query
            return
        }
        isSearchingChapters = true
        chapterSearchHits = []
        chapterSearchCompletedQuery = nil
        let libraryRoot = AppDirectories.library
        chapterSearchTask = Task(priority: .utility) {
            let found = await Self.searchChapters(
                books: books, query: query, libraryRoot: libraryRoot)
            guard !Task.isCancelled, generation == chapterSearchGeneration else { return }
            chapterSearchHits = found
            chapterSearchCompletedQuery = query
            isSearchingChapters = false
        }
    }

    private nonisolated static func searchChapters(
        books: [LibraryClip], query: String, libraryRoot: URL
    ) async -> [ChapterSearchHit] {
        var results: [ChapterSearchHit] = []
        for book in books {
            if Task.isCancelled || results.count >= 20 { break }
            for chapter in (book.chapters ?? []) {
                if Task.isCancelled || results.count >= 20 { break }
                let chapterURL = AppDirectories.chapterTextURL(
                    clipID: book.id,
                    index: chapter.index,
                    under: libraryRoot
                )
                guard let data = try? Data(contentsOf: chapterURL),
                      let text = String(data: data, encoding: .utf8),
                      text.localizedCaseInsensitiveContains(query) else { continue }
                let sentences = LiveReaderPlayer.sentences(for: text)
                if let idx = sentences.firstIndex(where: { $0.text.localizedCaseInsensitiveContains(query) }) {
                    results.append(ChapterSearchHit(
                        clipID: book.id,
                        clipTitle: book.displayTitle,
                        chapterIndex: chapter.index,
                        chapterTitle: chapter.title,
                        sentenceIndex: idx,
                        snippet: String(sentences[idx].text.prefix(180))
                    ))
                }
            }
        }
        return results
    }

    private func runArticleSearch(query: String) {
        articleSearchTask?.cancel()
        articleSearchGeneration += 1
        let generation = articleSearchGeneration
        let articles = appState.libraryStore.clips.filter { !$0.isBook }
        guard !articles.isEmpty else {
            articleSearchCompletedQuery = query
            return
        }
        isSearchingArticles = true
        articleSearchHits = []
        articleSearchCompletedQuery = nil
        articleSearchTask = Task(priority: .utility) {
            let found = await Self.searchArticles(articles: articles, query: query)
            guard !Task.isCancelled, generation == articleSearchGeneration else { return }
            articleSearchHits = found
            articleSearchCompletedQuery = query
            isSearchingArticles = false
        }
    }

    private nonisolated static func searchArticles(
        articles: [LibraryClip], query: String
    ) async -> [ArticleSearchHit] {
        var results: [ArticleSearchHit] = []
        for clip in articles {
            if Task.isCancelled || results.count >= 20 { break }
            guard clip.text.localizedCaseInsensitiveContains(query) else { continue }
            let sentences = LiveReaderPlayer.sentences(for: clip.text)
            if let idx = sentences.firstIndex(where: { $0.text.localizedCaseInsensitiveContains(query) }) {
                results.append(ArticleSearchHit(
                    clipID: clip.id,
                    clipTitle: clip.displayTitle,
                    sentenceIndex: idx,
                    snippet: String(sentences[idx].text.prefix(180))
                ))
            }
        }
        return results
    }

    private func sanitizedFilename(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>").union(.controlCharacters)
        let cleaned = raw
            .components(separatedBy: forbidden)
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if cleaned.isEmpty { return "Pocket Reader clip" }
        return String(cleaned.prefix(80))
    }
}

/// FileDocument wrapper so clips (WAV or M4A) can be saved to Files via fileExporter.
struct WAVFileDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        var types: [UTType] = [.wav, .mpeg4Audio]
        if let m4b = UTType(filenameExtension: "m4b"), !types.contains(m4b) {
            types.append(m4b)
        }
        return types
    }

    var url: URL?
    var data: Data?

    init(url: URL) {
        self.url = url
    }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = contents
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        if let data {
            return FileWrapper(regularFileWithContents: data)
        }
        guard let url else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try FileWrapper(url: url, options: .immediate)
    }
}

/// Horizontal swipe-action wrapper for ScrollView cards (does not block vertical scroll).
private struct SwipeableClipRow<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    var onPlayNext: () -> Void
    var onToggleFavourite: () -> Void
    var onDelete: () -> Void
    @ViewBuilder var content: Content

    @State private var offsetX: CGFloat = 0

    var body: some View {
        ZStack {
            HStack {
                if offsetX > 12 {
                    Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 14)
                        .frame(maxHeight: .infinity)
                        .background(Theme.accentColor, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                }
                Spacer(minLength: 0)
                if offsetX < -12 {
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { offsetX = 0 }
                            onToggleFavourite()
                        } label: {
                            Image(systemName: "heart.fill")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Theme.onAccent)
                                .frame(width: 52)
                                .frame(maxHeight: .infinity)
                                .background(Theme.accentColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Toggle favourite")

                        Button {
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { offsetX = 0 }
                            onDelete()
                        } label: {
                            Image(systemName: "trash.fill")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(colorScheme == .dark ? Theme.onAccent : Color.white)
                                .frame(width: 52)
                                .frame(maxHeight: .infinity)
                                .background(Theme.danger, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete clip")
                    }
                    .padding(.vertical, 2)
                }
            }

            content
                .offset(x: offsetX)
                .accessibilityAction(named: "Play next") { onPlayNext() }
                .accessibilityAction(named: "Toggle favourite") { onToggleFavourite() }
                .accessibilityAction(named: "Delete") { onDelete() }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            let dx = value.translation.width
                            let dy = value.translation.height
                            guard abs(dx) > abs(dy) * 1.3 else { return }
                            offsetX = max(-130, min(96, dx))
                        }
                        .onEnded { value in
                            let dx = value.translation.width
                            let dy = value.translation.height
                            guard abs(dx) > abs(dy) * 1.3 else {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { offsetX = 0 }
                                return
                            }
                            if dx > 64 {
                                onPlayNext()
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { offsetX = 0 }
                            } else if dx < -54 {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { offsetX = -124 }
                            } else {
                                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { offsetX = 0 }
                            }
                        }
                )
        }
    }
}
