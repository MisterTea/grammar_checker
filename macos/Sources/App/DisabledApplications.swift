import AppKit

struct TargetApplication: Equatable {
    let bundleID: String
    let name: String
}

extension Notification.Name {
    static let disabledApplicationsDidChange = Notification.Name("disabledApplicationsDidChange")
}

/// Applications the user turned checking off for, by bundle identifier.
@MainActor
final class DisabledApplications {
    private let defaults: UserDefaults
    private static let key = "disabledApplications"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private var stored: [String: String] {
        get { defaults.dictionary(forKey: Self.key) as? [String: String] ?? [:] }
        set { defaults.set(newValue, forKey: Self.key) }
    }

    /// Sorted by name.
    var all: [TargetApplication] {
        stored.map { TargetApplication(bundleID: $0.key, name: $0.value) }
            .sorted { ($0.name.localizedLowercase, $0.bundleID) < ($1.name.localizedLowercase, $1.bundleID) }
    }

    func contains(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return stored[bundleID] != nil
    }

    func disable(_ application: TargetApplication) {
        stored[application.bundleID] = application.name
        NotificationCenter.default.post(name: .disabledApplicationsDidChange, object: self)
    }

    func enable(_ bundleID: String) {
        guard stored[bundleID] != nil else { return }
        stored[bundleID] = nil
        NotificationCenter.default.post(name: .disabledApplicationsDidChange, object: self)
    }
}

extension TargetApplication {
    init?(_ application: NSRunningApplication?) {
        guard let application, let bundleID = application.bundleIdentifier else { return nil }
        self.init(bundleID: bundleID, name: application.localizedName ?? bundleID)
    }

    var icon: NSImage? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map {
            NSWorkspace.shared.icon(forFile: $0.path)
        }
    }
}
