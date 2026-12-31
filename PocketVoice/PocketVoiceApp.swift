import BackgroundTasks
import Observation
import SwiftUI
import UIKit

/// Once-only `BGTask.setTaskCompleted` gate. The expiration handler must
/// complete the task promptly even when the drain is stuck inside CoreML
/// and cannot observe cancellation; the drain's own completion then
/// becomes a no-op instead of a double-complete.
final class BGTaskCompletionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let onComplete: @Sendable (Bool) -> Void

    init(onComplete: @escaping @Sendable (Bool) -> Void) {
        self.onComplete = onComplete
    }

    @discardableResult
    func complete(success: Bool) -> Bool {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return false
        }
        completed = true
        lock.unlock()
        onComplete(success)
        return true
    }

    var isCompleted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }
}

/// Deterministic demo data for CI screenshots (Robustness Phase 1).
///
/// Enabled only by an explicit launch argument / environment variable, so a
/// normal launch is untouched:
///   xcrun simctl launch <sim> com.vignesh.pocketvoice --pocketvoice-screenshot-seed
///   SIMCTL_CHILD_POCKETVOICE_SCREENSHOT_SEED=1 xcrun simctl launch <sim> com.vignesh.pocketvoice
///
/// When enabled it bypasses onboarding, clears any last-document resume (the
/// app must land on Home; the reader is opened explicitly via
/// `--pocketvoice-screenshot-route=reader`; never `simctl openurl`, which
/// shows the system "Open in Pocket Reader?" prompt over every capture),
/// seeds listening stats, and — only if
/// the library is missing/empty — writes seeded clips/collection/chapter
/// text. It never overwrites a non-empty library, so accidentally passing
/// the flag on a real device cannot destroy user data. Seeded clips are
/// `isDownloaded == false` with no audio file: screenshots prove layout and
/// text, never audio. Dates are fixed offsets from a fixed epoch so the
/// seeded library is byte-stable across runs.
enum ScreenshotSeed {
    static let launchArgument = "--pocketvoice-screenshot-seed"
    static let environmentKey = "POCKETVOICE_SCREENSHOT_SEED"
    /// Route selected at launch, e.g. `--pocketvoice-screenshot-route=library`
    /// or `POCKETVOICE_SCREENSHOT_ROUTE=library`. Launch-time routing avoids
    /// `simctl openurl`, whose system confirmation prompt overlays the app
    /// and never delivers the deep link in CI (identical Home screenshots).
    static let routeArgumentPrefix = "--pocketvoice-screenshot-route="
    static let routeEnvironmentKey = "POCKETVOICE_SCREENSHOT_ROUTE"

    static var requestedRoute: String? {
        requestedRoute(arguments: ProcessInfo.processInfo.arguments,
                       environment: ProcessInfo.processInfo.environment)
    }

    static func requestedRoute(arguments: [String], environment: [String: String]) -> String? {
        if let arg = arguments.first(where: { $0.hasPrefix(routeArgumentPrefix) }) {
            let value = String(arg.dropFirst(routeArgumentPrefix.count))
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !value.isEmpty { return value }
        }
        let env = environment[routeEnvironmentKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return (env?.isEmpty == false) ? env : nil
    }

    static var isEnabled: Bool {
        isEnabled(
            arguments: ProcessInfo.processInfo.arguments,
            environment: ProcessInfo.processInfo.environment
        )
    }

    static func isEnabled(arguments: [String], environment: [String: String]) -> Bool {
        arguments.contains(launchArgument) || environment[environmentKey] == "1"
    }

    // Deterministic IDs (5EED = seed) so deep links and tests are stable.
    static let bookClipID = UUID(uuidString: "5EED0001-0000-4000-8000-000000000001")!
    static let articleClipID = UUID(uuidString: "5EED0002-0000-4000-8000-000000000002")!
    static let noteClipID = UUID(uuidString: "5EED0003-0000-4000-8000-000000000003")!
    static let collectionID = UUID(uuidString: "5EED0004-0000-4000-8000-000000000004")!

    static let readerTitle = "The Quiet Craft of Listening"
    static let readerText = """
    Listening is a craft. A good reader gives every sentence room to land, \
    and a good listener lets the words arrive at their own pace.

    Pocket Reader keeps your place on warm paper, highlights each sentence \
    as it is spoken, and lets you tap any line to hear it again. Books, \
    articles, and notes all live in one calm library.

    When you are ready, close your eyes. The story will keep reading, and \
    your place will be waiting when you come back.
    """

    private static let chapterOneText = """
    Chapter One. The house at the end of the lane had stood empty for a \
    hundred years, and everyone in the village had a story about why.

    Mara had heard them all. She had also heard the one thing nobody else \
    seemed to notice: on quiet nights, the house hummed, very softly, like \
    a kettle just before it sings.
    """

    private static let chapterTwoText = """
    Chapter Two. Inside, the rooms were smaller than Mara expected, and \
    warmer. Every wall held a shelf, and every shelf held a book with its \
    spine turned inward, titles hidden.

    She reached for the nearest one. It opened by itself, to a page that \
    began with her name.
    """

    /// Fixed epoch (2026-01-01T00:00:00Z) minus per-clip offsets: stable
    /// ordering and ages in screenshots regardless of when CI runs.
    private static let epoch = Date(timeIntervalSince1970: 1_767_225_600)

    static var clips: [LibraryClip] {
        [
            LibraryClip(
                id: bookClipID,
                text: "",
                voiceName: "Alba",
                voicePresetID: "alba",
                filename: "\(bookClipID.uuidString).wav",
                createdAt: epoch.addingTimeInterval(-86_400),
                title: "The House at the End of the Lane",
                isFavourite: true,
                isDownloaded: false,
                chapters: [
                    BookChapter(index: 0, title: "Chapter One",
                                characterCount: chapterOneText.count, lastSentence: 2),
                    BookChapter(index: 1, title: "Chapter Two",
                                characterCount: chapterTwoText.count),
                ],
                bookSourceKind: .epub,
                currentChapterIndex: 0,
                author: "A. Example",
                hasCustomVoice: true
            ),
            LibraryClip(
                id: articleClipID,
                text: readerText,
                voiceName: "Alba",
                voicePresetID: "alba",
                filename: "\(articleClipID.uuidString).wav",
                createdAt: epoch.addingTimeInterval(-3_600),
                sourceURL: "https://example.com/quiet-craft-of-listening",
                sourceTitle: readerTitle,
                title: readerTitle,
                isFavourite: true,
                isDownloaded: false,
                collectionID: collectionID,
                author: "Pocket Reader Journal",
                hasCustomVoice: true
            ),
            LibraryClip(
                id: noteClipID,
                text: "Ideas for the weekend: finish chapter two, record a short voice sample, and export the article for the train ride.",
                voiceName: "Alba",
                voicePresetID: "alba",
                filename: "\(noteClipID.uuidString).wav",
                createdAt: epoch.addingTimeInterval(-1_800),
                title: "Weekend notes",
                isDownloaded: false,
                hasCustomVoice: true
            ),
        ]
    }

    static var collections: [LibraryCollection] {
        [
            LibraryCollection(
                id: collectionID,
                name: "Reading List",
                icon: "bookmark.fill",
                createdAt: epoch.addingTimeInterval(-172_800),
                preferredVoicePresetID: "alba",
                preferredVoiceName: "Alba"
            ),
        ]
    }

    /// Applies the seed if (and only if) it was requested. Must run before
    /// `LibraryStore` loads, hence the hook in `AppState.libraryStore`'s
    /// initializer. Returns true when the seed was applied.
    @discardableResult
    static func applyIfRequested(
        enabled: Bool? = nil,
        defaults: UserDefaults = .standard,
        libraryRoot: URL = AppDirectories.library,
        now: Date = Date()
    ) -> Bool {
        guard enabled ?? isEnabled else { return false }

        // Onboarding bypass + land on Home (no last-document auto-resume).
        // Keys mirror AppState's last-document keys in this file.
        defaults.set(true, forKey: "hasSeenOnboarding")
        for key in ["lastReaderClipID", "lastReaderChapter", "lastReaderText",
                    "lastReaderTitle", "lastReaderSentence", "lastReaderVoiceKey",
                    "lastReaderResumePending"] {
            defaults.removeObject(forKey: key)
        }

        // Listening stats: a 5-day streak ending today (relative to `now`,
        // so Stats never shows an empty/expired streak in screenshots).
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        var days: [String] = []
        var seconds: [String: Double] = [:]
        for offset in 0..<5 {
            guard let day = Calendar.current.date(byAdding: .day, value: -offset, to: now) else { continue }
            let key = formatter.string(from: day)
            days.append(key)
            seconds[key] = Double(1_800 - offset * 300)
        }
        defaults.set(days.sorted(), forKey: "listeningDays")
        defaults.set(seconds, forKey: "listeningSecondsByDay")

        seedLibraryIfEmpty(libraryRoot: libraryRoot)
        return true
    }

    @MainActor
    static func makeLibraryStore() -> LibraryStore {
        applyIfRequested()
        return LibraryStore()
    }

    private static func seedLibraryIfEmpty(libraryRoot: URL) {
        let fm = FileManager.default
        let clipsURL = libraryRoot.appendingPathComponent("clips.json")
        if let data = try? Data(contentsOf: clipsURL), !data.isEmpty {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            if let existing = try? decoder.decode([LibraryClip].self, from: data),
               !existing.isEmpty {
                return // Never overwrite a real library.
            }
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            try fm.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
            try encoder.encode(clips).write(to: clipsURL, options: .atomic)
            let collectionsURL = libraryRoot.appendingPathComponent("collections.json")
            if !fm.fileExists(atPath: collectionsURL.path) {
                try encoder.encode(collections).write(to: collectionsURL, options: .atomic)
            }
            // Chapter text sidecars so the seeded book actually opens.
            for (index, text) in [chapterOneText, chapterTwoText].enumerated() {
                let url = AppDirectories.chapterTextURL(
                    clipID: bookClipID, index: index, under: libraryRoot)
                try fm.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(text.utf8).write(to: url, options: .atomic)
            }
        } catch {
            // Screenshots then show the empty state and the PNG-difference
            // assertions in CI fail loudly; never crash launch over seed data.
            NSLog("ScreenshotSeed failed: %@", error.localizedDescription)
        }
    }
}

enum AppTab: Hashable {
    case home
    case library
    case speak   // "Create" tab in v2 UI
    case voices
    case clone   // utility route from Voices / Home
    case stats   // utility route from Home streak card / iPad sidebar
    case about   // utility route from Home gear button / iPad sidebar
}

/// Shared app state: the TTS engine, voice/library stores, player, and the
/// currently selected voice. Everything runs on-device; there is no backend.
@Observable
@MainActor
final class AppState {
    /// Weak reference for system extensions / CarPlay scenes.
    static weak var shared: AppState?

    let engine = TTSEngine()
    let voiceStore = VoiceStore()
    // Screenshot seed must write clips.json before LibraryStore loads it.
    let libraryStore = ScreenshotSeed.makeLibraryStore()
    let player = AudioPlayer()
    let liveStream = LiveStreamPlayer()
    let pronunciationStore = PronunciationStore()
    let importCoordinator = ImportCoordinator()
    let offlineQueue = OfflineGenerationQueue()
    @ObservationIgnored private var queueTask: Task<Void, Never>?
    /// BGProcessingTask drain handle. Delete/cancel/voice-delete/
    /// user-pause must cancel this drain too, not only the
    /// foreground queueTask: a BG drain that ignored cancellation
    /// kept generating (CPU) for a job the user had deleted, and
    /// only the save-time identity guard prevented resurrection.
    @ObservationIgnored private var backgroundQueueTask: Task<Void, Never>?
    @ObservationIgnored private var queueBackoffTask: Task<Void, Never>?
    @ObservationIgnored private var queueTaskID = 0
    @ObservationIgnored private var queueRunID = 0
    /// Consecutive model-level (CoreML/E5RT) failures in the offline queue;
    /// drives the staged self-heal circuit breaker. Reset on any success.
    @ObservationIgnored private var consecutiveModelFailures = 0
    @ObservationIgnored private var queuePausedForBackground = false
    /// Language to restore after a queue drain switched the engine for
    /// a foreign-language job but foreground synthesis was busy at
    /// drain end. Without this the engine stayed on the queue job's
    /// language for later previews/reader sentences.
    @ObservationIgnored private var pendingLanguageRestore: SpeechLanguage?
    @ObservationIgnored private var sharedInboxURLInFlight: String?
    @ObservationIgnored private var pendingOpenTask: Task<Void, Never>?
    var isProcessingOfflineQueue = false

    var selectedTab: AppTab = .home {
        didSet {
            if selectedTab == .speak {
                selectedTab = .library
                importCoordinator.request(.write)
            }
        }
    }
    var presentPlayer = false
    var presentSettings = false
    @ObservationIgnored private var deferredSettingsTask: Task<Void, Never>?

    func openSettings() {
        deferredSettingsTask?.cancel()
        deferredSettingsTask = nil
        if importCoordinator.hasActivePresentation {
            importCoordinator.dismissAllPresentations()
            deferredSettingsTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, let self else { return }
                self.deferredSettingsTask = nil
                self.presentSettings = true
            }
        } else {
            presentSettings = true
        }
    }

    func cancelPendingSettingsPresentation() {
        deferredSettingsTask?.cancel()
        deferredSettingsTask = nil
        presentSettings = false
    }
    /// Remaining library clips after Play all. The reader opens the next
    /// clip when the current session finishes.
    var readerQueue: [UUID] = []

    /// Direct action chosen from Home Quick Add; SpeakView executes it
    /// immediately on arrival (paste / URL / link / file / scan / feed).
    enum PendingAddAction: Equatable {
        case paste, url, link(String), file, scan, feed
    }
    var pendingAddAction: PendingAddAction?
    /// When true, CloneView opens the audio/video file importer immediately on arrival.
    var pendingCloneUpload = false

    /// Filter chosen from Home Browse chips; Library consumes it.
    var pendingLibraryFilter: String?

    /// Hoisted live reader: minimising the reader keeps playback going
    /// in the mini-player instead of stopping it. The session text/title
    /// identify the current document so reopening resumes in place and
    /// only genuinely new text restarts generation.
    let liveReader = LiveReaderPlayer()
    /// True while the reader's settings sheet is previewing a voice
    /// through `player`. That preview must not stop the reader session
    /// it belongs to (the reader is paused for it and resumes after);
    /// any other clip playback stops the reader so the two never play
    /// at once. Set/cleared by LiveReaderView's preview lifecycle.
    @ObservationIgnored var isReaderVoicePreviewActive = false
    var presentLiveReader = false
    var liveReaderText = ""
    var liveReaderTitle = ""
    var liveReaderClipID: UUID?
    var liveReaderChapterIndex: Int?
    var liveReaderSettings: LiveReaderSettings?
    @ObservationIgnored var onSaveLiveReader: ((URL) -> Void)?

    var hasLiveReaderSession: Bool {
        !liveReader.sentences.isEmpty && !liveReader.isFinished
    }

    func openLiveReader(text: String, title: String,
                        settings: LiveReaderSettings,
                        clipID: UUID? = nil,
                        chapterIndex: Int? = nil,
                        resumeSentence: Int = 0,
                        resumePaused: Bool = false,
                        onSave: @escaping (URL) -> Void) {
        liveReaderText = text
        liveReaderTitle = title
        liveReaderClipID = clipID
        liveReaderChapterIndex = chapterIndex
        liveReaderSettings = settings
        onSaveLiveReader = onSave
        liveReaderResumeSentence = max(0, resumeSentence)
        liveReaderResumePaused = resumePaused
        persistLastDocument(sentence: max(0, resumeSentence))
        recordListeningDay()
        presentLiveReader = true
    }

    func openLibraryBook(_ clip: LibraryClip, chapter: Int? = nil, sentence: Int? = nil, autoplay: Bool = true) {
        pendingOpenTask?.cancel()
        pendingOpenTask = nil
        guard let chapters = clip.chapters, !chapters.isEmpty else {
            openLibraryClip(clip, sentence: sentence)
            return
        }
        let targetIndex = min(max(0, chapter ?? clip.currentChapterIndex ?? 0), chapters.count - 1)
        let chapterMeta = chapters[targetIndex]
        let loadedText = (try? libraryStore.chapterText(clipID: clip.id, chapterIndex: targetIndex)) ?? ""
        let resolved = resolveVoice(for: clip)
        let resolvedRate = resolveRate(for: clip)
        let second = PresetVoices.all.first { $0.presetID != resolved.voice.presetID }
            ?? PresetVoices.defaultVoice
        let performOpen = { @MainActor [weak self] in
            guard let self else { return }
            self.openLiveReader(
                text: loadedText,
                title: clip.displayTitle,
                settings: LiveReaderSettings(
                    voice: resolved.voice,
                    secondVoice: second,
                    controls: VoiceControls(speed: Double(resolvedRate), pitchSemitones: 0),
                    expressiveness: self.engine.expressiveness,
                    dialogue: false
                ),
                clipID: clip.id,
                chapterIndex: targetIndex,
                resumeSentence: max(0, sentence ?? chapterMeta.lastSentence),
                resumePaused: !autoplay,
                onSave: { [weak self] fileURL in
                    Task { @MainActor [weak self] in
                        defer { try? FileManager.default.removeItem(at: fileURL) }
                        guard let self else { return }
                        // The assembled file is for the chapter that
                        // was opened, not wherever the reader has
                        // navigated since; saving under the live
                        // index mislabelled another chapter's audio.
                        // Deleted/edited since open: do not resurrect.
                        guard self.libraryStore.clip(withID: clip.id) != nil,
                              (try? self.libraryStore.chapterText(
                                  clipID: clip.id, chapterIndex: targetIndex)) == loadedText
                        else { return }
                        do {
                            _ = try await self.libraryStore.saveChapterAudioAsM4AAsync(
                                wavFileURL: fileURL,
                                clipID: clip.id,
                                chapterIndex: targetIndex,
                                disclosureVoiceName: resolved.voice.isCloned ? resolved.voice.name : nil
                            )
                            guard self.libraryStore.clip(withID: clip.id) != nil,
                                  (try? self.libraryStore.chapterText(
                                      clipID: clip.id, chapterIndex: targetIndex)) == loadedText
                            else {
                                self.libraryStore.removeChapterAudio(
                                    clipID: clip.id, chapterIndex: targetIndex)
                                return
                            }
                            self.markOfflineQueueSatisfied(clipID: clip.id, chapterIndex: targetIndex)
                            self.importCoordinator.notice = "Saved offline audio for Chapter \(targetIndex + 1)."
                        } catch {
                            self.importCoordinator.errorMessage = "Couldn't save chapter audio: \(error.localizedDescription)"
                        }
                    }
                }
            )
        }
        if let rawLang = clip.preferredLanguageRaw,
           let targetLang = SpeechLanguage(rawValue: rawLang),
           targetLang != engine.language,
           engine.isLanguageCached(targetLang) {
            pendingOpenTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.engine.setLanguage(targetLang, autoPrepare: false)
                guard !Task.isCancelled else { return }
                self.pendingOpenTask = nil
                performOpen()
            }
            return
        }
        performOpen()
    }

    // MARK: - Book-first open (resume last document on launch)

    var liveReaderResumeSentence = 0
    var liveReaderResumePaused = false
    @ObservationIgnored var didHandleLaunchDeepLink = false
    static let lastDocClipIDKey = "lastReaderClipID"
    static let lastDocChapterKey = "lastReaderChapter"
    static let lastDocTextKey = "lastReaderText"
    static let lastDocTitleKey = "lastReaderTitle"
    static let lastDocSentenceKey = "lastReaderSentence"
    static let lastDocVoiceKey = "lastReaderVoiceKey"
    private static let resumePendingKey = "lastReaderResumePending"

    func persistLastDocument(sentence: Int, defaults: UserDefaults = .standard) {
        if let clipID = liveReaderClipID {
            defaults.set(clipID.uuidString, forKey: Self.lastDocClipIDKey)
            if let chapterIndex = liveReaderChapterIndex {
                defaults.set(chapterIndex, forKey: Self.lastDocChapterKey)
            } else {
                defaults.removeObject(forKey: Self.lastDocChapterKey)
            }
            defaults.removeObject(forKey: Self.lastDocTextKey)
            defaults.set(liveReaderTitle, forKey: Self.lastDocTitleKey)
            defaults.set(max(0, sentence), forKey: Self.lastDocSentenceKey)
            defaults.set(selectedVoiceKey, forKey: Self.lastDocVoiceKey)
            return
        }
        guard !liveReaderText.isEmpty else { return }
        defaults.removeObject(forKey: Self.lastDocClipIDKey)
        defaults.removeObject(forKey: Self.lastDocChapterKey)
        defaults.set(liveReaderText, forKey: Self.lastDocTextKey)
        defaults.set(liveReaderTitle, forKey: Self.lastDocTitleKey)
        defaults.set(max(0, sentence), forKey: Self.lastDocSentenceKey)
        defaults.set(selectedVoiceKey, forKey: Self.lastDocVoiceKey)
    }

    func markResumeAppeared() {
        UserDefaults.standard.removeObject(forKey: Self.resumePendingKey)
    }

    func clearLastDocument(defaults: UserDefaults = .standard) {
        for key in [Self.lastDocClipIDKey, Self.lastDocChapterKey,
                    Self.lastDocTextKey, Self.lastDocTitleKey,
                    Self.lastDocSentenceKey, Self.lastDocVoiceKey] {
            defaults.removeObject(forKey: key)
        }
    }

    var lastDocumentSummary: (title: String, sentence: Int)? {
        lastDocumentSummary(defaults: .standard)
    }

    func lastDocumentSummary(defaults: UserDefaults) -> (title: String, sentence: Int)? {
        if let idString = defaults.string(forKey: Self.lastDocClipIDKey),
           let uuid = UUID(uuidString: idString) {
            guard let clip = libraryStore.clips.first(where: { $0.id == uuid }) else {
                clearLastDocument(defaults: defaults)
                return nil
            }
            return (clip.displayTitle, defaults.integer(forKey: Self.lastDocSentenceKey))
        }
        guard let text = defaults.string(forKey: Self.lastDocTextKey),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return (defaults.string(forKey: Self.lastDocTitleKey) ?? "Reading",
                defaults.integer(forKey: Self.lastDocSentenceKey))
    }

    var lastDocumentClip: LibraryClip? {
        guard let idString = UserDefaults.standard.string(forKey: Self.lastDocClipIDKey),
              let uuid = UUID(uuidString: idString) else {
            return nil
        }
        return libraryStore.clip(withID: uuid)
    }

    func skipActivePlayback(by seconds: Double) {
        if hasLiveReaderSession && liveReader.isPlaying {
            liveReader.skip(bySeconds: seconds)
        } else if player.playingKey != nil && player.isPlaying {
            player.skip(by: seconds)
        } else if hasLiveReaderSession {
            liveReader.skip(bySeconds: seconds)
        } else if player.playingKey != nil {
            player.skip(by: seconds)
        }
    }

    /// On launch, reopen the last document in the reader, paused at the
    /// saved sentence — the book opens where you left it. Returns true
    /// when a document was resumed.
    @discardableResult
    func resumeLastDocumentIfNeeded(autoplay: Bool = false, defaults: UserDefaults = .standard) -> Bool {
        if !autoplay {
            consumeSharedInbox()
            guard !didHandleLaunchDeepLink,
                  !importCoordinator.didHandleImportOnLaunch,
                  !importCoordinator.isWorking,
                  pendingExtractURL == nil,
                  pendingSpeakText == nil,
                  pendingAddAction == nil else {
                return false
            }
        }
        // Crash-loop guard: if the previous auto-resume never finished
        // appearing, skip it once instead of relaunching into a crash.
        if defaults.bool(forKey: Self.resumePendingKey) {
            defaults.removeObject(forKey: Self.resumePendingKey)
            return false
        }
        guard !hasLiveReaderSession else { return false }

        if let idString = defaults.string(forKey: Self.lastDocClipIDKey),
           let uuid = UUID(uuidString: idString) {
            guard let clip = libraryStore.clips.first(where: { $0.id == uuid }) else {
                clearLastDocument(defaults: defaults)
                return false
            }
            defaults.set(true, forKey: Self.resumePendingKey)
            let sentence = defaults.integer(forKey: Self.lastDocSentenceKey)
            if let voiceKey = defaults.string(forKey: Self.lastDocVoiceKey) {
                selectedVoiceKey = voiceKey
            }
            let resolved = resolveVoice(for: clip)
            let resolvedRate = resolveRate(for: clip)
            let second = PresetVoices.all.first { $0.presetID != resolved.voice.presetID }
                ?? PresetVoices.defaultVoice
            let settings = LiveReaderSettings(
                voice: resolved.voice,
                secondVoice: second,
                controls: VoiceControls(speed: Double(resolvedRate), pitchSemitones: 0),
                expressiveness: engine.expressiveness,
                dialogue: false
            )
            if let chapters = clip.chapters, !chapters.isEmpty {
                let savedChapter = defaults.object(forKey: Self.lastDocChapterKey) as? Int
                    ?? clip.currentChapterIndex ?? 0
                let clampedChapter = min(max(0, savedChapter), chapters.count - 1)
                let text = (try? libraryStore.chapterText(clipID: clip.id, chapterIndex: clampedChapter)) ?? ""
                liveReaderText = text
                liveReaderTitle = clip.displayTitle
                liveReaderClipID = clip.id
                liveReaderChapterIndex = clampedChapter
                liveReaderSettings = settings
                onSaveLiveReader = nil
                liveReaderResumeSentence = max(0, sentence)
                liveReaderResumePaused = !autoplay
                presentLiveReader = true
                return true
            } else {
                liveReaderText = clip.text
                liveReaderTitle = clip.displayTitle
                liveReaderClipID = clip.id
                liveReaderChapterIndex = nil
                liveReaderSettings = settings
                onSaveLiveReader = nil
                liveReaderResumeSentence = max(0, sentence)
                liveReaderResumePaused = !autoplay
                presentLiveReader = true
                return true
            }
        }

        guard let text = defaults.string(forKey: Self.lastDocTextKey),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        defaults.set(true, forKey: Self.resumePendingKey)
        let title = defaults.string(forKey: Self.lastDocTitleKey) ?? "Reading"
        let sentence = defaults.integer(forKey: Self.lastDocSentenceKey)
        if let voiceKey = defaults.string(forKey: Self.lastDocVoiceKey) {
            selectedVoiceKey = voiceKey
        }
        let second = PresetVoices.all.first { $0.presetID != selectedVoice.presetID }
            ?? PresetVoices.defaultVoice
        liveReaderText = text
        liveReaderTitle = title
        liveReaderClipID = nil
        liveReaderChapterIndex = nil
        liveReaderSettings = LiveReaderSettings(
            voice: selectedVoice,
            secondVoice: second,
            controls: VoiceControls(speed: 1.0, pitchSemitones: 0),
            expressiveness: engine.expressiveness,
            dialogue: false
        )
        onSaveLiveReader = nil
        liveReaderResumeSentence = max(0, sentence)
        liveReaderResumePaused = !autoplay
        presentLiveReader = true
        return true
    }

    /// Default save for a resumed document (no SpeakView closure).
    func saveResumedReaderFile(_ fileURL: URL) {
        let clipID = liveReaderClipID
        let chapterIndex = liveReaderChapterIndex
        let text = liveReaderText
        let title = liveReaderTitle
        let voice = selectedVoice
        Task { @MainActor in
            defer { try? FileManager.default.removeItem(at: fileURL) }
            if let clipID, let chapterIndex {
                guard libraryStore.clip(withID: clipID) != nil,
                      (try? libraryStore.chapterText(
                          clipID: clipID, chapterIndex: chapterIndex)) == text
                else { return }
                if (try? await libraryStore.saveChapterAudioAsM4AAsync(
                    wavFileURL: fileURL,
                    clipID: clipID,
                    chapterIndex: chapterIndex,
                    disclosureVoiceName: voice.isCloned ? voice.name : nil
                )) != nil {
                    markOfflineQueueSatisfied(clipID: clipID, chapterIndex: chapterIndex)
                }
            } else if let clipID {
                guard libraryStore.clip(withID: clipID)?.text == text else { return }
                if let saved = try? await libraryStore.attachAudioAsync(to: clipID, wavFileURL: fileURL, voice: voice) {
                    markOfflineQueueSatisfied(clipID: clipID, chapterIndex: nil)
                    if player.playingKey != saved.id.uuidString {
                        try? await convertClipToM4A(saved)
                    }
                }
            } else {
                if let saved = try? await libraryStore.addAsync(
                    wavFileURL: fileURL, text: text, voiceName: voice.name,
                    voiceID: voice.isCloned ? voice.id : nil,
                    voicePresetID: voice.presetID, sourceTitle: title),
                   player.playingKey != saved.id.uuidString {
                    try? await convertClipToM4A(saved)
                }
            }
        }
    }

    /// When live-reader generation finishes, stitch the durable sentence
    /// cache into saved offline audio for library items that are not
    /// already downloaded.
    func promoteLiveReaderAudioIfNeeded() {
        guard liveReader.allGenerated else { return }
        guard let clipID = liveReaderClipID,
              let clip = libraryStore.clip(withID: clipID) else { return }
        let voice = liveReader.settings?.voice ?? selectedVoice
        let sessionText = liveReader.sessionText
        if clip.isBook, let chapterIndex = liveReaderChapterIndex {
            if libraryStore.savedChapterAudioURL(clipID: clipID, chapterIndex: chapterIndex) != nil {
                return
            }
            // A running queue job for this chapter will save its
            // own audio; promoting concurrently overwrote each
            // other's chapter file with different voices.
            if let running = offlineQueue.runningJob,
               running.clipID == clipID, running.chapterIndex == chapterIndex {
                return
            }
            Task { @MainActor in
                guard let fileURL = await liveReader.assembledWAVFileURLAsync() else { return }
                defer { try? FileManager.default.removeItem(at: fileURL) }
                guard libraryStore.clip(withID: clipID) != nil,
                      libraryStore.savedChapterAudioURL(
                          clipID: clipID, chapterIndex: chapterIndex) == nil,
                      (try? libraryStore.chapterText(
                          clipID: clipID, chapterIndex: chapterIndex)) == sessionText
                else { return }
                if (try? await libraryStore.saveChapterAudioAsM4AAsync(
                    wavFileURL: fileURL,
                    clipID: clipID,
                    chapterIndex: chapterIndex,
                    disclosureVoiceName: voice.isCloned ? voice.name : nil
                )) != nil {
                    markOfflineQueueSatisfied(clipID: clipID, chapterIndex: chapterIndex)
                }
            }
            return
        }
        guard !clip.isDownloaded else { return }
        if let running = offlineQueue.runningJob,
           running.clipID == clipID, running.chapterIndex == nil {
            return
        }
        Task { @MainActor in
            guard let fileURL = await liveReader.assembledWAVFileURLAsync() else { return }
            defer { try? FileManager.default.removeItem(at: fileURL) }
            guard let current = libraryStore.clip(withID: clipID),
                  !current.isDownloaded, current.text == sessionText
            else { return }
            if let saved = try? await libraryStore.attachAudioAsync(
                to: clipID, wavFileURL: fileURL, voice: voice
            ) {
                markOfflineQueueSatisfied(clipID: clipID, chapterIndex: nil)
                if player.playingKey != saved.id.uuidString {
                    try? await convertClipToM4A(saved)
                }
            }
        }
    }

    func resolveVoice(for clip: LibraryClip) -> (voice: VoiceProfile, usedFallback: Bool) {
        let collection = clip.collectionID.flatMap { id in
            libraryStore.collections.first(where: { $0.id == id })
        }
        return LibraryVoiceResolver.resolveVoice(
            for: clip,
            collection: collection,
            presetVoices: PresetVoices.all,
            clonedVoices: voiceStore.clonedVoices,
            fallback: PresetVoices.defaultVoice
        )
    }

    func resolveRate(for clip: LibraryClip) -> Float {
        let collection = clip.collectionID.flatMap { id in
            libraryStore.collections.first(where: { $0.id == id })
        }
        return LibraryVoiceResolver.resolveRate(for: clip, collection: collection)
    }

    /// Opens a Library clip in LiveReaderView. Shared by Library taps,
    /// Home taps, Play all, CarPlay, and ImportCoordinator.
    func openLibraryClip(_ clip: LibraryClip, sentence: Int? = nil) {
        guard !libraryStore.convertingIDs.contains(clip.id) else { return }
        if clip.isBook {
            openLibraryBook(clip, sentence: sentence)
            return
        }
        pendingOpenTask?.cancel()
        pendingOpenTask = nil
        let resolved = resolveVoice(for: clip)
        let resolvedRate = resolveRate(for: clip)
        let second = PresetVoices.all.first { $0.presetID != resolved.voice.presetID }
            ?? PresetVoices.defaultVoice
        let resumeSentence: Int = {
            if let sentence { return max(0, sentence) }
            guard clip.lastPosition > 0, let duration = clip.durationSeconds, duration > 0 else { return 0 }
            let sentences = LiveReaderPlayer.sentences(for: clip.text)
            return LiveReaderPlayer.sentenceIndex(
                forAudioFraction: min(1, clip.lastPosition / duration),
                in: sentences,
                paragraphTimings: clip.paragraphTimings
            )
        }()
        let performOpen = { @MainActor [weak self] in
            guard let self else { return }
            self.openLiveReader(
                text: clip.text,
                title: clip.displayTitle,
                settings: LiveReaderSettings(
                    voice: resolved.voice,
                    secondVoice: second,
                    controls: VoiceControls(speed: Double(resolvedRate), pitchSemitones: 0),
                    expressiveness: self.engine.expressiveness,
                    dialogue: false
                ),
                clipID: clip.id,
                resumeSentence: resumeSentence,
                resumePaused: false,
                onSave: { [weak self] fileURL in
                    Task { @MainActor [weak self] in
                        defer { try? FileManager.default.removeItem(at: fileURL) }
                        guard let self,
                              self.libraryStore.clip(withID: clip.id)?.text == clip.text
                        else { return }
                        do {
                            try await self.libraryStore.attachAudioAsync(
                                to: clip.id,
                                wavFileURL: fileURL,
                                voice: resolved.voice
                            )
                            guard self.libraryStore.clip(withID: clip.id)?.text == clip.text
                            else { return }
                            self.markOfflineQueueSatisfied(clipID: clip.id, chapterIndex: nil)
                            self.importCoordinator.notice = "Saved offline audio for “\(clip.displayTitle)”."
                        } catch {
                            self.importCoordinator.errorMessage = "Couldn't save audio: \(error.localizedDescription)"
                        }
                    }
                }
            )
        }
        if let rawLang = clip.preferredLanguageRaw,
           let targetLang = SpeechLanguage(rawValue: rawLang),
           targetLang != engine.language,
           engine.isLanguageCached(targetLang) {
            pendingOpenTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.engine.setLanguage(targetLang, autoPrepare: false)
                guard !Task.isCancelled else { return }
                self.pendingOpenTask = nil
                performOpen()
            }
            return
        }
        performOpen()
    }

    /// Opens the first clip in the reader and queues the rest.
    func playLibraryQueue(_ clips: [LibraryClip]) {
        let playable = clips.filter {
            !libraryStore.convertingIDs.contains($0.id) && !libraryStore.isDownloading($0)
        }
        guard let first = playable.first else { return }
        readerQueue = Array(playable.dropFirst().map(\.id))
        player.stop()
        openLibraryClip(first)
    }

    enum LibraryQueuePlacement {
        case next
        case end
    }

    enum LibraryQueueOutcome: Equatable {
        case started
        case queuedNext
        case addedToEnd
        case alreadyPlaying
        case alreadyQueued
        case failed(String?)
    }

    /// Queues a library clip for playback next or at the end of Up Next.
    /// If no reader or offline player session is active, starts playback immediately
    /// instead of silently parking the clip in `readerQueue`.
    @discardableResult
    func queueLibraryClip(_ clip: LibraryClip, placement: LibraryQueuePlacement) -> LibraryQueueOutcome {
        if (hasLiveReaderSession && liveReaderClipID == clip.id)
            || (!hasLiveReaderSession && player.playingKey == clip.id.uuidString) {
            return .alreadyPlaying
        }
        if !hasLiveReaderSession && player.playingKey == nil {
            readerQueue.removeAll { $0 == clip.id }
            openLibraryClip(clip)
            return .started
        }
        if player.playingKey != nil && !hasLiveReaderSession && clip.isDownloaded {
            let item = AudioPlayer.QueueItem(
                url: libraryStore.url(for: clip),
                key: clip.id.uuidString,
                title: clip.displayTitle,
                subtitle: clip.voiceName,
                text: clip.text,
                preferredRate: clip.preferredRate,
                paragraphTimings: clip.paragraphTimings
            )
            let ok = (placement == .next) ? player.playNext(item) : player.enqueue(item)
            if ok {
                return placement == .next ? .queuedNext : .addedToEnd
            }
            return .failed(player.errorMessage)
        }
        switch placement {
        case .next:
            readerQueue.removeAll { $0 == clip.id }
            readerQueue.insert(clip.id, at: 0)
            return .queuedNext
        case .end:
            if readerQueue.contains(clip.id) {
                return .alreadyQueued
            }
            readerQueue.append(clip.id)
            return .addedToEnd
        }
    }

    static let autoAdvanceDefaultsKey = "autoAdvanceUnread"

    /// After a reader session finishes naturally, open the next queued clip,
    /// or (when `autoAdvanceUnread` is enabled) the next uncompleted item.
    @discardableResult
    func advanceReaderQueueIfNeeded(finishedClipID: UUID? = nil) -> Bool {
        while let nextID = readerQueue.first {
            readerQueue.removeFirst()
            guard let clip = libraryStore.clip(withID: nextID) else { continue }
            openLibraryClip(clip)
            return true
        }
        guard UserDefaults.standard.bool(forKey: Self.autoAdvanceDefaultsKey) else {
            return false
        }
        let candidates = libraryStore.clips.filter { clip in
            !clip.isCompleted && clip.id != finishedClipID && !libraryStore.convertingIDs.contains(clip.id)
        }
        let finishedCollection = finishedClipID.flatMap { libraryStore.clip(withID: $0)?.collectionID }
        let next = (finishedCollection.flatMap { cid in candidates.first(where: { $0.collectionID == cid }) })
            ?? candidates.first
        guard let next else { return false }
        openLibraryClip(next)
        return true
    }

    static let onboardingSampleTitle = "Welcome to Pocket Reader"
    static let onboardingSampleText = """
    Follow every sentence on warm paper, or close your eyes and listen. Pocket Reader turns articles, books, and notes into calm speech on this phone.

    Tap any sentence to play from there. When you are ready, add something of your own from Home or Library.
    """

    /// CI screenshot route: seeded article in the reader, paused in place
    /// (resumePaused, so no synthesis/model download is needed to render).
    func openScreenshotReader() {
        let clip = libraryStore.clips.first { $0.id == ScreenshotSeed.articleClipID }
        let second = PresetVoices.all.first { $0.presetID != selectedVoice.presetID }
            ?? PresetVoices.defaultVoice
        openLiveReader(
            text: clip?.text ?? ScreenshotSeed.readerText,
            title: clip?.displayTitle ?? ScreenshotSeed.readerTitle,
            settings: LiveReaderSettings(
                voice: selectedVoice,
                secondVoice: second,
                controls: VoiceControls(speed: 1.0, pitchSemitones: 0),
                expressiveness: engine.expressiveness,
                dialogue: false
            ),
            clipID: clip?.id,
            resumeSentence: 0,
            resumePaused: true,
            onSave: { _ in }
        )
    }

    /// After first-run, land in the reader on a short sample, paused.
    func openOnboardingSample() {
        let second = PresetVoices.all.first { $0.presetID != selectedVoice.presetID }
            ?? PresetVoices.defaultVoice
        openLiveReader(
            text: Self.onboardingSampleText,
            title: Self.onboardingSampleTitle,
            settings: LiveReaderSettings(
                voice: selectedVoice,
                secondVoice: second,
                controls: VoiceControls(speed: 1.0, pitchSemitones: 0),
                expressiveness: engine.expressiveness,
                dialogue: false
            ),
            resumeSentence: 0,
            resumePaused: true,
            onSave: { _ in }
        )
    }

    /// User-facing Now Playing always lands in the live reader.
    func openNowPlayingInReader() {
        presentPlayer = false
        if hasLiveReaderSession {
            presentLiveReader = true
            return
        }
        if player.playingKey != nil {
            switchPlayerToLiveReader()
            return
        }
        if liveStream.isActive {
            importCoordinator.request(.write)
        }
    }

    // MARK: - Listening streak

    private static let listeningDaysKey = "listeningDays"
    private static let listeningSecondsKey = "listeningSecondsByDay"
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func dayKey(for date: Date = Date()) -> String {
        dayFormatter.string(from: date)
    }

    private(set) var listeningDays: Set<String> = []
    private(set) var listeningSecondsByDay: [String: Double] = [:]

    func recordListeningDay(for date: Date = Date()) {
        let day = Self.dayKey(for: date)
        guard !listeningDays.contains(day) else { return }
        listeningDays.insert(day)
        let sorted = Array(listeningDays.sorted().suffix(400))
        listeningDays = Set(sorted)
        UserDefaults.standard.set(sorted, forKey: Self.listeningDaysKey)
    }

    /// Consecutive days listened ending today (or yesterday if not yet listened today).
    var currentStreakDays: Int {
        var count = 0
        var date = Date()
        if !listeningDays.contains(Self.dayKey(for: date)) {
            date = Calendar.current.date(byAdding: .day, value: -1, to: date) ?? date
        }
        while listeningDays.contains(Self.dayKey(for: date)) {
            count += 1
            guard let previous = Calendar.current.date(byAdding: .day, value: -1, to: date) else { break }
            date = previous
        }
        return count
    }

    /// Real listened minutes across all recorded days (clip + live reader + background).
    var totalListeningMinutes: Double {
        listeningSecondsByDay.values.reduce(0, +) / 60
    }

    func listeningMinutes(onDayKey key: String) -> Double {
        (listeningSecondsByDay[key] ?? 0) / 60
    }

    func recordListeningSeconds(_ seconds: Double, on date: Date = Date()) {
        guard seconds.isFinite, seconds > 0 else { return }
        let clamped = min(seconds, 14_400)
        let key = Self.dayKey(for: date)
        listeningSecondsByDay[key, default: 0] += clamped
        if listeningSecondsByDay.count > 400 {
            for oldKey in listeningSecondsByDay.keys.sorted().prefix(listeningSecondsByDay.count - 400) {
                listeningSecondsByDay.removeValue(forKey: oldKey)
            }
        }
        UserDefaults.standard.set(listeningSecondsByDay, forKey: Self.listeningSecondsKey)
        recordListeningDay(for: date)
    }

    /// Populated by `pocketvoice://extract?url=...` deep links (e.g. Share Extension / Shortcuts).
    var pendingExtractURL: String?
    /// Populated by `pocketvoice://speak?text=...` deep links or Safari DOM extraction.
    var pendingSpeakText: String?
    var pendingSpeakTitle: String?
    var pendingSpeakSourceURL: String?

    /// Selected voice, persisted by preset ID or cloned-voice UUID string.
    var selectedVoiceKey: String {
        didSet { UserDefaults.standard.set(selectedVoiceKey, forKey: Self.selectedVoiceDefaultsKey) }
    }

    /// Temporary files currently referenced by active views so clearing temp
    /// files in About doesn't break Play, Save, or Share.
    @ObservationIgnored var activeSpeakURL: URL?
    @ObservationIgnored var activeCloneURL: URL?
    @ObservationIgnored var activeRecordingURL: URL?
    /// Lets PlayerView trigger saving the currently generated Speak preview and receive the new LibraryClip.
    @ObservationIgnored var onSaveActiveSpeak: (@MainActor () async -> LibraryClip?)?
    @ObservationIgnored private var togglePlaybackObserver: NSObjectProtocol?
    @ObservationIgnored private var skipBackwardObserver: NSObjectProtocol?
    @ObservationIgnored private var sharedInboxObserver: NSObjectProtocol?
    @ObservationIgnored private var continueListeningObserver: NSObjectProtocol?
    @ObservationIgnored private var isCheckingClipboardShare = false

    var protectedTempURLs: Set<URL> {
        var urls: Set<URL> = engine.activeTempURLs
        if let activeSpeakURL { urls.insert(activeSpeakURL.standardizedFileURL) }
        if let activeCloneURL { urls.insert(activeCloneURL.standardizedFileURL) }
        if let activeRecordingURL { urls.insert(activeRecordingURL.standardizedFileURL) }
        if let readerCache = liveReader.activeCacheDirectoryURL { urls.insert(readerCache.standardizedFileURL) }
        if let playingURL = player.currentURL { urls.insert(playingURL.standardizedFileURL) }
        for item in player.queue {
            urls.insert(item.url.standardizedFileURL)
        }
        return urls
    }

    private static let selectedVoiceDefaultsKey = "selectedVoiceKey"
    private static let positionSaveInterval: TimeInterval = 10
    private static let sharedURLKey = "pendingShareExtractURL"
    private static let sharedTextKey = "pendingShareSpeakText"
    private static let sharedTitleKey = "pendingShareSpeakTitle"
    private static let sharedSourceURLKey = "pendingShareSpeakSourceURL"
    @ObservationIgnored private var lastSavedPositions: [UUID: TimeInterval] = [:]
    @ObservationIgnored private var queueDeferredForForeground = false

    var isForegroundSynthesisBusy: Bool {
        engine.activeForegroundWaiters > 0 || liveReader.isGenerating
    }

    init() {
        selectedVoiceKey = UserDefaults.standard.string(forKey: Self.selectedVoiceDefaultsKey)
            ?? PresetVoices.defaultVoice.presetID
            ?? "alba"
        listeningDays = Set(UserDefaults.standard.stringArray(forKey: Self.listeningDaysKey) ?? [])
        listeningSecondsByDay = UserDefaults.standard.dictionary(forKey: Self.listeningSecondsKey) as? [String: Double] ?? [:]

        let initialTuning = voiceStore.tuning(for: selectedVoice)
        player.playbackRate = initialTuning.pace
        if let exp = TTSEngine.Expressiveness(rawValue: initialTuning.stylePresetRaw) {
            engine.expressiveness = exp
        }

        engine.pronunciationTransform = { [weak self] raw in
            guard let self else { return raw }
            let perVoice = self.voiceStore.applyVoicePronunciations(to: raw, voiceKey: self.selectedVoiceKey)
            return self.pronunciationStore.apply(to: perVoice)
        }
        engine.voicePronunciationTransform = { [weak self] raw, voice in
            guard let self else { return raw }
            let key = voice.map(VoiceStore.favouriteKey(for:)) ?? self.selectedVoiceKey
            let perVoice = self.voiceStore.applyVoicePronunciations(to: raw, voiceKey: key)
            return self.pronunciationStore.apply(to: perVoice)
        }
        engine.onForegroundIdle = { [weak self] in
            guard let self else { return }
            if let restore = self.pendingLanguageRestore,
               self.engine.language != restore,
               !self.isForegroundSynthesisBusy {
                self.pendingLanguageRestore = nil
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.engine.setLanguage(restore, autoPrepare: false)
                    self.resumeDeferredOfflineQueueIfIdle()
                }
            } else {
                self.resumeDeferredOfflineQueueIfIdle()
            }
        }
        // Every reader stop path (mini-player, Stop and close, clip
        // playback taking over, a fresh session replacing the old one)
        // releases the lock-screen remote commands back to AudioPlayer.
        liveReader.onStop = { [weak self] in
            self?.player.readerRemoteHandler = nil
        }
        liveReader.onListeningSeconds = { [weak self] seconds in
            self?.recordListeningSeconds(seconds)
        }
        liveReader.onAllGenerated = { [weak self] in
            self?.promoteLiveReaderAudioIfNeeded()
        }
        liveReader.onGenerationIdle = { [weak self] in
            self?.resumeDeferredOfflineQueueIfIdle()
        }
        player.onListeningSeconds = { [weak self] seconds in
            self?.recordListeningSeconds(seconds)
        }
        player.onWillStartPlayback = { [weak self] in
            guard let self else { return }
            self.liveStream.stop(deactivateSession: false)
            // Single audio owner: a clip starting ends the reader
            // session (which also clears readerRemoteHandler via
            // onStop) instead of playing over it while the mini-player
            // hides the clip. The reader's own voice preview is the
            // one exception — it plays through `player` while the
            // reader is paused for it.
            if !self.isReaderVoicePreviewActive {
                self.liveReader.stop(deactivateSession: false)
            }
            self.recordListeningDay()
        }
        player.onRemotePlayFallback = { [weak self] in
            guard let self, self.liveStream.isActive, self.liveStream.isPaused else { return false }
            self.liveStream.resume()
            return true
        }
        player.onRemotePauseFallback = { [weak self] in
            guard let self, self.liveStream.isActive, !self.liveStream.isPaused else { return false }
            self.liveStream.pause()
            return true
        }

        // Persist resume positions for library clips (key = clip UUID),
        // throttling periodic updates to avoid rewriting clips.json every second.
        player.onPositionUpdate = { [weak self] key, position, force in
            guard let self else { return }
            guard let uuid = UUID(uuidString: key) else { return }
            let lastSaved = self.lastSavedPositions[uuid]
            let existing = self.libraryStore.clips.first(where: { $0.id == uuid })
            let shouldClearCompleted = existing?.isCompleted == true
                && position > 5
                && (existing?.durationSeconds.map { position < $0 - 5 } ?? true)
            let completedUpdate: Bool? = shouldClearCompleted ? false : nil
            if force || position == 0 || shouldClearCompleted || lastSaved == nil || abs(position - (lastSaved ?? 0)) >= Self.positionSaveInterval {
                self.lastSavedPositions[uuid] = position
                self.libraryStore.updatePosition(clipID: uuid, position: position, completed: completedUpdate)
            }
        }
        player.onClipFinished = { [weak self] key in
            guard let self, let uuid = UUID(uuidString: key) else { return }
            self.lastSavedPositions[uuid] = 0
            self.libraryStore.updatePosition(clipID: uuid, position: 0, completed: true)
            self.convertWAVClipIfIdle(clipID: uuid)
        }
        player.onClipStopped = { [weak self] key in
            guard let self, let uuid = UUID(uuidString: key) else { return }
            self.convertWAVClipIfIdle(clipID: uuid)
        }

        togglePlaybackObserver = NotificationCenter.default.addObserver(
            forName: .pocketVoiceTogglePlayback,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.player.isPlaying {
                    self.player.pause()
                } else if self.player.playingKey != nil {
                    self.player.resume()
                } else if self.hasLiveReaderSession {
                    self.liveReader.togglePlayPause()
                } else if self.liveStream.isActive {
                    if self.liveStream.isPaused {
                        self.liveStream.resume()
                    } else {
                        self.liveStream.pause()
                    }
                }
            }
        }
        skipBackwardObserver = NotificationCenter.default.addObserver(
            forName: .pocketVoiceSkipBackward,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.skipActivePlayback(by: -15)
            }
        }
        sharedInboxObserver = NotificationCenter.default.addObserver(
            forName: .pocketVoiceSharedInboxDidUpdate,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.consumeSharedInbox()
            }
        }
        continueListeningObserver = NotificationCenter.default.addObserver(
            forName: .pocketVoiceContinueListening,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                _ = self?.continueListening()
            }
        }
        importCoordinator.appState = self
        Self.shared = self
        // CI screenshots: apply the seed route synchronously, before the
        // first frame. Applying it later from the scene's `.task` raced
        // the capture loop's capture-until-stable polling: on a slow
        // runner two identical pre-route (Home) frames could be accepted
        // as "stable" for a routed tab, failing the distinctness/OCR
        // assertions intermittently (run 287; green on 284/285). The
        // scene `.task` call remains as an idempotent no-op. No-op
        // unless the screenshot seed is explicitly enabled.
        applyScreenshotRouteIfRequested()
    }

    deinit {
        if let togglePlaybackObserver {
            NotificationCenter.default.removeObserver(togglePlaybackObserver)
        }
        if let skipBackwardObserver {
            NotificationCenter.default.removeObserver(skipBackwardObserver)
        }
        if let sharedInboxObserver {
            NotificationCenter.default.removeObserver(sharedInboxObserver)
        }
        if let continueListeningObserver {
            NotificationCenter.default.removeObserver(continueListeningObserver)
        }
    }

    func consumeSharedInbox() {
        var sources: [UserDefaults] = [.standard]
        if let groupDefaults = AppGroupResolver.defaults {
            sources.insert(groupDefaults, at: 0)
        }
        for defaults in sources {
            let rawText = defaults.string(forKey: Self.sharedTextKey)
            let rawURL = defaults.string(forKey: Self.sharedURLKey)
            let rawTitle = defaults.string(forKey: Self.sharedTitleKey)
            let rawSourceURL = defaults.string(forKey: Self.sharedSourceURLKey)
            guard rawText != nil || rawURL != nil else { continue }
            func clearInboxKeys() {
                defaults.removeObject(forKey: Self.sharedTextKey)
                defaults.removeObject(forKey: Self.sharedURLKey)
                defaults.removeObject(forKey: Self.sharedTitleKey)
                defaults.removeObject(forKey: Self.sharedSourceURLKey)
            }
            if let rawText, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let cleanTitle = (rawTitle?.isEmpty == false) ? rawTitle : nil
                let cleanSourceURL = (rawSourceURL?.isEmpty == false) ? rawSourceURL : nil
                if importCoordinator.acceptSharedText(rawText, title: cleanTitle, sourceURL: cleanSourceURL) {
                    clearInboxKeys()
                }
                return
            }
            if let rawURL, !rawURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                // Keep the inbox payload until extraction reaches a
                // terminal outcome; clearing first loses the share if the
                // process dies mid-extraction. Guard re-entry so repeated
                // activations don't restart the same extraction.
                guard sharedInboxURLInFlight != rawURL else { return }
                sharedInboxURLInFlight = rawURL
                importCoordinator.extractURL(rawURL, shared: true) { [weak self] in
                    self?.sharedInboxURLInFlight = nil
                    clearInboxKeys()
                }
                return
            }
            // Empty/whitespace-only payload: discard so it cannot block future shares.
            clearInboxKeys()
        }
    }

    /// Clipboard handoff fallback for free-signing installs where the App
    /// Group is not provisioned. The Share Extension copies a marked
    /// payload; we import it once.
    ///
    /// Non-nil when `UIPasteboard.general.detectPatterns(for: [.probableWebURL])`
    /// detected a web link that the user has not dismissed yet. Content is NEVER
    /// read until the user explicitly taps the pill on Home.
    private(set) var pendingClipboardURLChangeCount: Int?
    private static let dismissedClipboardURLKey = "dismissedClipboardURLChangeCount"

    func dismissPendingClipboardURL() {
        if let count = pendingClipboardURLChangeCount {
            UserDefaults.standard.set(count, forKey: Self.dismissedClipboardURLKey)
        }
        pendingClipboardURLChangeCount = nil
    }

    func importPendingClipboardURL() {
        let pasteboard = UIPasteboard.general
        let currentCount = pasteboard.changeCount
        UserDefaults.standard.set(currentCount, forKey: Self.dismissedClipboardURLKey)
        pendingClipboardURLChangeCount = nil
        if let url = pasteboard.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            importCoordinator.extractURL(url.absoluteString, shared: false)
            return
        }
        if let raw = pasteboard.string?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            if let extracted = ArticleExtractor.validatedURL(from: raw) {
                importCoordinator.extractURL(extracted.absoluteString, shared: false)
            } else {
                importCoordinator.request(.url(prefill: raw))
            }
        }
    }

    /// Gating, so ordinary activations never raise the iOS paste prompt:
    /// the changeCount guard skips unchanged clipboards, then we check
    /// for the PocketVoice pasteboard type and run pattern detection (`detectPatterns`)
    /// (probable web URL) — neither reads clipboard content. Only a
    /// recognised PocketVoice share payload is ever read automatically;
    /// copied web URLs only show a non-reading pill on Home until tapped.
    func consumeClipboardShare() {
        let pasteboard = UIPasteboard.general
        let defaults = UserDefaults.standard
        let lastSeen = defaults.integer(forKey: "lastClipboardChangeCount")
        let changeCount = pasteboard.changeCount
        if let pendingCount = pendingClipboardURLChangeCount, pendingCount != changeCount {
            pendingClipboardURLChangeCount = nil
        }
        guard changeCount != lastSeen, !isCheckingClipboardShare else { return }
        let hasSharePayloadType = pasteboard.contains(
            pasteboardTypes: [ClipboardSharePayload.pasteboardType]
        )
        isCheckingClipboardShare = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            var handedOffToRecheck = false
            defer { if !handedOffToRecheck { isCheckingClipboardShare = false } }
            let detectedProbableWebURL: Bool = await withCheckedContinuation { continuation in
                pasteboard.detectPatterns(for: [.probableWebURL]) { result in
                    let matched = (try? result.get()) ?? []
                    continuation.resume(returning: matched.contains(.probableWebURL))
                }
            }
            guard pasteboard.changeCount == changeCount else {
                handedOffToRecheck = true
                isCheckingClipboardShare = false
                consumeClipboardShare()
                return
            }
            let decision = ClipboardGate.decision(
                changeCount: changeCount,
                lastSeenChangeCount: lastSeen,
                hasSharePayloadType: hasSharePayloadType,
                detectedProbableWebURL: detectedProbableWebURL
            )
            guard decision == .readSharePayload else {
                defaults.set(changeCount, forKey: "lastClipboardChangeCount")
                if detectedProbableWebURL {
                    let dismissed = defaults.integer(forKey: Self.dismissedClipboardURLKey)
                    if dismissed != changeCount {
                        pendingClipboardURLChangeCount = changeCount
                    }
                } else {
                    pendingClipboardURLChangeCount = nil
                }
                return
            }
            defaults.set(changeCount, forKey: "lastClipboardChangeCount")
            pendingClipboardURLChangeCount = nil
            let raw = pasteboard.data(forPasteboardType: ClipboardSharePayload.pasteboardType)
                .flatMap { String(data: $0, encoding: .utf8) }
                ?? pasteboard.string
            guard let raw,
                  case .valid(let payload) = ClipboardSharePayload.parse(raw) else {
                // Expired or malformed share: drop it silently; the
                // user can share again from Safari.
                return
            }
            let trimmed = payload.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if payload.isURLBody {
                importCoordinator.extractURL(trimmed, shared: true)
            } else {
                importCoordinator.acceptSharedText(trimmed, title: payload.title, sourceURL: payload.sourceURL)
            }
        }
    }

    /// True when the pasteboard holds an unconsumed PocketVoice share payload
    /// from the Share Extension (free-signing fallback without an App Group).
    func hasPendingClipboardSharePayload(
        pasteboard: UIPasteboard = .general,
        defaults: UserDefaults = .standard
    ) -> Bool {
        let lastSeen = defaults.integer(forKey: "lastClipboardChangeCount")
        guard pasteboard.changeCount != lastSeen else { return false }
        return pasteboard.contains(pasteboardTypes: [ClipboardSharePayload.pasteboardType])
    }

    /// CI screenshots: apply `--pocketvoice-screenshot-route=<tab>` at
    /// launch instead of `simctl openurl` (system prompt blocks delivery).
    /// Seed-gated and once-only; reuses the deep-link route table.
    /// Called synchronously from `init` so the first rendered frame is
    /// already the routed screen (see init); the scene `.task` re-call
    /// is a no-op.
    @ObservationIgnored private var didApplyScreenshotRoute = false
    func applyScreenshotRouteIfRequested() {
        guard !didApplyScreenshotRoute, ScreenshotSeed.isEnabled,
              let route = ScreenshotSeed.requestedRoute,
              let url = URL(string: "pocketvoice://screenshot/\(route)") else { return }
        didApplyScreenshotRoute = true
        handleIncomingURL(url)
    }

    func handleIncomingURL(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "pocketvoice" || scheme == "pocketreader",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return
        }
        didHandleLaunchDeepLink = true
        let host = url.host?.lowercased() ?? ""
        if host == "tab" || host == "screenshot" {
            if !liveReader.isPlaying { presentLiveReader = false }
            let route = url.pathComponents.dropFirst().first?.lowercased()
            switch route {
            case "home", "today":
                importCoordinator.dismissAllPresentations()
                selectedTab = .home
            case "library":
                importCoordinator.dismissAllPresentations()
                selectedTab = .library
            case "create", "speak", "add", "capture":
                selectedTab = .library
                importCoordinator.request(.write)
            case "voices", "voice":
                importCoordinator.dismissAllPresentations()
                selectedTab = .voices
            case "clone":
                importCoordinator.dismissAllPresentations()
                selectedTab = .clone
            case "stats", "insights":
                importCoordinator.dismissAllPresentations()
                selectedTab = .stats
            case "about", "settings":
                importCoordinator.dismissAllPresentations()
                selectedTab = .about
            case "reader":
                // Screenshot-only: open the seeded article paused (no TTS /
                // model load). Without the seed flag this is just Library.
                importCoordinator.dismissAllPresentations()
                if ScreenshotSeed.isEnabled {
                    openScreenshotReader()
                } else {
                    selectedTab = .library
                }
            default: break
            }
        } else if host == "continue" {
            continueListening()
        } else if host == "play" {
            if !liveReader.isPlaying { presentLiveReader = false }
            if let idString = components.queryItems?.first(where: { $0.name == "id" })?.value,
               let uuid = UUID(uuidString: idString),
               let clip = libraryStore.clips.first(where: { $0.id == uuid }) {
                openLibraryClip(clip)
            } else {
                selectedTab = .home
            }
        } else if host == "inbox" {
            if !liveReader.isPlaying { presentLiveReader = false }
            selectedTab = .library
            consumeSharedInbox()
        } else if host == "paste-share" {
            if !liveReader.isPlaying { presentLiveReader = false }
            selectedTab = .library
            consumeClipboardShare()
        } else if host == "extract",
                  let raw = components.queryItems?.first(where: { $0.name == "url" })?.value {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if !liveReader.isPlaying { presentLiveReader = false }
            if hasPendingClipboardSharePayload() {
                consumeClipboardShare()
            } else if let target = URL(string: trimmed),
                      let targetScheme = target.scheme?.lowercased(),
                      targetScheme == "http" || targetScheme == "https",
                      target.host?.isEmpty == false {
                let sanitized = NetworkSecurity.strippingCredentials(from: target).absoluteString
                importCoordinator.extractURL(sanitized, shared: true)
            }
        } else if host == "speak" {
            if !liveReader.isPlaying { presentLiveReader = false }
            if hasPendingClipboardSharePayload() {
                selectedTab = .library
                consumeClipboardShare()
            } else if let raw = components.queryItems?.first(where: { $0.name == "text" })?.value,
                      !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                importCoordinator.acceptSharedText(raw, title: nil, sourceURL: nil)
            } else {
                selectedTab = .library
                importCoordinator.request(.write)
            }
        }
    }

    @discardableResult
    func continueListening() -> Bool {
        if hasLiveReaderSession {
            presentLiveReader = true
            if !liveReader.isPlaying { liveReader.resume() }
            return true
        }
        if resumeLastDocumentIfNeeded(autoplay: true) {
            return true
        }
        if let clip = CoverArt.homeContinueClip(from: libraryStore.clips) {
            openLibraryClip(clip)
            return true
        }
        selectedTab = .library
        return false
    }

    func switchPlayerToLiveReader() {
        let currentClip = player.playingKey
            .flatMap(UUID.init(uuidString:))
            .flatMap { id in libraryStore.clips.first(where: { $0.id == id }) }
        if let currentClip, currentClip.isBook {
            let wasPlaying = player.isPlaying
            player.pause()
            presentPlayer = false
            openLibraryBook(currentClip, autoplay: wasPlaying)
            return
        }
        let rawText: String
        if let active = player.activeText, !active.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            rawText = active
        } else {
            rawText = currentClip?.text ?? ""
        }
        guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        let title = player.nowPlayingTitle ?? currentClip?.displayTitle ?? "Reading"
        let fraction = (player.duration.isFinite && player.duration > 0)
            ? min(1.0, max(0.0, player.currentTime / player.duration))
            : 0.0
        let wasPlaying = player.isPlaying
        let rate = max(0.5, min(2.0, Double(player.playbackRate)))
        let exactSentences = LiveReaderPlayer.sentences(for: rawText)
        let exactResumeSentence = LiveReaderPlayer.sentenceIndex(
            forAudioFraction: fraction,
            in: exactSentences,
            paragraphTimings: currentClip?.paragraphTimings
        )
        player.pause()
        presentPlayer = false

        let second = PresetVoices.all.first { $0.presetID != selectedVoice.presetID }
            ?? PresetVoices.defaultVoice
        liveReaderText = rawText
        liveReaderTitle = title
        liveReaderClipID = currentClip?.id
        liveReaderChapterIndex = nil
        liveReaderSettings = LiveReaderSettings(
            voice: selectedVoice,
            secondVoice: second,
            controls: VoiceControls(speed: rate, pitchSemitones: 0),
            expressiveness: engine.expressiveness,
            dialogue: false
        )
        onSaveLiveReader = nil
        liveReaderResumeSentence = exactResumeSentence
        liveReaderResumePaused = !wasPlaying
        presentLiveReader = true
    }

    var selectedVoice: VoiceProfile {
        if let preset = PresetVoices.all.first(where: { $0.presetID == selectedVoiceKey }) {
            return preset
        }
        if let uuid = UUID(uuidString: selectedVoiceKey),
           let cloned = voiceStore.clonedVoices.first(where: { $0.id == uuid }) {
            return cloned
        }
        return PresetVoices.defaultVoice
    }

    func select(_ voice: VoiceProfile) {
        selectedVoiceKey = voice.presetID ?? voice.id.uuidString
        let tuning = voiceStore.tuning(for: voice)
        player.playbackRate = tuning.pace
        if let exp = TTSEngine.Expressiveness(rawValue: tuning.stylePresetRaw) {
            engine.expressiveness = exp
        }
    }

    func isSelected(_ voice: VoiceProfile) -> Bool {
        if let presetID = voice.presetID {
            return presetID == selectedVoiceKey
        }
        return voice.id.uuidString == selectedVoiceKey
    }

    func markOfflineQueueSatisfied(clipID: UUID, chapterIndex: Int?) {
        let removed = offlineQueue.removePendingJobs { job in
            job.clipID == clipID && job.chapterIndex == chapterIndex
        }
        if removed > 0 {
            scheduleBackgroundGenerationIfNeeded()
        }
    }

    func cancelOfflineJobs(forClipID clipID: UUID) {
        let wasRunning = offlineQueue.runningJob?.clipID == clipID
        offlineQueue.removeJobs(forClipID: clipID)
        if wasRunning {
            queueTask?.cancel()
            backgroundQueueTask?.cancel()
            scheduleBackgroundGenerationIfNeeded()
            if !offlineQueue.isPaused, offlineQueue.nextPendingJob() != nil {
                Task { @MainActor [weak self] in
                    self?.startOfflineQueueIfNeeded()
                }
            }
        } else {
            scheduleBackgroundGenerationIfNeeded()
        }
    }

    /// Cancels one queued job, including the running one. Removing a
    /// running job without cancelling the drain let generation finish
    /// and save audio the user had just cancelled; the drain also
    /// re-checks job existence before saving, so even a synthesis
    /// that ignores cancellation cannot resurrect deleted audio.
    /// Library queue-row hook: call this instead of
    /// `offlineQueue.removeJob(id:)` directly.
    func cancelOfflineJob(id: UUID) {
        let wasRunning = offlineQueue.runningJob?.id == id
        offlineQueue.removeJob(id: id)
        if wasRunning {
            queueTask?.cancel()
            backgroundQueueTask?.cancel()
        }
        scheduleBackgroundGenerationIfNeeded()
        if wasRunning, !offlineQueue.isPaused,
           offlineQueue.nextPendingJob() != nil {
            Task { @MainActor [weak self] in
                self?.startOfflineQueueIfNeeded()
            }
        }
    }

    /// Clears the durable synthesis cache except files currently
    /// playing, generating, or referenced by a view (and their
    /// timings sidecars). Settings hook: call this instead of
    /// `TTSEngine.clearSynthesisCache()` with no protected set, which
    /// either deleted the playing file or (with the all-or-nothing
    /// guard in About) cleared nothing while reporting success.
    func clearSynthesisCache() {
        TTSEngine.clearSynthesisCache(excluding: protectedTempURLs)
    }

    func handleDeletedClonedVoice(_ voiceID: UUID) {
        let wasRunning = offlineQueue.runningJob?.voiceID == voiceID
        // Every job for the deleted voice goes, running included:
        // leaving them queued silently regenerated chapters in a
        // fallback voice the user never chose.
        offlineQueue.removeJobs(forVoiceID: voiceID)
        if wasRunning {
            queueTask?.cancel()
            backgroundQueueTask?.cancel()
            if !offlineQueue.isPaused, offlineQueue.nextPendingJob() != nil {
                Task { @MainActor [weak self] in
                    self?.startOfflineQueueIfNeeded()
                }
            }
        }
        scheduleBackgroundGenerationIfNeeded()
    }

    func deleteClip(_ clip: LibraryClip) {
        let key = clip.id.uuidString
        player.removeFromQueue(key: key)
        if player.playingKey == key {
            player.stop(persistPosition: false)
        }
        if liveReaderClipID == clip.id {
            liveReader.stop()
            presentLiveReader = false
            liveReaderClipID = nil
            liveReaderChapterIndex = nil
        }
        lastSavedPositions.removeValue(forKey: clip.id)
        cancelOfflineJobs(forClipID: clip.id)
        libraryStore.delete(clip)
    }

    func deleteClipDownload(_ clip: LibraryClip) {
        let key = clip.id.uuidString
        player.removeFromQueue(key: key)
        if player.playingKey == key {
            player.stop(persistPosition: false)
        }
        if liveReaderClipID == clip.id && liveReader.isOfflinePlayback {
            liveReader.stop()
            presentLiveReader = false
        }
        lastSavedPositions.removeValue(forKey: clip.id)
        cancelOfflineJobs(forClipID: clip.id)
        libraryStore.deleteDownload(clip)
    }

    // MARK: - Offline Generation Queue & BGProcessingTask

    @discardableResult
    func enqueueBookDownload(
        _ clip: LibraryClip,
        includeFrontMatter: Bool? = nil
    ) -> (added: Int, error: String?) {
        guard let chapters = clip.chapters, !chapters.isEmpty else {
            return (0, "This item does not have book chapters.")
        }
        let skipFM = includeFrontMatter.map { !$0 } ?? OfflineGenerationQueue.isSkipFrontMatterEnabled()
        let missingChapters = libraryStore.missingOfflineChapters(for: clip, skipFrontMatter: skipFM)
        guard !missingChapters.isEmpty else {
            return (0, nil)
        }
        if let freeBytes = TTSEngine.freeStorageBytes() {
            let requiredBytes = GenerationStorage.estimatedBatchQueueRequiredBytes(
                itemCharacterCounts: missingChapters.map { max(0, $0.characterCount) }
            )
            if freeBytes < requiredBytes {
                return (0, "Not enough free storage to queue these chapters (needs about \(requiredBytes / 1_000_000) MB free including headroom; \(freeBytes / 1_000_000) MB available).")
            }
        }
        let missing = missingChapters.map { (index: $0.index, title: $0.title) }
        let resolved = resolveVoice(for: clip)
        let added = offlineQueue.enqueueBookChapters(
            clipID: clip.id,
            bookTitle: clip.displayTitle,
            chapters: missing,
            voice: resolved.voice,
            languageRaw: clip.preferredLanguageRaw ?? engine.language.rawValue
        )
        if added > 0 {
            scheduleBackgroundGenerationIfNeeded()
            startOfflineQueueIfNeeded()
        }
        return (added, nil)
    }

    func frontMatterChapters(for clip: LibraryClip) -> [BookChapter] {
        guard let chapters = clip.chapters else { return [] }
        return chapters.filter {
            !$0.needsOCR
                && libraryStore.savedChapterAudioURL(clipID: clip.id, chapterIndex: $0.index) == nil
                && FrontMatterDetector.isFrontMatter(title: $0.title, characterCount: $0.characterCount)
        }
    }

    func setOfflineQueueSkipFrontMatter(_ skip: Bool) {
        UserDefaults.standard.set(skip, forKey: OfflineGenerationQueue.skipFrontMatterDefaultsKey)
        let activeBookIDs = Set(
            offlineQueue.jobs
                .filter { $0.status == .pending || $0.status == .running || $0.status == .paused }
                .compactMap { job in job.chapterIndex != nil ? job.clipID : nil }
        )
        for clipID in activeBookIDs {
            guard let clip = libraryStore.clip(withID: clipID), clip.isBook else { continue }
            let fmChapters = frontMatterChapters(for: clip)
            guard !fmChapters.isEmpty else { continue }
            if skip {
                let fmIndices = Set(fmChapters.map(\.index))
                offlineQueue.removePendingJobs { job in
                    job.clipID == clipID && (job.chapterIndex.map(fmIndices.contains) ?? false)
                }
            } else {
                let resolved = resolveVoice(for: clip)
                let toAdd = fmChapters.map { (index: $0.index, title: $0.title) }
                let added = offlineQueue.enqueueBookChapters(
                    clipID: clipID,
                    bookTitle: clip.displayTitle,
                    chapters: toAdd,
                    voice: resolved.voice,
                    languageRaw: clip.preferredLanguageRaw ?? engine.language.rawValue
                )
                if added > 0 {
                    scheduleBackgroundGenerationIfNeeded()
                    startOfflineQueueIfNeeded()
                }
            }
        }
    }

    @discardableResult
    func enqueueClipDownload(_ clip: LibraryClip) -> (added: Int, error: String?) {
        if clip.isBook {
            return enqueueBookDownload(clip)
        }
        guard !clip.isDownloaded else {
            return (0, nil)
        }
        let trimmed = clip.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (0, "This item does not have text to generate audio from.")
        }
        if let freeBytes = TTSEngine.freeStorageBytes() {
            let requiredBytes = GenerationStorage.estimatedRequiredBytes(characterCount: clip.text.count)
            if freeBytes < requiredBytes {
                return (0, "Not enough free storage to generate offline audio (needs about \(requiredBytes / 1_000_000) MB free including headroom; \(freeBytes / 1_000_000) MB available).")
            }
        }
        let resolved = resolveVoice(for: clip)
        let added = offlineQueue.enqueue(
            clipID: clip.id,
            chapterIndex: nil,
            title: clip.displayTitle,
            voice: resolved.voice,
            languageRaw: clip.preferredLanguageRaw ?? engine.language.rawValue
        )
        if added {
            scheduleBackgroundGenerationIfNeeded()
            startOfflineQueueIfNeeded()
            return (1, nil)
        }
        return (0, nil)
    }

    @discardableResult
    func enqueueChapterDownload(_ clip: LibraryClip, chapterIndex: Int) -> (added: Bool, error: String?) {
        guard let chapter = clip.chapters?.first(where: { $0.index == chapterIndex }) else {
            return (false, "That chapter could not be found.")
        }
        guard !chapter.needsOCR else {
            return (false, "This chapter needs OCR before audio can be generated.")
        }
        guard libraryStore.savedChapterAudioURL(clipID: clip.id, chapterIndex: chapter.index) == nil else {
            return (false, nil)
        }
        if let freeBytes = TTSEngine.freeStorageBytes() {
            let requiredBytes = GenerationStorage.estimatedRequiredBytes(characterCount: max(0, chapter.characterCount))
            if freeBytes < requiredBytes {
                return (false, "Not enough free storage to queue this chapter (needs about \(requiredBytes / 1_000_000) MB free including headroom; \(freeBytes / 1_000_000) MB available).")
            }
        }
        let label = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let jobTitle = label.isEmpty ? "\(clip.displayTitle) — Ch \(chapter.index + 1)" : "\(clip.displayTitle) — \(label)"
        let resolved = resolveVoice(for: clip)
        let added = offlineQueue.enqueue(
            clipID: clip.id,
            chapterIndex: chapter.index,
            title: jobTitle,
            voice: resolved.voice,
            languageRaw: clip.preferredLanguageRaw ?? engine.language.rawValue
        )
        if added {
            scheduleBackgroundGenerationIfNeeded()
            startOfflineQueueIfNeeded()
        }
        return (added, nil)
    }

    func pauseOfflineQueue(forBackground: Bool = false) {
        let hadActiveOrBackoff = (queueTask != nil) || (queueBackoffTask != nil)
        queueBackoffTask?.cancel()
        queueBackoffTask = nil
        if forBackground {
            guard hadActiveOrBackoff || offlineQueue.nextPendingJob() != nil else { return }
            queuePausedForBackground = true
            queueTask?.cancel()
            return
        }
        queueDeferredForForeground = false
        queuePausedForBackground = false
        queueTask?.cancel()
        backgroundQueueTask?.cancel()
        offlineQueue.pauseAll()
        scheduleBackgroundGenerationIfNeeded()
    }

    func resumeOfflineQueue() {
        queuePausedForBackground = false
        consecutiveModelFailures = 0
        offlineQueue.resumeAll()
        scheduleBackgroundGenerationIfNeeded()
        startOfflineQueueIfNeeded()
    }

    func resumeOfflineQueueIfBackgroundPaused() {
        queuePausedForBackground = false
        guard !offlineQueue.isPaused, offlineQueue.nextPendingJob() != nil else { return }
        startOfflineQueueIfNeeded()
    }

    func retryFailedOfflineJobs() {
        let retried = offlineQueue.retryFailed()
        if retried > 0 {
            consecutiveModelFailures = 0
            scheduleBackgroundGenerationIfNeeded()
            startOfflineQueueIfNeeded()
        }
    }

    func resumeDeferredOfflineQueueIfIdle() {
        guard queueDeferredForForeground,
              !isForegroundSynthesisBusy,
              !offlineQueue.isPaused else { return }
        queueDeferredForForeground = false
        startOfflineQueueIfNeeded()
    }

    func clearFailedOfflineJobs() {
        offlineQueue.clearFailed()
        scheduleBackgroundGenerationIfNeeded()
    }

    func startOfflineQueueIfNeeded() {
        guard !offlineQueue.isPaused, offlineQueue.nextPendingJob() != nil else { return }
        if isForegroundSynthesisBusy {
            queueDeferredForForeground = true
            return
        }
        if queueTask != nil && !queueTask!.isCancelled {
            return
        }
        queueBackoffTask?.cancel()
        queueBackoffTask = nil
        let previousTask = queueTask
        queueTaskID += 1
        let myTaskID = queueTaskID
        queueTask = Task { @MainActor [weak self] in
            if let previousTask {
                await previousTask.value
            }
            guard let self else { return }
            guard !Task.isCancelled, !self.offlineQueue.isPaused else {
                if self.queueTaskID == myTaskID {
                    self.queueTask = nil
                }
                return
            }
            await self.drainOfflineQueue(notifyOnCompletion: true)
            if self.queueTaskID == myTaskID {
                self.queueTask = nil
            }
            self.scheduleBackgroundGenerationIfNeeded()
            // A foreground generation cancels the running queue job at
            // the inference gate; if that foreground work finished
            // before the drain's cancellation handler ran, nothing
            // restarted the queue and pending jobs stranded until the
            // next enqueue/foreground. Restart here when work is
            // ready and nothing legitimately blocks it (user pause,
            // background pause, foreground busy, backoff-only).
            if !self.offlineQueue.isPaused,
               !self.queuePausedForBackground,
               !self.isProcessingOfflineQueue,
               !self.isForegroundSynthesisBusy,
               self.offlineQueue.nextPendingJob(respectBackoff: true) != nil {
                self.startOfflineQueueIfNeeded()
                return
            }
            if !self.offlineQueue.isPaused, let wakeup = self.offlineQueue.nextBackoffDate() {
                let delay = max(0.5, wakeup.timeIntervalSinceNow)
                self.queueBackoffTask?.cancel()
                self.queueBackoffTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    guard !Task.isCancelled, let self else { return }
                    self.queueBackoffTask = nil
                    self.startOfflineQueueIfNeeded()
                }
            }
        }
    }

    func scheduleBackgroundGenerationIfNeeded() {
        let hasCachedJob = offlineQueue.hasPendingJobWithCachedLanguage(
            { engine.isLanguageCached($0) },
            fallbackLanguage: engine.language
        )
        let shouldSchedule = GenerationQueuePolicy.shouldScheduleBackgroundTask(
            pendingCount: offlineQueue.pendingCount,
            isModelCached: hasCachedJob
        )
        let scheduler = BGTaskScheduler.shared
        guard shouldSchedule else {
            scheduler.cancel(taskRequestWithIdentifier: GenerationQueuePolicy.taskIdentifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: GenerationQueuePolicy.taskIdentifier)
        request.requiresExternalPower = false
        request.requiresNetworkConnectivity = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        try? scheduler.submit(request)
    }

    func runBackgroundProcessingTask(_ task: BGProcessingTask, gate: BGTaskCompletionGate? = nil) {
        let completionGate = gate ?? BGTaskCompletionGate { success in
            task.setTaskCompleted(success: success)
        }
        guard backgroundQueueTask == nil else {
            // A BG drain is already running; a second one would
            // double-acquire CPU mode and race the first drain.
            scheduleBackgroundGenerationIfNeeded()
            completionGate.complete(success: false)
            return
        }
        let bgTask = Task { @MainActor [weak self] in
            guard let self else {
                completionGate.complete(success: false)
                return
            }
            defer { self.backgroundQueueTask = nil }
            let hasCachedJob = self.offlineQueue.hasPendingJobWithCachedLanguage(
                { self.engine.isLanguageCached($0) },
                fallbackLanguage: self.engine.language
            )
            guard hasCachedJob,
                  self.offlineQueue.nextPendingJob() != nil else {
                completionGate.complete(success: true)
                return
            }
            // A foreground drain (or reader refill swap) already owns
            // generation; a second drain returns immediately and its
            // CPU-mode toggle would swap managers under the first.
            guard !self.isProcessingOfflineQueue else {
                self.scheduleBackgroundGenerationIfNeeded()
                completionGate.complete(success: false)
                return
            }
            // Serious/critical thermal: do not start CPU synthesis in
            // the background. The queue is not paused (no user action
            // needed); reschedule and let the system retry when cool.
            let thermal = ProcessInfo.processInfo.thermalState
            guard thermal != .serious, thermal != .critical else {
                self.scheduleBackgroundGenerationIfNeeded()
                completionGate.complete(success: false)
                return
            }
            let acquired = await self.engine.acquireBackgroundCPUMode(
                owner: "offline-queue")
            guard acquired, self.engine.isBackgroundCPUMode else {
                // Swap could not drain (foreground inference tail):
                // never drain on the GPU manager from the background.
                // Drop any hold we took so CPU mode is not pinned
                // by a drain that never started.
                await self.engine.releaseBackgroundCPUMode(owner: "offline-queue")
                self.scheduleBackgroundGenerationIfNeeded()
                completionGate.complete(success: false)
                return
            }
            let finishedAll = await self.drainOfflineQueue(notifyOnCompletion: true)
            await self.engine.releaseBackgroundCPUMode(owner: "offline-queue")
            self.scheduleBackgroundGenerationIfNeeded()
            if UIApplication.shared.applicationState == .active {
                // Foreground returned during the BG drain; a
                // foreground start attempt during it no-oped on
                // isProcessingOfflineQueue, so restart here or
                // pending jobs strand until the next enqueue.
                self.startOfflineQueueIfNeeded()
            }
            completionGate.complete(success: finishedAll)
        }
        backgroundQueueTask = bgTask
        task.expirationHandler = {
            bgTask.cancel()
            // Complete promptly: a drain stuck in CoreML may never observe
            // cancellation, and an uncompleted expired task gets the app
            // killed. The gate makes the drain's later completion a no-op.
            completionGate.complete(success: false)
        }
    }

    private func resolveQueuedVoice(for job: GenerationQueueJob, fallbackClip: LibraryClip) -> VoiceProfile {
        if let voiceID = job.voiceID,
           let cloned = voiceStore.clonedVoices.first(where: { $0.id == voiceID }) {
            return cloned
        }
        if let presetID = job.voicePresetID,
           let preset = PresetVoices.all.first(where: { $0.presetID == presetID }) {
            return preset
        }
        return resolveVoice(for: fallbackClip).voice
    }

    /// Classifies an offline generation error and updates the queue.
    /// Returns `true` when the entire queue should pause and stop draining.
    ///
    /// Model-level failures (CoreML/E5RT prediction errors) trip a circuit
    /// breaker instead of per-job retries: the job is yielded back to pending
    /// without consuming an attempt, the engine self-heals in stages
    /// (fresh manager -> Compatibility compute units -> Compact int8), and
    /// only when every stage is exhausted does the whole queue pause. This
    /// replaces the old behaviour where one poisoned manager failed every
    /// queued chapter three times ("90 failed", 2026-12-30).
    private func handleOfflineJobError(_ error: Error, job: GenerationQueueJob) async -> Bool {
        if BackgroundSynthesisPolicy.isBackgroundGPUError(error) {
            // App backgrounded mid-job: yield without consuming an
            // attempt and stop draining; foreground resume (or the
            // CPU-only BGProcessingTask) picks the same job up.
            offlineQueue.yieldRunningJobToPending(job.id)
            queuePausedForBackground = true
            return true
        }
        if ModelLevelFailure.isModelLevel(error) {
            consecutiveModelFailures += 1
            let diagnostic = ModelLevelFailure.diagnosticDescription(for: error)
            TTSEngine.logError("Offline queue model-level failure #\(consecutiveModelFailures): \(diagnostic)")
            let stage = ModelRecoveryPolicy.stage(
                forConsecutiveFailures: consecutiveModelFailures,
                compatibilityAlreadyOn: engine.useCompatibilityComputeUnits,
                alreadyCompact: engine.precision == .compact
            )
            switch stage {
            case .recreateManager:
                offlineQueue.yieldRunningJobToPending(job.id)
                _ = await engine.recreateManagerAfterModelFailure()
                return false
            case .compatibilityComputeUnits:
                offlineQueue.yieldRunningJobToPending(job.id)
                await engine.setCompatibilityComputeUnits(true)
                return false
            case .compactInt8:
                offlineQueue.yieldRunningJobToPending(job.id)
                await engine.setPrecision(.compact)
                return false
            case .pauseQueue:
                offlineQueue.pauseAll(
                    reason: "Speech model keeps failing on-device. Queue paused so chapters are not marked failed — restart Pocket Reader, then Resume."
                )
                return true
            }
        }
        if let err = error as? TTSEngine.EngineError {
            switch err {
            case .thermalPaused(let msg), .insufficientStorage(let msg), .modelUnavailable(let msg):
                offlineQueue.pauseAll(reason: msg)
                return true
            case .networkUnavailable:
                offlineQueue.pauseAll(reason: err.localizedDescription)
                return true
            case .emptyText, .missingVoiceData, .cloneFailed:
                offlineQueue.markFailedOrRetry(job.id, error: err.localizedDescription, retryable: false)
                return false
            case .backgroundPaused:
                offlineQueue.yieldRunningJobToPending(job.id)
                queuePausedForBackground = true
                return true
            case .timedOut, .emptyAudio, .generationFailed, .importFailed:
                offlineQueue.markFailedOrRetry(
                    job.id,
                    error: err.localizedDescription,
                    retryable: true,
                    backoffSeconds: 10.0 * Double(max(1, job.attempts + 1))
                )
                return false
            }
        }
        offlineQueue.markFailedOrRetry(
            job.id,
            error: TTSEngine.friendlyMessage(for: error),
            retryable: true,
            backoffSeconds: 10.0 * Double(max(1, job.attempts + 1))
        )
        return false
    }

    @discardableResult
    private func drainOfflineQueue(notifyOnCompletion: Bool) async -> Bool {
        guard !isProcessingOfflineQueue else { return false }
        queueRunID += 1
        let myRunID = queueRunID
        isProcessingOfflineQueue = true
        defer {
            if queueRunID == myRunID {
                isProcessingOfflineQueue = false
            }
        }
        let priorLanguage = engine.language
        var queueSwitchedLanguageTo: SpeechLanguage?
        var completedAny = false
        var interrupted = false
        // Per-job cleanup must run between iterations: `defer` inside the
        // loop body would only run when the whole drain returns, leaving
        // download progress stuck and temp WAVs accumulating on disk.
        var activeDownloadClipID: UUID?
        var tempSynthesisURLs: [URL] = []
        // Text edited mid-generation yields the job for regeneration;
        // cap consecutive yields per job in one drain so continuous
        // editing cannot starve the queue in a regenerate loop
        // (attempts are refunded on yield, so it would never fail).
        var textEditYields: [UUID: Int] = [:]
        func yieldForTextEdit(_ job: GenerationQueueJob, checkpointID: String) {
            let yields = (textEditYields[job.id] ?? 0) + 1
            textEditYields[job.id] = yields
            engine.discardCheckpoint(identity: checkpointID)
            if yields > 3 {
                offlineQueue.markFailedOrRetry(
                    job.id,
                    error: "Text kept changing while generating; will retry shortly.",
                    retryable: true,
                    backoffSeconds: 60)
            } else {
                offlineQueue.yieldRunningJobToPending(job.id)
            }
        }
        func cleanupPreviousJob() {
            if let activeDownloadClipID {
                libraryStore.endDownload(clipID: activeDownloadClipID)
            }
            activeDownloadClipID = nil
            for url in tempSynthesisURLs {
                try? FileManager.default.removeItem(at: url)
            }
            tempSynthesisURLs = []
        }
        defer { cleanupPreviousJob() }

        while !Task.isCancelled, let job = offlineQueue.nextPendingJob(respectBackoff: true) {
            cleanupPreviousJob()
            if engine.isBackgroundCPUMode,
               UIApplication.shared.applicationState != .active,
               !BackgroundSynthesisPolicy.canContinueBackgroundQueue(
                   thermalState: ProcessInfo.processInfo.thermalState) {
                // Device heated up mid-drain: stop starting new
                // CPU chapters, reschedule for a cooler BG window.
                // Job stays pending, attempt untouched.
                interrupted = true
                break
            }
            if isForegroundSynthesisBusy {
                queueDeferredForForeground = true
                interrupted = true
                break
            }
            guard let clip = libraryStore.clip(withID: job.clipID) else {
                offlineQueue.markCompleted(job.id)
                continue
            }
            // A queued cloned voice that no longer exists must not
            // silently regenerate in a fallback voice (delete path
            // removes these jobs; a restored/resurrected queue can
            // still contain them).
            if let voiceID = job.voiceID,
               !voiceStore.clonedVoices.contains(where: { $0.id == voiceID }) {
                offlineQueue.markFailedOrRetry(
                    job.id,
                    error: "The voice for this download was deleted. Queue it again with a current voice.",
                    retryable: false
                )
                continue
            }
            let voice = resolveQueuedVoice(for: job, fallbackClip: clip)
            // Consume the enqueue-time expressiveness snapshot so a
            // later settings change does not silently change queued
            // chapters (fingerprint/cache key follow the snapshot).
            let jobExpressiveness = job.expressivenessRaw
                .flatMap(TTSEngine.Expressiveness.init(rawValue:))

            if let rawLang = job.languageRaw ?? clip.preferredLanguageRaw,
               let targetLang = SpeechLanguage(rawValue: rawLang),
               targetLang != engine.language {
                guard engine.isLanguageCached(targetLang) else {
                    offlineQueue.markFailedOrRetry(
                        job.id,
                        error: "Download the \(targetLang.displayName) pack in Settings first.",
                        retryable: false
                    )
                    continue
                }
                queueSwitchedLanguageTo = targetLang
                await engine.setLanguage(targetLang, autoPrepare: false)
            }
            // Deleted/cancelled/paused while switching language:
            // never synthesize for a job that no longer exists or
            // through a pause that landed during the switch.
            guard offlineQueue.containsJob(id: job.id) else { continue }
            if offlineQueue.isPaused {
                interrupted = true
                break
            }

            if let chapterIndex = job.chapterIndex {
                if libraryStore.savedChapterAudioURL(clipID: clip.id, chapterIndex: chapterIndex) != nil {
                    offlineQueue.markCompleted(job.id)
                    continue
                }
                guard let text = try? libraryStore.chapterText(clipID: clip.id, chapterIndex: chapterIndex),
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    offlineQueue.markFailedOrRetry(
                        job.id,
                        error: "Chapter \(chapterIndex + 1) has no readable text.",
                        retryable: false
                    )
                    continue
                }

                let snapshotText = text
                guard offlineQueue.markRunning(job.id) else {
                    interrupted = true
                    break
                }
                let checkpointID = GenerationStorage.checkpointIdentity(clipID: clip.id, chapterIndex: chapterIndex, text: snapshotText)
                let checkpointInfo = engine.preparedCheckpointInfo(for: snapshotText, voice: voice)
                let isResuming = GenerationCheckpointStore().hasResumableProgress(
                    identity: checkpointID,
                    textHash: checkpointInfo.textHash,
                    chunkTotal: checkpointInfo.chunkTotal,
                    fingerprint: engine.generationFingerprint(
                        voice: voice,
                        expressiveness: jobExpressiveness ?? engine.expressiveness)
                )
                libraryStore.beginDownload(clipID: clip.id, isResuming: isResuming)
                activeDownloadClipID = clip.id

                do {
                    var capturedTimings: [ParagraphTiming]?
                    let synthesis = try await engine.synthesizeLong(
                        text: snapshotText,
                        voice: voice,
                        progress: { _, _ in },
                        onDetailedProgress: { [weak self] progress in
                            self?.libraryStore.updateDownloadProgress(clipID: clip.id, progress: progress)
                        },
                        onParagraphTimings: { capturedTimings = $0 },
                        checkpointID: checkpointID,
                        discardCheckpointOnSuccess: false,
                        isBackgroundJob: true,
                        expressivenessOverride: jobExpressiveness
                    )
                    if !synthesis.fromCache {
                        tempSynthesisURLs.append(synthesis.url)
                    }
                    guard libraryStore.clip(withID: job.clipID) != nil else {
                        engine.discardCheckpoint(identity: checkpointID)
                        offlineQueue.markCompleted(job.id)
                        continue
                    }
                    // Job removed while generating (delete download,
                    // cancel job, deleted voice): synthesis may ignore
                    // cancellation and complete anyway — never save
                    // audio the user just deleted/cancelled.
                    guard offlineQueue.containsJob(id: job.id) else {
                        engine.discardCheckpoint(identity: checkpointID)
                        continue
                    }
                    if offlineQueue.isPaused {
                        // User/breaker pause landed while synthesis
                        // ignored cancellation and finished. Do not
                        // save or complete through the pause: the
                        // audio is in the durable synthesis cache and
                        // checkpoint, so resume completes instantly
                        // from cache.
                        interrupted = true
                        break
                    }
                    let currentChapterText = try? libraryStore.chapterText(clipID: job.clipID, chapterIndex: chapterIndex)
                    guard currentChapterText == snapshotText else {
                        yieldForTextEdit(job, checkpointID: checkpointID)
                        continue
                    }
                    _ = try await libraryStore.saveChapterAudioAsM4AAsync(
                        wavFileURL: synthesis.url,
                        clipID: clip.id,
                        chapterIndex: chapterIndex,
                        disclosureVoiceName: voice.isCloned ? voice.name : nil,
                        paragraphTimings: capturedTimings
                    )
                    // Text may have been edited while saving; audio for the
                    // old text must not be marked complete for the new text.
                    guard (try? libraryStore.chapterText(clipID: job.clipID, chapterIndex: chapterIndex)) == snapshotText else {
                        libraryStore.removeChapterAudio(clipID: clip.id, chapterIndex: chapterIndex)
                        yieldForTextEdit(job, checkpointID: checkpointID)
                        continue
                    }
                    // Deleted/cancelled during the M4A save itself.
                    guard offlineQueue.containsJob(id: job.id) else {
                        libraryStore.removeChapterAudio(clipID: clip.id, chapterIndex: chapterIndex)
                        engine.discardCheckpoint(identity: checkpointID)
                        continue
                    }
                    engine.discardCheckpoint(identity: checkpointID)
                    offlineQueue.markCompleted(job.id)
                    completedAny = true
                    consecutiveModelFailures = 0
                } catch is CancellationError {
                    offlineQueue.yieldRunningJobToPending(job.id)
                    if isForegroundSynthesisBusy && !offlineQueue.isPaused {
                        queueDeferredForForeground = true
                    }
                    interrupted = true
                    break
                } catch {
                    if await handleOfflineJobError(error, job: job) {
                        interrupted = true
                        break
                    }
                }
            } else {
                if clip.isDownloaded {
                    offlineQueue.markCompleted(job.id)
                    continue
                }
                let snapshotText = clip.text
                guard offlineQueue.markRunning(job.id) else {
                    interrupted = true
                    break
                }
                let checkpointID = GenerationStorage.checkpointIdentity(clipID: clip.id, chapterIndex: nil, text: snapshotText)
                let checkpointInfo = engine.preparedCheckpointInfo(for: snapshotText, voice: voice)
                let isResuming = GenerationCheckpointStore().hasResumableProgress(
                    identity: checkpointID,
                    textHash: checkpointInfo.textHash,
                    chunkTotal: checkpointInfo.chunkTotal,
                    fingerprint: engine.generationFingerprint(
                        voice: voice,
                        expressiveness: jobExpressiveness ?? engine.expressiveness)
                )
                libraryStore.beginDownload(clipID: clip.id, isResuming: isResuming)
                activeDownloadClipID = clip.id
                do {
                    var capturedTimings: [ParagraphTiming]?
                    let synthesis = try await engine.synthesizeLong(
                        text: snapshotText,
                        voice: voice,
                        progress: { _, _ in },
                        onDetailedProgress: { [weak self] progress in
                            self?.libraryStore.updateDownloadProgress(clipID: clip.id, progress: progress)
                        },
                        onParagraphTimings: { capturedTimings = $0 },
                        checkpointID: checkpointID,
                        discardCheckpointOnSuccess: false,
                        isBackgroundJob: true,
                        expressivenessOverride: jobExpressiveness
                    )
                    if !synthesis.fromCache {
                        tempSynthesisURLs.append(synthesis.url)
                    }
                    guard let latestClip = libraryStore.clip(withID: job.clipID) else {
                        engine.discardCheckpoint(identity: checkpointID)
                        offlineQueue.markCompleted(job.id)
                        continue
                    }
                    guard offlineQueue.containsJob(id: job.id) else {
                        engine.discardCheckpoint(identity: checkpointID)
                        continue
                    }
                    if offlineQueue.isPaused {
                        interrupted = true
                        break
                    }
                    guard latestClip.text == snapshotText else {
                        yieldForTextEdit(job, checkpointID: checkpointID)
                        continue
                    }
                    let restored = try await libraryStore.restoreDownloadAsync(
                        latestClip,
                        wavFileURL: synthesis.url,
                        voice: voice,
                        paragraphTimings: capturedTimings
                    )
                    if restored, !offlineQueue.containsJob(id: job.id) {
                        // Deleted/cancelled during the save commit.
                        if let staleClip = libraryStore.clip(withID: job.clipID) {
                            libraryStore.deleteDownload(staleClip)
                        }
                        engine.discardCheckpoint(identity: checkpointID)
                    } else if restored, libraryStore.clip(withID: job.clipID)?.text != snapshotText {
                        // Edited during the save commit: drop the stale
                        // audio and requeue for the new text.
                        if let staleClip = libraryStore.clip(withID: job.clipID) {
                            libraryStore.deleteDownload(staleClip)
                        }
                        yieldForTextEdit(job, checkpointID: checkpointID)
                    } else if restored {
                        engine.discardCheckpoint(identity: checkpointID)
                        try? await convertClipToM4A(latestClip)
                        offlineQueue.markCompleted(job.id)
                        completedAny = true
                    consecutiveModelFailures = 0
                    } else if libraryStore.clip(withID: job.clipID) == nil {
                        engine.discardCheckpoint(identity: checkpointID)
                        offlineQueue.markCompleted(job.id)
                    } else {
                        offlineQueue.markFailedOrRetry(
                            job.id,
                            error: libraryStore.errorMessage ?? "Could not save offline audio.",
                            retryable: true
                        )
                    }
                } catch is CancellationError {
                    offlineQueue.yieldRunningJobToPending(job.id)
                    if isForegroundSynthesisBusy && !offlineQueue.isPaused {
                        queueDeferredForForeground = true
                    }
                    interrupted = true
                    break
                } catch {
                    if await handleOfflineJobError(error, job: job) {
                        interrupted = true
                        break
                    }
                }
            }
        }

        if let switched = queueSwitchedLanguageTo,
           engine.language == switched,
           engine.language != priorLanguage {
            if isForegroundSynthesisBusy {
                // Restore on foreground idle (engine.onForegroundIdle)
                // instead of leaving the engine on the queue job's
                // language for later previews/reader sentences.
                pendingLanguageRestore = priorLanguage
            } else {
                await engine.setLanguage(priorLanguage, autoPrepare: false)
            }
        }
        if interrupted {
            return false
        }
        let allDone = offlineQueue.pendingCount == 0 && !offlineQueue.isPaused
        if allDone && completedAny && notifyOnCompletion {
            BackgroundGeneration.shared.finish(title: "Offline downloads", success: true)
        }
        return allDone
    }

    func convertClipToM4A(_ clip: LibraryClip) async throws {
        try await libraryStore.convertToM4A(clip) { [weak self] key in
            guard let self else { return }
            self.player.removeFromQueue(key: key)
            if self.player.playingKey == key {
                self.player.stop(persistPosition: true)
            }
        }
    }

    func convertWAVClipIfIdle(clipID: UUID) {
        let key = clipID.uuidString
        guard player.playingKey != key,
              !libraryStore.convertingIDs.contains(clipID),
              let clip = libraryStore.clip(withID: clipID),
              clip.isDownloaded,
              clip.filename.lowercased().hasSuffix(".wav") else { return }
        Task { @MainActor [weak self] in
            guard let self,
                  self.player.playingKey != key,
                  !self.libraryStore.convertingIDs.contains(clipID),
                  let fresh = self.libraryStore.clip(withID: clipID),
                  fresh.isDownloaded,
                  fresh.filename.lowercased().hasSuffix(".wav") else { return }
            try? await self.convertClipToM4A(fresh)
        }
    }

    var activeServiceError: String? {
        player.errorMessage
            ?? liveStream.errorMessage
            ?? voiceStore.errorMessage
            ?? libraryStore.errorMessage
            ?? pronunciationStore.errorMessage
    }

    func dismissActiveServiceError() {
        if player.errorMessage != nil {
            player.errorMessage = nil
        } else if liveStream.errorMessage != nil {
            liveStream.errorMessage = nil
        } else if voiceStore.errorMessage != nil {
            voiceStore.errorMessage = nil
        } else if libraryStore.errorMessage != nil {
            libraryStore.errorMessage = nil
        } else if pronunciationStore.errorMessage != nil {
            pronunciationStore.errorMessage = nil
        }
    }
}

@main
struct PocketVoiceApp: App {
    init() {
        if ScreenshotSeed.isEnabled {
            // CI screenshots must photograph settled screens, never a
            // presentation/tab transition frame that happened to repeat
            // for two captures. Seed launches only; normal launches
            // keep every animation.
            UIView.setAnimationsEnabled(false)
        }
        // New York navigation titles on the Paper Reader canvas.
        // Dynamic colours keep light/dark identical in layout.
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = UIColor { traits in
            PaperPalette.canvas(dark: traits.userInterfaceStyle == .dark).uiColor
        }
        appearance.shadowColor = .clear
        let serif = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .largeTitle)
            .withDesign(.serif)
        if let serif {
            appearance.largeTitleTextAttributes = [
                .font: UIFont(descriptor: serif, size: 34),
                .foregroundColor: UIColor { traits in
                    PaperPalette.ink(dark: traits.userInterfaceStyle == .dark).uiColor
                },
            ]
        }
        let titleSerif = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .headline)
            .withDesign(.serif)
        if let titleSerif {
            appearance.titleTextAttributes = [
                .font: UIFont(descriptor: titleSerif, size: 17),
                .foregroundColor: UIColor { traits in
                    PaperPalette.ink(dark: traits.userInterfaceStyle == .dark).uiColor
                },
            ]
        }
        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
        ReaderFontRegistrar.registerBundledFonts()
        // Forms/Lists (sheets, Library) sit on the same paper canvas.
        let paper = UIColor { traits in
            PaperPalette.canvas(dark: traits.userInterfaceStyle == .dark).uiColor
        }
        UITableView.appearance().backgroundColor = paper
        UICollectionView.appearance().backgroundColor = paper
        if !Self.isRunningUnitTests {
            BGTaskScheduler.shared.register(
                forTaskWithIdentifier: GenerationQueuePolicy.taskIdentifier,
                using: nil
            ) { task in
                guard let processingTask = task as? BGProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                let gate = BGTaskCompletionGate { success in
                    processingTask.setTaskCompleted(success: success)
                }
                processingTask.expirationHandler = {
                    gate.complete(success: false)
                }
                Task { @MainActor in
                    var attempts = 0
                    while AppState.shared == nil && !gate.isCompleted && attempts < 40 {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        attempts += 1
                    }
                    guard !gate.isCompleted, let state = AppState.shared else {
                        gate.complete(success: false)
                        return
                    }
                    state.runBackgroundProcessingTask(processingTask, gate: gate)
                }
            }
        }
    }
    @State private var appState = AppState()
    @Environment(\.scenePhase) private var scenePhase

    private static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    var body: some Scene {
        WindowGroup {
            if Self.isRunningUnitTests {
                Color.clear
            } else {
                ContentView()
                    .environment(appState)
                    .onOpenURL { url in
                        appState.handleIncomingURL(url)
                    }
                    .onChange(of: scenePhase) { _, phase in
                        if phase == .active {
                            appState.player.setUIUpdatesPaused(false)
                            appState.liveReader.resumeGenerationIfNeeded()
                            appState.resumeOfflineQueueIfBackgroundPaused()
                            appState.consumeSharedInbox()
                            appState.consumeClipboardShare()
                        } else if phase == .background {
                            appState.player.setUIUpdatesPaused(true)
                            appState.player.persistCurrentPosition()
                            appState.libraryStore.flushPendingSave()
                            appState.liveReader.pauseGenerationIfNotPlaying()
                            appState.pauseOfflineQueue(forBackground: true)
                            appState.scheduleBackgroundGenerationIfNeeded()
                            GenerationGuard.shared.releaseAllKeepAwake()
                        } else if phase == .inactive {
                            // GPU submission is already unsafe while
                            // transitioning out; pause synthesis now,
                            // saved audio keeps playing. .active resumes.
                            // The offline queue drain is synthesis too:
                            // it previously kept submitting GPU work
                            // through inactive until .background.
                            appState.liveReader.pauseGenerationIfNotPlaying()
                            appState.pauseOfflineQueue(forBackground: true)
                            appState.player.persistCurrentPosition()
                            appState.libraryStore.flushPendingSave()
                        }
                    }
                    .task {
                        appState.applyScreenshotRouteIfRequested()
                        appState.consumeSharedInbox()
                        appState.consumeClipboardShare()
                        if PlatformIntentInbox.consumeContinueListening() {
                            _ = appState.continueListening()
                        }
                        appState.resumeOfflineQueueIfBackgroundPaused()
                        // Model load is deferred until Speak appears / Generate is
                        // tapped (requireManager), so Library-only launches are fast
                        // and don't hold the resident model in memory.
                    }
            }
        }
    }
}
