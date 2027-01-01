import Foundation
import Observation
import UIKit
import UserNotifications

/// Truthful notification-permission state for Settings/onboarding.
/// The system prompt can only be shown from `.notDetermined`;
/// `.denied` can only be changed in iOS Settings, so UI must offer
/// that route instead of a dead "Notify me" button. Provisional and
/// ephemeral authorisation do deliver notifications and count as on.
enum NotificationPermissionState: Equatable {
    case notDetermined
    case enabled
    case denied

    init(_ status: UNAuthorizationStatus) {
        switch status {
        case .authorized, .provisional, .ephemeral:
            self = .enabled
        case .denied:
            self = .denied
        case .notDetermined:
            self = .notDetermined
        @unknown default:
            self = .notDetermined
        }
    }

    var settingsValue: String {
        switch self {
        case .enabled: return "On"
        case .denied: return "Off"
        case .notDetermined: return "Not set"
        }
    }
}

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
        postCompletionNotificationIfBackgrounded(
            title: resolvedTitle, success: success, key: key)
    }

    /// Posts a completion notification without acquiring a dummy background task.
    func finish(title: String, success: Bool) {
        lastTitle = title
        postCompletionNotificationIfBackgrounded(
            title: title, success: success, key: "default")
    }

    /// Explicit ask (onboarding): only prompts when undetermined.
    func requestNotificationPermission() {
        requestNotificationPermissionIfNeeded()
    }

    func notificationPermissionState() async -> NotificationPermissionState {
        let settings = await UNUserNotificationCenter.current()
            .notificationSettings()
        return NotificationPermissionState(settings.authorizationStatus)
    }

    /// Prompts only from `.notDetermined` and returns the actual
    /// resulting state (never an optimistic "enabled").
    func requestNotificationPermissionAndReport() async -> NotificationPermissionState {
        let center = UNUserNotificationCenter.current()
        let before = await center.notificationSettings().authorizationStatus
        if before == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        return await notificationPermissionState()
    }

    private func postCompletionNotificationIfBackgrounded(
        title: String, success: Bool, key: String
    ) {
        guard let plan = CompletionNotificationPolicy.plan(
            title: title, success: success, key: key,
            isAppActive: UIApplication.shared.applicationState == .active)
        else { return }
        let content = UNMutableNotificationContent()
        content.title = plan.title
        content.body = plan.body
        content.sound = .default
        // Stable identifier: re-finishing the same job replaces its
        // earlier notification instead of stacking duplicates.
        let request = UNNotificationRequest(
            identifier: plan.identifier, content: content, trigger: nil)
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
    /// Generation settings snapshot at enqueue time, so a later settings
    /// change does not silently change queued chapters. Optional for
    /// queues persisted before snapshotting.
    var expressivenessRaw: String? = nil
    var status: Status
    /// Why a paused job is paused: "global" (pauseAll / enqueue
    /// while globally paused), "individual" (per-job pause), or
    /// "unknownStatus" (future status decoded as paused). Resume-all
    /// only revives global pauses (F13); unknown-status jobs stay
    /// paused until an explicit per-job resume.
    var pauseOriginRaw: String? = nil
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
        expressivenessRaw: String? = nil,
        status: Status,
        pauseOriginRaw: String? = nil,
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
        self.expressivenessRaw = expressivenessRaw
        self.status = status
        self.pauseOriginRaw = pauseOriginRaw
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
        expressivenessRaw = try container.decodeIfPresent(String.self, forKey: .expressivenessRaw)
        status = try container.decode(Status.self, forKey: .status)
        pauseOriginRaw = try container.decodeIfPresent(String.self, forKey: .pauseOriginRaw)
        // Unknown future status decoded as .paused: tag it so
        // resume-all/retry never makes it executable (F13).
        let rawStatus = try? container.decode(String.self, forKey: .status)
        if let rawStatus, Status(rawValue: rawStatus) == nil {
            pauseOriginRaw = "unknownStatus"
        }
        attempts = min(100, max(0, try container.decodeIfPresent(Int.self, forKey: .attempts) ?? 0))
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        nextAttemptAt = try container.decodeIfPresent(Date.self, forKey: .nextAttemptAt)
        createdAt = (try? container.decodeIfPresent(Date.self, forKey: .createdAt)) ?? Date()
        updatedAt = (try? container.decodeIfPresent(Date.self, forKey: .updatedAt)) ?? createdAt
    }
}

/// Background synthesis state machine (2026-12-31 device bug: switching
/// app while playing, 37/318 generated, surfaced raw CoreML E5RT
/// "Insufficient Permission (to submit GPU work from background)" and
/// playback paused). Root cause: the resident manager is created with
/// `.default` compute units (GPU-eligible stages) and lookahead kept
/// submitting inference after backgrounding because generation was only
/// paused when *not* playing. iOS forbids GPU submission from the
/// background regardless of the audio background mode, so:
/// - foreground: inference may submit (GPU/ANE as configured);
/// - background + CPU-only manager (BGProcessingTask): may submit;
/// - background/inactive otherwise: never submit — pause generation,
///   keep playing already-saved audio, resume on foreground.
/// A background-GPU denial that still races through is a pause signal,
/// never a model failure: it must not mark sentences failed, trip the
/// circuit breaker, or trigger manager recreation/precision fallback.
enum BackgroundSynthesisPolicy {
    static let pausedMessage =
        "Generation is paused while Pocket Reader is in the background. "
        + "Saved audio keeps playing, and generation resumes when you return."

    static func canSubmitInference(
        appIsActive: Bool,
        isBackgroundCPUMode: Bool
    ) -> Bool {
        appIsActive || isBackgroundCPUMode
    }

    static func isBackgroundGPUError(_ error: Error) -> Bool {
        if let engineError = error as? TTSEngine.EngineError,
           case .backgroundPaused = engineError {
            return true
        }
        var current: NSError? = error as NSError
        var depth = 0
        while let nsError = current, depth < 5 {
            let text = (
                nsError.localizedDescription + " "
                + (nsError.userInfo[NSLocalizedFailureReasonErrorKey] as? String ?? "")
            ).lowercased()
            if text.contains("insufficient permission")
                || text.contains("submit gpu work")
                || text.contains("background execution not permitted")
                || text.contains("backgroundexecutionnotpermitted")
                || text.contains("kiogpucommandbuffercallbackerror") {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return false
    }

    /// Prebuffer target: generate/save this much audio ahead of the
    /// playhead while foreground, so an app switch has minutes of
    /// saved audio to play while generation is paused.
    static let prebufferTargetSeconds: Double = 180
    static let prebufferMaxSentences = 32

    /// Background CPU refill watermark: only swap to the CPU-only
    /// manager and refill when saved audio runs low, and only when
    /// thermal/battery state allows. Refill then banks back up to
    /// prebufferTargetSeconds (shouldGenerateAhead stops there), so
    /// the swap cost is paid rarely, not per sentence. ANE is not
    /// used in background: FluidAudio's ANE-eligible placement still
    /// routes some stages to GPU, which is exactly what iOS denies.
    static func refillWatermarkSeconds(
        thermalState: ProcessInfo.ThermalState,
        lowPowerMode: Bool
    ) -> Double? {
        switch thermalState {
        case .nominal:
            return lowPowerMode ? 45 : 120
        case .fair:
            return lowPowerMode ? 30 : 90
        case .serious, .critical:
            return nil
        @unknown default:
            return 60
        }
    }

    /// Inactive is not background: a transient interruption (call,
    /// Control Centre, app-switcher peek) must only pause GPU
    /// generation, never swap to the CPU-only manager for a refill
    /// that foreground return a second later would swap straight
    /// back. Refill starts only once actually backgrounded.
    static func canStartBackgroundRefill(
        appState: UIApplication.State
    ) -> Bool {
        appState == .background
    }

    static func shouldRefillInBackground(
        bufferedAheadSeconds: Double,
        wantsPlayback: Bool,
        thermalState: ProcessInfo.ThermalState,
        lowPowerMode: Bool,
        appIsBackground: Bool = true
    ) -> Bool {
        guard appIsBackground, wantsPlayback,
              let watermark = refillWatermarkSeconds(
                  thermalState: thermalState, lowPowerMode: lowPowerMode)
        else { return false }
        return bufferedAheadSeconds < watermark
    }

    static func shouldGenerateAhead(
        bufferedAheadSeconds: Double,
        isCurrentReady: Bool
    ) -> Bool {
        !isCurrentReady || bufferedAheadSeconds < prebufferTargetSeconds
    }

    /// A BGProcessingTask drain that started cool must not keep
    /// starting new CPU chapters once the device is serious/critical:
    /// the start-of-task thermal check alone let a long drain heat
    /// the device for its whole window. The current paragraph
    /// checkpoints; the next job waits for a cooler BG window.
    static func canContinueBackgroundQueue(
        thermalState: ProcessInfo.ThermalState
    ) -> Bool {
        thermalState != .serious && thermalState != .critical
    }
}

/// Per-owner refcount for the shared CPU-only background manager.
/// A plain integer count let one owner release another owner's hold
/// (foreground reader resume decrementing the BG queue drain's
/// acquisition, swapping the GPU manager back under it) and let a
/// duplicated refill acquisition pin CPU mode for an extra
/// foreground cycle. Releases only ever drop the caller's own hold.
struct BackgroundCPUModeOwners: Equatable {
    private(set) var counts: [String: Int] = [:]

    var total: Int { counts.values.reduce(0, +) }
    var isEmpty: Bool { total == 0 }

    /// Returns true when this acquisition is the first hold overall
    /// (the caller must swap to the CPU-only manager).
    @discardableResult
    mutating func acquire(owner: String) -> Bool {
        let wasEmpty = isEmpty
        counts[owner, default: 0] += 1
        return wasEmpty
    }

    /// Returns true when this release dropped the last hold overall
    /// (the caller must swap back). Releasing a hold the owner does
    /// not have is a no-op and never steals another owner's hold.
    @discardableResult
    mutating func release(owner: String) -> Bool {
        guard let count = counts[owner], count > 0 else { return false }
        if count == 1 {
            counts.removeValue(forKey: owner)
        } else {
            counts[owner] = count - 1
        }
        return isEmpty
    }

    func holds(owner: String) -> Bool {
        (counts[owner] ?? 0) > 0
    }
}

/// Classification of synthesis failures that indict the model/runtime itself
/// (CoreML/E5RT/ANE prediction), not the chapter being generated. Every queued
/// job will fail identically until the manager/compute configuration changes,
/// so these must trip a circuit breaker instead of burning each job's retries
/// (the 2026-12-30 "90 failed" incident: 90 chapters x 3 attempts, one cause).
enum ModelLevelFailure {
    static func isModelLevel(_ error: Error) -> Bool {
        // Background GPU denial indicts app state, not the model:
        // recreating the manager / dropping to int8 cannot fix it and
        // burning queue attempts on it recreates the 90-failed shape.
        if BackgroundSynthesisPolicy.isBackgroundGPUError(error) {
            return false
        }
        // A hung (rather than erroring) CoreML model surfaces as an
        // engine timeout / poisoned-gate refusal. That indicts the model
        // exactly like an E5RT error: without this, every queued job
        // burned its 3 attempts against the hung model (the "90 failed
        // jobs" incident shape, just slower).
        if let engineError = error as? TTSEngine.EngineError {
            switch engineError {
            case .timedOut:
                return true
            case .modelUnavailable(let message):
                if message.localizedCaseInsensitiveContains("still finishing") {
                    return true
                }
            default:
                break
            }
        }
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

    /// The foreground drain may only start while the app is active.
    /// Inactive/background starts would submit GPU-eligible work the
    /// system denies (or race the BGProcessingTask drain, which is
    /// the only background entry and acquires CPU mode first).
    static func canStartForegroundDrain(appIsActive: Bool) -> Bool {
        appIsActive
    }

    /// Voice-model readiness as the queue UI needs it, decoupled
    /// from TTSEngine so the waiting-reason wording is unit-testable.
    enum WaitingModelState: Equatable {
        case ready
        case preparing
        case loading
        case notPrepared
        case failed(String)
    }

    /// Why pending offline jobs are not generating yet, in plain
    /// language. Pending rows used to say only "Queued" and the
    /// banner only "Waiting…", which hid the actual blocker: a
    /// paused queue (user / circuit breaker / thermal / storage),
    /// a voice model still downloading or failed, a warm device,
    /// live reading owning the model, retry backoff, or Low Power
    /// Mode slowing generation to save battery. Priority follows
    /// the action/conflict matrix: an explicit pause (the only
    /// state needing a Resume tap) wins, then model failure, then
    /// thermal, then model preparation, then foreground work.
    /// Low Power Mode never blocks the foreground drain, so it is
    /// reported as slowing generation, never as the blocker.
    static func waitingReason(
        isPaused: Bool,
        pauseReason: String?,
        pendingCount: Int,
        hasRunningJob: Bool,
        modelState: WaitingModelState,
        modelPhaseText: String = "",
        isModelCached: Bool = true,
        thermalState: ProcessInfo.ThermalState,
        lowPowerMode: Bool,
        isForegroundBusy: Bool,
        nextBackoffDate: Date?,
        now: Date = Date(),
        missingLanguagePackName: String? = nil,
        individuallyPausedCount: Int = 0
    ) -> String {
        if isPaused {
            if let pauseReason, !pauseReason.isEmpty {
                return "Waiting — queue paused: \(pauseReason)"
            }
            return "Waiting — queue paused. Tap Resume to continue."
        }
        if pendingCount <= 0 {
            if hasRunningJob { return "Generating now…" }
            // M4: individually-paused jobs are not a global pause
            // and must not read as an empty/idle queue.
            if individuallyPausedCount > 0 {
                return individuallyPausedCount == 1
                    ? "Waiting — 1 download is paused individually and won't run until it is resumed."
                    : "Waiting — \(individuallyPausedCount) downloads are paused individually and won't run until they are resumed."
            }
            return ""
        }
        // M4: the blocking pack is the pending job's language, not
        // the currently selected one. Caller passes this only when
        // no pending job can run in a cached language.
        if let missingLanguagePackName, !missingLanguagePackName.isEmpty {
            return "Waiting — download the \(missingLanguagePackName) pack in Settings first, then Resume."
        }
        if case .failed(let message) = modelState, !message.isEmpty {
            return "Waiting — voice model problem: \(message)"
        }
        switch thermalState {
        case .critical:
            return "Waiting — device too warm. Generation resumes when it cools down."
        case .serious:
            return "Waiting — device is warm, so generation is slowed and background generation is paused until it cools down."
        case .nominal, .fair:
            break
        @unknown default:
            break
        }
        switch modelState {
        case .preparing:
            let phase = modelPhaseText.isEmpty
                ? "Preparing voice model…" : modelPhaseText
            return "Waiting — voice model: \(phase)"
        case .loading:
            return "Waiting — loading voice model…"
        case .notPrepared where !isModelCached:
            return "Waiting — voice model needs to download before generation can start."
        case .ready, .notPrepared, .failed(_):
            break
        }
        if isForegroundBusy {
            return "Waiting — live reading is using the voice model; the queue resumes when it finishes."
        }
        if let nextBackoffDate, nextBackoffDate > now {
            return "Waiting — retrying soon after a temporary failure."
        }
        let slowedNote: String? = lowPowerMode
            ? "Low Power Mode is on, so generation is slowed to save battery."
            : (thermalState == .fair
                ? "Device is warm, so generation is slowed."
                : nil)
        if hasRunningJob {
            if let slowedNote {
                return "Queued behind the chapter generating now. \(slowedNote)"
            }
            return "Queued behind the chapter generating now."
        }
        if let slowedNote {
            return "Waiting to start — \(slowedNote)"
        }
        return "Waiting to start…"
    }
}

@Observable
@MainActor
final class OfflineGenerationQueue {
    private struct QueueState: Codable {
        var isPaused: Bool
        var pauseReason: String? = nil
    }

    private(set) var jobs: [GenerationQueueJob] = []
    private(set) var isPaused = false
    /// Why the queue is paused (user / circuit breaker / background),
    /// persisted so the UI can explain and enqueue cannot silently
    /// clear a breaker or user pause.
    private(set) var pauseReason: String?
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
        let previousPauseReason = pauseReason
        let added = upsertJob(
            clipID: clipID,
            chapterIndex: chapterIndex,
            title: title,
            voice: voice,
            languageRaw: languageRaw
        )
        // Cross-action precedence (Task D / PR #106): a global
        // pause (user / circuit breaker / background) outranks
        // enqueue. Enqueue never clears isPaused/pauseReason; the
        // new job waits as .paused (see upsertJob) until an
        // explicit resumeAll()/retryFailed(). Persist any change
        // (new job or title/voice-name refresh) here, once: an
        // inner save inside upsertJob persisted partial batches
        // that a later rollback could not undo on disk. If
        // persistence fails, roll back so the caller never reports
        // a queued job that would vanish on relaunch.
        if jobs != previousJobs, !save() {
            jobs = previousJobs
            isPaused = previousPaused
            pauseReason = previousPauseReason
            _ = save()
            return false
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
        let previousPauseReason = pauseReason
        var added = 0
        for chapter in chapters {
            let label = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let chapterNumber = chapter.index == Int.max ? "?" : "\(chapter.index + 1)"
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
        // Same precedence as enqueue: pause (and its reason)
        // outranks enqueue; persistence failure rolls the whole
        // batch back (memory and disk) and reports zero added.
        if jobs != previousJobs, !save() {
            jobs = previousJobs
            isPaused = previousPaused
            pauseReason = previousPauseReason
            _ = save()
            return 0
        }
        return added
    }

    /// Runs a queue mutation and rolls it back in memory (and rewrites
    /// the prior files best-effort) when persistence fails, so UI never
    /// reports a transition that would revert on relaunch. A mutation
    /// that changes only the pause state writes only the state file
    /// (PR #106's saveStateOnly path, now with rollback), and a no-op
    /// mutation writes nothing.
    @discardableResult
    private func performMutation(_ mutate: () -> Void) -> Bool {
        guard !loadFailed else {
            lastSaveError = "Could not read saved offline queue; existing queue files were preserved."
            return false
        }
        let previousJobs = jobs
        let previousPaused = isPaused
        let previousPauseReason = pauseReason
        mutate()
        if jobs == previousJobs {
            if isPaused == previousPaused && pauseReason == previousPauseReason {
                return true
            }
            do {
                try writeState(fm: FileManager.default)
                lastSaveError = nil
                if lastRecoveryNotice?.hasPrefix("Could not save offline queue") == true {
                    lastRecoveryNotice = nil
                }
                return true
            } catch {
                isPaused = previousPaused
                pauseReason = previousPauseReason
                lastSaveError = "Could not save offline queue: \(error.localizedDescription)"
                lastRecoveryNotice = lastSaveError
                try? writeState(fm: FileManager.default)
                return false
            }
        }
        if save() { return true }
        jobs = previousJobs
        isPaused = previousPaused
        pauseReason = previousPauseReason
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

    func nextPendingJob(
        excludingIDs: Set<UUID>, now: Date = Date(), respectBackoff: Bool = false
    ) -> GenerationQueueJob? {
        guard !isPaused else { return nil }
        return jobs.first { job in
            guard job.status == .pending, !excludingIDs.contains(job.id) else { return false }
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

    /// Pending OR running: a running job yielded by backgrounding
    /// becomes pending moments later, so BG scheduling must count
    /// it or the request is cancelled in the race (F16).
    func hasSchedulableJobWithCachedLanguage(
        _ isCached: (SpeechLanguage) -> Bool,
        fallbackLanguage: SpeechLanguage
    ) -> Bool {
        jobs.contains { job in
            guard job.status == .pending || job.status == .running else { return false }
            let resolved = job.languageRaw.flatMap(SpeechLanguage.init(rawValue:)) ?? fallbackLanguage
            return isCached(resolved)
        }
    }

    var schedulableCount: Int {
        jobs.filter { $0.status == .pending || $0.status == .running }.count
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

    /// I5: at most one running job, and never while globally
    /// paused. Enforced here, not only by drain-loop discipline, so
    /// a second drain / stale caller cannot start parallel
    /// generation or run through a user/breaker pause. Returns
    /// whether the job actually transitioned *and persisted*;
    /// callers must not synthesize when it returns false (job
    /// deleted/paused while the drain was switching language, or
    /// the transition rolled back on a save failure).
    @discardableResult
    func markRunning(_ id: UUID, now: Date = Date()) -> Bool {
        var transitioned = false
        let persisted = performMutation {
            guard !isPaused, runningJob == nil,
                  let idx = jobs.firstIndex(where: { $0.id == id }),
                  jobs[idx].status == .pending,
                  // Backoff is enforced here too, not only by
                  // nextPendingJob(respectBackoff:): a stale caller
                  // holding a job ID must not run a job whose retry
                  // time has not arrived (tight-loop / hammering a
                  // failing model or edited text).
                  (jobs[idx].nextAttemptAt ?? .distantPast) <= now
            else { return }
            jobs[idx].status = .running
            jobs[idx].pauseOriginRaw = nil
            jobs[idx].attempts = min(jobs[idx].attempts + 1, GenerationQueuePolicy.maxAttempts + 1)
            jobs[idx].lastError = nil
            jobs[idx].nextAttemptAt = nil
            jobs[idx].updatedAt = Date()
            transitioned = true
        }
        return transitioned && persisted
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
            jobs[idx].pauseOriginRaw = "individual"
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
            jobs[idx].pauseOriginRaw = isPaused ? "global" : nil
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
            // A job that never ran has consumed no attempt (attempts
            // is left untouched), but a retryable failure recorded
            // against it must still back off and rotate: leaving it
            // immediately eligible made the drain re-pick the same
            // job in a tight loop. A minimum backoff applies when
            // the caller supplied none. Attempts at/over the cap
            // fail terminally either way (no resurrection past
            // maxAttempts without explicit retry/re-enqueue).
            // preserveAttempt (text-edit yield and friends) means the
            // failure is not the job's fault: it must never terminally
            // fail, even when attempts already sit at/over the cap
            // (markRunning can push attempts to maxAttempts + 1).
            let willRetry = retryable
                && (preserveAttempt || jobs[idx].attempts < GenerationQueuePolicy.maxAttempts)
            if willRetry {
                jobs[idx].status = .pending
                let effectiveBackoff = wasRunning ? safeBackoff : max(safeBackoff, 10)
                jobs[idx].nextAttemptAt = effectiveBackoff > 0
                    ? now.addingTimeInterval(effectiveBackoff) : nil
            } else {
                jobs[idx].status = .failed
                jobs[idx].nextAttemptAt = nil
            }
            jobs[idx].lastError = error
            jobs[idx].updatedAt = now
            if willRetry && !preserveAttempt && idx < jobs.count - 1 {
                // Rotate retried jobs to the tail so healthy pending chapters finish first.
                let rotated = jobs.remove(at: idx)
                jobs.append(rotated)
            }
        }
    }

    func pauseAll(reason: String? = nil) {
        performMutation {
            // First actionable reason wins (M1): a later pause
            // (user tap, a stale drain's error handler,
            // backgrounding) must not overwrite a recorded
            // breaker/language reason — that is what tells the
            // user what to fix before Resume can succeed. But a
            // reasonless first pause (plain user tap) must not
            // hide a later actionable reason, so a non-empty
            // reason upgrades an empty one. Resume/retry clears it.
            let existingReason = isPaused ? pauseReason : nil
            let effectiveReason = (existingReason?.isEmpty == false)
                ? existingReason : (reason ?? existingReason)
            isPaused = true
            pauseReason = effectiveReason
            let now = Date()
            for idx in jobs.indices where jobs[idx].status == .pending || jobs[idx].status == .running
                || (jobs[idx].status == .paused && jobs[idx].pauseOriginRaw == "global") {
                if jobs[idx].status == .running && jobs[idx].attempts > 0 {
                    jobs[idx].attempts -= 1
                }
                jobs[idx].status = .paused
                jobs[idx].pauseOriginRaw = "global"
                if let effectiveReason { jobs[idx].lastError = effectiveReason }
                jobs[idx].nextAttemptAt = nil
                jobs[idx].updatedAt = now
            }
        }
    }

    /// Only globally-paused jobs resume (F13): individually paused
    /// (text-edit) and unknown-future-status jobs stay paused.
    /// Legacy jobs with no origin resume only when the queue was
    /// globally paused, which is how they got paused.
    private func isGloballyPausedJob(_ job: GenerationQueueJob) -> Bool {
        job.status == .paused
            && (job.pauseOriginRaw == "global"
                || (job.pauseOriginRaw == nil && isPaused))
    }

    func resumeAll() {
        performMutation {
            let now = Date()
            for idx in jobs.indices where isGloballyPausedJob(jobs[idx]) {
                jobs[idx].status = .pending
                jobs[idx].pauseOriginRaw = nil
                jobs[idx].lastError = nil
                jobs[idx].nextAttemptAt = nil
                jobs[idx].updatedAt = now
            }
            isPaused = false
            pauseReason = nil
        }
    }

    /// Explicit per-job resume: the only way an individually
    /// paused or unknown-status job becomes executable (F13).
    @discardableResult
    func resumeJob(id: UUID) -> Bool {
        var resumed = false
        let ok = performMutation {
            guard let idx = jobs.firstIndex(where: { $0.id == id }),
                  jobs[idx].status == .paused else { return }
            jobs[idx].status = isPaused ? .paused : .pending
            jobs[idx].pauseOriginRaw = isPaused ? "global" : nil
            jobs[idx].lastError = nil
            jobs[idx].nextAttemptAt = nil
            jobs[idx].updatedAt = Date()
            resumed = true
        }
        return resumed && ok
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
                for idx in jobs.indices where isGloballyPausedJob(jobs[idx]) {
                    jobs[idx].status = .pending
                    jobs[idx].pauseOriginRaw = nil
                    jobs[idx].lastError = nil
                    jobs[idx].nextAttemptAt = nil
                    jobs[idx].updatedAt = now
                }
                isPaused = false
                pauseReason = nil
            }
        }
        return ok ? count : 0
    }

    func clearCompleted() {
        performMutation { jobs.removeAll { $0.status == .completed } }
    }

    /// Returns false when the removal could not be persisted (and
    /// was rolled back): delete callers must keep their tombstone
    /// and retry rather than believe the jobs are gone.
    @discardableResult
    func removeJobs(forClipID clipID: UUID) -> Bool {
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

    func containsJob(id: UUID) -> Bool {
        jobs.contains { $0.id == id }
    }

    /// Removes every job queued for a voice (pending, paused, failed
    /// and the running one). Used when a cloned voice is deleted:
    /// queued chapters must not silently regenerate in a fallback
    /// voice, and the drain's job-existence guard stops the running
    /// job's audio being saved after removal. Rolls back (and
    /// reports zero) when persistence fails, so removed jobs cannot
    /// resurrect on relaunch while the caller believes them gone.
    @discardableResult
    func removeJobs(forVoiceID voiceID: UUID) -> Int {
        var removed = 0
        let ok = performMutation {
            let before = jobs.count
            jobs.removeAll { $0.voiceID == voiceID }
            removed = before - jobs.count
        }
        return ok ? removed : 0
    }

    @discardableResult
    func removeJob(id: UUID) -> Bool {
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
        let backoffCount = jobs.filter {
            $0.status == .pending && ($0.nextAttemptAt ?? .distantPast) > Date()
        }.count
        if backoffCount > 0 { parts.append("\(backoffCount) waiting to retry") }
        if isPaused, let pauseReason, !pauseReason.isEmpty {
            parts.append("paused: \(pauseReason)")
        }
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
        // Same (clip, chapter) can exist in several statuses (a
        // running job + its F12 follow-up, completed history + a
        // pending follow-up). First-match picked the completed
        // record and resurrected it as a second pending job beside
        // the follow-up, double-generating the chapter. Prefer the
        // live record: running > pending > paused > failed >
        // completed.
        let pairIndices = jobs.indices.filter {
            self.jobs[$0].clipID == clipID && self.jobs[$0].chapterIndex == chapterIndex
        }
        let priority: [GenerationQueueJob.Status] = [.running, .pending, .paused, .failed, .completed]
        let preferredIdx = priority.lazy.compactMap { status in
            pairIndices.first(where: { self.jobs[$0].status == status })
        }.first
        if let idx = preferredIdx {
            switch jobs[idx].status {
            case .running:
                // In-flight generation keeps its snapshot, but a
                // re-enqueue with a different voice/language must
                // not be silently ignored (F12): queue a follow-up
                // job with the new snapshot behind the running one.
                // Identical snapshot is a dedupe no-op.
                let expressiveness = UserDefaults.standard.string(forKey: "voiceExpressiveness")
                let voiceID = voice.isCloned ? voice.id : nil
                let generationChanged = jobs[idx].voicePresetID != voice.presetID
                    || jobs[idx].voiceID != voiceID
                    || jobs[idx].languageRaw != languageRaw
                    || jobs[idx].expressivenessRaw != expressiveness
                guard generationChanged else { return false }
                // An existing follow-up for this clip/chapter takes
                // the newest snapshot instead of stacking duplicates.
                if let followIdx = jobs.indices.first(where: {
                    $0 != idx && self.jobs[$0].clipID == clipID
                        && self.jobs[$0].chapterIndex == chapterIndex
                        && (self.jobs[$0].status == .pending || jobs[$0].status == .paused)
                }) {
                    // Identical follow-up snapshot dedupes, matching
                    // the pending-job semantics: compare against the
                    // follow-up, not the running job.
                    let followUpChanged = jobs[followIdx].voicePresetID != voice.presetID
                        || jobs[followIdx].voiceID != voiceID
                        || jobs[followIdx].languageRaw != languageRaw
                        || jobs[followIdx].expressivenessRaw != expressiveness
                    guard followUpChanged else {
                        if jobs[followIdx].title != title || jobs[followIdx].voiceName != voice.name {
                            jobs[followIdx].title = title
                            jobs[followIdx].voiceName = voice.name
                            jobs[followIdx].updatedAt = now
                            save()
                        }
                        return false
                    }
                    jobs[followIdx].title = title
                    jobs[followIdx].voicePresetID = voice.presetID
                    jobs[followIdx].voiceID = voiceID
                    jobs[followIdx].voiceName = voice.name
                    jobs[followIdx].languageRaw = languageRaw
                    jobs[followIdx].expressivenessRaw = expressiveness
                    jobs[followIdx].updatedAt = now
                    return true
                }
                jobs.append(GenerationQueueJob(
                    id: UUID(),
                    clipID: clipID,
                    chapterIndex: chapterIndex,
                    title: title,
                    voicePresetID: voice.presetID,
                    voiceID: voiceID,
                    voiceName: voice.name,
                    languageRaw: languageRaw,
                    expressivenessRaw: expressiveness,
                    status: isPaused ? .paused : .pending,
                    pauseOriginRaw: isPaused ? "global" : nil,
                    attempts: 0,
                    createdAt: now,
                    updatedAt: now
                ))
                return true
            case .pending:
                // Not started yet: a re-enqueue with a different
                // voice/language/settings snapshot must update the
                // job instead of silently generating in the old
                // voice. Identical re-enqueue is a dedupe no-op so
                // added-counts stay truthful.
                let expressiveness = UserDefaults.standard.string(forKey: "voiceExpressiveness")
                let voiceID = voice.isCloned ? voice.id : nil
                let generationChanged = jobs[idx].voicePresetID != voice.presetID
                    || jobs[idx].voiceID != voiceID
                    || jobs[idx].languageRaw != languageRaw
                    || jobs[idx].expressivenessRaw != expressiveness
                guard generationChanged else {
                    // Title/voice-name refresh only: persist it, but
                    // it is not a newly added job.
                    if jobs[idx].title != title || jobs[idx].voiceName != voice.name {
                        jobs[idx].title = title
                        jobs[idx].voiceName = voice.name
                        jobs[idx].updatedAt = now
                        // Caller persists once (batch atomicity).
                    }
                    return false
                }
                jobs[idx].title = title
                jobs[idx].voicePresetID = voice.presetID
                jobs[idx].voiceID = voiceID
                jobs[idx].voiceName = voice.name
                jobs[idx].languageRaw = languageRaw
                jobs[idx].expressivenessRaw = expressiveness
                jobs[idx].status = isPaused ? .paused : .pending
                jobs[idx].pauseOriginRaw = isPaused ? "global" : nil
                // New snapshot = new generation: attempts reset so
                // a job at the cap does not die on its next failure
                // for the old voice's failures (M2).
                jobs[idx].attempts = 0
                jobs[idx].lastError = nil
                jobs[idx].nextAttemptAt = nil
                jobs[idx].updatedAt = now
                return true
            case .paused, .failed, .completed:
                jobs[idx].title = title
                jobs[idx].voicePresetID = voice.presetID
                jobs[idx].voiceID = voice.isCloned ? voice.id : nil
                jobs[idx].voiceName = voice.name
                jobs[idx].languageRaw = languageRaw
                jobs[idx].expressivenessRaw = UserDefaults.standard.string(forKey: "voiceExpressiveness")
                jobs[idx].status = isPaused ? .paused : .pending
                jobs[idx].pauseOriginRaw = isPaused ? "global" : nil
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
            expressivenessRaw: UserDefaults.standard.string(forKey: "voiceExpressiveness"),
            status: isPaused ? .paused : .pending,
            pauseOriginRaw: isPaused ? "global" : nil,
            attempts: 0,
            lastError: nil,
            nextAttemptAt: nil,
            createdAt: now,
            updatedAt: now
        ))
        return true
    }

    /// A queue file whose payload is a JSON object (envelope) rather
    /// than the legacy bare job array was written by a newer build
    /// (or is not a queue at all): peek and refuse, never recover an
    /// older .bak over it and then overwrite it on the next save.
    static func isFutureEnvelopePayload(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let envelope = object as? [String: Any] else { return false }
        if let version = envelope["schemaVersion"] as? Int {
            return version > schemaVersion
        }
        // Any object payload is not the legacy array format; treat
        // it as a future envelope and preserve it untouched.
        return true
    }

    private func load() {
        let fm = FileManager.default
        if let primaryData = try? Data(contentsOf: queueURL),
           Self.isFutureEnvelopePayload(primaryData) {
            loadFailed = true
            lastRecoveryNotice = "Saved offline queue was written by a newer version; existing queue files were preserved."
            return
        }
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
                pauseReason = loadedState.pauseReason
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
            // No save yet: isPaused/pauseReason are not restored at
            // this point, and saving here rewrote the state file as
            // unpaused over a paused queue. Saved once below, after
            // reconciliation.
        } else {
            loadFailed = true
            lastRecoveryNotice = "Could not read saved offline queue; existing queue files were preserved."
            return
        }

        // Dedupe restored/crafted files: duplicate job IDs and duplicate
        // (clip, chapter) pairs break first-match mutators and
        // double-generate chapters. Prune retained completed history.
        let loadedCount = jobs.count
        var seenIDs: Set<UUID> = []
        var seenPairs: Set<String> = []
        jobs = jobs.filter { job in
            guard seenIDs.insert(job.id).inserted else { return false }
            // Same (clip, chapter) in different statuses is a
            // running job plus its re-enqueue follow-up (F12), not
            // a duplicate; dedupe within one status only.
            let pair = "\(job.clipID.uuidString)|\(job.chapterIndex.map(String.init) ?? "-")|\(job.status.rawValue)"
            return seenPairs.insert(pair).inserted
        }
        pruneRetainedCompleted()
        pauseReason = loadedState?.pauseReason
        // Individually/unknown-status paused jobs do not imply a
        // global pause (F13).
        let hasGloballyPausedJob = jobs.contains {
            $0.status == .paused
                && $0.pauseOriginRaw != "individual"
                && $0.pauseOriginRaw != "unknownStatus"
        }
        var effectivePaused = loadedState?.isPaused ?? (
            !jobs.contains(where: { $0.status == .pending || $0.status == .running })
                && hasGloballyPausedJob
        )
        // Torn two-file commit (force-close between the state and jobs
        // writes): state says unpaused but every live job is .paused.
        // That is a half-written pause/resume; treating it as paused
        // keeps the jobs resumable from the UI instead of stranding
        // them under an unpaused queue that never picks them up.
        if !effectivePaused,
           hasGloballyPausedJob,
           !jobs.contains(where: { $0.status == .pending || $0.status == .running }) {
            effectivePaused = true
        }
        // Restore paused state *before* any recovery save, so the state
        // file is never briefly rewritten as unpaused.
        isPaused = effectivePaused
        // Persist dedupe/prune/torn-state reconciliation, not just
        // running-job recovery, so disk converges to the loaded queue.
        var recovered = jobs.count != loadedCount
            || (loadedState != nil && loadedState?.isPaused != effectivePaused)
        // Recover any job left in `.running` after an unexpected termination.
        let now = Date()
        for idx in jobs.indices where jobs[idx].status == .running {
            jobs[idx].status = effectivePaused ? .paused : .pending
            jobs[idx].pauseOriginRaw = effectivePaused ? "global" : nil
            if jobs[idx].attempts > 0 {
                jobs[idx].attempts -= 1
            }
            jobs[idx].updatedAt = now
            recovered = true
        }
        // Reconcile a crash between the state and jobs writes (state
        // is written first in save()): a paused queue holds no pending
        // jobs, so pending jobs under a paused state become .paused
        // and counts and Resume agree.
        if effectivePaused {
            for idx in jobs.indices where jobs[idx].status == .pending {
                jobs[idx].status = .paused
                jobs[idx].pauseOriginRaw = "global"
                jobs[idx].updatedAt = now
                recovered = true
            }
        }
        if recovered || recoveredFromBackup { _ = save() }
    }

    private func writeState(fm: FileManager) throws {
        try fm.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(QueueState(isPaused: isPaused, pauseReason: pauseReason))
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
            // State first, then jobs: load reconciles both torn
            // directions, so a crash between writes never strands
            // paused jobs under an unpaused queue (or vice versa).
            try writeState(fm: fm)
            try data.write(to: queueURL, options: .atomic)
            let schemaData = try JSONEncoder().encode(["schemaVersion": Self.schemaVersion])
            try? schemaData.write(to: schemaURL, options: .atomic)
            lastSaveError = nil
            if lastRecoveryNotice?.hasPrefix("Could not save offline queue") == true {
                lastRecoveryNotice = nil
            }
            return true
        } catch {
            lastSaveError = "Could not save offline queue: \(error.localizedDescription)"
            lastRecoveryNotice = lastSaveError
            return false
        }
    }
}

// MARK: - Completion notification policy (pure)

/// Decides whether/what a generation-completion notification says.
/// Delivery and permission prompting are system/device behaviour;
/// the gate (success + backgrounded only), body sanitisation and
/// de-duplication identifier are pure and unit tested.
enum CompletionNotificationPolicy {
    static let maxTitleCharacters = 120

    struct Plan: Equatable {
        var identifier: String
        var title: String
        var body: String
    }

    static func plan(
        title: String, success: Bool, key: String, isAppActive: Bool
    ) -> Plan? {
        // Failures never notify (the in-app error surface owns them),
        // and a foreground finish needs no banner.
        guard success, !isAppActive else { return nil }
        let cleanTitle = title
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let displayTitle = cleanTitle.isEmpty
            ? "Speech"
            : String(cleanTitle.prefix(maxTitleCharacters))
        return Plan(
            identifier: identifier(key: key, title: displayTitle),
            title: "Pocket Reader",
            body: "\u{201C}\(displayTitle)\u{201D} is ready to play.")
    }

    /// Deterministic per job key + title, so a repeated finish for
    /// the same job replaces rather than duplicates. FNV-1a keeps
    /// the identifier bounded for arbitrary titles.
    static func identifier(key: String, title: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in "\(key)\u{1}\(title)".utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        let cleanKey = key
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        return "pocketvoice-generation-\(cleanKey.isEmpty ? "default" : cleanKey)-\(String(hash, radix: 16))"
    }

    /// Whether Settings/onboarding should offer the system prompt,
    /// the iOS Settings route, or neither (already enabled).
    enum PermissionAction: Equatable {
        case prompt
        case openSettings
        case none
    }

    static func permissionAction(
        for state: NotificationPermissionState
    ) -> PermissionAction {
        switch state {
        case .notDetermined: return .prompt
        case .denied: return .openSettings
        case .enabled: return .none
        }
    }
}
