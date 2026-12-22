import SwiftUI

/// Shared app state: the TTS engine, voice/library stores, player, and the
/// currently selected voice. Everything runs on-device; there is no backend.
@MainActor
final class AppState: ObservableObject {
    let engine = TTSEngine()
    let voiceStore = VoiceStore()
    let libraryStore = LibraryStore()
    let player = AudioPlayer()

    /// Selected voice, persisted by preset ID or cloned-voice UUID string.
    @Published var selectedVoiceKey: String {
        didSet { UserDefaults.standard.set(selectedVoiceKey, forKey: Self.selectedVoiceDefaultsKey) }
    }

    private static let selectedVoiceDefaultsKey = "selectedVoiceKey"

    init() {
        selectedVoiceKey = UserDefaults.standard.string(forKey: Self.selectedVoiceDefaultsKey)
            ?? PresetVoices.defaultVoice.presetID
            ?? "alba"
        // Persist resume positions for library clips (key = clip UUID).
        player.onPositionUpdate = { [weak self] key, position in
            guard let uuid = UUID(uuidString: key) else { return }
            Task { @MainActor in
                self?.libraryStore.updatePosition(clipID: uuid, position: position)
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
}

@main
struct PocketVoiceApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .task {
                    // First launch downloads the English model pack
                    // (several hundred MB); later launches just load it.
                    await appState.engine.prepare()
                }
        }
    }
}
