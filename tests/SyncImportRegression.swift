import Foundation
import MultipeerConnectivity

// Only platform UI and media parsing are substituted; transfer, integrity,
// staging, serialization, indexing and receipts use the production controller.
struct SystemSong { var title: String; var artist: String; var album: String; var duration: Double }
enum UIDevice { static let current = Device(); struct Device { var name: String { "Regression" } } }
enum L10n { static func tr(_ key: String, _ values: Any...) -> String { key } }
enum PlaybackDebugLogger { static func event(_ value: String) {} }
struct LocalTrackMetadata: Sendable {
    var url: URL; var title: String; var artist: String; var album: String
}
final class LocalMediaManager: @unchecked Sendable {
    static let shared = LocalMediaManager()
    static let supportedAudioExtensions: Set<String> = ["m4a"]
    func scanLocalFiles() async -> [LocalTrackMetadata] {
        try? await Task.sleep(for: .milliseconds(250))
        return []
    }
}
enum LocalMediaMetadataReader {
    struct Metadata { var duration = 1.0; var title = "Fixture"; var artist = "Artist"; var album = "Album" }
    static func read(_ url: URL) async throws -> Metadata {
        try await Task.sleep(for: .milliseconds(50))
        if try Data(contentsOf: url).first == 0 { throw CocoaError(.fileReadCorruptFile) }
        return Metadata()
    }
}
@main struct SyncImportRegression {
    @MainActor static func main() async throws {
        let reserve: Int64 = 256 * 1_024 * 1_024
        precondition(DesktopSyncController.canReceiveResource(fileSize: 100, received: 10, available: reserve + 90))
        precondition(!DesktopSyncController.canReceiveResource(fileSize: 100, received: 10, available: reserve + 89))
        precondition(!DesktopSyncController.canReceiveResource(fileSize: 0, received: 0, available: nil))
        precondition(DesktopSyncController.canReceiveResource(fileSize: 100, received: 0, available: nil))
        let controller = DesktopSyncController()
        let peer = MCPeerID(displayName: "Regression Mac")
        let session = MCSession(peer: peer, securityIdentity: nil, encryptionPreference: .required)
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SYNC_TEST_ROOT"]!)
        let staging = root.appendingPathComponent("OngakuSyncIncoming", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let abandoned = staging.appendingPathComponent("interrupted.m4a")
        try Data([0]).write(to: abandoned)
        func receive(_ bytes: Data, title: String = "song.m4a", corrupt: Bool = false) throws -> UUID {
            let file = root.appendingPathComponent(UUID().uuidString + ".m4a")
            try bytes.write(to: file)
            let item = DeviceSyncItem(id: UUID(), title: title, artist: "Mac Artist", album: "Mac Album", fileName: title,
                fileSize: Int64(bytes.count), sha256: corrupt ? "invalid" : try DeviceSyncFileIntegrity.sha256(of: file), modifiedAt: .now)
            let id = UUID()
            let announcement = DeviceSyncResourceAnnouncement(transferID: id, direction: .macToPhone, item: item)
            controller.session(session, didReceive: try JSONEncoder().encode(DeviceSyncMessage.resource(announcement)), fromPeer: peer)
            controller.session(session, didFinishReceivingResourceWithName: id.uuidString, fromPeer: peer, at: file, withError: nil)
            return id
        }
        // A stale full refresh must not erase an incrementally committed item.
        let refresh = Task { await controller.refreshLocalLibrary() }
        try await Task.sleep(for: .milliseconds(10))
        let first = try receive(Data([1,2,3]))
        let duplicate = try receive(Data([1,2,3]))
        let unreadable = try receive(Data([0,2,3]))
        let corrupt = try receive(Data([8,2,3]), corrupt: true)
        let unsupported = try receive(Data([1,9,9]), title: "song.exe")
        await refresh.value
        for _ in 0..<100 {
            if controller.transfers.count == 5 && controller.transfers.allSatisfy({
                switch $0.phase { case .completed, .failed: true; default: false }
            }) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        func state(_ id: UUID) -> DeviceTransferState.Phase? { controller.transfers.first { $0.id == id }?.phase }
        precondition(state(first) == .completed && state(duplicate) == .completed)
        for id in [unreadable, corrupt, unsupported] {
            guard case .failed = state(id) else { fatalError("Invalid import must fail") }
        }
        precondition(controller.localItems.count == 1, "Duplicate/stale refresh damaged index")
        let committed = controller.localItems[0]
        precondition(controller.hasLocalCopy(of: committed))
        let cancelledRefresh = Task { await controller.refreshLocalLibrary() }
        cancelledRefresh.cancel()
        await cancelledRefresh.value
        precondition(controller.localItems == [committed] && controller.hasLocalCopy(of: committed),
                     "Cancelled scan replaced the committed library")
        let files = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("Ongaku"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        precondition(files.count == 1, "Duplicate/invalid files published")
        let stored = try Data(contentsOf: files[0])
        precondition(stored == Data([1,2,3]))
        let synced = SyncedTrackMetadata.load(for: files[0])
        precondition(synced?.artist == "Mac Artist" && synced?.album == "Mac Album")
        let stagingFiles = try FileManager.default.contentsOfDirectory(atPath: staging.path)
        precondition(stagingFiles.isEmpty, "Abandoned and processed staging files must be reclaimed")
        let receipts = controller.regressionReceipts
        precondition(receipts.count == 5)
        precondition(receipts.filter { $0.error == nil }.count == 2)
        // The path can be edited between a library scan and a duplicate transfer.
        let edited = Data([4, 5, 6])
        try edited.write(to: files[0])
        let replacement = try receive(stored)
        for _ in 0..<100 {
            if state(replacement) == .completed { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(state(replacement) == .completed)
        let preserved = try Data(contentsOf: files[0])
        precondition(preserved == edited)
        let restored = root.appendingPathComponent("Ongaku").appendingPathComponent(controller.localItems[0].fileName)
        let restoredBytes = try Data(contentsOf: restored)
        precondition(restoredBytes == stored && restored != files[0])
        print("PASS: duplicate serialization, stale refresh, incremental index, corrupt hash, unreadable media, unsupported extension, commit receipts, cancelled refresh, stale destination (9 groups)")
    }
}
