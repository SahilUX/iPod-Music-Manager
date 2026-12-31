import Foundation

/// A track this app converted and imported into Apple Music, plus enough provenance
/// to re-source and re-convert it later when the user changes format/quality/art.
struct ImportRecord: Codable, Identifiable, Hashable {
    enum Source: Codable, Hashable {
        case navidrome(id: String)
        case local(path: String)
    }

    let title: String
    let artist: String
    var source: Source
    var libraryIdentity: ReprocessIdentity?
    /// `FLACFile.fingerprint` of the source this track was made from.
    var sourceFingerprint: String?

    // Settings the file was produced with — compared against current settings to
    // decide whether a track is out of date.
    var format: String          // OutputFormat.rawValue
    var quality: String         // QualityTier.rawValue
    var embedAlbumArt: Bool

    var importedAt: Date

    /// Stable identity: a track is one logical (title, artist) pair in the library.
    var id: String { libraryIdentity.map { "music:\($0.databaseID)" } ?? ImportRecord.key(title: title, artist: artist) }

    /// Uses the shared tolerant matcher so records, scanning, and self-heal all identify
    /// a track the same way Navidrome and the file's embedded tags can be reconciled.
    static func key(title: String, artist: String) -> String {
        TrackMatch.key(title: title, artist: artist)
    }
}

/// Tolerant matching across data sources whose metadata often disagrees — Navidrome's
/// reported tags vs. the file's embedded tags. The two clash most on multi-artist tracks
/// ("Rex Vijayan, Pradeep Kumar, Sithara" vs. just "Rex Vijayan") and "feat." titles.
/// Reducing each track to (normalized title | primary artist) makes logically-identical
/// tracks produce the same key from either source, so duplicates are detected reliably.
enum TrackMatch {
    static func key(title: String, artist: String) -> String {
        "\(normalizedTitle(title))\u{1}\(primaryArtist(artist))"
    }

    /// Lowercased, accent/quote-folded title with "(feat. …)" / "feat. …" stripped and
    /// punctuation removed, so title variants between sources collapse together.
    static func normalizedTitle(_ s: String) -> String {
        var t = fold(s)
        for p in ["\\((feat|ft)\\.?[^)]*\\)", "\\b(feat|ft)\\.?.*$"] {
            t = t.replacingOccurrences(of: p, with: " ", options: [.regularExpression])
        }
        return collapse(t)
    }

    /// The first credited artist, used as a representation-stable anchor: both
    /// "A, B, C" and "A feat. B" reduce to "a" from either source.
    static func primaryArtist(_ s: String) -> String {
        var primary = fold(s)
        for sep in [",", "&", ";", "/", " feat", " ft"] {
            if let r = primary.range(of: sep) { primary = String(primary[..<r.lowerBound]) }
        }
        return collapse(primary)
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
    }

    /// Keeps alphanumerics + spaces, collapses runs of whitespace, trims.
    private static func collapse(_ s: String) -> String {
        s.replacingOccurrences(of: "[^\\p{L}\\p{M}\\p{N} ]", with: "", options: [.regularExpression])
            .replacingOccurrences(of: "\\s+", with: " ", options: [.regularExpression])
            .trimmingCharacters(in: .whitespaces)
    }
}

struct ReprocessIdentity: Codable, Hashable {
    let databaseID: Int
    let title: String
    let artist: String
    let album: String
    let duration: Int

    var matchKey: [String] {
        [title, artist, album].map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    static func verifiedSources(for identities: [Self], byTitle: [String: [NavidromeTrack]]) -> [Self: String] {
        let groups = Dictionary(grouping: identities, by: \.matchKey)
        let claims = identities.compactMap { identity -> (identity: Self, source: String)? in
            guard let title = identity.matchKey.first,
                  let song = identity.uniqueSource(in: byTitle[title] ?? []) else { return nil }
            return (identity, song.id)
        }
        let bySource = Dictionary(grouping: claims, by: \.source)
        var verified: [Self: String] = [:]
        for claim in claims where bySource[claim.source]?.count == 1 {
            let identity = claim.identity
            let competingTracks = (groups[identity.matchKey] ?? []).filter {
                abs(Double($0.duration) - Double(identity.duration)) <= 1
            }
            if competingTracks.count == 1 {
                verified[identity] = claim.source
            }
        }
        return verified
    }

    func uniqueSource(in candidates: [NavidromeTrack]) -> NavidromeTrack? {
        guard databaseID > 0, duration > 0, matchKey.allSatisfy({ !$0.isEmpty }) else { return nil }
        let matching = candidates.filter { song in
            guard let duration = song.duration, duration > 0,
                  abs(Double(duration) - Double(self.duration)) <= 1 else { return false }
            return ReprocessIdentity(databaseID: 0, title: song.title,
                                     artist: song.artist ?? "", album: song.album ?? "",
                                     duration: duration).matchKey == matchKey
        }
        guard matching.count == 1, matching[0].suffix?.lowercased() == "flac" else { return nil }
        return matching[0]
    }

    /// Stored import records that carry an exact Apple Music database ID, identical metadata
    /// and a source fingerprint, by database ID. Ambiguous and older records are ignored.
    /// Navidrome sources must still exist as FLAC in the current catalog. The caller must
    /// compare the fingerprint with the source before replacing anything.
    static func verifiedStoredRecords(for identities: [Self], records: [ImportRecord],
                                      flacIDs: Set<String>) -> [Int: ImportRecord] {
        let byDatabaseID = Dictionary(grouping: records) { $0.libraryIdentity?.databaseID }
        var verified: [Int: ImportRecord] = [:]
        for identity in identities where identity.databaseID > 0 && identity.duration > 0 {
            let matches = (byDatabaseID[identity.databaseID] ?? []).filter { $0.libraryIdentity == identity }
            guard matches.count == 1, let record = matches.first, record.sourceFingerprint != nil else { continue }
            if case .navidrome(let id) = record.source, !flacIDs.contains(id) { continue }
            verified[identity.databaseID] = record
        }
        return verified
    }
}

enum FLACFile {
    /// The file's STREAMINFO block: sample count, format and MD5 of the audio. Tag and
    /// artwork edits don't change it; different audio does. Nil if this isn't a FLAC file.
    static func fingerprint(of url: URL) -> String? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let header = try? file.read(upToCount: 42), header.count == 42,
              header.prefix(4) == Data("fLaC".utf8), header[4] & 0x7F == 0 else { return nil }
        return header.dropFirst(8).base64EncodedString()
    }
}

/// Persistent store of imported-track provenance, shared between the import queue
/// (which writes records) and the re-processor (which reads/updates them).
@MainActor
final class ImportRecordStore: ObservableObject {
    @Published private(set) var records: [ImportRecord] = []

    private let storageKey = "com.sahil.ipm.importRecords"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    /// Insert or replace the record for a (title, artist) pair.
    func upsert(_ record: ImportRecord, replacing previousID: String? = nil) {
        if let previousID, previousID != record.id {
            records.removeAll { $0.id == previousID }
        }
        if let idx = records.firstIndex(where: { $0.id == record.id }) {
            records[idx] = record
        } else {
            records.append(record)
        }
        save()
    }

    func remove(title: String, artist: String) {
        let key = ImportRecord.key(title: title, artist: artist)
        records.removeAll { $0.id == key }
        save()
    }

    // MARK: - Persistence

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        defaults.set(data, forKey: storageKey)
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey),
              let saved = try? JSONDecoder().decode([ImportRecord].self, from: data) else { return }
        records = saved
    }
}
