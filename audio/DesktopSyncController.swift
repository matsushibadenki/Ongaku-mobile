@preconcurrency import MultipeerConnectivity
import Combine
import Foundation
import UIKit

nonisolated struct DesktopPairingRequest: Identifiable, Equatable, Sendable {
    var id: UUID
    var deviceName: String
    var pairingCode: String
}

nonisolated enum DiscoveryRetryFeedback: Equatable, Sendable {
    case restarting
    case ready
}

final class DesktopSyncController: NSObject, ObservableObject, @unchecked Sendable {
    nonisolated static let overlayReceiptHistoryDefaultsKey = "sync.overlayReceiptHistory.v1"
    @Published private(set) var connectionState: DeviceSyncConnectionState = .disconnected
    @Published private(set) var localItems: [DeviceSyncItem] = []
    @Published private(set) var remoteItems: [DeviceSyncItem] = []
    @Published private(set) var transfers: [DeviceTransferState] = []
    @Published private(set) var discoveryRetryFeedback: DiscoveryRetryFeedback?
    @Published private(set) var latestOverlayReceipt: DeviceSyncOverlayReceipt?
    @Published private(set) var overlayReceiptHistory: [DeviceSyncOverlayReceipt] = []
    @Published var pairingRequest: DesktopPairingRequest?

    var onLibraryChanged: (() -> Void)?
    var overlayProvider: (() -> [DeviceSyncTrackOverlay])?
    var playlistOverlayProvider: (() -> [DeviceSyncPlaylistOverlay])?
    var onReceivedOverlays: (([DeviceSyncTrackOverlay]) -> Void)?
    var onReceivedPlaylistOverlays: (([DeviceSyncPlaylistOverlay]) -> Void)?
    let pairingCode = String(format: "%06d", Int.random(in: 0 ... 999_999))

    private let peerID = MCPeerID(displayName: UIDevice.current.name)
    private lazy var session = MCSession(
        peer: peerID,
        securityIdentity: nil,
        encryptionPreference: .required
    )
    private lazy var advertiser = MCNearbyServiceAdvertiser(
        peer: peerID,
        discoveryInfo: ["code": pairingCode],
        serviceType: DeviceSyncService.serviceType
    )
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var transferObservations: [UUID: NSKeyValueObservation] = [:]
    private var incomingTail: Task<Void, Never>?
    private var libraryRevision = 0
    private var refreshGeneration = 0
    @MainActor private var refreshTask: Task<Void, Never>?
    private var resourceReceipts: [DeviceResourceReceipt] = []
    private var libraryNotification: DispatchWorkItem?
    private let lock = NSLock()
    @MainActor private var urlsByHash: [String: URL] = [:]
    private var pendingResources: [UUID: DeviceSyncResourceAnnouncement] = [:]
    private var invitationHandlers: [UUID: (Bool, MCSession?) -> Void] = [:]
    private var isAdvertising = false
    private var discoveryFeedbackWorkItem: DispatchWorkItem?
    private var pairingTimeoutWorkItem: DispatchWorkItem?
    private var isStarted = false

    // Initialize once per process, before any receive callback can stage a file.
    nonisolated private static let incomingStagingDirectory: Result<URL, Error> = Result {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("OngakuSyncIncoming", isDirectory: true)
        do {
            try manager.removeItem(at: directory)
        } catch CocoaError.fileNoSuchFile {
            // A fresh install has no abandoned staging directory.
        }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    override init() {
        super.init()
        session.delegate = self
        advertiser.delegate = self
        if let data = UserDefaults.standard.data(forKey: Self.overlayReceiptHistoryDefaultsKey),
           let history = try? decoder.decode([DeviceSyncOverlayReceipt].self, from: data) {
            overlayReceiptHistory = history
            latestOverlayReceipt = history.first
        }
    }

    deinit {
        discoveryFeedbackWorkItem?.cancel()
        pairingTimeoutWorkItem?.cancel()
        advertiser.stopAdvertisingPeer()
        session.disconnect()
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        connectionState = .searching
        beginAdvertising()
    }

    func stop() {
        isStarted = false
        discoveryFeedbackWorkItem?.cancel()
        discoveryFeedbackWorkItem = nil
        discoveryRetryFeedback = nil
        pairingTimeoutWorkItem?.cancel()
        pairingTimeoutWorkItem = nil
        let handlers = lock.withLock { () -> [(Bool, MCSession?) -> Void] in
            let values = Array(invitationHandlers.values)
            invitationHandlers.removeAll()
            return values
        }
        handlers.forEach { $0(false, nil) }
        pairingRequest = nil
        advertiser.stopAdvertisingPeer()
        isAdvertising = false
        session.disconnect()
        connectionState = .disconnected
        remoteItems = []
    }

    // SwiftUI may dismiss the presentation before invoking its button action.
    // Dismissal must not consume the invitation's one-shot response handler.
    func dismissPairingPresentation(_ request: DesktopPairingRequest) {
        guard pairingRequest?.id == request.id else { return }
        pairingRequest = nil
    }

    func acceptPairing(_ request: DesktopPairingRequest) {
        guard let handler = lock.withLock({ invitationHandlers.removeValue(forKey: request.id) }) else {
            PlaybackDebugLogger.event("sync.pairing.accept_ignored request=\(request.id)")
            return
        }
        pairingTimeoutWorkItem?.cancel()
        pairingTimeoutWorkItem = nil
        if pairingRequest?.id == request.id { pairingRequest = nil }
        connectionState = .connecting(request.deviceName)
        PlaybackDebugLogger.event("sync.pairing.accepted request=\(request.id)")
        let timeout = DispatchWorkItem { [weak self] in self?.expireAcceptedPairing() }
        pairingTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + DeviceSyncService.connectionAttemptTimeout, execute: timeout)
        handler(true, session)
    }

    private func expireAcceptedPairing() {
        guard case .connecting = connectionState, session.connectedPeers.isEmpty else { return }
        pairingTimeoutWorkItem = nil
        PlaybackDebugLogger.event("sync.pairing.handshake_timeout")
        session.disconnect()
        beginAdvertising()
        connectionState = .failed(L10n.tr("sync.error.handshake_timeout"))
    }

    func declinePairing(_ request: DesktopPairingRequest) {
        guard let handler = lock.withLock({ invitationHandlers.removeValue(forKey: request.id) }) else { return }
        pairingTimeoutWorkItem?.cancel()
        pairingTimeoutWorkItem = nil
        if pairingRequest?.id == request.id { pairingRequest = nil }
        PlaybackDebugLogger.event("sync.pairing.declined request=\(request.id)")
        handler(false, nil)
        if isStarted { beginAdvertising() }
    }

    private func expirePairingRequest(_ requestID: UUID) {
        guard let handler = lock.withLock({ invitationHandlers.removeValue(forKey: requestID) }) else { return }
        pairingTimeoutWorkItem?.cancel()
        pairingTimeoutWorkItem = nil
        if pairingRequest?.id == requestID { pairingRequest = nil }
        handler(false, nil)
        PlaybackDebugLogger.event("sync.pairing.expired request=\(requestID)")
        if isStarted { beginAdvertising() }
        connectionState = .failed(L10n.tr("sync.error.pairing_expired"))
    }

    private func registerPairingInvitation(_ request: DesktopPairingRequest,
                                          handler: @escaping (Bool, MCSession?) -> Void) {
        guard isStarted, session.connectedPeers.isEmpty, lock.withLock({ invitationHandlers.isEmpty }) else {
            handler(false, nil)
            return
        }
        if case .connecting = connectionState {
            handler(false, nil)
            return
        }
        lock.withLock { invitationHandlers[request.id] = handler }
        pairingRequest = request
        PlaybackDebugLogger.event("sync.pairing.received request=\(request.id)")
        let timeout = DispatchWorkItem { [weak self] in self?.expirePairingRequest(request.id) }
        pairingTimeoutWorkItem?.cancel()
        pairingTimeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + DeviceSyncService.pairingDecisionTimeout, execute: timeout)
    }

    func disconnect() {
        session.disconnect()
        remoteItems = []
        connectionState = isStarted ? .searching : .disconnected
        if isStarted { beginAdvertising() }
    }

    func sendOverlayReceipt(_ receipt: DeviceSyncOverlayReceipt) {
        storeOverlayReceipt(receipt)
        send(.overlayReceipt(receipt))
    }

    private func storeOverlayReceipt(_ receipt: DeviceSyncOverlayReceipt) {
        latestOverlayReceipt = receipt
        overlayReceiptHistory.removeAll { $0.id == receipt.id }
        overlayReceiptHistory.insert(receipt, at: 0)
        overlayReceiptHistory = Array(overlayReceiptHistory.prefix(50))
        guard let data = try? encoder.encode(overlayReceiptHistory) else { return }
        UserDefaults.standard.set(data, forKey: Self.overlayReceiptHistoryDefaultsKey)
    }

    func resumeDiscovery() {
        guard isStarted, session.connectedPeers.isEmpty,
              lock.withLock({ invitationHandlers.isEmpty }) else { return }
        if case .connecting = connectionState { return }
        beginAdvertising()
    }

    func retryDiscovery() {
        guard discoveryRetryFeedback != .restarting, session.connectedPeers.isEmpty,
              lock.withLock({ invitationHandlers.isEmpty }) else { return }
        if case .connecting = connectionState { return }
        advertiser.stopAdvertisingPeer()
        isAdvertising = false
        advertiser.delegate = nil
        advertiser = MCNearbyServiceAdvertiser(peer: peerID,
            discoveryInfo: ["code": pairingCode, "reconnectRequest": UUID().uuidString],
            serviceType: DeviceSyncService.serviceType)
        advertiser.delegate = self
        discoveryFeedbackWorkItem?.cancel()
        discoveryRetryFeedback = .restarting

        if isStarted {
            connectionState = .searching
            beginAdvertising()
        } else {
            start()
        }

        let readyWorkItem = DispatchWorkItem { [weak self] in
            guard let self, session.connectedPeers.isEmpty else { return }
            discoveryRetryFeedback = .ready
            let dismissWorkItem = DispatchWorkItem { [weak self] in
                self?.discoveryRetryFeedback = nil
                self?.discoveryFeedbackWorkItem = nil
            }
            discoveryFeedbackWorkItem = dismissWorkItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: dismissWorkItem)
        }
        discoveryFeedbackWorkItem = readyWorkItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: readyWorkItem)
    }

    @MainActor
    func refreshLocalLibrary() async {
        refreshGeneration += 1
        let generation = refreshGeneration
        let revision = libraryRevision
        refreshTask?.cancel()
        let task = Task { [weak self] in
            let tracks = await LocalMediaManager.shared.scanLocalFiles()
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .utility) {
                Self.makeSyncLibrary(from: tracks)
            }
            let built = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, !Task.isCancelled,
                  generation == refreshGeneration, revision == libraryRevision else { return }
            urlsByHash = built.urlsByHash
            localItems = built.items
            sendManifestIfConnected()
        }
        refreshTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        if generation == refreshGeneration { refreshTask = nil }
    }

    @MainActor
    func uploadToMac(_ item: DeviceSyncItem) {
        sendLocalItem(item.id, direction: .phoneToMac)
    }

    func downloadFromMac(_ item: DeviceSyncItem) {
        send(.requestItem(item.id))
    }

    @MainActor
    func hasLocalCopy(of item: DeviceSyncItem) -> Bool {
        urlsByHash[item.sha256] != nil
    }

    private func beginAdvertising() {
        guard isStarted, !isAdvertising, session.connectedPeers.isEmpty,
              lock.withLock({ invitationHandlers.isEmpty }) else { return }
        // Keep the advertised endpoint stable while the Mac uses its discovery result.
        isAdvertising = true
        advertiser.startAdvertisingPeer()
    }

    private func sendManifestIfConnected() {
        guard !session.connectedPeers.isEmpty else { return }
        send(.manifest(DeviceSyncManifest(
            deviceName: peerID.displayName,
            generatedAt: .now,
            items: localItems,
            storage: Self.deviceStorageInfo(),
            overlays: overlayProvider?(),
            playlistOverlays: playlistOverlayProvider?(),
            supportsChunkTransfer: false,
            supportsResourceReceipts: true,
            resourceReceipts: resourceReceipts
        )))
    }

    nonisolated private static func deviceStorageInfo() -> DeviceStorageInfo? {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let values = try? documents.resourceValues(forKeys: [
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]), let total = values.volumeTotalCapacity else { return nil }
        let available = values.volumeAvailableCapacityForImportantUsage
            ?? values.volumeAvailableCapacity.map(Int64.init)
            ?? 0
        return DeviceStorageInfo(totalBytes: Int64(total), availableBytes: available)
    }

    private func send(_ message: DeviceSyncMessage) {
        guard !session.connectedPeers.isEmpty else { return }
        do {
            try session.send(
                encoder.encode(message),
                toPeers: session.connectedPeers,
                with: .reliable
            )
        } catch {
            publishFailure(error.localizedDescription)
        }
    }

    @MainActor
    private func sendLocalItem(_ id: UUID, direction: DeviceSyncDirection) {
        guard let item = localItems.first(where: { $0.id == id }),
              let url = urlsByHash[item.sha256],
              let peer = session.connectedPeers.first else { return }

        let transferID = UUID()
        updateTransfer(DeviceTransferState(
            id: transferID,
            item: item,
            direction: direction,
            phase: .preparing
        ))
        send(.resource(DeviceSyncResourceAnnouncement(
            transferID: transferID,
            direction: direction,
            item: item
        )))
        updateTransfer(id: transferID, phase: .transferring)
        let progress = session.sendResource(at: url, withName: transferID.uuidString, toPeer: peer) { [weak self] error in
            self?.updateTransfer(
                id: transferID,
                phase: error.map { .failed($0.localizedDescription) } ?? .completed
            )
        }
        if let progress { observe(progress, transferID: transferID) }
    }

    private func observe(_ progress: Progress, transferID: UUID) {
        let observation = progress.observe(\.fractionCompleted, options: [.initial, .new]) { [weak self] value, _ in
            let fraction = value.fractionCompleted
            DispatchQueue.main.async {
                guard let self, let index = self.transfers.firstIndex(where: { $0.id == transferID }),
                      self.transfers[index].phase == .transferring, fraction.isFinite else { return }
                let clamped = min(1, max(0, fraction))
                let previous = self.transfers[index].fractionCompleted
                guard (clamped * 100).rounded() > (previous * 100).rounded() else { return }
                self.transfers[index].fractionCompleted = clamped
            }
        }
        lock.withLock { transferObservations[transferID] = observation }
    }

    private func handle(_ message: DeviceSyncMessage) {
        switch message {
        case .manifest(let manifest):
            DispatchQueue.main.async { [weak self] in
                self?.remoteItems = manifest.items
                if let overlays = manifest.overlays, !overlays.isEmpty {
                    self?.onReceivedOverlays?(overlays)
                }
                if let playlists = manifest.playlistOverlays, !playlists.isEmpty {
                    self?.onReceivedPlaylistOverlays?(playlists)
                }
            }
        case .requestItem(let id):
            DispatchQueue.main.async { [weak self] in self?.sendLocalItem(id, direction: .phoneToMac) }
        case .resource(let announcement):
            PlaybackDebugLogger.event("sync.transfer.announced id=\(announcement.transferID)")
            lock.withLock { pendingResources[announcement.transferID] = announcement }
            updateTransfer(DeviceTransferState(
                id: announcement.transferID,
                item: announcement.item,
                direction: announcement.direction,
                phase: .transferring
            ))
        case .overlayReceipt(let receipt):
            DispatchQueue.main.async { [weak self] in
                self?.storeOverlayReceipt(receipt)
            }
        case .error(let message):
            publishFailure(message)
        }
    }

    // Match the reserve used by the Mac chunk receiver.
    nonisolated static func canReceiveResource(fileSize: Int64, received: Int64, available: Int64?) -> Bool {
        guard fileSize > 0 else { return false }
        guard let available, available >= 0 else { return true }
        let remaining = fileSize - min(fileSize, max(0, received))
        let reserve: Int64 = 256 * 1_024 * 1_024
        return remaining <= max(0, available - reserve)
    }

    private func finishReceivedResource(name: String, temporaryURL: URL?, error: Error?) {
        guard let id = UUID(uuidString: name),
              let announcement = lock.withLock({ pendingResources.removeValue(forKey: id) }) else { return }
        if let error { finishImport(announcement, error: error); return }
        guard let temporaryURL else {
            finishImport(announcement, error: CocoaError(.fileReadNoSuchFile)); return
        }
        // MCSession owns its temporary URL only for this delegate callback.
        let staged: URL
        do {
            staged = try Self.incomingStagingDirectory.get().appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(URL(fileURLWithPath: announcement.item.fileName).pathExtension)
            try FileManager.default.moveItem(at: temporaryURL, to: staged)
        }
        catch { finishImport(announcement, error: error); return }
        updateTransfer(id: id, phase: .verifying)
        lock.withLock {
            let previous = incomingTail
            incomingTail = Task.detached(priority: .utility) { [weak self] in
                await previous?.value
                defer { try? FileManager.default.removeItem(at: staged) }
                guard let self else { return }
                do {
                    guard try DeviceSyncFileIntegrity.verified(staged, matches: announcement.item),
                          LocalMediaManager.supportedAudioExtensions.contains(staged.pathExtension.lowercased()) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let metadata = try await LocalMediaMetadataReader.read(staged)
                    guard metadata.duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
                    let existingURL = await MainActor.run {
                        self.urlsByHash[announcement.item.sha256]
                    }
                    let destination: URL
                    if let existingURL, FileManager.default.fileExists(atPath: existingURL.path),
                       try DeviceSyncFileIntegrity.verified(existingURL, matches: announcement.item) {
                        destination = existingURL
                        if existingURL.deletingLastPathComponent().standardizedFileURL == Self.managedLibraryDirectory.standardizedFileURL {
                            try SyncedTrackMetadata.save(announcement.item, verifiedFile: existingURL, destination: existingURL)
                        }
                    } else {
                        destination = try Self.uniqueLibraryDestination(for: announcement.item.fileName)
                        // Same-volume rename publishes the complete verified file atomically.
                        try SyncedTrackMetadata.save(announcement.item, verifiedFile: staged, destination: destination)
                        do {
                            try FileManager.default.moveItem(at: staged, to: destination)
                        } catch {
                            SyncedTrackMetadata.remove(for: destination)
                            throw error
                        }
                    }
                    await MainActor.run {
                        var item = announcement.item
                        item.id = DeviceSyncFileIntegrity.stableID(forSHA256: item.sha256)
                        item.fileName = destination.lastPathComponent
                        // Preserve the sender's display metadata; staging URLs must not
                        // become fallback titles/albums for untagged audio.
                        self.libraryRevision += 1
                        self.urlsByHash[item.sha256] = destination
                        self.localItems.removeAll { $0.sha256 == item.sha256 }
                        self.localItems.append(item)
                        self.localItems.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                        self.finishImport(announcement, error: nil)
                    }
                } catch {
                    await MainActor.run { self.finishImport(announcement, error: error) }
                }
            }
        }
    }

    private func finishImport(_ announcement: DeviceSyncResourceAnnouncement, error: Error?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let receipt = DeviceResourceReceipt(transferID: announcement.transferID,
                                                sha256: announcement.item.sha256,
                                                error: error?.localizedDescription)
            PlaybackDebugLogger.event("sync.transfer.import_finished success=\(error == nil)")
            self.resourceReceipts.removeAll { $0.transferID == receipt.transferID }
            self.resourceReceipts.append(receipt)
            self.resourceReceipts = Array(self.resourceReceipts.suffix(64))
            self.updateTransfer(id: receipt.transferID,
                                phase: error.map { .failed($0.localizedDescription) } ?? .completed)
            self.sendManifestIfConnected()
            if error == nil {
                self.libraryNotification?.cancel()
                let notification = DispatchWorkItem { [weak self] in self?.onLibraryChanged?() }
                self.libraryNotification = notification
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: notification)
            }
        }
    }

    private func updateTransfer(_ state: DeviceTransferState) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let index = transfers.firstIndex(where: { $0.id == state.id }) {
                transfers[index] = state
            } else {
                transfers.insert(state, at: 0)
            }
        }
    }

    private func updateTransfer(id: UUID, phase: DeviceTransferState.Phase) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let index = transfers.firstIndex(where: { $0.id == id }) else { return }
            transfers[index].phase = phase
            if phase != .transferring && phase != .preparing {
                self.lock.withLock { self.transferObservations.removeValue(forKey: id) }?.invalidate()
            }
            if phase == .completed { transfers[index].fractionCompleted = 1 }
        }
    }

    private func publishFailure(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.connectionState = .failed(message)
        }
    }

    nonisolated private static func makeSyncLibrary(
        from tracks: [LocalTrackMetadata]
    ) -> (items: [DeviceSyncItem], urlsByHash: [String: URL]) {
        var items: [DeviceSyncItem] = []
        var urlsByHash: [String: URL] = [:]

        for track in tracks {
            guard !Task.isCancelled else { break }
            do {
                let digest = try DeviceSyncFileIntegrity.sha256(of: track.url) { try Task.checkCancellation() }
                guard urlsByHash[digest] == nil else { continue }
                let values = try track.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let item = DeviceSyncItem(
                    id: DeviceSyncFileIntegrity.stableID(forSHA256: digest),
                    title: track.title,
                    artist: track.artist,
                    album: track.album,
                    fileName: track.url.lastPathComponent,
                    fileSize: Int64(values.fileSize ?? 0),
                    sha256: digest,
                    modifiedAt: values.contentModificationDate ?? .now
                )
                items.append(item)
                urlsByHash[digest] = track.url
            } catch {
                continue
            }
        }

        items.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return (items, urlsByHash)
    }

    nonisolated private static var managedLibraryDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ongaku", isDirectory: true)
    }

    nonisolated private static func uniqueLibraryDestination(for fileName: String) throws -> URL {
        let directory = managedLibraryDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        let source = URL(fileURLWithPath: safeName)
        let stem = source.deletingPathExtension().lastPathComponent
        let ext = source.pathExtension
        var candidate = directory.appendingPathComponent(safeName)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let nextName = ext.isEmpty ? "\(stem) \(counter)" : "\(stem) \(counter).\(ext)"
            candidate = directory.appendingPathComponent(nextName)
            counter += 1
        }
        return candidate
    }
}

extension DesktopSyncController: MCNearbyServiceAdvertiserDelegate {
    func advertiser(
        _ advertiser: MCNearbyServiceAdvertiser,
        didReceiveInvitationFromPeer peerID: MCPeerID,
        withContext context: Data?,
        invitationHandler: @escaping (Bool, MCSession?) -> Void
    ) {
        let requestID = UUID()
        let receivedCode = context
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }?["pairingCode"]
            ?? pairingCode
        DispatchQueue.main.async { [weak self] in
            guard let self, advertiser === self.advertiser else {
                PlaybackDebugLogger.event("sync.pairing.stale_advertiser")
                invitationHandler(false, nil)
                return
            }
            PlaybackDebugLogger.event("sync.pairing.invitation_delivered request=\(requestID)")
            self.registerPairingInvitation(
                DesktopPairingRequest(id: requestID, deviceName: peerID.displayName, pairingCode: receivedCode),
                handler: invitationHandler
            )
        }
    }

    func advertiser(_ advertiser: MCNearbyServiceAdvertiser, didNotStartAdvertisingPeer error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, advertiser === self.advertiser, isStarted else { return }
            isAdvertising = false
            connectionState = .failed(error.localizedDescription)
        }
    }
}

extension DesktopSyncController: MCSessionDelegate {
    func session(_ session: MCSession, peer peerID: MCPeerID, didChange state: MCSessionState) {
        let name = peerID.displayName
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            PlaybackDebugLogger.event("sync.session.state state=\(state.rawValue) connectedPeers=\(session.connectedPeers.count)")
            switch state {
            case .notConnected:
                let observations = self.lock.withLock {
                    let values = Array(self.transferObservations.values)
                    self.transferObservations.removeAll()
                    self.pendingResources.removeAll()
                    return values
                }
                observations.forEach { $0.invalidate() }
                for index in transfers.indices {
                    if transfers[index].phase == .transferring || transfers[index].phase == .preparing {
                        transfers[index].phase = .failed(L10n.tr("sync.failed"))
                    }
                }
                connectionState = isStarted ? .searching : .disconnected
                remoteItems = []
                if isStarted { beginAdvertising() }
            case .connecting:
                connectionState = .connecting(name)
            case .connected:
                pairingTimeoutWorkItem?.cancel()
                pairingTimeoutWorkItem = nil
                discoveryFeedbackWorkItem?.cancel()
                discoveryFeedbackWorkItem = nil
                discoveryRetryFeedback = nil
                connectionState = .connected(name)
                sendManifestIfConnected()
            @unknown default:
                connectionState = .failed(L10n.tr("sync.error.unknown_state"))
            }
        }
    }

    func session(_ session: MCSession, didReceive data: Data, fromPeer peerID: MCPeerID) {
        do {
            handle(try decoder.decode(DeviceSyncMessage.self, from: data))
        } catch {
            publishFailure(error.localizedDescription)
        }
    }

    func session(
        _ session: MCSession,
        didStartReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        with progress: Progress
    ) {
        guard let id = UUID(uuidString: resourceName),
              let announcement = lock.withLock({ pendingResources[id] }) else { return }
        let available = try? FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        PlaybackDebugLogger.event("sync.transfer.resource_started id=\(id)")
        let size = announcement.item.fileSize
        guard Self.canReceiveResource(fileSize: size, received: progress.completedUnitCount,
                                      available: available.map(Int64.init)) else {
            // Consume the announcement before cancel triggers the finish callback.
            guard lock.withLock({ pendingResources.removeValue(forKey: id) }) != nil else { return }
            progress.cancel()
            finishImport(announcement, error: CocoaError(size > 0 ? .fileWriteOutOfSpace : .fileReadCorruptFile))
            return
        }
        observe(progress, transferID: id)
    }

    func session(
        _ session: MCSession,
        didFinishReceivingResourceWithName resourceName: String,
        fromPeer peerID: MCPeerID,
        at localURL: URL?,
        withError error: Error?
    ) {
        finishReceivedResource(name: resourceName, temporaryURL: localURL, error: error)
    }

    func session(
        _ session: MCSession,
        didReceive stream: InputStream,
        withName streamName: String,
        fromPeer peerID: MCPeerID
    ) {}
}

nonisolated private extension NSLock {
    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
