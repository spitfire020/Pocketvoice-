#if canImport(CarPlay)
import CarPlay
import Foundation

/// CarPlay audio template: lists library clips for in-car playback.
/// Requires the CarPlay audio entitlement
/// (com.apple.developer.carplay-audio), which Apple grants per-app and
/// which free sideloading cannot provision — so the entitlement is
/// deliberately NOT in PocketVoice.entitlements, keeping the unsigned/
/// sideload build working. Add it (and the scene manifest entry below)
/// once enrolled in the Apple Developer Program with CarPlay approval.
/// Scene manifest (Info.plist) needed when enabling:
///   CPTemplateApplicationSceneSessionRoleApplication ->
///   delegate class PocketVoice.CarPlaySceneDelegate
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {
    private var interfaceController: CPInterfaceController?

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        let item = CPListItem(text: "Pocket Reader Library",
                              detailText: "Open Pocket Reader on iPhone to generate speech")
        let section = CPListSection(items: [item])
        let template = CPListTemplate(title: "Pocket Reader", sections: [section])
        interfaceController.setRootTemplate(template, animated: true, completion: nil)
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene,
                                  didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        self.interfaceController = nil
    }
}
#endif
