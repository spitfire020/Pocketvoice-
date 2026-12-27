#if canImport(CarPlay)
import CarPlay
import Foundation

/// CarPlay audio template: lists Up Next queue and downloaded library clips for in-car playback.
/// Requires the CarPlay audio entitlement (com.apple.developer.carplay-audio), which free
/// sideloading cannot provision — deliberately NOT in PocketVoice.entitlements so the
/// unsigned/sideload build works cleanly.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        Task { @MainActor [weak self] in
            self?.reloadRootTemplate(animated: true)
        }
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        self.interfaceController = nil
    }

    @MainActor
    private func reloadRootTemplate(animated: Bool) {
        guard let interfaceController else { return }
        let appState = AppState.shared
        var sections: [CPListSection] = []

        if let appState, !appState.player.queue.isEmpty {
            let queueItems = appState.player.queue.prefix(15).map { queued -> CPListItem in
                let item = CPListItem(text: queued.title, detailText: queued.subtitle ?? "Up Next")
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        AppState.shared?.player.jumpToQueueItem(queued)
                        self?.pushNowPlayingIfNeeded()
                        completion()
                    }
                }
                return item
            }
            sections.append(CPListSection(items: queueItems, header: "Up Next", sectionIndexTitle: nil))
        }

        let downloadedClips: [LibraryClip] = appState.map { Array($0.libraryStore.clips.filter { $0.isDownloaded && !$0.isBook }.prefix(25)) } ?? []
        if !downloadedClips.isEmpty, let appState {
            let clipItems = downloadedClips.map { clip -> CPListItem in
                let durationText = PocketFormatters.time(clip.durationSeconds ?? 0)
                let item = CPListItem(text: clip.displayTitle, detailText: "\(clip.voiceName) · \(durationText)")
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        appState.player.play(
                            url: appState.libraryStore.url(for: clip),
                            key: clip.id.uuidString,
                            title: clip.displayTitle,
                            subtitle: clip.voiceName,
                            startAt: clip.lastPosition,
                            text: clip.text,
                            preferredRate: clip.preferredRate,
                            paragraphTimings: clip.paragraphTimings
                        )
                        self?.pushNowPlayingIfNeeded()
                        completion()
                    }
                }
                return item
            }
            sections.append(CPListSection(items: clipItems, header: "Library", sectionIndexTitle: nil))
        } else {
            let emptyItem = CPListItem(
                text: "Pocket Reader Library",
                detailText: "Download articles on iPhone for offline listening in the car"
            )
            sections.append(CPListSection(items: [emptyItem]))
        }

        let template = CPListTemplate(title: "Pocket Reader", sections: sections)
        template.trailingNavigationBarButtons = [
            CPBarButton(title: "Refresh") { [weak self] _ in
                Task { @MainActor in
                    self?.reloadRootTemplate(animated: false)
                }
            }
        ]
        interfaceController.setRootTemplate(template, animated: animated, completion: nil)
    }

    @MainActor
    private func pushNowPlayingIfNeeded() {
        guard let interfaceController else { return }
        if interfaceController.topTemplate is CPNowPlayingTemplate { return }
        interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }
}
#endif
