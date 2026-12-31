import Foundation

private final class MemoryKeychain: PasswordStorage {
    var stored: [String: String] = [:]
    func read(account: String) -> String? { stored[account] }
    func write(_ password: String, account: String) -> Bool {
        stored[account] = password
        return true
    }
}

private final class FakeAppleMusicService: AppleMusicService {
    var libraryResult: [LibraryTrackInfo]? = []
    var playlistEntriesResult: [(id: Int, title: String, artist: String)]? = []
    var libraryReads = 0
    var ensurePlaylistCalls = 0
    var addToPlaylistCalls = 0
    var removeFromPlaylistCalls = 0
    var importCalls = 0
    var removeSucceeds = true

    override func allLibraryTracks(databaseID: Int? = nil) async -> [LibraryTrackInfo]? {
        libraryReads += 1
        return libraryResult
    }

    override func playlistTrackIdentities(playlistName: String) async -> [(id: Int, title: String, artist: String)]? {
        playlistEntriesResult
    }

    override func ensurePlaylistExists(name: String) async throws { ensurePlaylistCalls += 1 }
    override func addTrackToPlaylistByID(databaseID: Int, playlistName: String) async throws { addToPlaylistCalls += 1 }
    override func removeTrackFromPlaylist(title: String, artist: String, playlistName: String) async -> Bool {
        removeFromPlaylistCalls += 1
        return removeSucceeds
    }
    override func importTrack(m4aURL: URL) async throws -> Int? { importCalls += 1; return 999 }
}

@main
struct SyncLibraryReadTests {
    @MainActor
    static func main() async throws {
        let suite = "sync-read-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Missing preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }

        let playlist = StubJSON.subsonic([
            "playlist": [
                "id": "pl1", "name": "P",
                "entry": [[
                    "id": "t1", "title": "One", "artist": "A", "album": "Alb",
                    "duration": 100, "suffix": "flac"
                ]]
            ]
        ])
        let server = try StubHTTP(routes: [[
            "endpoint": "getPlaylist", "match": ["id": "pl1"], "body": playlist
        ]])
        let keychain = MemoryKeychain()
        let store = CredentialStore(defaults: defaults, keychain: keychain,
                                    requestCache: URLCache(memoryCapacity: 0, diskCapacity: 0))
        let client = NavidromeClient(credentials: store)
        precondition(client.configure(url: server.baseURL, username: "stub", password: "fake-pass"))

        // A failed library read stops playlist sync instead of enqueueing every track.
        let fake = FakeAppleMusicService()
        fake.libraryResult = nil
        fake.playlistEntriesResult = []
        let queue = QueueViewModel(appleMusic: fake, defaults: defaults, notifier: { _, _ in })
        let sync = PlaylistSyncService(navidrome: client, pipeline: ConversionPipeline(),
                                       appleMusic: fake, queueVM: queue, defaults: defaults,
                                       notifier: { _, _ in })
        let link = PlaylistLink(navidromePlaylistId: "pl1", navidromePlaylistName: "P",
                                appleMusicPlaylistName: "AM", autoSync: false, isEnabled: true)
        sync.addLink(link)
        await sync.syncNow(id: "pl1")
        precondition(fake.libraryReads == 1)
        precondition(queue.jobs.isEmpty, "Library read failure must not enqueue tracks")
        precondition(fake.ensurePlaylistCalls == 0 && fake.addToPlaylistCalls == 0 && fake.removeFromPlaylistCalls == 0)
        precondition(sync.links[0].lastSyncedAt == nil)
        precondition(sync.links[0].syncedTrackIds.isEmpty)

        // A failed playlist membership read also stops the sync.
        fake.libraryResult = [LibraryTrackInfo(
            databaseID: 7, title: "One", artist: "A", kind: "AAC audio file",
            bitRate: 256, hasArtwork: true, album: "Alb", duration: 100
        )]
        fake.playlistEntriesResult = nil
        await sync.syncNow(id: "pl1")
        precondition(fake.libraryReads == 2)
        precondition(fake.addToPlaylistCalls == 0, "Playlist read failure must not add tracks")
        precondition(queue.jobs.isEmpty)
        precondition(sync.links[0].lastSyncedAt == nil)
        precondition(sync.links[0].syncedTrackIds.isEmpty)

        // A genuinely empty library still enqueues the playlist track.
        fake.libraryResult = []
        fake.playlistEntriesResult = []
        queue.isRunning = true
        await sync.syncNow(id: "pl1")
        precondition(queue.jobs.count == 1)
        precondition(sync.links[0].lastSyncedAt != nil)

        // The next sync must not add a second job for a track that is still queued.
        await sync.syncNow(id: "pl1")
        precondition(queue.jobs.count == 1, "A waiting job must not be queued again")

        // A song re-listed under a new server ID stays in the playlist.
        fake.libraryResult = [LibraryTrackInfo(
            databaseID: 7, title: "One", artist: "A", kind: "AAC audio file",
            bitRate: 256, hasArtwork: true, album: "Alb", duration: 100
        )]
        fake.playlistEntriesResult = [(id: 7, title: "One", artist: "A")]
        var relisted = sync.links[0]
        relisted.syncedTrackIds = ["old-id"]
        relisted.syncedTrackInfo = ["old-id": SyncedTrackInfo(title: "One", artist: "A")]
        sync.updateLink(relisted)
        await sync.syncNow(id: "pl1")
        precondition(fake.removeFromPlaylistCalls == 0, "A re-listed song must stay in the playlist")
        precondition(sync.links[0].syncedTrackIds == ["t1"])

        // A removal that fails partway is kept and retried by the next sync.
        var departed = sync.links[0]
        departed.syncedTrackIds.insert("gone")
        departed.syncedTrackInfo["gone"] = SyncedTrackInfo(title: "Gone", artist: "B")
        sync.updateLink(departed)
        fake.removeSucceeds = false
        await sync.syncNow(id: "pl1")
        precondition(fake.removeFromPlaylistCalls == 1)
        precondition(sync.links[0].syncedTrackInfo["gone"] != nil, "A failed removal must be retried")
        fake.removeSucceeds = true
        await sync.syncNow(id: "pl1")
        precondition(fake.removeFromPlaylistCalls == 2 && sync.links[0].syncedTrackIds == ["t1"])

        // A failed queue library read stops the run before any job is processed.
        let queueFake = FakeAppleMusicService()
        queueFake.libraryResult = nil
        let stoppedQueue = QueueViewModel(appleMusic: queueFake, defaults: defaults, notifier: { _, _ in })
        let track = try JSONDecoder().decode(NavidromeTrack.self, from: JSONSerialization.data(withJSONObject: [
            "id": "t2", "title": "Two", "artist": "B", "album": "Alb", "duration": 90, "suffix": "flac"
        ]))
        stoppedQueue.enqueue(tracks: [track])
        stoppedQueue.start()
        while stoppedQueue.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        precondition(queueFake.libraryReads == 1)
        precondition(queueFake.importCalls == 0, "Queue must not import against a failed library read")
        precondition(stoppedQueue.jobs.count == 1 && stoppedQueue.jobs[0].status == .queued)
        precondition(stoppedQueue.runError != nil)

        print("Passed sync and queue nil library read checks")
    }
}
