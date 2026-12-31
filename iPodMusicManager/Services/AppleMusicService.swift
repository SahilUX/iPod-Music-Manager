import Foundation

/// A snapshot of an Apple Music library track's current encoding/art state.
struct LibraryTrackInfo {
    let databaseID: Int
    let title: String
    let artist: String
    let kind: String        // e.g. "AAC audio file", "Apple Lossless audio file", "MPEG audio file"
    let bitRate: Int        // kbps (0 if unknown)
    let hasArtwork: Bool
    let album: String
    let duration: Int

    var identity: ReprocessIdentity {
        ReprocessIdentity(databaseID: databaseID, title: title, artist: artist, album: album, duration: duration)
    }
}

class AppleMusicService {

    /// Adds a file to the library and returns the new track's database ID — or nil if
    /// Apple Music silently ignored it (e.g. FLAC). The ID lets callers reference the
    /// exact track afterward without relying on (often-mismatched) metadata matching.
    @discardableResult
    func importTrack(m4aURL: URL) async throws -> Int? {
        // No `activate` — adding a track shouldn't steal focus by bringing Music forward.
        let result = try await osascriptResult("""
        tell application "Music"
            try
                set newTrack to (add POSIX file "\(escaped(m4aURL.path))")
                return (database ID of newTrack) as text
            on error
                return ""
            end try
        end tell
        """)
        return Int(result.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func ensurePlaylistExists(name: String) async throws {
        try await osascript("""
        tell application "Music"
            if not (exists user playlist "\(escaped(name))") then
                make new user playlist with properties {name:"\(escaped(name))"}
            end if
        end tell
        """)
    }

    /// Adds the library track with `databaseID` to a playlist, creating the playlist if
    /// needed and skipping if the track is already in it — so a track appearing in several
    /// playlists is added to each without ever duplicating it.
    func addTrackToPlaylistByID(databaseID: Int, playlistName: String) async throws {
        try await osascript("""
        tell application "Music"
            if not (exists user playlist "\(escaped(playlistName))") then
                make new user playlist with properties {name:"\(escaped(playlistName))"}
            end if
            set thePlaylist to user playlist "\(escaped(playlistName))"
            set libMatches to (tracks of library playlist 1 whose database ID is \(databaseID))
            if (count of libMatches) > 0 then
                if (count of (tracks of thePlaylist whose database ID is \(databaseID))) = 0 then
                    duplicate item 1 of libMatches to thePlaylist
                end if
            end if
        end tell
        """)
    }

    /// Removes a track from a user playlist using tolerant matching: it reads the
    /// playlist's tracks, matches by normalized title + primary artist (so multi-artist
    /// tracks aren't missed), and deletes the matching entries by database ID. Only the
    /// playlist entry is removed — the library track is untouched. Returns false if the
    /// playlist couldn't be read or an entry couldn't be deleted.
    func removeTrackFromPlaylist(title: String, artist: String, playlistName: String) async -> Bool {
        guard let entries = await playlistTrackIdentities(playlistName: playlistName) else { return false }
        let targetKey = TrackMatch.key(title: title, artist: artist)
        let ids = entries
            .filter { TrackMatch.key(title: $0.title, artist: $0.artist) == targetKey }
            .map(\.id)
        do {
            for id in ids {
                try await deletePlaylistTrackByID(databaseID: id, playlistName: playlistName)
            }
        } catch {
            return false
        }
        return true
    }

    /// (databaseID, title, artist) for each track in a user playlist. Returns [] if the
    /// playlist doesn't exist, or nil if the read failed (distinguished by the "OK" marker).
    func playlistTrackIdentities(playlistName: String) async -> [(id: Int, title: String, artist: String)]? {
        let result = try? await osascriptResult("""
        tell application "Music"
            if not (exists user playlist "\(escaped(playlistName))") then return "OK"
            set fs to (ASCII character 30)
            set out to "OK" & linefeed
            repeat with t in (tracks of user playlist "\(escaped(playlistName))")
                set out to out & (database ID of t) & fs & (name of t) & fs & (artist of t) & linefeed
            end repeat
            return out
        end tell
        """)
        var lines = (result ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let header = lines.first, header.trimmingCharacters(in: .whitespacesAndNewlines) == "OK" else {
            return nil
        }
        lines.removeFirst()
        let sep = Character(UnicodeScalar(30))
        return lines.compactMap { line in
            guard !line.isEmpty else { return nil }
            let f = line.split(separator: sep, omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 3, let id = Int(f[0]) else { return nil }
            return (id: id, title: f[1], artist: f[2])
        }
    }

    /// Deletes the playlist entry with `databaseID` from a user playlist (library untouched).
    func deletePlaylistTrackByID(databaseID: Int, playlistName: String) async throws {
        try await osascript("""
        tell application "Music"
            if exists user playlist "\(escaped(playlistName))" then
                set thePlaylist to user playlist "\(escaped(playlistName))"
                repeat with t in (tracks of thePlaylist whose database ID is \(databaseID))
                    delete t
                end repeat
            end if
        end tell
        """)
    }

    func deleteTrack(matching identity: ReprocessIdentity) async throws {
        try await osascript(verifiedMutation(identity, command: "delete t"))
    }

    /// Names of user playlists that currently contain the track — captured before a
    /// replace so membership can be restored afterward.
    func playlistsContaining(databaseID: Int) async throws -> [String] {
        let result = try await osascriptResult("""
        tell application "Music"
            set out to ""
            repeat with p in user playlists
                try
                    if (count of (tracks of p whose database ID is \(databaseID))) > 0 then
                        set out to out & (name of p) & linefeed
                    end if
                end try
            end repeat
            return out
        end tell
        """)
        return result
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Whether a track's location is still the imported temp file or another file in the
    /// temporary directory, rather than Music's own copy.
    static func isTemporaryLocation(_ locationPath: String, importedURL: URL) -> Bool {
        // Foundation drops /private only for paths that exist, so drop it for every path.
        func resolved(_ url: URL) -> String {
            let path = url.resolvingSymlinksInPath().path
            return path.hasPrefix("/private/") ? String(path.dropFirst("/private".count)) : path
        }
        let location = resolved(URL(fileURLWithPath: locationPath))
        if location == resolved(importedURL) { return true }
        let temp = resolved(FileManager.default.temporaryDirectory)
        let prefix = temp.hasSuffix("/") ? temp : temp + "/"
        return location.hasPrefix(prefix)
    }

    /// Whether Music made its own copy of an imported file. With "Copy files to Music
    /// Media folder when adding to library" off, the track points at the temporary file,
    /// so callers must keep that file and stop instead of deleting it. A failed read is
    /// retried, because Music can be briefly busy after an import.
    func ownsCopy(databaseID: Int, of importedURL: URL) async throws -> Bool {
        for attempt in 0..<3 {
            if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
            if let location = try? await trackLocation(databaseID: databaseID), !location.isEmpty,
               !Self.isTemporaryLocation(location, importedURL: importedURL) {
                return true
            }
        }
        return false
    }

    func trackLocation(databaseID: Int) async throws -> String {
        try await osascriptResult("""
        tell application "Music"
            set matches to (tracks of library playlist 1 whose database ID is \(databaseID))
            if (count of matches) is not 1 then error "Track is no longer available"
            set t to item 1 of matches
            set f to location of t
            return POSIX path of f
        end tell
        """).trimmingCharacters(in: .newlines)
    }

    /// Sets cover art on an existing library track from raw image data.
    func setArtwork(matching identity: ReprocessIdentity, imageData: Data) async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).artwork")
        try imageData.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await osascript(verifiedMutation(identity, command:
            """
            set data of artwork 1 of t to (read (POSIX file "\(escaped(tmp.path))") as picture)
            """
        ))
    }

    func removeArtwork(matching identity: ReprocessIdentity) async throws {
        try await osascript(verifiedMutation(identity, command:
            "if (count of artworks of t) > 0 then delete artwork 1 of t"
        ))
    }

    private func verifiedMutation(_ identity: ReprocessIdentity, command: String) -> String {
        """
        tell application "Music"
            set matches to (tracks of library playlist 1 whose database ID is \(identity.databaseID))
            if (count of matches) is not 1 then error "Track is no longer available"
            set t to item 1 of matches
            considering case, diacriticals, punctuation, white space and hyphens
                if name of t is not "\(escaped(identity.title))" then error "Track title changed"
                if artist of t is not "\(escaped(identity.artist))" then error "Track artist changed"
                if album of t is not "\(escaped(identity.album))" then error "Track album changed"
            end considering
            if (round (duration of t)) is not \(identity.duration) then error "Track duration changed"
            \(command)
        end tell
        """
    }

    /// Reads one library track's Music metadata, retrying briefly while Music settles after an import.
    func libraryTrack(databaseID: Int) async -> LibraryTrackInfo? {
        for attempt in 0..<3 {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            if let tracks = await allLibraryTracks(databaseID: databaseID),
               let track = tracks.first(where: { $0.databaseID == databaseID }) {
                return track
            }
        }
        return nil
    }

    /// Reads every library track's title/artist/kind/bitrate/artwork state in one pass.
    /// Fields are separated by ASCII 30 and records by newline so titles/artists
    /// containing tabs or other punctuation parse cleanly. Returns nil if the library
    /// couldn't be read (vs. an empty array for a genuinely empty library) — the leading
    /// "OK" marker tells the two apart so callers never mistake a read error for "empty".
    func allLibraryTracks(databaseID: Int? = nil) async -> [LibraryTrackInfo]? {
        let selector = databaseID.map { "tracks of library playlist 1 whose database ID is \($0)" }
            ?? "every track of library playlist 1"
        let result = try? await osascriptResult("""
        tell application "Music"
            set fs to (ASCII character 30)
            set out to "OK" & linefeed
            repeat with t in (\(selector))
                set hasArt to "0"
                try
                    if (count of artworks of t) > 0 then set hasArt to "1"
                end try
                set br to 0
                try
                    set br to (bit rate of t)
                end try
                set albumName to ""
                set durationSeconds to 0
                try
                    set albumName to (album of t) as text
                end try
                try
                    set durationSeconds to round (duration of t)
                end try
                set out to out & (database ID of t) & fs & (name of t) & fs & (artist of t) & fs & (kind of t) & fs & (br as text) & fs & hasArt & fs & albumName & fs & (durationSeconds as text) & linefeed
            end repeat
            return out
        end tell
        """)
        var lines = (result ?? "").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let header = lines.first, header.trimmingCharacters(in: .whitespacesAndNewlines) == "OK" else {
            return nil  // script didn't run to completion
        }
        lines.removeFirst()
        let sep = Character(UnicodeScalar(30))
        return lines.compactMap { line in
            guard !line.isEmpty else { return nil }
            let f = line.split(separator: sep, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 8 else { return nil }
            return LibraryTrackInfo(
                databaseID: Int(f[0]) ?? 0, title: f[1], artist: f[2], kind: f[3],
                bitRate: Int(f[4]) ?? 0, hasArtwork: f[5] == "1", album: f[6], duration: Int(f[7]) ?? 0
            )
        }
    }

    // MARK: - Private

    private func escaped(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func osascript(_ script: String) async throws {
        _ = try await osascriptResult(script)
    }

    private func osascriptResult(_ script: String) async throws -> String {
        try await Self.runScript(
            executable: URL(fileURLWithPath: "/usr/bin/osascript"), arguments: ["-e", script]
        )
    }

    static func runScript(executable: URL, arguments: [String]) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments
                let output = Pipe()
                let errors = Pipe()
                process.standardOutput = output
                process.standardError = errors
                do {
                    try process.run()
                    let diagnostics = DispatchGroup()
                    let diagnosticData = PipeContents()
                    DispatchQueue.global(qos: .userInitiated).async(group: diagnostics) {
                        diagnosticData.data = errors.fileHandleForReading.readDataToEndOfFile()
                    }
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    diagnostics.wait()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else {
                        let message = String(decoding: diagnosticData.data, as: UTF8.self)
                        throw AppleMusicError.scriptFailed(message.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    continuation.resume(returning: String(data: data, encoding: .utf8) ?? "")
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

}

// The dispatch group joins the sole writer before its result is read.
private final class PipeContents: @unchecked Sendable {
    var data = Data()
}

enum AppleMusicError: LocalizedError {
    case scriptFailed(String)
    var errorDescription: String? {
        if case .scriptFailed(let msg) = self { return "Apple Music: \(msg)" }
        return nil
    }
}
