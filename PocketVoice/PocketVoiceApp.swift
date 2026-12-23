import Observation
import SwiftUI

enum AppTab: Hashable {
    case speak
    case clone
    case voices
    case library
    case about
}

/// Shared app state: the TTS engine, voice/library stores, player, and the
/// currently selected voice. Everything runs on-device; there is no backend.
@Observable
@MainActor
final class AppState {
    let engine = TTSEngine()
    let voiceStore = VoiceStore()
    let libraryStore = LibraryStore()
    let player = AudioPlayer()

    var selectedTab: AppTab = .speak

    /// Selected voice, persisted by preset ID or cloned-voice UUID string.
    var selectedVoiceKey: String {
        didSet { UserDefaults.standard.set(selectedVoiceKey, forKey: Self.selectedVoiceDefaultsKey) }
    }

    /// Temporary files currently referenced by active views so clearing temp
    /// files in About doesn't break Play, Save, or Share.
    @ObservationIgnored var activeSpeakURL: URL?
    @ObservationIgnored var activeCloneURL: URL?

    var protectedTempURLs: Set<URL> {
        var urls: Set<URL> = []
        if let activeSpeakURL { urls.insert(activeSpeakURL.standardizedFileURL) }
        if let activeCloneURL { urls.insert(activeCloneURL.standardizedFileURL) }
        if let playingURL = player.currentURL { urls.insert(playingURL.standardizedFileURL) }
        for item in player.queue {
            urls.insert(item.url.standardizedFileURL)
        }
        return urls
    }

    private static let selectedVoiceDefaultsKey = "selectedVoiceKey"
    private static let positionSaveInterval: TimeInterval = 10
    @ObservationIgnored private var lastSavedPositions: [UUID: TimeInterval] = [:]

    init() {
        selectedVoiceKey = UserDefaults.standard.string(forKey: Self.selectedVoiceDefaultsKey)
            ?? PresetVoices.defaultVoice.presetID
            ?? "alba"

        // Persist resume positions for library clips (key = clip UUID),
        // throttling periodic updates to avoid rewriting clips.json every second.
        player.onPositionUpdate = { [weak self] key, position, force in
            guard let self, let uuid = UUID(uuidString: key) else { return }
            let lastSaved = self.lastSavedPositions[uuid]
            if force || position == 0 || lastSaved == nil || abs(position - (lastSaved ?? 0)) >= Self.positionSaveInterval {
                self.lastSavedPositions[uuid] = position
                self.libraryStore.updatePosition(clipID: uuid, position: position)
            }
        }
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
    }

    func isSelected(_ voice: VoiceProfile) -> Bool {
        if let presetID = voice.presetID {
            return presetID == selectedVoiceKey
        }
        return voice.id.uuidString == selectedVoiceKey
    }

    func deleteClip(_ clip: LibraryClip) {
        let key = clip.id.uuidString
        player.removeFromQueue(key: key)
        if player.playingKey == key {
            player.stop(persistPosition: false)
        }
        lastSavedPositions.removeValue(forKey: clip.id)
        libraryStore.delete(clip)
    }

    func deleteClipDownload(_ clip: LibraryClip) {
        let key = clip.id.uuidString
        player.removeFromQueue(key: key)
        if player.playingKey == key {
            player.stop(persistPosition: false)
        }
        lastSavedPositions.removeValue(forKey: clip.id)
        libraryStore.deleteDownload(clip)
    }

    var activeServiceError: String? {
        player.errorMessage ?? voiceStore.errorMessage ?? libraryStore.errorMessage
    }

    func dismissActiveServiceError() {
        if player.errorMessage != nil {
            player.errorMessage = nil
        } else if voiceStore.errorMessage != nil {
            voiceStore.errorMessage = nil
        } else if libraryStore.errorMessage != nil {
            libraryStore.errorMessage = nil
        }
    }
}

@main
struct PocketVoiceApp: App {
    @State private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(appState)
                .task {
                    // First launch downloads the English model pack
                    // (several hundred MB); later launches just load it.
                    await appState.engine.prepare()
                }
        }
    }
}
