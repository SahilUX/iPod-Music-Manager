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

/// The start of a FLAC file: marker, STREAMINFO header, STREAMINFO filled with `audio`, then a tag.
private func flac(audio: UInt8, tag: String = "") -> Data {
    Data("fLaC".utf8) + [0, 0, 0, 34] + Data(repeating: audio, count: 34) + Data(tag.utf8)
}

@main
struct ReprocessRecordIdentityTests {
    @MainActor
    static func main() async throws {
        // Pure checks for stored-source verification.
        let identity = ReprocessIdentity(databaseID: 5, title: "Tag Song", artist: "A",
                                         album: "Alb", duration: 200)
        func stored(_ identity: ReprocessIdentity?, _ source: ImportRecord.Source,
                    title: String = "Tag Song", artist: String = "A", fingerprint: String? = "f") -> ImportRecord {
            ImportRecord(title: title, artist: artist, source: source, libraryIdentity: identity, sourceFingerprint: fingerprint,
                         format: "aac", quality: "high", embedAlbumArt: false, importedAt: Date())
        }
        let navSource = ImportRecord.Source.navidrome(id: "nav5")
        let localSource = ImportRecord.Source.local(path: "/nonexistent-local/source.flac")
        precondition(ReprocessIdentity.verifiedStoredRecords(
            for: [identity], records: [stored(identity, navSource)], flacIDs: ["nav5"]
        )[5]?.source == navSource)
        precondition(ReprocessIdentity.verifiedStoredRecords(
            for: [identity], records: [stored(identity, navSource)], flacIDs: []
        ).isEmpty, "Navidrome source must exist as FLAC in the catalog")
        precondition(ReprocessIdentity.verifiedStoredRecords(
            for: [identity], records: [stored(identity, localSource)], flacIDs: []
        )[5]?.source == localSource)
        precondition(ReprocessIdentity.verifiedStoredRecords(
            for: [identity], records: [stored(identity, navSource, fingerprint: nil)], flacIDs: ["nav5"]
        ).isEmpty, "A record without a fingerprint cannot authorize a change")
        let legacy = stored(nil, navSource)
        precondition(ReprocessIdentity.verifiedStoredRecords(
            for: [identity], records: [legacy], flacIDs: ["nav5"]
        ).isEmpty, "Legacy records without a database ID cannot authorize a change")
        let mismatched = ReprocessIdentity(databaseID: 5, title: "Tag Song", artist: "A, B",
                                           album: "Alb", duration: 200)
        precondition(ReprocessIdentity.verifiedStoredRecords(
            for: [identity], records: [stored(mismatched, navSource)], flacIDs: ["nav5"]
        ).isEmpty, "Metadata must match exactly")
        precondition(ReprocessIdentity.verifiedStoredRecords(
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
        let flacBytes = flac(audio: 1)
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
        try flac(audio: 2).write(to: localFile)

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

        // 3. Records that must not lead to a deletion.
        precondition(FLACFile.fingerprint(of: localFile) != nil)
        let suite3 = "identity-unsure-\(UUID().uuidString)"
        guard let defaults3 = UserDefaults(suiteName: suite3) else { fatalError("Missing preferences") }
        defer { defaults3.removePersistentDomain(forName: suite3) }

        /// Runs scan, then `change`, then re-process for one stored record, and returns the fake library.
        func replace(_ track: LibraryTrackInfo, source: ImportRecord.Source, fingerprint: String?,
                     storedAs identity: ReprocessIdentity? = nil,
                     change: (FakeAppleMusic) throws -> Void = { _ in }) async throws -> FakeAppleMusic {
            let fake = FakeAppleMusic()
            fake.library = [track]
            fake.nextID = 900
            fake.nextImportedInfo = track
            let store = ImportRecordStore(defaults: defaults3)
            store.upsert(ImportRecord(
                title: track.title, artist: track.artist, source: source, libraryIdentity: identity ?? track.identity,
                sourceFingerprint: fingerprint, format: "aac", quality: "high", embedAlbumArt: false, importedAt: Date()
            ))
            let reprocessor = LibraryReprocessor(
                navidrome: client, pipeline: FakePipeline(outputDirectory: dir),
                appleMusic: fake, store: store, notifier: { _ in }
            )
            await reprocessor.scanLibrary()
            try change(fake)
            await reprocessor.reprocessAll(format: .alac, quality: .high, embedArt: false)
            return fake
        }
        func track(_ id: Int, artist: String = "Real Artist", title: String = "Real Title") -> LibraryTrackInfo {
            LibraryTrackInfo(databaseID: id, title: title, artist: artist, kind: "AAC audio file",
                             bitRate: 256, hasArtwork: false, album: "Tag Album", duration: 180)
        }
        let localPath = ImportRecord.Source.local(path: localFile.path)
        let original = FLACFile.fingerprint(of: localFile)

        // Re-tagging the local file keeps its audio, so it may still replace the track.
        try flac(audio: 2, tag: "new tags").write(to: localFile)
        var result = try await replace(track(501), source: localPath, fingerprint: original)
        precondition(result.deletedIDs == [501])

        // Another song at the same path, replaced before or after the scan.
        result = try await replace(track(502), source: localPath, fingerprint: original) { _ in
            try flac(audio: 3).write(to: localFile)
        }
        precondition(result.importCalls == 0 && result.deleteCalls == 0, "A file swapped after the scan must be skipped")
        result = try await replace(track(503), source: localPath, fingerprint: original)
        precondition(result.importCalls == 0 && result.deleteCalls == 0, "A different song at the same path must be skipped")
        try flac(audio: 2).write(to: localFile)

        // A reused database ID, or metadata edited in Music after the import.
        result = try await replace(track(504), source: localPath, fingerprint: original,
                                   storedAs: track(504, title: "Earlier Song").identity)
        precondition(result.importCalls == 0 && result.deleteCalls == 0, "A reused database ID must be skipped")
        result = try await replace(track(505), source: localPath, fingerprint: original) {
            $0.library = [track(505, title: "Edited")]
        }
        precondition(result.importCalls == 0 && result.deleteCalls == 0, "A track edited after the scan must be skipped")

        // The import comes back as something else.
        result = try await replace(track(506), source: localPath, fingerprint: original) {
            $0.nextImportedInfo = track(0, title: "Something Else")
        }
        precondition(result.importCalls == 1 && result.deleteCalls == 0, "An unconfirmed import must not delete the old track")

        // The server now holds different audio under the stored ID, and the tags don't match uniquely.
        client.isConnected = true
        result = try await replace(track(507), source: .navidrome(id: "nav1"), fingerprint: "other")
        precondition(result.importCalls == 0 && result.deleteCalls == 0, "Changed server audio must be skipped")

        // The local file is gone, but Navidrome has one exact match.
        let exact = LibraryTrackInfo(databaseID: 508, title: "Song", artist: "A, B", kind: "AAC audio file",
                                     bitRate: 256, hasArtwork: false, album: "Album", duration: 200)
        result = try await replace(exact, source: .local(path: "/nonexistent-local/source.flac"), fingerprint: original)
        precondition(result.deletedIDs == [508], "An exact Navidrome match must still work when the local file is gone")

        // 4. Music names an untagged file after the temp file, so its record can't identify it later.
        let untaggedFake = FakeAppleMusic()
        untaggedFake.nextID = 601
        untaggedFake.nextImportedInfo = LibraryTrackInfo(
            databaseID: 0, title: "out-1", artist: "", kind: "AAC audio file",
            bitRate: 256, hasArtwork: false, album: "", duration: 180
        )
        let untaggedStore = ImportRecordStore(defaults: defaults3)
        let untaggedQueue = QueueViewModel(pipeline: FakePipeline(outputDirectory: dir), appleMusic: untaggedFake,
                                           defaults: defaults3, notifier: { _, _ in })
        untaggedQueue.configure(navidrome: client, recordStore: untaggedStore)
        untaggedQueue.enqueueLocalFiles([localFile])
        untaggedQueue.start()
        while untaggedQueue.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        precondition(untaggedQueue.jobs[0].status == .done)
        let untagged = untaggedStore.records.first { $0.title == "local tune" }
        precondition(untagged != nil && untagged?.libraryIdentity == nil)

        print("Passed stored identity and reprocess checks")
    }
}
