#if canImport(CarPlay)
import CarPlay
import Foundation
import UIKit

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

        if let appState {
            let continueClips = CoverArt.continueClips(from: appState.libraryStore.clips)
            if !continueClips.isEmpty {
                let items = continueClips.prefix(8).map { clip -> CPListItem in
                    let item = CPListItem(text: clip.displayTitle, detailText: "Continue · \(clip.voiceName)")
                    if let image = CoverArt.image(for: clip) {
                        item.setImage(image)
                    }
                    item.handler = { [weak self] _, completion in
                        Task { @MainActor in
                            appState.openLibraryClip(clip)
                            self?.pushNowPlayingIfNeeded()
                            completion()
                        }
                    }
                    return item
                }
                sections.append(CPListSection(items: Array(items), header: "Continue", sectionIndexTitle: nil))
            }
        }

        if let appState, !appState.readerQueue.isEmpty {
            let queued = appState.readerQueue.compactMap { appState.libraryStore.clip(withID: $0) }
            let queueItems = queued.prefix(15).map { clip -> CPListItem in
                let item = CPListItem(text: clip.displayTitle, detailText: clip.voiceName)
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        appState.readerQueue.removeAll { $0 == clip.id }
                        appState.openLibraryClip(clip)
                        self?.pushNowPlayingIfNeeded()
                        completion()
                    }
                }
                return item
            }
            sections.append(CPListSection(items: queueItems, header: "Up Next", sectionIndexTitle: nil))
        } else if let appState, !appState.player.queue.isEmpty {
            let queueItems = appState.player.queue.prefix(15).map { queued -> CPListItem in
                let item = CPListItem(text: queued.title, detailText: queued.subtitle ?? "Up Next")
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        AppState.shared?.player.jumpToQueueItem(queued)
                        AppState.shared?.openNowPlayingInReader()
                        self?.pushNowPlayingIfNeeded()
                        completion()
                    }
                }
                return item
            }
            sections.append(CPListSection(items: queueItems, header: "Up Next", sectionIndexTitle: nil))
        }

        let libraryClips: [LibraryClip] = appState.map { Array($0.libraryStore.clips.prefix(25)) } ?? []
        if !libraryClips.isEmpty, let appState {
            let clipItems = libraryClips.map { clip -> CPListItem in
                let detail: String
                if let chapters = clip.chapters, !chapters.isEmpty {
                    let currentCh = min(max(0, clip.currentChapterIndex ?? 0), chapters.count - 1) + 1
                    detail = "Book · Ch \(currentCh) of \(chapters.count)"
                } else if clip.isDownloaded {
                    let durationText = PocketFormatters.time(clip.durationSeconds ?? 0)
                    detail = "\(clip.voiceName) · \(durationText)"
                } else {
                    detail = "\(clip.voiceName) · Stream"
                }
                let item = CPListItem(text: clip.displayTitle, detailText: detail)
                if let image = CoverArt.image(for: clip) {
                    item.setImage(image)
                }
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        appState.openLibraryClip(clip)
                        self?.pushNowPlayingIfNeeded()
                        completion()
                    }
                }
                if clip.isBook, let chapters = clip.chapters, chapters.count > 1 {
                    item.accessoryType = .disclosureIndicator
                }
                return item
            }
            sections.append(CPListSection(items: clipItems, header: "Library", sectionIndexTitle: nil))
        } else {
            let emptyItem = CPListItem(
                text: "Pocket Reader Library",
                detailText: "Add articles or books on iPhone to listen in the car"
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
