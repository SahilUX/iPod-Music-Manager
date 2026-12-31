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
        guard let keptQueueFile = queuePipeline.lastOutputURL else { fatalError("Missing queue output") }
        precondition(FileManager.default.fileExists(atPath: keptQueueFile.path), "The imported temp file must be kept")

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
