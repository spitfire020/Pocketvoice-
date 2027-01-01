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
/// Identical copies of this file are compiled into the app, widget and
/// share extension targets; keep them byte-identical (check_config gate).
enum AppGroupResolver {
    static let literalGroupID = "group.com.vignesh.pocketvoice"
    static let altStoreInfoPlistKey = "ALTAppGroups"

    /// Candidate group IDs in priority order, de-duplicated.
    static func candidateIDs(infoDictionary: [String: Any]?) -> [String] {
        var candidates: [String] = []
        if let altGroups = infoDictionary?[altStoreInfoPlistKey] as? [String] {
            for raw in altGroups {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                // AltStore groups are team-prefixed forms of our own
                // group; never bind another app's group.
                // AltStore form inserts the team ID after "group.":
                // group.TEAMID.com.vignesh.pocketvoice
                guard trimmed == literalGroupID
                    || (trimmed.hasPrefix("group.")
                        && trimmed.hasSuffix(".com.vignesh.pocketvoice")) else { continue }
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

    private static let resolvedLock = NSLock()
    private static var cachedResolvedID: String??
    /// First candidate the system actually provisioned, or `nil`.
    static var resolvedID: String? {
        resolvedLock.lock()
        defer { resolvedLock.unlock() }
        if let cachedResolvedID { return cachedResolvedID }
        let resolved = candidateIDs.first {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) != nil
        }
        cachedResolvedID = resolved
        return resolved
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
