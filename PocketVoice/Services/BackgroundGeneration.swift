import Foundation
import Observation
import UIKit
import UserNotifications

/// Keeps speech generation alive briefly after backgrounding using
/// `UIApplication.shared.beginBackgroundTask` (iOS grants ~30s+, enough to
/// finish in-flight sentences or short clips; very long articles resume on
/// return to foreground) and optionally notifies when batch generation finishes.
@MainActor
final class BackgroundGeneration {
    static let shared = BackgroundGeneration()
    private var activeTaskBox: TaskIDBox?
    private var title = "Speech"

    private init() {}

    private final class TaskIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UIBackgroundTaskIdentifier = .invalid
        func set(_ id: UIBackgroundTaskIdentifier) {
            lock.lock(); value = id; lock.unlock()
        }
        func take() -> UIBackgroundTaskIdentifier {
            lock.lock(); let id = value; value = .invalid; lock.unlock(); return id
        }
    }

    /// Acquires a background task keepalive without prompting for notification
    /// permission (used by `LiveReaderPlayer` while synthesizing lookahead sentences).
    func beginKeepalive(title: String, onExpiration: (@MainActor @Sendable () -> Void)? = nil) {
        begin(title: title, requestNotifications: false, onExpiration: onExpiration)
    }

    /// Releases the active background task keepalive without posting a notification.
    func endKeepalive() {
        endBackgroundTask()
    }

    func begin(title: String, requestNotifications: Bool = true, onExpiration: (@MainActor @Sendable () -> Void)? = nil) {
        self.title = title
        if requestNotifications {
            requestNotificationPermissionIfNeeded()
        }
        endBackgroundTask()
        let box = TaskIDBox()
        let id = UIApplication.shared.beginBackgroundTask(withName: "PocketVoice generation") { [weak self] in
            let expiredID = box.take()
            if expiredID != .invalid {
                let finishExpired: @MainActor () -> Void = {
                    onExpiration?()
                    UIApplication.shared.endBackgroundTask(expiredID)
                    if self?.activeTaskBox === box {
                        self?.activeTaskBox = nil
                    }
                }
                if Thread.isMainThread {
                    MainActor.assumeIsolated { finishExpired() }
                } else {
                    DispatchQueue.main.sync {
                        MainActor.assumeIsolated { finishExpired() }
                    }
                }
            }
        }
        box.set(id)
        activeTaskBox = (id != .invalid) ? box : nil
    }

    func finish(success: Bool) {
        endBackgroundTask()
        guard success, UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "Pocket Reader"
        content.body = "\"\(title)\" is ready to play."
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    /// Explicit ask (onboarding): only prompts when undetermined.
    func requestNotificationPermission() {
        requestNotificationPermissionIfNeeded()
    }

    private func requestNotificationPermissionIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            }
        }
    }

    private func endBackgroundTask() {
        guard let box = activeTaskBox else { return }
        activeTaskBox = nil
        let id = box.take()
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
        }
    }
}

// MARK: - Thermal, Low-Power & Watchdog Policy

enum GenerationThermalPolicy {
    static let minWatchdogSeconds: Double = 45
    static let maxWatchdogSeconds: Double = 180
    static let stalledStreamSeconds: Double = 30

    /// Cooldown delay inserted between synthesized paragraphs to reduce thermal throttling.
    static func cooldownSeconds(
        for thermalState: ProcessInfo.ThermalState,
        lowPowerMode: Bool
    ) -> Double {
        switch thermalState {
        case .nominal:
            return lowPowerMode ? 0.15 : 0.0
        case .fair:
            return lowPowerMode ? 0.5 : 0.25
        case .serious:
            return lowPowerMode ? 3.0 : 2.0
        case .critical:
            return 0.0
        @unknown default:
            return 0.5
        }
    }

    /// Returns true when the device is critically hot and generation should checkpoint and pause.
    static func shouldPause(for thermalState: ProcessInfo.ThermalState) -> Bool {
        thermalState == .critical
    }

    /// Computes a bounded per-paragraph watchdog timeout from estimated spoken duration.
    static func watchdogTimeoutSeconds(estimatedAudioSeconds: Double) -> Double {
        let safeEstimate = estimatedAudioSeconds.isFinite ? max(1.0, estimatedAudioSeconds) : 5.0
        return min(maxWatchdogSeconds, max(minWatchdogSeconds, safeEstimate * 8.0))
    }
}

// MARK: - Ref-counted Keep-Awake Guard

@MainActor
final class GenerationGuard {
    static let shared = GenerationGuard()
    static let keepAwakeDefaultsKey = "keepAwakeDuringGeneration"

    private var activeReasons: Set<String> = []
    /// Optional seam for unit tests to observe idle-timer updates without mutating UIApplication.
    var applyIdleTimerDisabled: (Bool) -> Void = { disabled in
        UIApplication.shared.isIdleTimerDisabled = disabled
    }

    private(set) var isKeepAwakeActive = false

    init() {}

    static func isKeepAwakeEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: keepAwakeDefaultsKey) == nil { return true }
        return defaults.bool(forKey: keepAwakeDefaultsKey)
    }

    func acquireKeepAwake(reason: String, defaults: UserDefaults = .standard) {
        guard Self.isKeepAwakeEnabled(defaults: defaults) else { return }
        activeReasons.insert(reason)
        syncIdleTimer()
    }

    func releaseKeepAwake(reason: String) {
        activeReasons.remove(reason)
        syncIdleTimer()
    }

    func releaseAllKeepAwake() {
        activeReasons.removeAll()
        syncIdleTimer()
    }

    var activeReasonCount: Int { activeReasons.count }

    private func syncIdleTimer() {
        let shouldDisable = !activeReasons.isEmpty
        if isKeepAwakeActive != shouldDisable {
            isKeepAwakeActive = shouldDisable
            applyIdleTimerDisabled(shouldDisable)
        }
    }
}

// MARK: - Durable Offline Generation Queue

struct GenerationQueueJob: Codable, Identifiable, Equatable, Sendable {
    enum Status: String, Codable, Equatable, Sendable {
        case pending
        case running
        case paused
        case completed
        case failed
    }

    var id: UUID
    var clipID: UUID
    var chapterIndex: Int?
    var title: String
    var voicePresetID: String?
    var voiceID: UUID?
    var voiceName: String
    var languageRaw: String?
    var status: Status
    var attempts: Int = 0
    var lastError: String? = nil
    var createdAt: Date = Date()
    var updatedAt: Date = Date()
}

enum GenerationQueuePolicy {
    static let maxAttempts = 3
    static let taskIdentifier = "com.vignesh.pocketvoice.generation"
    static let minFreeBytesForEnqueue: Int64 = 200_000_000

    static func shouldScheduleBackgroundTask(pendingCount: Int, isModelCached: Bool) -> Bool {
        pendingCount > 0 && isModelCached
    }
}

@Observable
@MainActor
final class OfflineGenerationQueue {
    private(set) var jobs: [GenerationQueueJob] = []
    private(set) var isPaused = false
    var lastRecoveryNotice: String?

    @ObservationIgnored private let queueURL: URL
    private var backupURL: URL {
        URL(fileURLWithPath: queueURL.path + ".bak")
    }

    init(queueURL: URL = AppDirectories.library.appendingPathComponent("generation-queue.json")) {
        self.queueURL = queueURL
        load()
    }

    var pendingCount: Int { jobs.filter { $0.status == .pending }.count }
    var pausedCount: Int { jobs.filter { $0.status == .paused }.count }
    var failedCount: Int { jobs.filter { $0.status == .failed }.count }
    var completedCount: Int { jobs.filter { $0.status == .completed }.count }
    var runningJob: GenerationQueueJob? { jobs.first(where: { $0.status == .running }) }
    var hasActiveOrPausedJobs: Bool {
        jobs.contains { $0.status == .pending || $0.status == .running || $0.status == .paused }
    }

    @discardableResult
    func enqueue(
        clipID: UUID,
        chapterIndex: Int?,
        title: String,
        voice: VoiceProfile,
        languageRaw: String? = nil
    ) -> Bool {
        let added = upsertJob(
            clipID: clipID,
            chapterIndex: chapterIndex,
            title: title,
            voice: voice,
            languageRaw: languageRaw
        )
        if added {
            isPaused = false
            save()
        }
        return added
    }

    @discardableResult
    func enqueueBookChapters(
        clipID: UUID,
        bookTitle: String,
        chapters: [(index: Int, title: String)],
        voice: VoiceProfile,
        languageRaw: String? = nil
    ) -> Int {
        var added = 0
        for chapter in chapters {
            let label = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let jobTitle = label.isEmpty ? "\(bookTitle) — Ch \(chapter.index + 1)" : "\(bookTitle) — \(label)"
            if upsertJob(
                clipID: clipID,
                chapterIndex: chapter.index,
                title: jobTitle,
                voice: voice,
                languageRaw: languageRaw
            ) {
                added += 1
            }
        }
        if added > 0 {
            isPaused = false
            save()
        }
        return added
    }

    func nextPendingJob() -> GenerationQueueJob? {
        guard !isPaused else { return nil }
        return jobs.first(where: { $0.status == .pending })
    }

    func markRunning(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[idx].status = .running
        jobs[idx].attempts += 1
        jobs[idx].lastError = nil
        jobs[idx].updatedAt = Date()
        save()
    }

    func markCompleted(_ id: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[idx].status = .completed
        jobs[idx].lastError = nil
        jobs[idx].updatedAt = Date()
        save()
    }

    func markPaused(_ id: UUID, reason: String? = nil, preserveAttempt: Bool = false) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[idx].status = .paused
        if preserveAttempt && jobs[idx].attempts > 0 {
            jobs[idx].attempts -= 1
        }
        jobs[idx].lastError = reason
        jobs[idx].updatedAt = Date()
        save()
    }

    func markFailedOrRetry(_ id: UUID, error: String, retryable: Bool, preserveAttempt: Bool = false) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        if preserveAttempt && jobs[idx].attempts > 0 {
            jobs[idx].attempts -= 1
        }
        if retryable && jobs[idx].attempts < GenerationQueuePolicy.maxAttempts {
            jobs[idx].status = .pending
        } else {
            jobs[idx].status = .failed
        }
        jobs[idx].lastError = error
        jobs[idx].updatedAt = Date()
        save()
    }

    func pauseAll(reason: String? = nil) {
        isPaused = true
        var changed = false
        let now = Date()
        for idx in jobs.indices where jobs[idx].status == .pending || jobs[idx].status == .running {
            if jobs[idx].status == .running && jobs[idx].attempts > 0 {
                jobs[idx].attempts -= 1
            }
            jobs[idx].status = .paused
            if let reason { jobs[idx].lastError = reason }
            jobs[idx].updatedAt = now
            changed = true
        }
        if changed { save() }
    }

    func resumeAll() {
        isPaused = false
        var changed = false
        let now = Date()
        for idx in jobs.indices where jobs[idx].status == .paused {
            jobs[idx].status = .pending
            jobs[idx].lastError = nil
            jobs[idx].updatedAt = now
            changed = true
        }
        if changed { save() }
    }

    func clearFailed() {
        let before = jobs.count
        jobs.removeAll { $0.status == .failed }
        if jobs.count != before { save() }
    }

    func clearCompleted() {
        let before = jobs.count
        jobs.removeAll { $0.status == .completed }
        if jobs.count != before { save() }
    }

    func removeJobs(forClipID clipID: UUID) {
        let before = jobs.count
        jobs.removeAll { $0.clipID == clipID }
        if jobs.count != before { save() }
    }

    var statusSummary: String {
        var parts: [String] = []
        if runningJob != nil { parts.append("1 generating") }
        if pendingCount > 0 { parts.append("\(pendingCount) pending") }
        if pausedCount > 0 { parts.append("\(pausedCount) paused") }
        if failedCount > 0 { parts.append("\(failedCount) failed") }
        if parts.isEmpty && completedCount > 0 {
            return "\(completedCount) completed"
        }
        return parts.joined(separator: " · ")
    }

    private func upsertJob(
        clipID: UUID,
        chapterIndex: Int?,
        title: String,
        voice: VoiceProfile,
        languageRaw: String?
    ) -> Bool {
        let now = Date()
        if let idx = jobs.firstIndex(where: { $0.clipID == clipID && $0.chapterIndex == chapterIndex }) {
            switch jobs[idx].status {
            case .pending, .running:
                return false
            case .paused, .failed, .completed:
                jobs[idx].title = title
                jobs[idx].voicePresetID = voice.presetID
                jobs[idx].voiceID = voice.isCloned ? voice.id : nil
                jobs[idx].voiceName = voice.name
                jobs[idx].languageRaw = languageRaw
                jobs[idx].status = .pending
                jobs[idx].attempts = 0
                jobs[idx].lastError = nil
                jobs[idx].updatedAt = now
                return true
            }
        }
        jobs.append(GenerationQueueJob(
            id: UUID(),
            clipID: clipID,
            chapterIndex: chapterIndex,
            title: title,
            voicePresetID: voice.presetID,
            voiceID: voice.isCloned ? voice.id : nil,
            voiceName: voice.name,
            languageRaw: languageRaw,
            status: .pending,
            attempts: 0,
            lastError: nil,
            createdAt: now,
            updatedAt: now
        ))
        return true
    }

    private func load() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: queueURL.path) || fm.fileExists(atPath: backupURL.path) else {
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: queueURL),
           let decoded = try? decoder.decode([GenerationQueueJob].self, from: data) {
            jobs = decoded
        } else if let bakData = try? Data(contentsOf: backupURL),
                  let decoded = try? decoder.decode([GenerationQueueJob].self, from: bakData) {
            jobs = decoded
            lastRecoveryNotice = "Recovered offline queue from backup."
            save()
        } else {
            return
        }

        // Recover any job left in `.running` after an unexpected termination.
        var recovered = false
        let now = Date()
        for idx in jobs.indices where jobs[idx].status == .running {
            jobs[idx].status = .pending
            if jobs[idx].attempts > 0 {
                jobs[idx].attempts -= 1
            }
            jobs[idx].updatedAt = now
            recovered = true
        }
        isPaused = !jobs.contains(where: { $0.status == .pending || $0.status == .running })
            && jobs.contains(where: { $0.status == .paused })
        if recovered { save() }
    }

    private func save() {
        let fm = FileManager.default
        try? fm.createDirectory(at: queueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(jobs) else { return }
        if fm.fileExists(atPath: queueURL.path) {
            try? fm.removeItem(at: backupURL)
            try? fm.copyItem(at: queueURL, to: backupURL)
        }
        try? data.write(to: queueURL, options: .atomic)
    }
}
