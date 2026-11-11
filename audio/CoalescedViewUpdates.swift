import Combine
import Foundation

/// Observes only the signals a screen uses, and folds a synchronous batch of
/// Published writes into one update after the model has committed its values.
@MainActor
final class CoalescedViewUpdates: ObservableObject {
    private var activationRefreshPending = false
    private var isActive: Bool
    private var subscription: AnyCancellable?

    init(events: [AnyPublisher<Void, Never>], initiallyActive: Bool = true) {
        isActive = initiallyActive
        subscription = Publishers.MergeMany(events)
            .debounce(for: .milliseconds(1), scheduler: RunLoop.main)
            .sink { [weak self] in
                guard let self, self.isActive else { return }
                self.objectWillChange.send()
            }
    }
    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active, !activationRefreshPending {
            activationRefreshPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.activationRefreshPending = false
                guard self.isActive else { return }
                self.objectWillChange.send()
            }
        }
    }
}

