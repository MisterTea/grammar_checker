import Foundation

/// An exclusive lock held for the process's lifetime, so only one copy of
/// the app runs. The system releases it when the process exits or crashes.
final class SingleInstanceLock {
    static let defaultURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("com.mistertea.grammarchecker.macos.lock")

    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    /// The lock, or nil when another process holds it.
    static func acquire(at url: URL = defaultURL) -> SingleInstanceLock? {
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { return nil }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return nil
        }
        return SingleInstanceLock(descriptor: descriptor)
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}
