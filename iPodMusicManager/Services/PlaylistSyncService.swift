import Foundation
import UserNotifications

@MainActor
final class PlaylistSyncService: ObservableObject {
    @Published var links: [PlaylistLink] = []

    private let navidrome: NavidromeClient
    private let pipeline: ConversionPipeline
    private let appleMusic: AppleMusicService
    private let queueVM: QueueViewModel
    private let defaults: UserDefaults
    private let notifier: (_ title: String, _ body: String) async -> Void
    private var timers: [String: Task<Void, Never>] = [:]

    private let storageKey = "com.sahil.ipm.playlistLinks"

    init(navidrome: NavidromeClient, pipeline: ConversionPipeline, appleMusic: AppleMusicService,
         queueVM: QueueViewModel, defaults: UserDefaults = .standard,
         notifier: @escaping (_ title: String, _ body: String) async -> Void = PlaylistSyncService.systemNotify) {
        self.navidrome = navidrome
        self.pipeline = pipeline
        self.appleMusic = appleMusic
        self.queueVM = queueVM
        self.defaults = defaults
        self.notifier = notifier
        load()
        links.filter(\.autoSync).forEach { startTimer(for: $0) }
    }

    // MARK: - CRUD

    func addLink(_ link: PlaylistLink) {
        guard !links.contains(where: { $0.id == link.id }) else { return }
        links.append(link)
        save()
        if link.autoSync { startTimer(for: link) }
    }

    func removeLink(id: String) {
        stopTimer(id: id)
        links.removeAll { $0.id == id }
        save()
    }

    func updateLink(_ link: PlaylistLink) {
        guard let idx = links.firstIndex(where: { $0.id == link.id }) else { return }
        links[idx] = link
        save()
        stopTimer(id: link.id)
        if link.autoSync && link.isEnabled { startTimer(for: link) }
    }

    func resetSync(id: String) {
        guard let idx = links.firstIndex(where: { $0.id == id }) else { return }
        links[idx].syncedTrackIds = []
        links[idx].syncedTrackInfo = [:]
        links[idx].lastSyncedAt = nil
        save()
    }

    // MARK: - Sync

    /// Fetches the Navidrome playlist, converts any new tracks, and adds them to the
    /// linked Apple Music playlist. New tracks are injected directly into the queue.
    func syncNow(id: String) async {
        guard let idx = links.firstIndex(where: { $0.id == id }) else { return }
        guard !links[idx].isSyncing, links[idx].isEnabled else { return }

        links[idx].isSyncing = true
        defer {
            if let i = links.firstIndex(where: { $0.id == id }) {
                links[i].isSyncing = false
            }
            save()
        }

        do {
            let tracks = try await navidrome.getPlaylist(id: id)
            let playlistName = links[idx].appleMusicPlaylistName
            let libraryOnly = links[idx].libraryOnly
            let currentIds = Set(tracks.map(\.id))

            // A failed library read is not an empty library. Stop the sync before it can
            // enqueue every playlist track again.
            guard let libraryTracks = await appleMusic.allLibraryTracks() else { return }
            let libIndex: [String: Int] = libraryTracks
                .reduce(into: [:]) { dict, t in
                    let key = TrackMatch.key(title: t.title, artist: t.artist)
                    if dict[key] == nil { dict[key] = t.databaseID }
                }

            var playlistIDs: Set<Int> = []
            if !libraryOnly {
                guard let entries = await appleMusic.playlistTrackIdentities(playlistName: playlistName) else { return }
                playlistIDs = Set(entries.map(\.id))
                try await appleMusic.ensurePlaylistExists(name: playlistName)
            }

            // --- Removals: tracks that left the Navidrome playlist since last sync ---
            // For a playlist link, remove them from the Apple Music playlist (library
            // untouched). For a library-only link there's no playlist, so just forget them.
            // A song re-listed under a new server ID still belongs in the playlist, and a
            // failed removal stays recorded so the next sync retries it.
            let removedIds = links[idx].syncedTrackIds.subtracting(currentIds)
            let currentKeys = Set(tracks.map { TrackMatch.key(title: $0.title, artist: $0.artist ?? "") })
            var removedCount = 0
            for removedId in removedIds {
                if !libraryOnly, let info = links[idx].syncedTrackInfo[removedId],
                   !currentKeys.contains(TrackMatch.key(title: info.title, artist: info.artist)) {
                    guard await appleMusic.removeTrackFromPlaylist(
                        title: info.title, artist: info.artist, playlistName: playlistName
                    ) else { continue }
                }
                removedCount += 1
                links[idx].syncedTrackIds.remove(removedId)
                links[idx].syncedTrackInfo.removeValue(forKey: removedId)
            }

            // --- Reconcile every current track ---
            // In library  -> ensure it's in the playlist (add by ID if missing).
            // Not in library -> enqueue for download/convert/import.
            var toEnqueue: [NavidromeTrack] = []
            var hasPendingJobs = false
            var addedToPlaylist = 0
            for track in tracks {
                links[idx].syncedTrackIds.insert(track.id)
                links[idx].syncedTrackInfo[track.id] = SyncedTrackInfo(
                    title: track.title, artist: track.artist ?? ""
                )
                if let dbID = libIndex[TrackMatch.key(title: track.title, artist: track.artist ?? "")] {
                    if !libraryOnly && !playlistIDs.contains(dbID) {
                        try? await appleMusic.addTrackToPlaylistByID(databaseID: dbID, playlistName: playlistName)
                        addedToPlaylist += 1
                    }
                } else if queueVM.hasPendingJob(trackID: track.id, playlistName: libraryOnly ? nil : playlistName) {
                    // A stopped queue keeps its jobs; adding them again would grow it on every sync.
                    hasPendingJobs = true
                } else {
                    toEnqueue.append(track)
                }
            }

            for track in toEnqueue {
                queueVM.enqueue(ConversionJob(
                    track: track, targetPlaylistName: libraryOnly ? nil : playlistName
                ))
            }
            if !toEnqueue.isEmpty || hasPendingJobs, !queueVM.isRunning, !queueVM.stoppedForMissingCopy {
                queueVM.start()
            }

            links[idx].lastSyncedAt = Date()
            save()

            let changed = toEnqueue.count + addedToPlaylist + removedCount
            if changed > 0 {
                await notify(playlistName: links[idx].navidromePlaylistName,
                             added: toEnqueue.count + addedToPlaylist, removed: removedCount)
            }
        } catch {
            // Interpolating a URLError prints the request URL, which carries the auth token.
            print("PlaylistSync error for \(links[idx].navidromePlaylistName): \(error.localizedDescription)")
        }
    }

    // MARK: - Private

    private func startTimer(for link: PlaylistLink) {
        let interval = TimeInterval(max(link.syncIntervalMinutes, 1) * 60)
        timers[link.id]?.cancel()
        timers[link.id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { break }
                await self?.syncNow(id: link.id)
            }
        }
    }

    private func stopTimer(id: String) {
        timers[id]?.cancel()
        timers.removeValue(forKey: id)
    }

    private func notify(playlistName: String, added: Int, removed: Int) async {
        var parts: [String] = []
        if added > 0  { parts.append("\(added) added") }
        if removed > 0 { parts.append("\(removed) removed") }
        await notifier("Playlist Synced — \(playlistName)", parts.joined(separator: ", "))
    }

    static func systemNotify(title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(links) else { return }
        defaults.set(data, forKey: storageKey)
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let saved = try? JSONDecoder().decode([PlaylistLink].self, from: data) else { return }
        links = saved
    }
}
