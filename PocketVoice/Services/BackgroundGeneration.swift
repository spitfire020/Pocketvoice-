import Foundation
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
