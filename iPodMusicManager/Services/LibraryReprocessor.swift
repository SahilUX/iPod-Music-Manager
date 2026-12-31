import Foundation
import UserNotifications

@MainActor
final class LibraryReprocessor: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var progress: Double = 0
    @Published private(set) var statusText = ""
    @Published private(set) var lastSummary: String?
    @Published private(set) var isScanning = false
    @Published private(set) var scanSummary: String?

    private let navidrome: NavidromeClient
    private let pipeline: ConversionPipeline
    private let appleMusic: AppleMusicService
    private struct ServerAccount: Equatable {
        let url: String
        let username: String
    }

    private var currentAccount: ServerAccount {
        ServerAccount(url: navidrome.baseURL, username: navidrome.username)
    }

    private var scannedAccount: ServerAccount?
    private var scannedRecords: [ImportRecord] = []
    private let store: ImportRecordStore
    private let notifier: (String) async -> Void

    init(navidrome: NavidromeClient, pipeline: ConversionPipeline,
         appleMusic: AppleMusicService, store: ImportRecordStore,
         notifier: @escaping (String) async -> Void = LibraryReprocessor.systemNotify) {
        self.navidrome = navidrome
        self.pipeline = pipeline
        self.appleMusic = appleMusic
        self.store = store
        self.notifier = notifier
    }

    // MARK: - Scan: reconcile records with the real Apple Music library

    /// Reads the Apple Music library, infers each track's current format/quality/art,
    /// and matches it to a unique Navidrome FLAC source for this session.
    func scanLibrary() async {
        guard !isScanning, !isRunning else { return }
        isScanning = true
        scanSummary = nil
        scannedRecords = []
        scannedAccount = nil
        let account = currentAccount
        statusText = "Reading Apple Music library…"
        defer { isScanning = false; statusText = "" }

        guard let tracks = await appleMusic.allLibraryTracks() else {
            scanSummary = "Couldn't read the Apple Music library."
            return
        }
        guard !tracks.isEmpty else { scanSummary = "No tracks found in Apple Music."; return }

        statusText = "Matching against Navidrome…"
        guard let catalog = try? await serverCatalog(account: account) else {
            scanSummary = "Couldn’t verify Navidrome sources."
            return
        }
        let identities = tracks.map(\.identity)
        let sources = ReprocessIdentity.verifiedSources(for: identities, byTitle: catalog.byTitle)
        let storedRecords = ReprocessIdentity.verifiedStoredRecords(
            for: identities, records: store.records, flacIDs: catalog.flacIDs
        )
        var eligible = 0
        for t in tracks {
            guard let fmt = Self.inferFormat(kind: t.kind) else { continue }
            eligible += 1
            let identity = t.identity
            let source: ImportRecord.Source
            var fingerprint: String?
            if let stored = storedRecords[identity.databaseID], isSourceUnchanged(stored) {
                source = stored.source
                fingerprint = stored.sourceFingerprint
            } else if let sourceID = sources[identity] {
                source = .navidrome(id: sourceID)
            } else {
                continue
            }

            scannedRecords.append(ImportRecord(
                title: t.title,
                artist: t.artist,
                source: source,
                libraryIdentity: identity,
                sourceFingerprint: fingerprint,
                format: fmt.rawValue,
                quality: Self.inferQuality(bitRate: t.bitRate).rawValue,
                embedAlbumArt: t.hasArtwork,
                importedAt: Date()
            ))
        }

        scannedAccount = account
        let matched = scannedRecords.count
        let unsourceable = eligible - matched
        scanSummary = "\(matched) re-sourceable track\(matched == 1 ? "" : "s") found"
            + (unsourceable > 0 ? ", \(unsourceable) without a source" : "")
            + (navidrome.isConnected ? "." : " (connect Navidrome to match more).")
    }

    private struct Catalog {
        let byTitle: [String: [NavidromeTrack]]
        let flacIDs: Set<String>
    }

    private func serverCatalog(account: ServerAccount) async throws -> Catalog {
        guard navidrome.isConnected else { return Catalog(byTitle: [:], flacIDs: []) }
        var songs: [NavidromeTrack] = []
        var seen: Set<String> = []
        while true {
            let page = try await navidrome.getAllSongs(count: 500, offset: songs.count)
            guard currentAccount == account else {
                throw NavidromeError.apiError("Navidrome connection changed while verifying sources")
            }
            if page.isEmpty { break }
            for song in page where !seen.insert(song.id).inserted {
                throw NavidromeError.apiError("Track listing changed while verifying sources")
            }
            songs.append(contentsOf: page)
        }
        let byTitle = Dictionary(grouping: songs) {
            $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        let flacIDs = Set(songs.filter { $0.suffix?.lowercased() == "flac" }.map(\.id))
        return Catalog(byTitle: byTitle, flacIDs: flacIDs)
    }

    private static func inferFormat(kind: String) -> OutputFormat? {
        let k = kind.lowercased()
        if k.contains("lossless") { return .alac }
        if k.contains("flac")     { return .flac }
        if k.contains("aac")      { return .aac }
        if k.contains("mpeg") || k.contains("mp3") { return .mp3 }
        return nil  // WAV/AIFF/unknown — not a format we target
    }

    private static func inferQuality(bitRate: Int) -> QualityTier {
        if bitRate >= 288 { return .maximum }   // ~320
        if bitRate >= 224 { return .high }       // ~256
        if bitRate >= 160 { return .medium }     // ~192
        return .low                              // ~128
    }

    private enum Action { case upToDate, artInPlace, reconvert }

    /// What the current settings would do to a given record.
    private func action(for record: ImportRecord,
                        format: OutputFormat, quality: QualityTier, embedArt: Bool) -> Action {
        let formatChanged = record.format != format.rawValue
        let qualityChanged = format.isLossy && record.quality != quality.rawValue
        if formatChanged || qualityChanged { return .reconvert }
        if record.embedAlbumArt != embedArt { return .artInPlace }
        return .upToDate
    }

    /// Number of tracks that differ from the current settings (for the UI).
    func outdatedCount(format: OutputFormat, quality: QualityTier, embedArt: Bool) -> Int {
        scannedRecords.filter {
            action(for: $0, format: format, quality: quality, embedArt: embedArt) != .upToDate
        }.count
    }

    func replacementCount(format: OutputFormat, quality: QualityTier, embedArt: Bool) -> Int {
        scannedRecords.filter {
            action(for: $0, format: format, quality: quality, embedArt: embedArt) == .reconvert
        }.count
    }

    func reprocessAll(format: OutputFormat, quality: QualityTier, embedArt: Bool) async {
        guard !isRunning, !isScanning else { return }
        guard format != .flac else {
            lastSummary = "Apple Music can't import FLAC — choose Apple Lossless to re-process."
            return
        }
        isRunning = true
        lastSummary = nil
        progress = 0
        defer { isRunning = false; statusText = "" }

        let targets = scannedRecords.filter {
            action(for: $0, format: format, quality: quality, embedArt: embedArt) != .upToDate
        }
        guard !targets.isEmpty else { lastSummary = "Everything is already up to date."; return }

        guard let current = await appleMusic.allLibraryTracks() else {
            lastSummary = "Couldn’t verify the Apple Music library. Scan again."
            return
        }
        guard let account = scannedAccount, account == currentAccount else {
            lastSummary = "Scan again after changing the Navidrome connection."
            return
        }
        let existingIDs = Set(current.map(\.databaseID))
        guard let catalog = try? await serverCatalog(account: account) else {
            lastSummary = "Couldn’t verify Navidrome sources. Try again after reconnecting."
            return
        }

        let currentIdentities = current.map(\.identity)
        let sources = ReprocessIdentity.verifiedSources(for: currentIdentities, byTitle: catalog.byTitle)
        let storedRecords = ReprocessIdentity.verifiedStoredRecords(
            for: currentIdentities, records: store.records, flacIDs: catalog.flacIDs
        )
        var reconverted = 0, artUpdated = 0, skipped = 0, failed = 0
        var stopReason: String?

        targetLoop: for (i, record) in targets.enumerated() {
            progress = Double(i) / Double(targets.count)
            statusText = "\(record.title) — \(record.artist)"
            guard currentAccount == account, let identity = record.libraryIdentity,
                  current.contains(where: { $0.identity == identity }),
                  isAuthorized(record.source, identity: identity, verified: sources, stored: storedRecords) else {
                skipped += 1
                continue
            }
            do {
                switch action(for: record, format: format, quality: quality, embedArt: embedArt) {
                case .upToDate:
                    continue
                case .artInPlace:
                    if try await updateArtInPlace(record, identity: identity, account: account, embedArt: embedArt) {
                        artUpdated += 1
                    } else {
                        skipped += 1
                    }
                case .reconvert:
                    if try await reconvert(record, identity: identity, account: account, existingIDs: existingIDs, metadataVerified: isMetadataVerified(record.source, identity: identity, verified: sources), format: format, quality: quality, embedArt: embedArt) {
                        reconverted += 1
                    } else {
                        skipped += 1
                    }
                }
            } catch let error as ReprocessError {
                // This applies to every track, so continuing would add an unusable copy of each.
                failed += 1
                stopReason = error.localizedDescription
                break targetLoop
            } catch {
                failed += 1
            }
        }

        progress = 1
        var parts: [String] = []
        if reconverted > 0 { parts.append("\(reconverted) re-converted") }
        if artUpdated > 0  { parts.append("\(artUpdated) art updated") }
        if skipped > 0     { parts.append("\(skipped) skipped (source or track could not be verified)") }
        if failed > 0      { parts.append("\(failed) failed (check Apple Music for an extra copy)") }
        lastSummary = parts.isEmpty ? "Nothing to do." : parts.joined(separator: ", ") + "."
        if let stopReason { lastSummary = "\(stopReason) \(lastSummary ?? "")" }
        await notify(summary: lastSummary ?? "")
    }

    private func isAuthorized(_ source: ImportRecord.Source, identity: ReprocessIdentity,
                              verified: [ReprocessIdentity: String],
                              stored: [Int: ImportRecord]) -> Bool {
        if isMetadataVerified(source, identity: identity, verified: verified) { return true }
        guard let record = stored[identity.databaseID], record.source == source else { return false }
        return isSourceUnchanged(record)
    }

    private func isMetadataVerified(_ source: ImportRecord.Source, identity: ReprocessIdentity,
                                    verified: [ReprocessIdentity: String]) -> Bool {
        guard case .navidrome(let id) = source else { return false }
        return verified[identity] == id
    }

    /// A local file can be replaced by another song at the same path. Navidrome files are
    /// checked after download, in `reconvert`.
    private func isSourceUnchanged(_ record: ImportRecord) -> Bool {
        guard case .local(let path) = record.source else { return true }
        return FLACFile.fingerprint(of: URL(fileURLWithPath: path)) == record.sourceFingerprint
    }

    // MARK: - Album art in place

    /// Returns true if art was actually updated; false if it had to be skipped.
    private func updateArtInPlace(_ record: ImportRecord, identity: ReprocessIdentity, account: ServerAccount, embedArt: Bool) async throws -> Bool {
        if !embedArt {
            try await appleMusic.removeArtwork(matching: identity)
            commit(record, embedArt: false)
            return true
        }

        // Need image data to embed.
        let imageData: Data?
        switch record.source {
        case .navidrome(let id):
            guard navidrome.isConnected, let url = navidrome.coverArtURL(id: id, size: 1024) else { return false }
            imageData = try? await URLSession.shared.data(from: url).0
        case .local(let path):
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: path) else { return false }
            imageData = await pipeline.extractCoverArt(from: url)
        }
        guard currentAccount == account, let data = imageData, !data.isEmpty else { return false }

        try await appleMusic.setArtwork(matching: identity, imageData: data)
        commit(record, embedArt: true)
        return true
    }

    // MARK: - Full re-convert + replace

    /// Returns true if the track was re-converted and replaced; false if source was unavailable.
    private func reconvert(_ record: ImportRecord, identity: ReprocessIdentity, account: ServerAccount, existingIDs: Set<Int>,
                           metadataVerified: Bool, format: OutputFormat, quality: QualityTier, embedArt: Bool) async throws -> Bool {
        // 1. Obtain the lossless source.
        let flacURL: URL
        var tempFlac: URL?
        switch record.source {
        case .navidrome(let id):
            guard navidrome.isConnected else { return false }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).flac")
            try await navidrome.downloadTrack(id: id, to: tmp)
            flacURL = tmp
            tempFlac = tmp
        case .local(let path):
            guard FileManager.default.fileExists(atPath: path) else { return false }
            flacURL = URL(fileURLWithPath: path)
        }
        defer { if let t = tempFlac { try? FileManager.default.removeItem(at: t) } }

        let source = try FileHandle(forReadingFrom: flacURL)
        defer { try? source.close() }
        guard try source.read(upToCount: 4) == Data("fLaC".utf8) else { return false }

        // 2. Convert with the new settings.
        let outURL = try await pipeline.convert(
            flacURL: flacURL, format: format, quality: quality, embedAlbumArt: embedArt, progress: { _ in }
        )
        var keepOutput = false
        defer { if !keepOutput { try? FileManager.default.removeItem(at: outURL) } }

        // Without a unique metadata match, only the audio this track was made from may replace it.
        let fingerprint = FLACFile.fingerprint(of: flacURL)
        guard metadataVerified || (fingerprint != nil && fingerprint == record.sourceFingerprint) else { return false }

        let playlists = try await appleMusic.playlistsContaining(databaseID: identity.databaseID)
        guard currentAccount == account else { return false }
        guard let newID = try await appleMusic.importTrack(m4aURL: outURL),
              !existingIDs.contains(newID) else {
            throw QueueError.importRejected(format)
        }
        guard (try? await appleMusic.ownsCopy(databaseID: newID, of: outURL)) == true else {
            // Music points at this temp file; deleting it would leave the new track broken.
            keepOutput = true
            throw ReprocessError.fileNotCopied
        }
        guard let newTracks = await appleMusic.allLibraryTracks(databaseID: newID),
              newTracks.contains(where: {
                  $0.databaseID == newID && $0.identity.matchKey == identity.matchKey
                      && abs(Double($0.duration) - Double(identity.duration)) <= 1
              }) else {
            throw QueueError.importRejected(format)
        }
        guard currentAccount == account else { return false }
        try await appleMusic.deleteTrack(matching: identity)
        for name in playlists {
            try? await appleMusic.addTrackToPlaylistByID(databaseID: newID, playlistName: name)
        }

        // 4. Record the new settings.
        var updated = record
        updated.libraryIdentity = newTracks.first { $0.databaseID == newID }?.identity
        updated.sourceFingerprint = fingerprint
        updated.format = format.rawValue
        updated.quality = quality.rawValue
        updated.embedAlbumArt = embedArt
        if let index = scannedRecords.firstIndex(where: { $0.id == record.id }) {
            scannedRecords[index] = updated
        }
        store.upsert(updated, replacing: record.id)
        return true
    }

    private func commit(_ record: ImportRecord, embedArt: Bool) {
        var updated = record
        updated.embedAlbumArt = embedArt
        if let index = scannedRecords.firstIndex(where: { $0.id == record.id }) {
            scannedRecords[index] = updated
        }
        store.upsert(updated)
    }

    private func notify(summary: String) async {
        await notifier(summary)
    }

    static func systemNotify(summary: String) async {
        let content = UNMutableNotificationContent()
        content.title = "Library Re-process Complete"
        content.body = summary
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(req)
    }
}

enum ReprocessError: LocalizedError {
    case fileNotCopied

    var errorDescription: String? {
        "Stopped: Apple Music didn’t confirm its own copy of the new file. The old track was kept. The new track may play from a temporary file that macOS can delete. Before trying again, in Music turn on Settings → Files → “Copy files to Music Media folder when adding to library”."
    }
}
