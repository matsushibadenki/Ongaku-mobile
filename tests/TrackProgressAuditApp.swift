import SwiftUI
import AVFoundation
import MediaPlayer

@main struct TrackProgressAuditApp: App {
    var body: some Scene { WindowGroup { Text("Track progress audit").task { await run() } } }
    @MainActor private func run() async {
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let report = root.appendingPathComponent("native-first-result.txt")
        var lines: [String] = []
        func log(_ text: String) { lines.append(text); try? lines.joined(separator: "\n").write(to: report, atomically: true, encoding: .utf8) }
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: message, code: 1) }
        }
        func wait(_ message: String, until condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while !condition() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            try require(condition(), message)
        }
        do {
            if CommandLine.arguments.contains("--verify-queue-restore") {
                let vm = AudioPlayerViewModel()
                let saved = try JSONDecoder().decode(PlaybackSnapshot.self,
                    from: Data(contentsOf: root.appendingPathComponent("queue-fixture.json")))
                vm.scanLocalLibrary()
                try await wait("saved local selection did not restore after relaunch") {
                    vm.selectedSystemSongID == saved.selectedSongID && vm.supportsRealtimeEffects && vm.canGoToPreviousTrack
                }
                let queue = saved.resolvedQueue(in: vm.systemSongs)
                try require(queue?.index == 1 && queue?.songs.count == 2, "wrong surviving queue")
                try require(!vm.isPlaying, "restoration unexpectedly started playback")
                log("PASS: relaunch and rescan restore the selected local track after an earlier file disappears")
                log("COMPLETE")
                return
            }
            let vm = AudioPlayerViewModel()
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
            let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100 * 3)!
            pcm.frameLength = pcm.frameCapacity
            for channel in 0..<2 { for frame in 0..<Int(pcm.frameLength) {
                pcm.floatChannelData![channel][frame] = Float(sin(Double(frame) * 0.03)) * 0.001
            } }
            var songs: [SystemSong] = []
            let seeding = CommandLine.arguments.contains("--seed-queue-restore")
            for index in 1...(seeding ? 3 : 2) {
                let url = root.appendingPathComponent("track-progress-\(index).caf")
                do { let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: pcm) }
                songs.append(SystemSong(id: UInt64(index), title: "Audit \(index)", artist: "Audit", album: "Audit",
                    artistID: nil, albumID: nil, discNumber: nil, trackNumber: index, duration: 3, url: url))
            }
            if seeding {
                let directory = LocalMediaManager.shared.libraryDirectoryURL
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                for song in songs {
                    let destination = directory.appendingPathComponent(song.url!.lastPathComponent)
                    if FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.removeItem(at: destination)
                    }
                    try FileManager.default.copyItem(at: song.url!, to: destination)
                }
                let tracks = await LocalMediaManager.shared.scanLocalFiles()
                    .filter { $0.url.lastPathComponent.hasPrefix("track-progress-") }
                    .sorted { $0.url.path < $1.url.path }
                let ids = tracks.compactMap(\.libraryID)
                try require(Set(ids).count == 3, "missing managed IDs")
                let saved = PlaybackSnapshot(selectedSongID: ids[2], queueSongIDs: ids,
                                             queueIndex: 2, queueTitle: "Audit album")
                var state = AppLibraryStore().loadState()
                state.playback = saved
                try AppLibraryStore().saveState(state)
                try FileManager.default.removeItem(at: tracks[0].url)
                try JSONEncoder().encode(saved).write(to: root.appendingPathComponent("queue-fixture.json"))
                log("COMPLETE")
                return
            }
            if vm.isAlbumRepeatEnabled { vm.toggleAlbumRepeat() }
            if vm.isSingleTrackRepeatEnabled { vm.toggleSingleTrackRepeat() }
            func matchesNowPlaying(_ song: SystemSong, rate: Double) -> Bool {
                let info = MPNowPlayingInfoCenter.default().nowPlayingInfo
                return info?[MPMediaItemPropertyTitle] as? String == song.title
                    && (info?[MPNowPlayingInfoPropertyPlaybackRate] as? NSNumber)?.doubleValue == rate
                    && vm.isPlaying == (rate == 1)
            }
            vm.playSystemQueue(songs, startAt: 0, title: nil)
            try await wait("first track never started") { vm.isPlaying && vm.lyricsPlaybackTime > 0.1 }
            try await wait("first song publication mismatch") { matchesNowPlaying(songs[0], rate: 1) }
            vm.togglePlayback()
            try await wait("pause publication mismatch") { matchesNowPlaying(songs[0], rate: 0) }
            vm.togglePlayback()
            try await wait("resume publication mismatch") { matchesNowPlaying(songs[0], rate: 1) }
            log("PASS: app and Now Playing title/rate agree on play, pause and resume")
            let engine = Mirror(reflecting: vm).children.first {
                $0.label?.contains("hiResPlaybackEngine") == true
            }!.value as! HiResPlaybackEngine
            // Drop the real engine's UI completion delivery. The production
            // timer must consume retained EOF and drive the actual queue.
            engine.onPlaybackEnded = nil
            try await wait("missing callback stranded next track") { vm.isSongActive(songs[1]) && vm.isPlaying }
            try await wait("next song publication mismatch") { matchesNowPlaying(songs[1], rate: 1) }
            log("PASS: real ViewModel/engine reaches next song with completion delivery removed")
            try await wait("final track did not stop") { !vm.isPlaying && vm.progress == 1 }
            try await wait("final stop publication mismatch") { matchesNowPlaying(songs[1], rate: 0) }
            log("PASS: real queue stops at final EOF with repeat off")

            vm.toggleSingleTrackRepeat()
            vm.playSystemQueue([songs[0]], startAt: 0, title: nil)
            try await wait("repeat source not started") { vm.isPlaying && vm.lyricsPlaybackTime > 1.5 }
            let repeatSchedule = engine.playbackScheduleID
            try await wait("repeat-one did not reschedule") {
                engine.playbackScheduleID > repeatSchedule && vm.isPlaying && vm.lyricsPlaybackTime < 1
            }
            log("PASS: real repeat-one restarts through the timer without a completion delivery")
            vm.toggleSingleTrackRepeat()
            vm.toggleAlbumRepeat()
            vm.playSystemQueue(songs, startAt: 1, title: nil)
            try await wait("album last song not started") { vm.isSongActive(songs[1]) && vm.isPlaying }
            try await wait("album did not wrap") { vm.isSongActive(songs[0]) && vm.isPlaying }
            log("PASS: real album repeat wraps from last song to first")
            vm.togglePlayback()
            try await Task.sleep(for: .milliseconds(150))
            try require(!vm.isPlaying, "pause overridden")
            log("COMPLETE")
        } catch { log("FAIL: \(error)") }
    }
}
