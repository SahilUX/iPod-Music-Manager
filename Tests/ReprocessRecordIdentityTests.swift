import Foundation

private final class MemoryKeychain: PasswordStorage {
    var stored: [String: String] = [:]
    func read(account: String) -> String? { stored[account] }
    func write(_ password: String, account: String) -> Bool { stored[account] = password; return true }
}

private final class FakeAppleMusic: AppleMusicService {
    var library: [LibraryTrackInfo] = []
    var nextID = 1
    var nextImportedInfo: LibraryTrackInfo?
    var ownsCopyResult = true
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

    override func playlistsContaining(databaseID: Int) async throws -> [String] { [] }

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
        progress(1.0)
        return url
    }
}

@main
struct ReprocessRecordIdentityTests {
    @MainActor
    static func main() async throws {
        // Pure checks for stored-source verification.
        let identity = ReprocessIdentity(databaseID: 5, title: "Tag Song", artist: "A",
                                         album: "Alb", duration: 200)
        func stored(_ identity: ReprocessIdentity?, _ source: ImportRecord.Source,
                    title: String = "Tag Song", artist: String = "A") -> ImportRecord {
            ImportRecord(title: title, artist: artist, source: source, libraryIdentity: identity,
                         format: "aac", quality: "high", embedAlbumArt: false, importedAt: Date())
        }
        let navSource = ImportRecord.Source.navidrome(id: "nav5")
        let localSource = ImportRecord.Source.local(path: "/nonexistent-local/source.flac")
        precondition(ReprocessIdentity.verifiedStoredSources(
            for: [identity], records: [stored(identity, navSource)], flacIDs: ["nav5"]
        )[5] == navSource)
        precondition(ReprocessIdentity.verifiedStoredSources(
            for: [identity], records: [stored(identity, navSource)], flacIDs: []
        ).isEmpty, "Navidrome source must exist as FLAC in the catalog")
        precondition(ReprocessIdentity.verifiedStoredSources(
            for: [identity], records: [stored(identity, localSource)], flacIDs: []
        )[5] == localSource)
        precondition(ReprocessIdentity.verifiedStoredSources(
            for: [identity], records: [stored(identity, .local(path: ""))], flacIDs: []
        ).isEmpty)
        let legacy = stored(nil, navSource)
        precondition(ReprocessIdentity.verifiedStoredSources(
            for: [identity], records: [legacy], flacIDs: ["nav5"]
        ).isEmpty, "Legacy records without a database ID cannot authorize a change")
        let mismatched = ReprocessIdentity(databaseID: 5, title: "Tag Song", artist: "A, B",
                                           album: "Alb", duration: 200)
        precondition(ReprocessIdentity.verifiedStoredSources(
            for: [identity], records: [stored(mismatched, navSource)], flacIDs: ["nav5"]
        ).isEmpty, "Metadata must match exactly")
        precondition(ReprocessIdentity.verifiedStoredSources(
            for: [identity],
            records: [stored(identity, navSource), stored(identity, localSource)],
            flacIDs: ["nav5"]
        ).isEmpty, "Ambiguous stored records must be skipped")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ipm-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let catalog = StubJSON.subsonic([
            "searchResult3": ["song": [[
                "id": "nav1", "title": "Song", "artist": "A, B", "album": "Album",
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

        // 1. Multi-artist Navidrome track: Navidrome says "A, B", Music's tag says "A".
        let suite1 = "identity-nav-\(UUID().uuidString)"
        guard let defaults1 = UserDefaults(suiteName: suite1) else { fatalError("Missing preferences") }
        defer { defaults1.removePersistentDomain(forName: suite1) }
        defaults1.set("aac", forKey: "outputFormat")
        defaults1.set("high", forKey: "outputQuality")
        defaults1.set(false, forKey: "embedAlbumArt")

        let keychain = MemoryKeychain()
        let credentials = CredentialStore(defaults: defaults1, keychain: keychain,
                                          requestCache: URLCache(memoryCapacity: 0, diskCapacity: 0))
        let client = NavidromeClient(credentials: credentials)
        precondition(client.configure(url: server.baseURL, username: "stub", password: "fake-pass"))
        client.isConnected = true

        let musicTag = LibraryTrackInfo(
            databaseID: 0, title: "Song", artist: "A", kind: "AAC audio file",
            bitRate: 256, hasArtwork: false, album: "Album", duration: 200
        )
        let navFake = FakeAppleMusic()
        navFake.nextID = 101
        navFake.nextImportedInfo = musicTag
        let navPipeline = FakePipeline(outputDirectory: dir)
        let navStore = ImportRecordStore(defaults: defaults1)
        let navTrack = try JSONDecoder().decode(NavidromeTrack.self, from: JSONSerialization.data(withJSONObject: [
            "id": "nav1", "title": "Song", "artist": "A, B", "album": "Album", "duration": 200, "suffix": "flac"
        ]))
        let queue = QueueViewModel(pipeline: navPipeline, appleMusic: navFake,
                                   defaults: defaults1, notifier: { _, _ in })
        queue.configure(navidrome: client, recordStore: navStore)
        queue.enqueue(tracks: [navTrack])
        queue.start()
        while queue.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        precondition(queue.jobs.count == 1 && queue.jobs[0].status == .done)
        precondition(navStore.records.count == 1)
        let importedRecord = navStore.records[0]
        precondition(importedRecord.title == "Song" && importedRecord.artist == "A")
        precondition(importedRecord.source == .navidrome(id: "nav1"))
        let importedIdentity = ReprocessIdentity(databaseID: 101, title: "Song", artist: "A",
                                                 album: "Album", duration: 200)
        precondition(importedRecord.libraryIdentity == importedIdentity)

        navFake.nextID = 202
        navFake.nextImportedInfo = LibraryTrackInfo(
            databaseID: 0, title: "Song", artist: "A", kind: "Apple Lossless audio file",
            bitRate: 0, hasArtwork: false, album: "Album", duration: 200
        )
        let navReprocessor = LibraryReprocessor(
            navidrome: client, pipeline: FakePipeline(outputDirectory: dir),
            appleMusic: navFake, store: navStore, notifier: { _ in }
        )
        await navReprocessor.scanLibrary()
        precondition(navReprocessor.scanSummary?.hasPrefix("1 re-sourceable track") == true)
        precondition(navReprocessor.outdatedCount(format: .alac, quality: .high, embedArt: false) == 1)
        precondition(navReprocessor.replacementCount(format: .alac, quality: .high, embedArt: false) == 1)
        await navReprocessor.reprocessAll(format: .alac, quality: .high, embedArt: false)
        precondition(navFake.deleteCalls == 1 && navFake.deletedIDs == [101])
        precondition(navFake.library.map(\.databaseID) == [202])
        precondition(navReprocessor.lastSummary == "1 re-converted.")
        precondition(navStore.records.count == 1)
        precondition(navStore.records[0].libraryIdentity?.databaseID == 202)
        precondition(navStore.records[0].source == .navidrome(id: "nav1"))

        // 2. Dropped local FLAC: record used the file name and empty artist before import.
        let suite2 = "identity-local-\(UUID().uuidString)"
        guard let defaults2 = UserDefaults(suiteName: suite2) else { fatalError("Missing preferences") }
        defer { defaults2.removePersistentDomain(forName: suite2) }
        defaults2.set("aac", forKey: "outputFormat")
        defaults2.set("high", forKey: "outputQuality")
        defaults2.set(false, forKey: "embedAlbumArt")
        let localFile = dir.appendingPathComponent("local tune.flac")
        try Data("fLaC-local-source".utf8).write(to: localFile)

        let localFake = FakeAppleMusic()
        localFake.nextID = 303
        localFake.nextImportedInfo = LibraryTrackInfo(
            databaseID: 0, title: "Real Title", artist: "Real Artist", kind: "AAC audio file",
            bitRate: 256, hasArtwork: false, album: "Tag Album", duration: 180
        )
        let localStore = ImportRecordStore(defaults: defaults2)
        let localQueue = QueueViewModel(pipeline: FakePipeline(outputDirectory: dir), appleMusic: localFake,
                                        defaults: defaults2, notifier: { _, _ in })
        localQueue.configure(navidrome: client, recordStore: localStore)
        localQueue.enqueueLocalFiles([localFile])
        localQueue.start()
        while localQueue.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        precondition(localQueue.jobs.count == 1 && localQueue.jobs[0].status == .done)
        precondition(localStore.records.count == 1)
        let localRecord = localStore.records[0]
        precondition(localRecord.title == "Real Title" && localRecord.artist == "Real Artist")
        precondition(localRecord.source == .local(path: localFile.path))
        let localIdentity = ReprocessIdentity(databaseID: 303, title: "Real Title", artist: "Real Artist",
                                              album: "Tag Album", duration: 180)
        precondition(localRecord.libraryIdentity == localIdentity)

        client.isConnected = false
        localFake.nextID = 404
        localFake.nextImportedInfo = LibraryTrackInfo(
            databaseID: 0, title: "Real Title", artist: "Real Artist", kind: "Apple Lossless audio file",
            bitRate: 0, hasArtwork: false, album: "Tag Album", duration: 180
        )
        let localReprocessor = LibraryReprocessor(
            navidrome: client, pipeline: FakePipeline(outputDirectory: dir),
            appleMusic: localFake, store: localStore, notifier: { _ in }
        )
        await localReprocessor.scanLibrary()
        precondition(localReprocessor.scanSummary?.hasPrefix("1 re-sourceable track") == true)
        precondition(localReprocessor.outdatedCount(format: .alac, quality: .high, embedArt: false) == 1)
        await localReprocessor.reprocessAll(format: .alac, quality: .high, embedArt: false)
        precondition(localFake.deleteCalls == 1 && localFake.deletedIDs == [303])
        precondition(localFake.library.map(\.databaseID) == [404])
        precondition(localReprocessor.lastSummary == "1 re-converted.")
        precondition(localStore.records.count == 1)
        precondition(localStore.records[0].libraryIdentity?.databaseID == 404)
        precondition(localStore.records[0].source == .local(path: localFile.path))

        print("Passed stored identity and reprocess checks")
    }
}
