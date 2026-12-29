import Foundation

@main
struct ReprocessIdentityTests {
    static func main() throws {
        func song(_ id: String, title: String = "導入", album: String = "Live",
                  duration: Int = 120, suffix: String = "flac") throws -> NavidromeTrack {
            let data = try JSONSerialization.data(withJSONObject: [
                "id": id, "title": title, "artist": "歌手", "album": album,
                "duration": duration, "suffix": suffix
            ])
            return try JSONDecoder().decode(NavidromeTrack.self, from: data)
        }

        let track = ReprocessIdentity(databaseID: 42, title: "導入", artist: "歌手", album: "Live", duration: 121)
        let good = try song("good")
        let differentTitle = try song("different-title", title: "結末")
        let differentAlbum = try song("different-album", album: "Studio")
        let longer = try song("longer", duration: 124)
        let lossy = try song("lossy", suffix: "mp3")
        precondition(TrackMatch.key(title: track.title, artist: track.artist) !=
                     TrackMatch.key(title: differentTitle.title, artist: track.artist))
        precondition(track.uniqueSource(in: [good, differentTitle, differentAlbum, longer])?.id == "good")
        precondition(track.uniqueSource(in: [lossy]) == nil)
        precondition(track.uniqueSource(in: [good, lossy]) == nil)

        let oldRecord = ImportRecord(title: track.title, artist: track.artist,
                                     source: .navidrome(id: "old"), format: "aac",
                                     quality: "high", embedAlbumArt: false, importedAt: Date())
        let decoded = try JSONDecoder().decode(ImportRecord.self, from: JSONEncoder().encode(oldRecord))
        precondition(decoded.libraryIdentity == nil)
        let oppositeDuration = ReprocessIdentity(databaseID: 43, title: track.title,
                                                 artist: track.artist, album: track.album, duration: 119)
        precondition(oppositeDuration.uniqueSource(in: [good])?.id == good.id)
        let catalog = [track.matchKey[0]: [good]]
        precondition(ReprocessIdentity.verifiedSources(for: [track], byTitle: catalog)[track] == good.id)
        precondition(ReprocessIdentity.verifiedSources(for: [track, oppositeDuration], byTitle: catalog).isEmpty)

        for (first, second) in [("கா", "கி"), ("दिल", "दल"), ("عَلَم", "عِلْم"), ("か", "が")] {
            precondition(TrackMatch.key(title: first, artist: "x") != TrackMatch.key(title: second, artist: "x"))
            let marked = ReprocessIdentity(databaseID: 1, title: first, artist: "歌手", album: "Live", duration: 120)
            let otherSong = try song("other", title: second)
            precondition(marked.uniqueSource(in: [otherSong]) == nil)
        }
        let decomposed = ReprocessIdentity(databaseID: 1, title: "Cafe\u{301}", artist: "歌手", album: "Live", duration: 120)
        let composedSong = try song("composed", title: "Caf\u{e9}")
        precondition(decomposed.uniqueSource(in: [composedSong])?.id == "composed")
        let noAlbum = ReprocessIdentity(databaseID: 1, title: "導入", artist: "歌手", album: "", duration: 120)
        let noAlbumSong = try song("no-album", album: "")
        precondition(noAlbum.uniqueSource(in: [noAlbumSong]) == nil)
        let noDuration = ReprocessIdentity(databaseID: 1, title: "導入", artist: "歌手", album: "Live", duration: 0)
        let noDurationSong = try song("no-duration", duration: 0)
        precondition(noDuration.uniqueSource(in: [noDurationSong]) == nil)
        print("Passed reprocess identity checks")
    }
}
