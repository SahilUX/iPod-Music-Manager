import Foundation
import CryptoKit
import Security

@MainActor
final class NavidromeClient: ObservableObject {
    @Published var isConnected = false
    @Published var serverVersion: String?

    private(set) var baseURL: String = ""
    private(set) var username: String = ""
    private(set) var password: String = ""

    private let clientName = "iPodMusicManager"
    private let apiVersion = "1.16.1"
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private let credentials: CredentialStore

    // Views compare cover URLs on every redraw, so artwork needs one salt per session.
    private let coverArtSalt = NavidromeClient.makeSalt()

    init(credentials: CredentialStore = CredentialStore()) {
        self.credentials = credentials
    }

    @discardableResult
    func configure(url: String, username: String, password: String) -> Bool {
        self.baseURL = url.hasSuffix("/") ? String(url.dropLast()) : url
        self.username = username
        self.password = password
        guard credentials.savePassword(password, url: baseURL, username: username) else { return false }
        credentials.defaults.set(url, forKey: "navidrome_url")
        credentials.defaults.set(username, forKey: "navidrome_user")
        return true
    }

    func loadSavedCredentials() {
        let url = credentials.defaults.string(forKey: "navidrome_url") ?? ""
        baseURL = url.hasSuffix("/") ? String(url.dropLast()) : url
        username = credentials.defaults.string(forKey: "navidrome_user") ?? ""
        password = credentials.loadPassword(url: baseURL, username: username) ?? ""
    }

    func ping() async throws {
        let body = try await fetch(endpoint: "ping")
        isConnected = body.status == "ok"
        serverVersion = body.serverVersion ?? body.version
        if let err = body.error { throw NavidromeError.apiError(err.message) }
    }

    func getArtists() async throws -> [NavidromeArtist] {
        let body = try await fetch(endpoint: "getArtists")
        if let err = body.error { throw NavidromeError.apiError(err.message) }
        return body.artists?.index.flatMap(\.artist) ?? []
    }

    func getArtist(id: String) async throws -> ArtistDetailResponse? {
        let body = try await fetch(endpoint: "getArtist", params: ["id": id])
        if let err = body.error { throw NavidromeError.apiError(err.message) }
        return body.artist
    }

    func getAlbum(id: String) async throws -> AlbumDetailResponse? {
        let body = try await fetch(endpoint: "getAlbum", params: ["id": id])
        if let err = body.error { throw NavidromeError.apiError(err.message) }
        return body.album
    }

    func getPlaylists() async throws -> [NavidromePlaylist] {
        let body = try await fetch(endpoint: "getPlaylists")
        if let err = body.error { throw NavidromeError.apiError(err.message) }
        return body.playlists?.playlist ?? []
    }

    func getPlaylist(id: String) async throws -> [NavidromeTrack] {
        let body = try await fetch(endpoint: "getPlaylist", params: ["id": id])
        if let err = body.error { throw NavidromeError.apiError(err.message) }
        return body.playlist?.entry ?? []
    }

    func getAllSongs(count: Int = 500, offset: Int = 0) async throws -> [NavidromeTrack] {
        let body = try await fetch(endpoint: "search3", params: [
            "query": "", "artistCount": "0", "albumCount": "0", "songCount": "\(count)", "songOffset": "\(offset)"
        ])
        if let err = body.error { throw NavidromeError.apiError(err.message) }
        return body.searchResult3?.song ?? []
    }

    func getAlbumList(type: AlbumListType, size: Int = 500, offset: Int = 0) async throws -> [NavidromeAlbum] {
        var params = ["type": type.rawValue, "size": "\(size)", "offset": "\(offset)"]
        if case .byGenre(let g) = type { params["genre"] = g }
        let body = try await fetch(endpoint: "getAlbumList2", params: params)
        if let err = body.error { throw NavidromeError.apiError(err.message) }
        return body.albumList2?.album ?? []
    }

    func getGenres() async throws -> [NavidromeGenre] {
        let body = try await fetch(endpoint: "getGenres")
        if let err = body.error { throw NavidromeError.apiError(err.message) }
        return body.genres?.genre ?? []
    }

    func getSongsByGenre(genre: String, count: Int = 500) async throws -> [NavidromeTrack] {
        let body = try await fetch(endpoint: "getSongsByGenre", params: ["genre": genre, "count": "\(count)"])
        if let err = body.error { throw NavidromeError.apiError(err.message) }
        return body.songsByGenre?.song ?? []
    }

    func search(query: String) async throws -> SearchResult3Response? {
        let body = try await fetch(endpoint: "search3", params: [
            "query": query, "artistCount": "10", "albumCount": "20", "songCount": "50"
        ])
        return body.searchResult3
    }

    func downloadTrack(id: String, to destination: URL) async throws {
        guard let url = buildURL(endpoint: "download", params: ["id": id]) else {
            throw NavidromeError.invalidURL
        }
        let (tmpURL, response) = try await URLSession.shared.download(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NavidromeError.downloadFailed
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: tmpURL, to: destination)
    }

    func coverArtURL(id: String, size: Int = 256) -> URL? {
        buildURL(endpoint: "getCoverArt", params: ["id": id, "size": "\(size)"], salt: coverArtSalt)
    }

    // MARK: - Private

    private func fetch(endpoint: String, params: [String: String] = [:]) async throws -> SubsonicBody {
        guard let url = buildURL(endpoint: endpoint, params: params) else {
            throw NavidromeError.invalidURL
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw NavidromeError.httpError(http.statusCode)
        }
        do {
            let envelope = try decoder.decode(SubsonicResponse.self, from: data)
            return envelope.response
        } catch {
            let raw = String(data: data, encoding: .utf8) ?? "<binary>"
            print("[NavidromeClient] Decode failed for \(endpoint): \(error)\nRaw response: \(raw)")
            throw NavidromeError.decodingFailed(String(raw.prefix(300)))
        }
    }

    private static func makeSalt() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    func buildURL(endpoint: String, params: [String: String] = [:], salt: String? = nil) -> URL? {
        guard !baseURL.isEmpty else { return nil }
        var components = URLComponents(string: "\(baseURL)/rest/\(endpoint).view")
        let salt = salt ?? Self.makeSalt()
        let token = Insecure.MD5.hash(data: Data((password + salt).utf8))
            .map { String(format: "%02x", $0) }.joined()
        var items: [URLQueryItem] = [
            .init(name: "u", value: username),
            .init(name: "t", value: token),
            .init(name: "s", value: salt),
            .init(name: "v", value: apiVersion),
            .init(name: "c", value: clientName),
            .init(name: "f", value: "json")
        ]
        params.sorted { $0.key < $1.key }.forEach { items.append(.init(name: $0.key, value: $0.value)) }
        components?.queryItems = items
        return components?.url
    }
}

enum AlbumListType {
    case alphabetical, newest, recent, frequent, starred, byGenre(String)
    var rawValue: String {
        switch self {
        case .alphabetical: return "alphabeticalByName"
        case .newest:       return "newest"
        case .recent:       return "recent"
        case .frequent:     return "frequent"
        case .starred:      return "starred"
        case .byGenre:      return "byGenre"
        }
    }
}

enum NavidromeError: LocalizedError {
    case invalidURL, downloadFailed
    case apiError(String)
    case httpError(Int)
    case decodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "Invalid server URL"
        case .downloadFailed: return "Download failed"
        case .apiError(let msg): return msg
        case .httpError(let code): return "Server returned HTTP \(code)"
        case .decodingFailed(let raw): return "Unexpected response: \(raw)"
        }
    }
}

struct CredentialStore {
    let defaults: UserDefaults
    let keychain: any PasswordStorage
    private let requestCache: URLCache
    private let legacyKey = "navidrome_pass"

    init(defaults: UserDefaults = UserDefaults(suiteName: "com.sahil.iPodMusicManager") ?? .standard,
         keychain: any PasswordStorage = KeychainPasswordStorage(),
         requestCache: URLCache = .shared) {
        self.defaults = defaults
        self.keychain = keychain
        self.requestCache = requestCache
    }

    func savePassword(_ password: String, url: String, username: String) -> Bool {
        let account = "\(url.utf8.count):\(url)\(username)"
        guard keychain.write(password, account: account), keychain.read(account: account) == password else { return false }
        if defaults.object(forKey: legacyKey) != nil {
            defaults.removeObject(forKey: legacyKey)
            // Request URLs cached by older versions contain the plain password.
            requestCache.removeAllCachedResponses()
        }
        return true
    }

    func loadPassword(url: String, username: String) -> String? {
        if let legacy = defaults.string(forKey: legacyKey) {
            _ = savePassword(legacy, url: url, username: username)
            return legacy
        }
        return keychain.read(account: "\(url.utf8.count):\(url)\(username)")
    }
}

protocol PasswordStorage {
    func read(account: String) -> String?
    func write(_ password: String, account: String) -> Bool
}

struct KeychainPasswordStorage: PasswordStorage {
    private func query(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.sahil.iPodMusicManager",
            kSecAttrAccount as String: account
        ]
    }

    func read(account: String) -> String? {
        var lookup = query(account: account)
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func write(_ password: String, account: String) -> Bool {
        let query = query(account: account)
        let data = Data(password.utf8)
        let changes = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }
}
