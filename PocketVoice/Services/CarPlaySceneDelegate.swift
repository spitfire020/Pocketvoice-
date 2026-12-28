#if canImport(CarPlay)
import CarPlay
import Foundation
import UIKit

/// CarPlay audio template: Continue, Up Next, Library, and book chapters.
/// Playback always opens the unified live reader. Requires the CarPlay audio
/// entitlement (com.apple.developer.carplay-audio), which free sideloading
/// cannot provision — deliberately NOT in PocketVoice.entitlements so the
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
            let continueClips = CoverArt.continueClips(from: appState.libraryStore.clips, limit: 8)
            if !continueClips.isEmpty {
                let items = continueClips.map { clip -> CPListItem in
                    let item = CPListItem(
                        text: clip.displayTitle,
                        detailText: CoverArt.remainingTimeLabel(for: clip),
                        image: CoverArt.image(for: clip)
                    )
                    item.handler = { [weak self] _, completion in
                        Task { @MainActor in
                            AppState.shared?.openLibraryClip(clip)
                            self?.pushNowPlayingIfNeeded()
                            completion()
                        }
                    }
                    return item
                }
                sections.append(CPListSection(items: items, header: "Continue", sectionIndexTitle: nil))
            }
        }

        if let appState, !appState.player.queue.isEmpty {
            let queueItems = appState.player.queue.prefix(15).map { queued -> CPListItem in
                let item = CPListItem(text: queued.title, detailText: queued.subtitle ?? "Up Next")
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        AppState.shared?.openQueuedClipInReader(queued)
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
                let item = CPListItem(
                    text: clip.displayTitle,
                    detailText: detail,
                    image: CoverArt.image(for: clip)
                )
                item.handler = { [weak self] _, completion in
                    Task { @MainActor in
                        if clip.isBook, let chapters = clip.chapters, chapters.count > 1 {
                            self?.pushChapterList(for: clip, chapters: chapters)
                        } else {
                            appState.openLibraryClip(clip)
                            self?.pushNowPlayingIfNeeded()
                        }
                        completion()
                    }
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
    private func pushChapterList(for clip: LibraryClip, chapters: [BookChapter]) {
        guard let interfaceController else { return }
        let items = chapters.map { chapter -> CPListItem in
            let item = CPListItem(
                text: chapter.title,
                detailText: CoverArt.readingTimeLabel(characterCount: chapter.characterCount)
            )
            item.handler = { [weak self] _, completion in
                Task { @MainActor in
                    AppState.shared?.openLibraryBook(clip, chapter: chapter.index, autoplay: true)
                    self?.pushNowPlayingIfNeeded()
                    completion()
                }
            }
            return item
        }
        let template = CPListTemplate(title: clip.displayTitle, sections: [
            CPListSection(items: items, header: "Chapters", sectionIndexTitle: nil)
        ])
        interfaceController.pushTemplate(template, animated: true, completion: nil)
    }

    @MainActor
    private func pushNowPlayingIfNeeded() {
        guard let interfaceController else { return }
        if interfaceController.topTemplate is CPNowPlayingTemplate { return }
        interfaceController.pushTemplate(CPNowPlayingTemplate.shared, animated: true, completion: nil)
    }
}
#endif
