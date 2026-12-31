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
    private struct TaskEntry {
        let box: TaskIDBox
        var title: String
    }
    private var tasks: [String: TaskEntry] = [:]
    private var lastTitle = "Speech"

    private init() {}

    private final class TaskIDBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UIBackgroundTaskIdentifier = .invalid
        private var expired = false

        /// Stores `id` unless expiration already raced ahead. Returns `false` if expired.
        func setOrExpire(_ id: UIBackgroundTaskIdentifier) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if expired { return false }
            value = id
            return true
        }

        func take() -> UIBackgroundTaskIdentifier {
            lock.lock()
            defer { lock.unlock() }
            let id = value
            value = .invalid
            return id
        }

        func expire() -> UIBackgroundTaskIdentifier {
            lock.lock()
            defer { lock.unlock() }
            expired = true
            let id = value
            value = .invalid
            return id
        }
    }

    /// Acquires a keyed background task keepalive without prompting for notification
    /// permission (used by `LiveReaderPlayer` while synthesizing lookahead sentences).
    func beginKeepalive(
        title: String,
        key: String = "live-reader",
        onExpiration: (@MainActor @Sendable () -> Void)? = nil
    ) {
        begin(title: title, key: key, requestNotifications: false, onExpiration: onExpiration)
    }

    /// Releases the keyed background task keepalive without posting a notification.
    func endKeepalive(key: String = "live-reader") {
        endBackgroundTask(forKey: key)
    }

    func begin(
        title: String,
        key: String = "default",
        requestNotifications: Bool = true,
        onExpiration: (@MainActor @Sendable () -> Void)? = nil
    ) {
        lastTitle = title
        if requestNotifications {
            requestNotificationPermissionIfNeeded()
        }
        endBackgroundTask(forKey: key)
        let box = TaskIDBox()
        let invokeExpirationCleanup: @Sendable () -> Void = { [weak self] in
            let cleanup: @MainActor () -> Void = {
                onExpiration?()
                if self?.tasks[key]?.box === box {
                    self?.tasks.removeValue(forKey: key)
                }
            }
            if Thread.isMainThread {
                MainActor.assumeIsolated { cleanup() }
            } else {
                Task { @MainActor in cleanup() }
            }
        }
        let id = UIApplication.shared.beginBackgroundTask(withName: "PocketVoice generation (\(key))") {
            let expiredID = box.expire()
            guard expiredID != .invalid else { return }
            invokeExpirationCleanup()
            // End promptly inside the expiration handler without blocking on main.sync.
            UIApplication.shared.endBackgroundTask(expiredID)
        }
        guard id != .invalid else { return }
        if box.setOrExpire(id) {
            tasks[key] = TaskEntry(box: box, title: title)
        } else {
            // Expiration handler raced ahead before `setOrExpire`; end immediately.
            invokeExpirationCleanup()
            UIApplication.shared.endBackgroundTask(id)
        }
    }

    func finish(success: Bool, key: String = "default") {
        let resolvedTitle = tasks[key]?.title ?? lastTitle
        endBackgroundTask(forKey: key)
        postCompletionNotificationIfBackgrounded(title: resolvedTitle, success: success)
    }

    /// Posts a completion notification without acquiring a dummy background task.
    func finish(title: String, success: Bool) {
        lastTitle = title
        postCompletionNotificationIfBackgrounded(title: title, success: success)
    }

    /// Explicit ask (onboarding): only prompts when undetermined.
    func requestNotificationPermission() {
        requestNotificationPermissionIfNeeded()
    }

    private func postCompletionNotificationIfBackgrounded(title: String, success: Bool) {
        guard success, UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "Pocket Reader"
        content.body = "\"\(title)\" is ready to play."
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func requestNotificationPermissionIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            }
        }
    }

    private func endBackgroundTask(forKey key: String) {
        guard let entry = tasks.removeValue(forKey: key) else { return }
        let id = entry.box.take()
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

    private var activeReasons: [String: Int] = [:]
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
        // True refcount: two acquires of one reason need two releases.
        activeReasons[reason, default: 0] += 1
        syncIdleTimer()
    }

    func releaseKeepAwake(reason: String) {
        if let count = activeReasons[reason] {
            if count <= 1 {
                activeReasons.removeValue(forKey: reason)
            } else {
                activeReasons[reason] = count - 1
            }
        }
        syncIdleTimer()
    }

    func releaseAllKeepAwake() {
        activeReasons.removeAll()
        syncIdleTimer()
    }

    var activeReasonCount: Int { activeReasons.values.reduce(0, +) }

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

        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            // Fall back to .paused so an unknown future status never executes automatically.
            self = Status(rawValue: raw) ?? .paused
        }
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
    var nextAttemptAt: Date? = nil
    var createdAt: Date = Date()
    var updatedAt: Date = Date()

    init(
        id: UUID,
        clipID: UUID,
        chapterIndex: Int?,
        title: String,
        voicePresetID: String?,
        voiceID: UUID?,
        voiceName: String,
        languageRaw: String?,
        status: Status,
        attempts: Int = 0,
        lastError: String? = nil,
        nextAttemptAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.clipID = clipID
        self.chapterIndex = chapterIndex
        self.title = title
        self.voicePresetID = voicePresetID
        self.voiceID = voiceID
        self.voiceName = voiceName
        self.languageRaw = languageRaw
        self.status = status
        self.attempts = attempts
        self.lastError = lastError
        self.nextAttemptAt = nextAttemptAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        clipID = try container.decode(UUID.self, forKey: .clipID)
        chapterIndex = try container.decodeIfPresent(Int.self, forKey: .chapterIndex)
            .flatMap { (0...100_000).contains($0) ? $0 : nil }
        title = try container.decode(String.self, forKey: .title)
        voicePresetID = try container.decodeIfPresent(String.self, forKey: .voicePresetID)
        voiceID = try container.decodeIfPresent(UUID.self, forKey: .voiceID)
        voiceName = try container.decode(String.self, forKey: .voiceName)
        languageRaw = try container.decodeIfPresent(String.self, forKey: .languageRaw)
        status = try container.decode(Status.self, forKey: .status)
        attempts = min(100, max(0, try container.decodeIfPresent(Int.self, forKey: .attempts) ?? 0))
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        nextAttemptAt = try container.decodeIfPresent(Date.self, forKey: .nextAttemptAt)
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
    }
}

/// Classification of synthesis failures that indict the model/runtime itself
/// (CoreML/E5RT/ANE prediction), not the chapter being generated. Every queued
/// job will fail identically until the manager/compute configuration changes,
/// so these must trip a circuit breaker instead of burning each job's retries
/// (the 2026-12-30 "90 failed" incident: 90 chapters x 3 attempts, one cause).
enum ModelLevelFailure {
    static func isModelLevel(_ error: Error) -> Bool {
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 5 {
            let domain = nsError.domain.lowercased()
            let text = (nsError.localizedDescription + " " + (nsError.userInfo[NSLocalizedFailureReasonErrorKey] as? String ?? "")).lowercased()
            if domain.contains("coreml") || domain.contains("e5rt")
                || text.contains("ml program")
                || text.contains("asynchronous prediction")
                || text.contains("aneprogram")
                || text.contains("e5rt") {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// Full diagnostic identity (domain/code chain), not just the truncated
    /// localized description the queue card can show.
    static func diagnosticDescription(for error: Error) -> String {
        var parts: [String] = []
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 5 {
            parts.append("[\(nsError.domain) \(nsError.code)] \(nsError.localizedDescription)")
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return parts.joined(separator: " <- ")
    }
}

/// Staged self-heal for model-level failures. Each stage is tried at most once
/// per failure streak; the streak (and stage) reset on the next success, and
/// the final stage pauses the whole queue rather than failing every job.
enum ModelRecoveryPolicy {
    enum Stage: Equatable {
        case recreateManager
        case compatibilityComputeUnits
        case compactInt8
        case pauseQueue
    }

    /// Consecutive identical model-level failures tolerated before pausing
    /// when no recovery stage remains.
    static let pauseThreshold = 3

    static func stage(
        forConsecutiveFailures failures: Int,
        compatibilityAlreadyOn: Bool,
        alreadyCompact: Bool
    ) -> Stage {
        switch failures {
        case ...1:
            return .recreateManager
        case 2:
            if !compatibilityAlreadyOn { return .compatibilityComputeUnits }
            return alreadyCompact ? .pauseQueue : .compactInt8
        default:
            if failures >= pauseThreshold && alreadyCompact && compatibilityAlreadyOn {
                return .pauseQueue
            }
            if !alreadyCompact { return .compactInt8 }
            if !compatibilityAlreadyOn { return .compatibilityComputeUnits }
            return .pauseQueue
        }
    }
}

enum GenerationQueuePolicy {
    static let maxAttempts = 3
    static let taskIdentifier = "com.vignesh.pocketvoice.generation"

    static func shouldScheduleBackgroundTask(pendingCount: Int, isModelCached: Bool) -> Bool {
        pendingCount > 0 && isModelCached
    }
}

@Observable
@MainActor
final class OfflineGenerationQueue {
    private struct QueueState: Codable {
        var isPaused: Bool
    }

    private(set) var jobs: [GenerationQueueJob] = []
    private(set) var isPaused = false
    var lastRecoveryNotice: String?
    /// Set when the most recent persistence attempt failed, so callers
    /// can report failure instead of claiming a job was queued.
    private(set) var lastSaveError: String?

    @ObservationIgnored private let queueURL: URL
    @ObservationIgnored private var loadFailed = false
    private var backupURL: URL {
        URL(fileURLWithPath: queueURL.path + ".bak")
    }
    private var stateURL: URL {
        URL(fileURLWithPath: queueURL.path + ".state.json")
    }
    private var schemaURL: URL {
        URL(fileURLWithPath: queueURL.path + ".schema.json")
    }
    static let schemaVersion = 1
    /// Completed jobs retained for history; older ones are pruned so
    /// the queue file cannot grow without bound.
    static let maxRetainedCompleted = 50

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

    func hasActiveJob(forClipID clipID: UUID, chapterIndex: Int? = nil) -> Bool {
        jobs.contains { job in
            job.clipID == clipID
                && (chapterIndex == nil || job.chapterIndex == chapterIndex)
                && (job.status == .pending || job.status == .running || job.status == .paused)
        }
    }

    @discardableResult
    func enqueue(
        clipID: UUID,
        chapterIndex: Int?,
        title: String,
        voice: VoiceProfile,
        languageRaw: String? = nil
    ) -> Bool {
        guard !loadFailed else {
            lastRecoveryNotice = "Could not read saved offline queue; existing queue files were preserved."
            return false
        }
        let previousJobs = jobs
        let previousPaused = isPaused
        let added = upsertJob(
            clipID: clipID,
            chapterIndex: chapterIndex,
            title: title,
            voice: voice,
            languageRaw: languageRaw
        )
        if added {
            // Cross-action precedence (Task D, aligned with PR #106):
            // a global pause (user / circuit breaker / background)
            // outranks enqueue. Enqueue never clears the pause; the
            // new job waits as .paused (see upsertJob) until an
            // explicit resumeAll()/retryFailed().
            if !save() {
                jobs = previousJobs
                isPaused = previousPaused
                return false
            }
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
        guard !loadFailed else {
            lastRecoveryNotice = "Could not read saved offline queue; existing queue files were preserved."
            return 0
        }
        let previousJobs = jobs
        let previousPaused = isPaused
        var added = 0
        for chapter in chapters {
            let label = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let chapterNumber = chapter.index >= Int.max ? chapter.index : chapter.index + 1
            let jobTitle = label.isEmpty ? "\(bookTitle) — Ch \(chapterNumber)" : "\(bookTitle) — \(label)"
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
            // Same precedence as enqueue: pause outranks enqueue.
            if !save() {
                jobs = previousJobs
                isPaused = previousPaused
                return 0
            }
        }
        return added
    }

    /// Runs a queue mutation and rolls it back in memory (and rewrites
    /// the prior files best-effort) when persistence fails, so UI never
    /// reports a transition that would revert on relaunch.
    @discardableResult
    private func performMutation(_ mutate: () -> Void) -> Bool {
        guard !loadFailed else {
            lastSaveError = "Could not read saved offline queue; existing queue files were preserved."
            return false
        }
        let previousJobs = jobs
        let previousPaused = isPaused
        mutate()
        if save() { return true }
        jobs = previousJobs
        isPaused = previousPaused
        _ = save()
        return false
    }

    func nextPendingJob(now: Date = Date(), respectBackoff: Bool = false) -> GenerationQueueJob? {
        guard !isPaused else { return nil }
        return jobs.first { job in
            guard job.status == .pending else { return false }
            if respectBackoff, let next = job.nextAttemptAt, next > now {
                return false
            }
            return true
        }
    }

    func nextBackoffDate(now: Date = Date()) -> Date? {
        guard !isPaused else { return nil }
        return jobs
            .compactMap { job -> Date? in
                guard job.status == .pending, let next = job.nextAttemptAt, next > now else {
                    return nil
                }
                return next
            }
            .min()
    }

    func hasPendingJobWithCachedLanguage(
        _ isCached: (SpeechLanguage) -> Bool,
        fallbackLanguage: SpeechLanguage
    ) -> Bool {
        guard !isPaused else { return false }
        return jobs.contains { job in
            guard job.status == .pending else { return false }
            let resolved = job.languageRaw.flatMap(SpeechLanguage.init(rawValue:)) ?? fallbackLanguage
            return isCached(resolved)
        }
    }

    func markRunning(_ id: UUID) {
        performMutation {
            // I5: drain implies not paused and at most one running
            // job, enforced here at the transition, not only by
            // callers checking nextPendingJob first.
            guard !isPaused,
                  !jobs.contains(where: { $0.status == .running }),
                  let idx = jobs.firstIndex(where: { $0.id == id }),
                  jobs[idx].status == .pending else { return }
            jobs[idx].status = .running
            jobs[idx].attempts = min(100, jobs[idx].attempts + 1)
            jobs[idx].lastError = nil
            jobs[idx].nextAttemptAt = nil
            jobs[idx].updatedAt = Date()
        }
    }

    func markCompleted(_ id: UUID) {
        // Pending/paused -> completed clears jobs whose audio is already
        // downloaded or whose clip was deleted; completed/failed must not flip.
        performMutation {
            guard let idx = jobs.firstIndex(where: { $0.id == id }),
                  jobs[idx].status == .running || jobs[idx].status == .pending || jobs[idx].status == .paused else { return }
            jobs[idx].status = .completed
            jobs[idx].lastError = nil
            jobs[idx].nextAttemptAt = nil
            jobs[idx].updatedAt = Date()
            pruneRetainedCompleted()
        }
    }

    /// Caps retained completed history (newest kept).
    private func pruneRetainedCompleted() {
        let completedIndices = jobs.indices.filter { jobs[$0].status == .completed }
        guard completedIndices.count > Self.maxRetainedCompleted else { return }
        let excess = completedIndices.count - Self.maxRetainedCompleted
        let drop = Set(completedIndices.prefix(excess))
        jobs = jobs.enumerated().filter { !drop.contains($0.offset) }.map(\.element)
    }

    func markPaused(_ id: UUID, reason: String? = nil, preserveAttempt: Bool = false) {
        performMutation {
            guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
            let wasRunning = jobs[idx].status == .running
            guard wasRunning || jobs[idx].status == .pending else { return }
            jobs[idx].status = .paused
            if wasRunning && preserveAttempt && jobs[idx].attempts > 0 {
                jobs[idx].attempts -= 1
            }
            jobs[idx].lastError = reason
            jobs[idx].nextAttemptAt = nil
            jobs[idx].updatedAt = Date()
        }
    }

    /// Returns an interrupted `.running` job to `.pending` (or `.paused` if the queue was paused)
    /// without recording a failure or double-decrementing attempts after `pauseAll()`.
    func yieldRunningJobToPending(_ id: UUID) {
        performMutation {
            guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
            guard jobs[idx].status == .running else { return }
            if jobs[idx].attempts > 0 {
                jobs[idx].attempts -= 1
            }
            jobs[idx].status = isPaused ? .paused : .pending
            jobs[idx].nextAttemptAt = nil
            jobs[idx].updatedAt = Date()
        }
    }

    func markFailedOrRetry(
        _ id: UUID,
        error: String,
        retryable: Bool,
        preserveAttempt: Bool = false,
        backoffSeconds: TimeInterval = 0
    ) {
        performMutation {
            guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
            let wasRunning = jobs[idx].status == .running
            guard wasRunning || jobs[idx].status == .pending else { return }
            if wasRunning && preserveAttempt && jobs[idx].attempts > 0 {
                jobs[idx].attempts -= 1
            }
            let now = Date()
            let safeBackoff = backoffSeconds.isFinite ? max(0, backoffSeconds) : 0
            // A job that never ran has consumed no attempt: it may be
            // deferred with backoff, but must not rotate or burn retries.
            let willRetry = retryable && (wasRunning ? jobs[idx].attempts < GenerationQueuePolicy.maxAttempts : true)
            if willRetry {
                jobs[idx].status = .pending
                jobs[idx].nextAttemptAt = safeBackoff > 0 ? now.addingTimeInterval(safeBackoff) : nil
            } else {
                jobs[idx].status = .failed
                jobs[idx].nextAttemptAt = nil
            }
            jobs[idx].lastError = error
            jobs[idx].updatedAt = now
            if wasRunning && willRetry && !preserveAttempt && idx < jobs.count - 1 {
                // Rotate retried jobs to the tail so healthy pending chapters finish first.
                let rotated = jobs.remove(at: idx)
                jobs.append(rotated)
            }
        }
    }

    func pauseAll(reason: String? = nil) {
        performMutation {
            isPaused = true
            let now = Date()
            for idx in jobs.indices where jobs[idx].status == .pending || jobs[idx].status == .running {
                if jobs[idx].status == .running && jobs[idx].attempts > 0 {
                    jobs[idx].attempts -= 1
                }
                jobs[idx].status = .paused
                if let reason { jobs[idx].lastError = reason }
                jobs[idx].nextAttemptAt = nil
                jobs[idx].updatedAt = now
            }
        }
    }

    func resumeAll() {
        performMutation {
            isPaused = false
            let now = Date()
            for idx in jobs.indices where jobs[idx].status == .paused {
                jobs[idx].status = .pending
                jobs[idx].lastError = nil
                jobs[idx].nextAttemptAt = nil
                jobs[idx].updatedAt = now
            }
        }
    }

    func clearFailed() {
        performMutation { jobs.removeAll { $0.status == .failed } }
    }

    @discardableResult
    func retryFailed() -> Int {
        var count = 0
        let ok = performMutation {
            let now = Date()
            for idx in jobs.indices where jobs[idx].status == .failed {
                jobs[idx].status = .pending
                jobs[idx].attempts = 0
                jobs[idx].lastError = nil
                jobs[idx].nextAttemptAt = nil
                jobs[idx].updatedAt = now
                count += 1
            }
            if count > 0 {
                // Explicit retry is an explicit resume (PR #106
                // semantics): clearing the global pause while leaving
                // .paused jobs behind would strand them, since drain
                // only takes .pending and the UI would show Pause,
                // not Resume. Paused jobs resume alongside.
                for idx in jobs.indices where jobs[idx].status == .paused {
                    jobs[idx].status = .pending
                    jobs[idx].lastError = nil
                    jobs[idx].nextAttemptAt = nil
                    jobs[idx].updatedAt = now
                }
                isPaused = false
            }
        }
        return ok ? count : 0
    }

    func clearCompleted() {
        performMutation { jobs.removeAll { $0.status == .completed } }
    }

    func removeJobs(forClipID clipID: UUID) {
        performMutation { jobs.removeAll { $0.clipID == clipID } }
    }

    /// Removes jobs in any status matching the predicate (e.g. every
    /// job for a deleted voice, including a running one whose drain
    /// was cancelled: leaving it would let a later drain silently
    /// fall back to a different voice).
    @discardableResult
    func removeJobs(where predicate: (GenerationQueueJob) -> Bool) -> Int {
        var removed = 0
        let ok = performMutation {
            let before = jobs.count
            jobs.removeAll(where: predicate)
            removed = before - jobs.count
        }
        return ok ? removed : 0
    }

    func removeJob(id: UUID) {
        performMutation { jobs.removeAll { $0.id == id } }
    }

    @discardableResult
    func removePendingJobs(where predicate: (GenerationQueueJob) -> Bool) -> Int {
        var removed = 0
        let ok = performMutation {
            let before = jobs.count
            jobs.removeAll { job in
                (job.status == .pending || job.status == .paused) && predicate(job)
            }
            removed = before - jobs.count
        }
        return ok ? removed : 0
    }

    static let skipFrontMatterDefaultsKey = "offlineQueueSkipFrontMatter"

    static func isSkipFrontMatterEnabled(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: skipFrontMatterDefaultsKey) == nil { return true }
        return defaults.bool(forKey: skipFrontMatterDefaultsKey)
    }

    var statusSummary: String {
        var parts: [String] = []
        let runningCount = jobs.filter { $0.status == .running }.count
        if runningCount > 0 { parts.append("\(runningCount) generating") }
        if pendingCount > 0 { parts.append("\(pendingCount) pending") }
        if nextBackoffDate() != nil { parts.append("waiting to retry") }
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
                jobs[idx].status = isPaused ? .paused : .pending
                jobs[idx].attempts = 0
                jobs[idx].lastError = nil
                jobs[idx].nextAttemptAt = nil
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
            status: isPaused ? .paused : .pending,
            attempts: 0,
            lastError: nil,
            nextAttemptAt: nil,
            createdAt: now,
            updatedAt: now
        ))
        return true
    }

    private func load() {
        let fm = FileManager.default
        // Unknown future schema: preserve everything, never recover an
        // older .bak over it or overwrite it from this build.
        if let schemaData = try? Data(contentsOf: schemaURL) {
            // A present-but-unreadable schema sidecar means the
            // version is unknown, not legacy: preserve and refuse
            // rather than overwrite a possibly-newer queue (I10).
            guard let schema = try? JSONDecoder().decode([String: Int].self, from: schemaData),
                  let version = schema["schemaVersion"] else {
                loadFailed = true
                lastRecoveryNotice = "Saved offline queue version could not be read; existing queue files were preserved."
                return
            }
            if version > Self.schemaVersion {
                loadFailed = true
                lastRecoveryNotice = "Saved offline queue was written by a newer version; existing queue files were preserved."
                return
            }
        }
        let loadedState: QueueState? = {
            guard let stateData = try? Data(contentsOf: stateURL) else { return nil }
            return try? JSONDecoder().decode(QueueState.self, from: stateData)
        }()
        guard fm.fileExists(atPath: queueURL.path) || fm.fileExists(atPath: backupURL.path) else {
            if let loadedState {
                isPaused = loadedState.isPaused
            }
            return
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var recoveredFromBackup = false
        if let data = try? Data(contentsOf: queueURL),
           let decoded = try? decoder.decode([GenerationQueueJob].self, from: data) {
            jobs = decoded
            loadFailed = false
        } else if let bakData = try? Data(contentsOf: backupURL),
                  let decoded = try? decoder.decode([GenerationQueueJob].self, from: bakData) {
            jobs = decoded
            loadFailed = false
            recoveredFromBackup = true
            lastRecoveryNotice = "Recovered offline queue from backup."
        } else {
            loadFailed = true
            lastRecoveryNotice = "Could not read saved offline queue; existing queue files were preserved."
            return
        }

        // Dedupe restored/crafted files: duplicate job IDs and duplicate
        // (clip, chapter) pairs break first-match mutators.
        var seenIDs: Set<UUID> = []
        var seenPairs: Set<String> = []
        jobs = jobs.filter { job in
            guard seenIDs.insert(job.id).inserted else { return false }
            let pair = "\(job.clipID.uuidString)|\(job.chapterIndex.map(String.init) ?? "-")"
            return seenPairs.insert(pair).inserted
        }
        pruneRetainedCompleted()

        let effectivePaused = loadedState?.isPaused ?? (
            !jobs.contains(where: { $0.status == .pending || $0.status == .running })
                && jobs.contains(where: { $0.status == .paused })
        )
        // Restore paused state *before* any recovery save, so the state
        // file is never briefly rewritten as unpaused.
        isPaused = effectivePaused
        var recovered = false
        let now = Date()
        for idx in jobs.indices where jobs[idx].status == .running {
            jobs[idx].status = effectivePaused ? .paused : .pending
            if jobs[idx].attempts > 0 {
                jobs[idx].attempts -= 1
            }
            jobs[idx].updatedAt = now
            recovered = true
        }
        // Reconcile a crash between the state and jobs writes: a paused
        // queue holds no pending jobs.
        if effectivePaused {
            for idx in jobs.indices where jobs[idx].status == .pending {
                jobs[idx].status = .paused
                jobs[idx].updatedAt = now
                recovered = true
            }
        }
        if recovered || recoveredFromBackup { _ = save() }
    }

    private func writeState(fm: FileManager) throws {
        try fm.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(QueueState(isPaused: isPaused))
        try data.write(to: stateURL, options: .atomic)
    }

    @discardableResult
    private func save() -> Bool {
        if loadFailed {
            // Preserve the corrupt files for recovery. Enqueue paths
            // check `loadFailed` up front and report failure instead of
            // claiming success for jobs that would vanish on relaunch.
            lastSaveError = "Could not read saved offline queue; existing queue files were preserved."
            return false
        }
        let fm = FileManager.default
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            try fm.createDirectory(at: queueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(jobs)
            if fm.fileExists(atPath: queueURL.path),
               let existing = try? Data(contentsOf: queueURL) {
                // Only a schema-valid primary may replace the backup;
                // parseable-but-corrupt JSON must not destroy the .bak.
                let validator = JSONDecoder()
                validator.dateDecodingStrategy = .iso8601
                if (try? validator.decode([GenerationQueueJob].self, from: existing)) != nil {
                    let stagedBackup = URL(fileURLWithPath: backupURL.path + ".tmp")
                    try? fm.removeItem(at: stagedBackup)
                    try fm.copyItem(at: queueURL, to: stagedBackup)
                    if fm.fileExists(atPath: backupURL.path) {
                        _ = try fm.replaceItemAt(backupURL, withItemAt: stagedBackup)
                    } else {
                        try fm.moveItem(at: stagedBackup, to: backupURL)
                    }
                }
            }
            // State first, then jobs: load reconciles pending jobs under
            // a paused state, so a crash between writes stays paused.
            try writeState(fm: fm)
            try data.write(to: queueURL, options: .atomic)
            let schemaData = try JSONEncoder().encode(["schemaVersion": Self.schemaVersion])
            try? schemaData.write(to: schemaURL, options: .atomic)
            lastSaveError = nil
            return true
        } catch {
            lastSaveError = "Could not save offline queue: \(error.localizedDescription)"
            lastRecoveryNotice = lastSaveError
            return false
        }
    }
}
