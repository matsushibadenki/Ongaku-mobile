//
//  /Users/Shared/Program/Xcode/Ongaku/audio/LocalMediaManager.swift
//  LocalMediaManager.swift
//  「Ongaku」フォルダ内の音楽ファイルをスキャンし、メタデータを取得するためのマネージャー
//

import Foundation
import AVFoundation
import UIKit

final class LocalMediaManager: @unchecked Sendable {
    static let shared = LocalMediaManager()
    nonisolated static let supportedAudioExtensions: Set<String> = [
        "aac", "aif", "aiff", "alac", "caf", "flac", "m4a", "mp3", "wav",
    ]
    private let fileManager = FileManager.default
    private let metadataCacheLock = NSLock()

    private struct LocalFileCandidate: Sendable {
        let index: Int
        let rootURL: URL
        let url: URL
        let relativePath: String
        let fileSize: Int64
        let modificationTimestamp: TimeInterval
    }

    private struct CachedLocalTrack: Codable, Sendable {
        let relativePath: String
        let fileSize: Int64
        let modificationTimestamp: TimeInterval
        let title: String
        let artist: String
        let album: String
        let duration: TimeInterval
        let trackNumber: Int?
        let discNumber: Int?
        let albumArtist: String?
        var libraryID: UInt64? = nil

        func metadata(at url: URL) -> LocalTrackMetadata {
            LocalTrackMetadata(
                url: url,
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                trackNumber: trackNumber,
                discNumber: discNumber,
                albumArtist: albumArtist
            )
        }
    }

    private struct MetadataCache: Codable, Sendable {
        let version: Int
        let tracks: [CachedLocalTrack]
    }
    
    // アプリが自由にアクセス・作成できる Documents ディレクトリ内の「Ongaku」フォルダ
    private var ongakuDirectory: URL {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        return documents.appendingPathComponent("Ongaku", isDirectory: true)
    }

    var libraryDirectoryURL: URL {
        ongakuDirectory
    }

    private var metadataCacheURL: URL {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        return documents
            .appendingPathComponent("PlayerLibrary", isDirectory: true)
            .appendingPathComponent("local-track-metadata-v1.json")
    }
    
    // フォルダの準備
    func ensureOngakuDirectoryExists() {
        if !fileManager.fileExists(atPath: ongakuDirectory.path) {
            try? fileManager.createDirectory(at: ongakuDirectory, withIntermediateDirectories: true)
            print("[LocalMediaManager] Created 'Ongaku' directory at: \(ongakuDirectory.path)")
        }
    }
    
    // 再帰的にファイルをスキャン
    func scanLocalFiles() async -> [LocalTrackMetadata] {
        ensureOngakuDirectoryExists()

        var candidates: [LocalFileCandidate] = []
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .fileSizeKey,
            .contentModificationDateKey,
        ]
        
        let roots = [(id: "managed", url: ongakuDirectory)] +
            RemoteMusicSourceStore.shared.resolvedDirectories().map { (id: $0.id.uuidString, url: $0.url) }

        for root in roots {
            guard !Task.isCancelled else { return [] }
            guard let enumerator = fileManager.enumerator(
                at: root.url,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }

            while let fileURL = enumerator.nextObject() as? URL {
                guard !Task.isCancelled else { return [] }
                let ext = fileURL.pathExtension.lowercased()
                guard Self.supportedAudioExtensions.contains(ext),
                      let values = try? fileURL.resourceValues(forKeys: resourceKeys),
                      values.isRegularFile == true else { continue }

                let childPath = fileURL.path.replacingOccurrences(
                    of: root.url.path + "/",
                    with: "",
                    options: [.anchored]
                )
                candidates.append(LocalFileCandidate(
                    index: candidates.count,
                    rootURL: root.url.standardizedFileURL,
                    url: fileURL,
                    relativePath: root.id + "/" + childPath,
                    fileSize: Int64(values.fileSize ?? -1),
                    modificationTimestamp: values.contentModificationDate?.timeIntervalSinceReferenceDate ?? -1
                ))
            }
        }

        guard !Task.isCancelled else { return [] }
        guard !candidates.isEmpty else {
            saveMetadataCache([])
            return GoogleDriveLibraryStore.shared.localTracks()
        }

        let cachedByPath = Dictionary(
            loadMetadataCache().map { ($0.relativePath, $0) }, uniquingKeysWith: { _, latest in latest }
        )
        // Older builds saved process-random IDs in the library snapshot. Reuse
        // those IDs when the URL is known so playlists and favorites still match.
        var legacyIDs: [URL: UInt64] = [:]
        if cachedByPath.isEmpty || cachedByPath.values.contains(where: { $0.libraryID == nil }) {
            for song in AppLibraryStore().loadCachedSystemLibrarySnapshot()?.songs ?? [] {
                if let url = song.url { legacyIDs[url.standardizedFileURL] = song.id }
            }
        }
        var results: [(Int, LocalTrackMetadata)] = []
        var changedCandidates: [LocalFileCandidate] = []

        for candidate in candidates {
            if let cached = cachedByPath[candidate.relativePath],
               cached.fileSize == candidate.fileSize,
               cached.modificationTimestamp == candidate.modificationTimestamp {
                results.append((candidate.index, cached.metadata(at: candidate.url)))
            } else {
                changedCandidates.append(candidate)
            }
        }

        // AVURLAsset metadata loading is I/O bound. Only added or modified
        // files enter the bounded worker pool; unchanged files reuse cache.
        if !changedCandidates.isEmpty {
            let concurrency = min(4, changedCandidates.count)
            let parsed = await withTaskGroup(of: (Int, LocalTrackMetadata?).self) { group in
                var parsedResults: [(Int, LocalTrackMetadata)] = []
                var nextIndex = 0

                for _ in 0..<concurrency {
                    let candidate = changedCandidates[nextIndex]
                    nextIndex += 1
                    group.addTask { [weak self] in
                        guard !Task.isCancelled, let self else { return (candidate.index, nil) }
                        return (candidate.index, await self.extractMetadata(from: candidate.url))
                    }
                }

                while let result = await group.next() {
                    guard !Task.isCancelled else {
                        group.cancelAll()
                        break
                    }
                    if let metadata = result.1 {
                        parsedResults.append((result.0, metadata))
                    }
                    guard nextIndex < changedCandidates.count else { continue }
                    let candidate = changedCandidates[nextIndex]
                    nextIndex += 1
                    group.addTask { [weak self] in
                        guard !Task.isCancelled, let self else { return (candidate.index, nil) }
                        return (candidate.index, await self.extractMetadata(from: candidate.url))
                    }
                }

                return parsedResults
            }
            results.append(contentsOf: parsed)
        }

        // Never overwrite a complete cache with the partial result of a cancelled scan.
        guard !Task.isCancelled else { return [] }
        let sortedResults = results.sorted { $0.0 < $1.0 }.map { index, metadata in
            var track = metadata
            track.isInAlbumFolder = LocalAlbumFiles.albumDirectory(for: track.url) != candidates[index].rootURL
            let path = candidates[index].relativePath
            track.libraryID = cachedByPath[path]?.libraryID ?? legacyIDs[track.url.standardizedFileURL]
                ?? SystemLibraryIndex.localSongID(path)
            return (index, track)
        }
        let metadataByIndex = Dictionary(uniqueKeysWithValues: sortedResults)
        let refreshedCache = candidates.compactMap { candidate -> CachedLocalTrack? in
            guard let metadata = metadataByIndex[candidate.index] else { return nil }
            return CachedLocalTrack(
                relativePath: candidate.relativePath,
                fileSize: candidate.fileSize,
                modificationTimestamp: candidate.modificationTimestamp,
                title: metadata.title,
                artist: metadata.artist,
                album: metadata.album,
                duration: metadata.duration,
                trackNumber: metadata.trackNumber,
                discNumber: metadata.discNumber,
                albumArtist: metadata.albumArtist, libraryID: metadata.libraryID
            )
        }
        saveMetadataCache(refreshedCache)
        return sortedResults.map { _, track in
            guard track.url.deletingLastPathComponent().standardizedFileURL == ongakuDirectory.standardizedFileURL,
                  let synced = SyncedTrackMetadata.load(for: track.url) else { return track }
            func syncedValue(_ tagged: String, placeholder: String, from sender: String) -> String {
                let value = sender.trimmingCharacters(in: .whitespacesAndNewlines)
                return value.isEmpty || value == placeholder ? tagged : value
            }
            return LocalTrackMetadata(
                url: track.url,
                title: syncedValue(track.title, placeholder: track.url.deletingPathExtension().lastPathComponent, from: synced.title),
                artist: syncedValue(track.artist, placeholder: "Unknown Artist", from: synced.artist),
                album: syncedValue(track.album, placeholder: ongakuDirectory.lastPathComponent, from: synced.album),
                duration: track.duration, trackNumber: track.trackNumber, discNumber: track.discNumber,
                albumArtist: track.albumArtist, libraryID: track.libraryID, isInAlbumFolder: track.isInAlbumFolder
            )
        } + GoogleDriveLibraryStore.shared.localTracks()
    }

    private func loadMetadataCache() -> [CachedLocalTrack] {
        metadataCacheLock.lock()
        defer { metadataCacheLock.unlock() }
        guard let data = try? Data(contentsOf: metadataCacheURL),
              let cache = try? JSONDecoder().decode(MetadataCache.self, from: data),
              cache.version == 3 else { return [] }
        return cache.tracks
    }

    private func saveMetadataCache(_ tracks: [CachedLocalTrack]) {
        metadataCacheLock.lock()
        defer { metadataCacheLock.unlock() }
        do {
            let directory = metadataCacheURL.deletingLastPathComponent()
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(MetadataCache(version: 3, tracks: tracks))
            try data.write(to: metadataCacheURL, options: .atomic)
        } catch {
            print("[LocalMediaManager] Failed to save metadata cache: \(error)")
        }
    }
    
    // メタデータの抽出
    private func extractMetadata(from url: URL) async -> LocalTrackMetadata? {
        guard !Task.isCancelled else { return nil }
        do {
            return try await LocalMediaMetadataReader.read(url)
        } catch {
            return nil
        }
    }

    // アートワークの抽出（オンデマンド用）
    func fetchArtwork(from url: URL) async -> UIImage? {
        guard let data = await LocalMediaMetadataReader.artworkData(url) else { return nil }
        return UIImage(data: data)
    }
}
