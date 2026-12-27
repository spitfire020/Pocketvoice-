import BackgroundTasks
import Foundation
import UIKit
import UserNotifications

/// Keeps speech generation alive briefly after backgrounding and notifies
/// when it finishes. BGProcessingTask is registered for completeness;
/// the in-flight generation itself is protected by beginBackgroundTask
/// (iOS grants ~30s+, enough to finish most clips; very long articles
/// may still be suspended — generation resumes on return to foreground).
@MainActor
final class BackgroundGeneration {
    static let shared = BackgroundGeneration()
    static let taskIdentifier = "com.vignesh.pocketvoice.generation"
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

    func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { task in
            task.expirationHandler = {
                task.setTaskCompleted(success: false)
            }
            task.setTaskCompleted(success: true)
        }
    }

    func scheduleProcessing() {
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    func begin(title: String) {
        self.title = title
        requestNotificationPermissionIfNeeded()
        endBackgroundTask()
        let box = TaskIDBox()
        let id = UIApplication.shared.beginBackgroundTask(withName: "PocketVoice generation") { [weak self] in
            let expiredID = box.take()
            if expiredID != .invalid {
                let finishExpired: @MainActor () -> Void = {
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
