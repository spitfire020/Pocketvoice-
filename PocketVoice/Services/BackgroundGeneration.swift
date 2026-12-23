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
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var title = "Speech"

    private init() {}

    func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskIdentifier, using: nil) { task in
            task.setTaskCompleted(success: true)
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func scheduleProcessing() {
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        try? BGTaskScheduler.shared.submit(request)
    }

    func begin(title: String) {
        self.title = title
        endBackgroundTask()
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "PocketVoice generation") { [weak self] in
            Task { @MainActor in self?.endBackgroundTask() }
        }
    }

    func finish(success: Bool) {
        endBackgroundTask()
        guard success, UIApplication.shared.applicationState != .active else { return }
        let content = UNMutableNotificationContent()
        content.title = "PocketVoice"
        content.body = "\"\(title)\" is ready to play."
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private func endBackgroundTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }
}
