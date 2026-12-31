import Foundation

private final class MemoryKeychain: PasswordStorage {
    var stored: [String: String] = [:]
    func read(account: String) -> String? { stored[account] }
    func write(_ password: String, account: String) -> Bool { stored[account] = password; return true }
}

private final class FakeAppleMusic: AppleMusicService {
    var library: [LibraryTrackInfo] = []
    var nextID = 10
    var nextImportedInfo: LibraryTrackInfo?
    var ownsCopyResult = true
    var playlistsForTrack: [String] = []
    var ownsCopyCalls = 0
    var importCalls = 0
    var deleteCalls = 0
    var addPlaylistCalls = 0
    var deletedIDs: [Int] = []

    override func allLibraryTracks(databaseID: Int? = nil) async -> [LibraryTrackInfo]? {
        if let databaseID { return library.filter { $0.databaseID == databaseID } }
        return library
    }

    override func importTrack(m4aURL: URL) async throws -> Int? {
        importCalls += 1
        let id = nextID
        nextID += 1
        if let template = nextImportedInfo {
            library.append(LibraryTrackInfo(
                databaseID: id, title: template.title, artist: template.artist, kind: template.kind,
                bitRate: template.bitRate, hasArtwork: template.hasArtwork,
                album: template.album, duration: template.duration
            ))
        }
        return id
    }

    override func ownsCopy(databaseID: Int, of importedURL: URL) async throws -> Bool {
        ownsCopyCalls += 1
        return ownsCopyResult
    }

    override func playlistsContaining(databaseID: Int) async throws -> [String] { playlistsForTrack }

    override func deleteTrack(matching identity: ReprocessIdentity) async throws {
        deleteCalls += 1
        deletedIDs.append(identity.databaseID)
        library.removeAll { $0.databaseID == identity.databaseID }
    }

    override func addTrackToPlaylistByID(databaseID: Int, playlistName: String) async throws {
        addPlaylistCalls += 1
    }
}

private final class LocationMusic: AppleMusicService {
    var locations: [String?] = []

    override func trackLocation(databaseID: Int) async throws -> String {
        guard let location = locations.removeFirst() else { throw AppleMusicError.scriptFailed("busy") }
        return location
    }
}

private final class FakePipeline: ConversionPipeline {
    let outputDirectory: URL
    var convertCalls = 0
    var lastOutputURL: URL?

    init(outputDirectory: URL) {
        self.outputDirectory = outputDirectory
        super.init()
    }

    override func convert(flacURL: URL, format: OutputFormat = .aac, quality: QualityTier = .high,
                          embedAlbumArt: Bool = true,
                          progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        convertCalls += 1
        let url = outputDirectory.appendingPathComponent("out-\(convertCalls).m4a")
        try Data("fake-audio".utf8).write(to: url)
        lastOutputURL = url
        progress(1.0)
        return url
    }
}

@main
struct ReprocessTempFileTests {
    @MainActor
    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ipm-temp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Pure location check: the imported path and any other file in temp count as temporary.
        let m4a = dir.appendingPathComponent("import.m4a")
        try Data("x".utf8).write(to: m4a)
        precondition(AppleMusicService.isTemporaryLocation(m4a.path, importedURL: m4a))
        let otherTemp = dir.appendingPathComponent("other.m4a")
        precondition(AppleMusicService.isTemporaryLocation(otherTemp.path, importedURL: m4a))
        precondition(!AppleMusicService.isTemporaryLocation("/nonexistent-media-folder/import.m4a", importedURL: m4a))

        precondition(!AppleMusicService.isTemporaryLocation("/Volumes/Other Drive/Media/import.m4a", importedURL: m4a))
        let tempPath = FileManager.default.temporaryDirectory.path
        let physicalTemp = tempPath.hasPrefix("/private") ? tempPath : "/private" + tempPath
        precondition(AppleMusicService.isTemporaryLocation(physicalTemp + "/missing.m4a", importedURL: m4a),
                     "/private/var and /var are the same temporary directory")

        // One failed location read must not be mistaken for a file that was not copied.
        let located = LocationMusic()
        located.locations = [nil, "/nonexistent-media-folder/import.m4a"]
        let copiedAfterRetry = (try? await located.ownsCopy(databaseID: 1, of: m4a)) == true
        precondition(copiedAfterRetry, "A failed location read must be retried")
        located.locations = [m4a.path, m4a.path, m4a.path]
        let copied = try await located.ownsCopy(databaseID: 1, of: m4a)
        precondition(!copied)

        let suite = "temp-file-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Missing preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("aac", forKey: "outputFormat")
        defaults.set("high", forKey: "outputQuality")
        defaults.set(false, forKey: "embedAlbumArt")

        // Queue import with Music's copy setting off: stop, keep the file as error evidence, fail the job.
        let dropOne = dir.appendingPathComponent("one.flac")
        let dropTwo = dir.appendingPathComponent("two.flac")
        try Data("fLaC".utf8).write(to: dropOne)
        try Data("fLaC".utf8).write(to: dropTwo)
        let queueFake = FakeAppleMusic()
        queueFake.library = []
        queueFake.ownsCopyResult = false
        let queuePipeline = FakePipeline(outputDirectory: dir)
        let queue = QueueViewModel(pipeline: queuePipeline, appleMusic: queueFake,
                                   defaults: defaults, notifier: { _, _ in })
        queue.enqueueLocalFiles([dropOne, dropTwo])
        queue.start()
        while queue.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        precondition(queueFake.ownsCopyCalls == 1, "Queue must check the imported track's location")
        precondition(queueFake.importCalls == 1, "A non-copied import must stop the queue run")
        precondition(queuePipeline.convertCalls == 1)
        precondition(queue.jobs.count == 2)
        precondition(queue.jobs[0].status == .failed)
        precondition(queue.jobs[0].errorMessage?.contains("Media folder") == true)
        precondition(queue.jobs[1].status == .queued)
        precondition(queue.runError == queue.jobs[0].errorMessage, "The panel must show the whole error")
        guard let keptQueueFile = queuePipeline.lastOutputURL else { fatalError("Missing queue output") }
        precondition(FileManager.default.fileExists(atPath: keptQueueFile.path), "The imported temp file must be kept")

        // A playlist sync must not restart that queue; the user's own start may.
        let playlist = StubJSON.subsonic(["playlist": ["id": "pl1", "name": "P", "entry": [
            ["id": "t1", "title": "New", "artist": "A", "album": "Alb", "duration": 100, "suffix": "flac"]
        ]]])
        let playlistServer = try StubHTTP(routes: [["endpoint": "getPlaylist", "match": ["id": "pl1"], "body": playlist]])
        let syncClient = NavidromeClient(credentials: CredentialStore(
            defaults: defaults, keychain: MemoryKeychain(), requestCache: URLCache(memoryCapacity: 0, diskCapacity: 0)
        ))
        precondition(syncClient.configure(url: playlistServer.baseURL, username: "stub", password: "fake-pass"))
        let sync = PlaylistSyncService(navidrome: syncClient, pipeline: queuePipeline, appleMusic: queueFake,
                                       queueVM: queue, defaults: defaults, notifier: { _, _ in })
        sync.addLink(PlaylistLink(navidromePlaylistId: "pl1", navidromePlaylistName: "P",
                                  appleMusicPlaylistName: "AM", autoSync: false, libraryOnly: true))
        await sync.syncNow(id: "pl1")
        precondition(queue.jobs.count == 3 && !queue.isRunning, "Sync must not restart a queue Music can't copy for")
        queue.start()
        while queue.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        precondition(queueFake.importCalls == 2)

        // Re-process with Music's copy setting off: stop, keep the old track and the new file.
        let catalog = StubJSON.subsonic([
            "searchResult3": ["song": [[
                "id": "nav1", "title": "Song", "artist": "Artist", "album": "Album",
                "duration": 200, "suffix": "flac"
            ]]]
        ])
        let emptyCatalog = StubJSON.subsonic(["searchResult3": ["song": []]])
        let flacBytes = Data("fLaC-fake-source".utf8)
        let server = try StubHTTP(routes: [
            ["endpoint": "search3", "match": ["songOffset": "0"], "body": catalog],
            ["endpoint": "search3", "match": ["songOffset": "1"], "body": emptyCatalog],
            ["endpoint": "download", "match": ["id": "nav1"], "bodyBase64": flacBytes.base64EncodedString(),
             "contentType": "audio/flac"]
        ])
        let keychain = MemoryKeychain()
        let credentials = CredentialStore(defaults: defaults, keychain: keychain,
                                          requestCache: URLCache(memoryCapacity: 0, diskCapacity: 0))
        let client = NavidromeClient(credentials: credentials)
        precondition(client.configure(url: server.baseURL, username: "stub", password: "fake-pass"))
        client.isConnected = true

        let oldTrack = LibraryTrackInfo(
            databaseID: 10, title: "Song", artist: "Artist", kind: "AAC audio file",
            bitRate: 256, hasArtwork: false, album: "Album", duration: 200
        )
        let reprocessFake = FakeAppleMusic()
        reprocessFake.library = [oldTrack]
        reprocessFake.nextID = 11
        reprocessFake.ownsCopyResult = false
        reprocessFake.nextImportedInfo = LibraryTrackInfo(
            databaseID: 0, title: "Song", artist: "Artist", kind: "Apple Lossless audio file",
            bitRate: 0, hasArtwork: false, album: "Album", duration: 200
        )
        let reprocessPipeline = FakePipeline(outputDirectory: dir)
        let recordStore = ImportRecordStore(defaults: defaults)
        let reprocessor = LibraryReprocessor(
            navidrome: client, pipeline: reprocessPipeline, appleMusic: reprocessFake,
            store: recordStore, notifier: { _ in }
        )
        await reprocessor.scanLibrary()
        precondition(reprocessor.scanSummary?.hasPrefix("1 re-sourceable track") == true)
        precondition(reprocessor.outdatedCount(format: .alac, quality: .high, embedArt: false) == 1)
        await reprocessor.reprocessAll(format: .alac, quality: .high, embedArt: false)
        guard let keptReprocessFile = reprocessPipeline.lastOutputURL else { fatalError("Missing reprocess output") }
        precondition(reprocessFake.ownsCopyCalls == 1)
        precondition(reprocessFake.deleteCalls == 0, "The old track must be kept")
        precondition(reprocessFake.library.contains { $0.databaseID == 10 })
        precondition(FileManager.default.fileExists(atPath: keptReprocessFile.path), "The new file must be kept")
        precondition(reprocessor.lastSummary?.contains("Media folder") == true)

        // The file must also be kept when the imported track fails the identity check.
        reprocessFake.library = [oldTrack]
        reprocessFake.nextImportedInfo = LibraryTrackInfo(
            databaseID: 0, title: "Other", artist: "Artist", kind: "Apple Lossless audio file",
            bitRate: 0, hasArtwork: false, album: "Album", duration: 200
        )
        await reprocessor.reprocessAll(format: .alac, quality: .high, embedArt: false)
        guard let mismatchedFile = reprocessPipeline.lastOutputURL else { fatalError("Missing output") }
        precondition(reprocessFake.deleteCalls == 0)
        precondition(FileManager.default.fileExists(atPath: mismatchedFile.path), "Music still points at this file")

        // Normal replace path: when Music owns its copy, the old track is deleted and temp output removed.
        let okFake = FakeAppleMusic()
        okFake.library = [oldTrack]
        okFake.nextID = 21
        okFake.ownsCopyResult = true
        okFake.nextImportedInfo = LibraryTrackInfo(
            databaseID: 0, title: "Song", artist: "Artist", kind: "Apple Lossless audio file",
            bitRate: 0, hasArtwork: false, album: "Album", duration: 200
        )
        let okPipeline = FakePipeline(outputDirectory: dir)
        let okStore = ImportRecordStore(defaults: defaults)
        let okReprocessor = LibraryReprocessor(
            navidrome: client, pipeline: okPipeline, appleMusic: okFake,
            store: okStore, notifier: { _ in }
        )
        await okReprocessor.scanLibrary()
        await okReprocessor.reprocessAll(format: .alac, quality: .high, embedArt: false)
        guard let okOutput = okPipeline.lastOutputURL else { fatalError("Missing output") }
        precondition(okFake.deleteCalls == 1 && okFake.deletedIDs == [10])
        precondition(okFake.library.map(\.databaseID) == [21])
        precondition(!FileManager.default.fileExists(atPath: okOutput.path))
        precondition(okReprocessor.lastSummary == "1 re-converted.")

        print("Passed queue and reprocess temporary file checks")
    }
}
