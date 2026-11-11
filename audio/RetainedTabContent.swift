import SwiftUI
import UIKit

/// Content-only tabs for the custom menu. No UITabBar is created, even during
/// the first layout. Each visited page keeps its hosting controller and state.
struct RetainedTabContent<Selection: Hashable, Content: View>: UIViewControllerRepresentable {
    var selection: Selection
    var prewarmSelection: Selection? = nil
    var allowsPrewarming = false
    var canPrewarmNow: @MainActor () -> Bool = { false }
    @ViewBuilder var content: (Selection) -> Content

    func makeUIViewController(context: Context) -> Container {
        Container()
    }

    func updateUIViewController(_ controller: Container, context: Context) {
        controller.show(selection, content: AnyView(
            content(selection).environment(\.self, context.environment)
        ))
        if allowsPrewarming, let candidate = prewarmSelection, candidate != selection {
            controller.requestPrewarm(candidate, content: AnyView(
                content(candidate).environment(\.self, context.environment)
            ), canPrepare: canPrewarmNow)
        } else { controller.cancelPrewarm() }
    }

    static func dismantleUIViewController(_ controller: Container, coordinator: ()) {
        controller.cancelPrewarm()
    }

    final class Container: UIViewController {
        private var pages: [Selection: UIHostingController<AnyView>] = [:]
        private var activeSelection: Selection?
        private var prewarmTask: Task<Void, Never>?
        private var pendingPrewarm: Selection?

        func cancelPrewarm() {
            prewarmTask?.cancel(); prewarmTask = nil; pendingPrewarm = nil
        }

        func requestPrewarm(_ selection: Selection, content: AnyView,
                            canPrepare: @escaping @MainActor () -> Bool) {
            guard pages[selection] == nil, activeSelection != selection else { return }
            guard pendingPrewarm != selection else { return }
            cancelPrewarm()
            pendingPrewarm = selection
            prewarmTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
                guard let self else { return }
                defer { self.prewarmTask = nil; self.pendingPrewarm = nil }
                guard !Task.isCancelled, canPrepare(), self.viewIfLoaded?.window != nil,
                      self.view.bounds.width > 0, self.view.bounds.height > 0 else { return }
                self.preparePage(selection, content: content)
            }
        }

        /// Synchronous UIKit mounting is done only after the idle recheck.
        /// It cannot interrupt a layout already in progress to handle a new tap.
        private func preparePage(_ selection: Selection, content: AnyView) {
            guard pages[selection] == nil, activeSelection != selection else { return }
            let page = UIHostingController(rootView: content)
            page.safeAreaRegions = []
            page.view.backgroundColor = .clear
            page.view.isUserInteractionEnabled = false
            page.view.accessibilityElementsHidden = true
            addChild(page)
            page.view.frame = view.bounds
            page.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            // No frame is presented between insertion and removal. Behind the
            // current page, let UIKit initialize real controls instead of a mock.
            view.insertSubview(page.view, at: 0)
            page.didMove(toParent: self)
            page.view.layoutIfNeeded()
            page.willMove(toParent: nil)
            page.view.removeFromSuperview(); page.removeFromParent()
            page.view.isUserInteractionEnabled = true
            page.view.accessibilityElementsHidden = false
            pages[selection] = page
        }

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
        }

        func show(_ selection: Selection, content: AnyView) {
            if activeSelection != selection { cancelPrewarm() }
            let next: UIHostingController<AnyView>
            if let cached = pages[selection] {
                next = cached
                next.rootView = content
            } else {
                next = UIHostingController(rootView: content)
                // SwiftUI's outer viewport already accounts for safe areas.
                next.safeAreaRegions = []
                next.view.backgroundColor = .clear
                pages[selection] = next
            }
            guard activeSelection != selection else { return }

            let isVisible = isViewLoaded && view.window != nil
            if let activeSelection, let previous = pages[activeSelection] {
                previous.willMove(toParent: nil)
                if isVisible { previous.beginAppearanceTransition(false, animated: false) }
                previous.view.removeFromSuperview()
                previous.removeFromParent()
                if isVisible { previous.endAppearanceTransition() }
            }

            activeSelection = selection
            addChild(next)
            next.view.frame = view.bounds
            next.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            if isVisible { next.beginAppearanceTransition(true, animated: false) }
            view.addSubview(next.view)
            next.didMove(toParent: self)
            if isVisible { next.endAppearanceTransition() }
        }
    }
}
