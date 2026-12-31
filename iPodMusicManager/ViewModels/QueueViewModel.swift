import Foundation
import UserNotifications

@MainActor
final class QueueViewModel: ObservableObject {
    @Published var jobs: [ConversionJob] = []
    @Published var isRunning = false
    @Published var showQueue = false
    @Published var runError: String?
    /// Music isn't copying imported files. Playlist sync must not restart the queue on its
    /// timer until the user has started it again.
    private(set) var stoppedForMissingCopy = false

    private let pipeline: ConversionPipeline
    private let appleMusic: AppleMusicService
    private let defaults: UserDefaults
    private let notifier: (_ title: String, _ body: String) async -> Void
    private var navidrome: NavidromeClient?
    private var recordStore: ImportRecordStore?
    private var runTask: Task<Void, Never>?

    init(pipeline: ConversionPipeline = ConversionPipeline(),
         appleMusic: AppleMusicService = AppleMusicService(),
         defaults: UserDefaults = .standard,
         notifier: @escaping (_ title: String, _ body: String) async -> Void = QueueViewModel.systemNotify) {
        self.pipeline = pipeline
        self.appleMusic = appleMusic
        self.defaults = defaults
        self.notifier = notifier
    }

    func configure(navidrome: NavidromeClient, recordStore: ImportRecordStore? = nil) {
        self.navidrome = navidrome
        if let recordStore { self.recordStore = recordStore }
    }

    // MARK: - Queue management

    func enqueue(_ job: ConversionJob) {
        jobs.append(job)
        showQueue = true
    }

    func enqueue(tracks: [NavidromeTrack], playlistName: String? = nil) {
        tracks.forEach { enqueue(ConversionJob(track: $0, targetPlaylistName: playlistName)) }
    }

    func enqueueLocalFiles(_ urls: [URL]) {
        for url in urls where url.pathExtension.lowercased() == "flac" {
            let title = url.deletingPathExtension().lastPathComponent
            let fakeTrack = NavidromeTrack(
                id: url.path, title: title, artist: nil, artistId: nil,
                album: nil, albumId: nil, track: nil, discNumber: nil,
                year: nil, genre: nil, duration: nil, bitRate: nil,
                size: nil, coverArt: nil, suffix: "flac"
            )
            enqueue(ConversionJob(track: fakeTrack, localFlacURL: url))
        }
        showQueue = true
    }

    func hasPendingJob(trackID: String, playlistName: String?) -> Bool {
        jobs.contains { !$0.isFinished && $0.track.id == trackID && $0.targetPlaylistName == playlistName }
    }

    func removeJob(id: UUID) {
        guard !isRunning else { return }
        jobs.removeAll { $0.id == id }
    }

    func clearFinished() {
        jobs.removeAll { $0.isFinished }
    }

    func clearAll() {
        guard !isRunning else { return }
        jobs.removeAll()
    }

    // MARK: - Execution

    func start() {
        guard !isRunning else { return }
        isRunning = true
        runError = nil
        stoppedForMissingCopy = false
        runTask = Task { await processQueue() }
    }

    func pause() {
        runTask?.cancel()
        runTask = nil
        isRunning = false
    }

    // MARK: - Private pipeline

    /// Tolerant index of the current library: match key → track database ID. Built once
    /// per run and updated as tracks are imported, so duplicate detection and playlist
    /// membership don't re-scan the library for every job.
    private var libraryIndex: [String: Int] = [:]

    private func processQueue() async {
        guard await buildLibraryIndex() else {
            // A failed read is not an empty library: importing against an empty index would
            // re-import every track and can fire unattended on a sync timer.
            runError = "Couldn't read the Apple Music library. The queue was stopped before importing anything."
            isRunning = false
            return
        }
        for job in jobs where job.status == .queued {
            if Task.isCancelled { break }
            if !(await processJob(job)) {
                // The job row shows only two lines of its error.
                runError = job.errorMessage
                stoppedForMissingCopy = true
                break
            }
        }
        isRunning = false
        let done = jobs.filter { $0.status == .done }.count
        let failed = jobs.filter { $0.status == .failed }.count
        if done + failed > 0 { await sendNotification(done: done, failed: failed) }
    }

    private func buildLibraryIndex() async -> Bool {
        guard let snapshot = await appleMusic.allLibraryTracks() else { return false }
        var idx: [String: Int] = [:]
        for t in snapshot {
            let key = TrackMatch.key(title: t.title, artist: t.artist)
            if idx[key] == nil { idx[key] = t.databaseID }
        }
        libraryIndex = idx
        return true
    }

    /// Returns false when the run must stop before starting another job.
    private func processJob(_ job: ConversionJob) async -> Bool {
        let tmpFlac = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).flac")

        defer { try? FileManager.default.removeItem(at: tmpFlac) }

        do {
            let matchKey = TrackMatch.key(title: job.track.title, artist: job.track.artist ?? "")

            // Duplicate detection (tolerant): if the track is already in the library,
            // don't re-import it — just make sure it's in the target playlist (no dup).
            if let existingID = libraryIndex[matchKey] {
                if let playlist = job.targetPlaylistName {
                    try? await appleMusic.addTrackToPlaylistByID(databaseID: existingID, playlistName: playlist)
                }
                job.status = .alreadyInLibrary
                return true
            }

            let flacURL: URL
            if let local = job.localFlacURL {
                flacURL = local
            } else {
                guard let nav = navidrome else { throw QueueError.notConfigured }
                job.status = .downloading
                try await nav.downloadTrack(id: job.track.id, to: tmpFlac)
                job.downloadProgress = 1.0
                flacURL = tmpFlac
            }

            let fingerprint = FLACFile.fingerprint(of: flacURL)
            job.status = .converting
            let embedArt = defaults.object(forKey: "embedAlbumArt") as? Bool ?? true
            let format = OutputFormat(rawValue: defaults.string(forKey: "outputFormat") ?? "") ?? .aac
            let quality = QualityTier(rawValue: defaults.string(forKey: "outputQuality") ?? "") ?? .high
            let m4aURL = try await pipeline.convert(
                flacURL: flacURL, format: format, quality: quality, embedAlbumArt: embedArt
            ) { p in
                Task { @MainActor in job.convertProgress = p }
            }
            var keepConvertedFile = false
            defer { if !keepConvertedFile { try? FileManager.default.removeItem(at: m4aURL) } }

            job.status = .importing
            // nil: Apple Music silently rejected the format (e.g. FLAC).
            guard let newID = try await appleMusic.importTrack(m4aURL: m4aURL) else {
                throw QueueError.importRejected(format)
            }
            guard (try? await appleMusic.ownsCopy(databaseID: newID, of: m4aURL)) == true else {
                // Music points at this temp file; deleting it would leave a broken song.
                keepConvertedFile = true
                throw QueueError.fileNotCopied
            }
            // Music's own metadata can differ from Navidrome's or the dropped file's name.
            // Music names an untagged file after the temp file, which no later import can match.
            let importedInfo = await appleMusic.libraryTrack(databaseID: newID)
                .flatMap { $0.title == m4aURL.deletingPathExtension().lastPathComponent ? nil : $0 }

            // Remember it so other jobs for the same track (in other playlists) treat it
            // as a duplicate instead of re-importing.
            libraryIndex[matchKey] = newID
            if let info = importedInfo {
                libraryIndex[TrackMatch.key(title: info.title, artist: info.artist)] = newID
            }

            if let playlist = job.targetPlaylistName {
                try? await appleMusic.addTrackToPlaylistByID(databaseID: newID, playlistName: playlist)
            }

            // Record provenance + the settings used, so the track can be re-processed later.
            let source: ImportRecord.Source = job.localFlacURL.map { .local(path: $0.path) }
                ?? .navidrome(id: job.track.id)
            recordStore?.upsert(ImportRecord(
                title: importedInfo?.title ?? job.track.title,
                artist: importedInfo?.artist ?? job.track.artist ?? "",
                source: source,
                libraryIdentity: importedInfo?.identity,
                sourceFingerprint: fingerprint,
                format: format.rawValue,
                quality: quality.rawValue,
                embedAlbumArt: embedArt,
                importedAt: Date()
            ))

            job.status = .done
            return true

        } catch {
            job.status = .failed
            job.errorMessage = error.localizedDescription
            if case QueueError.fileNotCopied = error { return false }
            return true
        }
    }

    private func sendNotification(done: Int, failed: Int) async {
        await notifier("Import Complete",
                       "\(done) track\(done == 1 ? "" : "s") imported\(failed > 0 ? ", \(failed) failed" : "").")
    }

    static func systemNotify(title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}

enum QueueError: LocalizedError {
    case notConfigured
    case importRejected(OutputFormat)
    case fileNotCopied

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Navidrome client not configured"
        case .importRejected(let format):
            if format == .flac {
                return "Apple Music can't import FLAC. Choose Apple Lossless in Settings for lossless playback."
            }
            return "Apple Music rejected the \(format.label) file — it didn't appear in the library."
        case .fileNotCopied:
            return "Apple Music didn't confirm its own copy of the imported file, so the queue was stopped. The new song may play from a temporary file that macOS can delete. In Music, turn on Settings → Files → “Copy files to Music Media folder when adding to library”, remove the new song from Music, then add it again."
        }
    }
}
