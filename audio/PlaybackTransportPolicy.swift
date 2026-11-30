import Foundation

/// UI state is an observation, never a request to stop a recovering player.
nonisolated enum PlaybackTransportPolicy {
    /// Expensive quality/effect work never blocks a ready native transport.
    static func controlsBlocked(nativeReady: Bool, preparing: Bool, initialLibraryLoading: Bool) -> Bool {
        !nativeReady && (preparing || initialLibraryLoading)
    }

    enum SessionRecoveryDisposition: Equatable {
        case ignore, deferUntilForeground, activationFailure, startFailure
    }

    static func sessionRecoveryDisposition(current: Bool, playing: Bool, foreground: Bool,
                                           leaseExpired: Bool, activationFailed: Bool) -> SessionRecoveryDisposition {
        if !current || playing { return .ignore }
        if !foreground && leaseExpired { return .deferUntilForeground }
        return activationFailed ? .activationFailure : .startFailure
    }

    enum InterruptionEvent {
        case began
        case ended
        case explicitPlay
    }

    static func interruptionRemainsActive(after event: InterruptionEvent) -> Bool {
        switch event {
        case .began:
            return true
        case .ended, .explicitPlay:
            // A user request may attempt activation. The OS still arbitrates
            // audio ownership (and may reject activation during a call).
            return false
        }
    }

    static func shouldPublishNowPlaying(systemSource: Bool, force: Bool,
                                        trackChanged: Bool, stateChanged: Bool,
                                        elapsedDelta: Double) -> Bool {
        // Music owns the system player's Now Playing session. Publishing a
        // second app-owned session is not a way to synchronize that player.
        guard !systemSource else { return false }
        return force || trackChanged || stateChanged || abs(elapsedDelta) >= 5
    }

    enum SystemStartupAction: Equatable {
        case wait, play, complete, preparationFailed, timedOut
    }

    static func systemStartupAction(confirmed: Bool, prepared: Bool, preparationFailed: Bool,
                                    playIssued: Bool, deadlineReached: Bool) -> SystemStartupAction {
        // A delayed completion/error must never hide actual confirmed playback.
        if confirmed { return .complete }
        if preparationFailed { return .preparationFailed }
        if deadlineReached { return .timedOut }
        if prepared && !playIssued { return .play }
        return .wait
    }

    static func requiresSystemPlayer(protectedAsset: Bool, hasAssetURL: Bool) -> Bool {
        protectedAsset || !hasAssetURL
    }

    /// Store-backed playback can expose a different library ID. Never fall
    /// back to title/artist or accept an empty/placeholder store ID.
    static func systemItemsMatch(expectedID: UInt64, expectedStoreID: String,
                                 observedID: UInt64, observedStoreID: String) -> Bool {
        if expectedID != 0 && expectedID == observedID { return true }
        return !expectedStoreID.isEmpty && expectedStoreID != "0"
            && expectedStoreID == observedStoreID
    }

    /// MediaPlayer can keep reporting the old item while a new queue is pending.
    /// Observations must not replace the identity of an in-flight user request.
    static func acceptsSystemObservation(systemSource: Bool, starting: Bool,
                                         selectedSongID: UInt64?, observedSongID: UInt64?) -> Bool {
        guard systemSource else { return false }
        return !starting || (selectedSongID != nil && selectedSongID == observedSongID)
    }

    static func systemStartConfirmed(expectedSongID: UInt64?, observedSongID: UInt64?,
                                     playing: Bool, interrupted: Bool, explicitlyPaused: Bool) -> Bool {
        expectedSongID != nil && expectedSongID == observedSongID
            && playing && !interrupted && !explicitlyPaused
    }

    static func mayResume(osRecommended: Bool, otherAudioPlaying: Bool) -> Bool {
        osRecommended || !otherAudioPlaying
    }

    static func isPlaying(nodePlaying: Bool, engineRunning: Bool,
                          interrupted: Bool, explicitlyPaused: Bool) -> Bool {
        nodePlaying && engineRunning && !interrupted && !explicitlyPaused
    }

    static func shouldEnforcePause(explicitlyPaused: Bool, interrupted: Bool,
                                   starting: Bool, recovering: Bool) -> Bool {
        explicitlyPaused && !interrupted && !starting && !recovering
    }

    static func requestIsCurrent(pauseToken: UInt64, currentPauseToken: UInt64,
                                 preparationToken: UInt64, currentPreparationToken: UInt64,
                                 interrupted: Bool, cancelled: Bool) -> Bool {
        pauseToken == currentPauseToken && preparationToken == currentPreparationToken
            && !interrupted && !cancelled
    }
}


/// A suspended/recovering app may clear a transient error before its alert can
/// be presented. Keep persistent failures visible; reject superseded requests.
nonisolated struct PlaybackErrorPresentationRequest: Hashable {
    let message: String?
    let isActive: Bool

    func shouldPresent(currentMessage: String?, isActive: Bool, cancelled: Bool) -> Bool {
        self.isActive && isActive && !cancelled && message != nil && message == currentMessage
    }
}

/// One preparation attempt per observed track/selection generation. Repeated
/// Music notifications must not restart failed exports; explicit retry and
/// cancelled work reset the gate, while automatic queue advancement gets a new key.
nonisolated struct SystemAssetRecoveryGate {
    private var attempt: (songID: UInt64, generation: UInt64)?

    mutating func begin(songID: UInt64, generation: UInt64) -> Bool {
        if let attempt, attempt.songID == songID, attempt.generation == generation { return false }
        attempt = (songID, generation)
        return true
    }

    mutating func reset() { attempt = nil }
}

/// Music can clear its item or rewind its clock before delivering the stop notification.
nonisolated struct SystemTrackEndObservation {
    private var songID: UInt64?
    private var position: TimeInterval = 0
    private var duration: TimeInterval = 0

    mutating func observePlayback(songID: UInt64, position: TimeInterval, duration: TimeInterval) {
        guard position.isFinite, position >= 0, duration.isFinite, duration > 0 else {
            reset()
            return
        }
        self.songID = songID
        self.position = position
        self.duration = duration
    }

    mutating func reset() { self = Self() }

    mutating func consume(selectedID: UInt64, observedID: UInt64?, position: TimeInterval, stopped: Bool) -> Bool {
        guard selectedID == songID, observedID == nil || observedID == selectedID else { return false }
        let ended: Bool
        if observedID != nil, position.isFinite, position > 0 {
            // A remote pause close to the end is still a pause.
            let tolerance = stopped ? min(0.5, duration * 0.1) : 0
            ended = position >= duration - tolerance
        } else {
            // Use the last *playing* sample only when Music discarded its clock.
            ended = (stopped || observedID == nil) && self.position > 0
                && self.position >= duration - min(0.5, duration * 0.1)
        }
        guard ended else { return false }
        reset()
        return true
    }
}

/// Detect a frozen source clock even while the output graph renders silence.
/// No RMS/silence or wall-clock estimate is used to declare a track complete.
nonisolated struct PlaybackProgressWatchdog {
    private var generation: UInt64?
    private var position = 0.0
    private var progressedAt = 0.0
    private var observedAt = 0.0
    private var reported = false

    mutating func reset() { self = Self() }

    mutating func observe(generation: UInt64, position: TimeInterval,
                          expectedToProgress: Bool, now: TimeInterval) -> Bool {
        guard expectedToProgress, position.isFinite, now.isFinite else {
            reset()
            return false
        }
        // A suspended app or busy main queue has not observed a continuous
        // source stall. Start a fresh window when polling itself was delayed.
        if self.generation != generation || now < observedAt || now - observedAt > 1
            || abs(position - self.position) >= 0.005 {
            self.generation = generation
            self.position = position
            progressedAt = now
            reported = false
        }
        observedAt = now
        guard !reported, now - progressedAt >= 2 else { return false }
        reported = true
        return true
    }
}
