import Foundation

/// Resolves the App Group that is actually provisioned for this install.
///
/// Order: (1) the `ALTAppGroups` Info.plist key AltStore/SideStore injects
/// when it re-signs the app (its groups are team-prefixed, so the literal
/// group from the entitlements file is not usable), (2) the literal
/// `group.com.vignesh.pocketvoice` from the entitlements, (3) `nil`.
///
/// A candidate only counts if the system vends a container for it;
/// `UserDefaults(suiteName:)` alone succeeds even for unprovisioned groups,
/// which would silently write into a container no other process can read.
///
/// This is the share-extension copy; the identical original lives in
/// PocketVoice/Services and is compiled into the app and widget targets.
enum AppGroupResolver {
    static let literalGroupID = "group.com.vignesh.pocketvoice"
    static let altStoreInfoPlistKey = "ALTAppGroups"

    /// Candidate group IDs in priority order, de-duplicated.
    static func candidateIDs(infoDictionary: [String: Any]?) -> [String] {
        var candidates: [String] = []
        if let altGroups = infoDictionary?[altStoreInfoPlistKey] as? [String] {
            for raw in altGroups {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !candidates.contains(trimmed) {
                    candidates.append(trimmed)
                }
            }
        }
        if !candidates.contains(literalGroupID) {
            candidates.append(literalGroupID)
        }
        return candidates
    }

    static var candidateIDs: [String] {
        candidateIDs(infoDictionary: Bundle.main.infoDictionary)
    }

    /// First candidate the system actually provisioned, or `nil`.
    static var resolvedID: String? {
        candidateIDs.first {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }
    }

    static var containerURL: URL? {
        resolvedID.flatMap {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        }
    }

    /// Shared defaults, or `nil` when no group is provisioned. Callers keep
    /// their existing fallbacks (standard defaults / clipboard / no-op).
    static var defaults: UserDefaults? {
        resolvedID.flatMap { UserDefaults(suiteName: $0) }
    }

    /// One-line summary for About diagnostics.
    static var diagnosticDescription: String {
        if let resolvedID {
            return "\(resolvedID) (provisioned)"
        }
        return "unavailable (tried \(candidateIDs.joined(separator: ", ")))"
    }
}
