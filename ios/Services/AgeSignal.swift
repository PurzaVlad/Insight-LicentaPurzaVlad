import DeclaredAgeRange
import UIKit

/// Asks Apple for the person's age range where a law requires it (California AB 1043,
/// Texas SB 2420). Everywhere else nothing is asked and nothing is shown.
/// Only "under 13" is kept, on this device. The range itself is never stored or sent.
enum AgeSignal {
    static let under13Key = "ageSignalUnder13"
    private static let declinedKey = "ageSignalDeclinedAt"

    static var isUnder13: Bool { UserDefaults.standard.bool(forKey: under13Key) }

    /// Run at every launch, since a person's age range and region change.
    @MainActor
    static func refresh() async {
        guard #available(iOS 26.4, *) else { return }
        let defaults = UserDefaults.standard
        do {
            guard try await AgeRangeService.shared.requiredRegulatoryFeatures.contains(.declaredAgeRangeRequired) else {
                defaults.removeObject(forKey: under13Key)
                return
            }
            // Someone who said no isn't asked again for a month.
            if let declined = defaults.object(forKey: declinedKey) as? Date,
               Date().timeIntervalSince(declined) < 30 * 24 * 3600 { return }
            guard let presenter = topViewController() else { return }

            switch try await AgeRangeService.shared.requestAgeRange(ageGates: 13, 16, 18, in: presenter) {
            case .sharing(let range):
                defaults.removeObject(forKey: declinedKey)
                // Under 13 comes back as 0–12, or with no lower bound at all.
                defaults.set((range.lowerBound ?? 0) < 13 && range.upperBound != nil, forKey: under13Key)
            case .declinedSharing:
                defaults.set(Date(), forKey: declinedKey)
            @unknown default:
                break
            }
        } catch {
            // No answer (offline, no Apple Account): keep what was known and try at the next launch.
        }
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        var top = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}
