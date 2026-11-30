import UIKit

/// Keeps a queue transition or session recovery runnable while audio is between tracks.
@MainActor
final class PlaybackRecoveryBackgroundLease {
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private(set) var expired = false

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Resume audio") { [weak self] in
            Task { @MainActor in
                self?.expired = true
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        let identifier = identifier
        self.identifier = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }
}
