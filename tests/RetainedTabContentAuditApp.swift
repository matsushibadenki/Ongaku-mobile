import SwiftUI
import UIKit

// Compile with audio/RetainedTabContent.swift as a standalone simulator app.
@MainActor private enum Audit {
    static var appearances: [Int: [Int]] = [:]
    static var disappearances: [Int: Int] = [:]
    static var paths: [Int: [Int]] = [:]
}

private struct AuditPage: View {
    let index: Int
    @State private var appearances = 0
    @State private var path: [Int] = []

    var body: some View {
        NavigationStack(path: $path) {
            Text("Page \(index)")
                .navigationDestination(for: Int.self) { Text("Detail \($0)") }
        }
        .onAppear {
            appearances += 1
            Audit.appearances[index, default: []].append(appearances)
            if path.isEmpty { path = [index + 100] }
        }
        .onDisappear { Audit.disappearances[index, default: 0] += 1 }
        .onChange(of: path, initial: true) { _, value in Audit.paths[index] = value }
    }
}

@main @MainActor final class AuditApp: UIResponder, UIApplicationDelegate {
    func application(_ application:UIApplication, configurationForConnecting session:UISceneSession, options:UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration=UISceneConfiguration(name:"Audit",sessionRole:session.role)
        configuration.delegateClass=RetainedTabAuditScene.self;return configuration
    }
}
@objc(RetainedTabAuditScene) @MainActor final class RetainedTabAuditScene: UIResponder, UIWindowSceneDelegate {
    var window:UIWindow?
    private let container=RetainedTabContent<Int,EmptyView>.Container()
    func scene(_ scene:UIScene,willConnectTo session:UISceneSession,options:UIScene.ConnectionOptions) {
        guard let scene=scene as? UIWindowScene else{return}
        let window=UIWindow(windowScene:scene);self.window=window
        window.rootViewController=container
        container.show(0,content:AnyView(AuditPage(index:0)))
        window.makeKeyAndVisible();Task{await run()}
    }

    private func settle() async { try? await Task.sleep(for: .milliseconds(300)) }

    private func run() async {
        await settle()
        let first = container.children.first!
        precondition(Audit.appearances[0] == [1])
        precondition(Audit.paths[0] == [100])
        container.show(1, content: AnyView(AuditPage(index: 1)))
        await settle()
        precondition(container.children.count == 1)
        precondition(Audit.disappearances[0] == 1)
        precondition(Audit.appearances[1] == [1])
        let second = container.children.first!
        container.show(0, content: AnyView(AuditPage(index: 0)))
        await settle()
        precondition(container.children.first === first)
        precondition(Audit.appearances[0] == [1, 2], "SwiftUI state must survive tab changes")
        precondition(Audit.paths[0] == [100], "Navigation path must survive tab changes")
        precondition(Audit.disappearances[1] == 1)
        container.show(0, content: AnyView(AuditPage(index: 0)))
        await settle()
        precondition(Audit.appearances[0] == [1, 2], "Root refresh must not repeat appearance")
        container.show(1, content: AnyView(AuditPage(index: 1)))
        await settle()
        precondition(container.children.first === second)
        precondition(Audit.appearances[1] == [1, 2])
        precondition(Audit.paths[1] == [101])
        func containsTabBar(_ view: UIView) -> Bool {
            view is UITabBar || view.subviews.contains(where: containsTabBar)
        }
        precondition(!containsTabBar(window!), "A content-only container must never create a native tab bar")
        let active=container.children.first!
        var canPrepare=true
        container.requestPrewarm(2,content:AnyView(AuditPage(index:2)),canPrepare:{canPrepare})
        try? await Task.sleep(for:.milliseconds(200));canPrepare=false
        try? await Task.sleep(for:.milliseconds(800))
        precondition(Audit.appearances[2]==nil,"Late readiness must be rechecked")
        canPrepare=true
        container.requestPrewarm(2,content:AnyView(AuditPage(index:2)),canPrepare:{canPrepare})
        try? await Task.sleep(for:.milliseconds(1000))
        precondition(container.children.count==1 && container.children.first === active)
        precondition(Audit.appearances[2]==[1] && Audit.disappearances[2]==1)
        container.show(2,content:AnyView(AuditPage(index:2)))
        await settle()
        precondition(Audit.appearances[2]==[1,2] && Audit.paths[2]==[102])
        container.requestPrewarm(3,content:AnyView(AuditPage(index:3)),canPrepare:{true})
        container.show(0,content:AnyView(AuditPage(index:0)))
        try? await Task.sleep(for:.milliseconds(1000))
        precondition(Audit.appearances[3]==nil,"Navigation must cancel pending preparation")
        container.requestPrewarm(4,content:AnyView(AuditPage(index:4)),canPrepare:{true})
        container.cancelPrewarm()
        try? await Task.sleep(for:.milliseconds(1000))
        precondition(Audit.appearances[4]==nil)
        let report = "PASS: retained hosts, local state, navigation paths, appearance/disappearance, refresh, no native tab bar; idle prewarm, late-playing rejection, active host preservation, warm state reuse, navigation/teardown cancellation"
        try! report.write(to: URL.documentsDirectory.appendingPathComponent("retained-tab-audit.txt"), atomically: true, encoding: .utf8)
    }
}
