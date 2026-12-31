import Foundation

private final class MemoryKeychain: PasswordStorage {
    var stored: [String: String] = [:]
    func read(account: String) -> String? { stored[account] }
    func write(_ password: String, account: String) -> Bool { stored[account] = password; return true }
}

/// Local HTTP stub on 127.0.0.1 with a random port; serves routes by endpoint and query match.
private final class LocalStubHTTP {
    private let process = Process()
    private let configURL: URL
    private let ready = DispatchSemaphore(value: 0)
    private var portText = ""
    private(set) var baseURL = ""

    init(routes: [[String: Any]]) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        configURL = dir.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: ["routes": routes]).write(to: configURL)
        let script = #"""
import http.server, json, sys, urllib.parse
routes = json.load(open(sys.argv[1])).get("routes", [])
class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        parts = [p for p in parsed.path.split("/") if p]
        endpoint = parts[-1].replace(".view", "") if parts else ""
        query = {k: v[-1] for k, v in urllib.parse.parse_qs(parsed.query, keep_blank_values=True).items()}
        for route in routes:
            if route.get("endpoint") not in (None, endpoint):
                continue
            if any(query.get(k) != v for k, v in route.get("match", {}).items()):
                continue
            body = route.get("body", "").encode("utf-8")
            self.send_response(route.get("status", 200))
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        body = b'{"error":"no stub route"}'
        self.send_response(404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_address[1], flush=True)
server.serve_forever()
"""#
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", script, configURL.path]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let handle = output.fileHandleForReading
        DispatchQueue.global().async { [weak self] in
            var bytes: [UInt8] = []
            while true {
                let chunk = handle.readData(ofLength: 1)
                if chunk.isEmpty { break }
                if chunk[0] == 10 { break }
                bytes.append(chunk[0])
            }
            self?.portText = String(decoding: bytes, as: UTF8.self)
            self?.ready.signal()
        }
        guard ready.wait(timeout: .now() + 5) == .success, let port = Int(portText) else {
            process.terminate()
            throw NSError(domain: "LocalStubHTTP", code: 1)
        }
        baseURL = "http://127.0.0.1:\(port)"
    }

    deinit {
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: configURL.deletingLastPathComponent())
    }

    static func subsonic(_ fields: [String: Any]) -> String {
        var body: [String: Any] = ["status": "ok", "version": "1.16.1"]
        for (key, value) in fields { body[key] = value }
        let data = try! JSONSerialization.data(withJSONObject: ["subsonic-response": body])
        return String(decoding: data, as: UTF8.self)
    }
}

@main
struct AlbumQueueTests {
    @MainActor
    static func main() async throws {
        let suite = "album-queue-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Missing preferences") }
        defer { defaults.removePersistentDomain(forName: suite) }

        let album = LocalStubHTTP.subsonic([
            "album": [
                "id": "alb1", "name": "Album", "artist": "Artist", "year": 2020,
                "song": [
                    ["id": "t1", "title": "One", "artist": "Artist", "album": "Album", "duration": 100, "suffix": "flac"],
                    ["id": "t2", "title": "Two", "artist": "Artist", "album": "Album", "duration": 120, "suffix": "flac"]
                ]
            ]
        ])
        let emptyAlbum = LocalStubHTTP.subsonic([
            "album": ["id": "alb2", "name": "Empty", "artist": "Artist"]
        ])
        let missingAlbum = LocalStubHTTP.subsonic([
            "error": ["code": 50, "message": "Album not found"]
        ])
        let server = try LocalStubHTTP(routes: [
            ["endpoint": "getAlbum", "match": ["id": "alb1"], "body": album],
            ["endpoint": "getAlbum", "match": ["id": "alb2"], "body": emptyAlbum],
            ["endpoint": "getAlbum", "match": ["id": "missing"], "body": missingAlbum]
        ])

        let keychain = MemoryKeychain()
        let store = CredentialStore(defaults: defaults, keychain: keychain,
                                    requestCache: URLCache(memoryCapacity: 0, diskCapacity: 0))

        // The old AlbumGridView path created an unconfigured client and hid this error with try?.
        let unconfigured = NavidromeClient(credentials: store)
        do {
            _ = try await unconfigured.getAlbum(id: "alb1")
            fatalError("Expected an unconfigured client to fail")
        } catch NavidromeError.invalidURL {
        }

        let client = NavidromeClient(credentials: store)
        precondition(client.configure(url: server.baseURL, username: "stub", password: "fake-pass"))
        let libraryVM = LibraryViewModel(client: client)

        let songs = try await libraryVM.albumSongs(id: "alb1")
        precondition(songs.map(\.id) == ["t1", "t2"])
        precondition(songs.map(\.title) == ["One", "Two"])
        let noSongs = try await libraryVM.albumSongs(id: "alb2")
        precondition(noSongs.isEmpty)
        do {
            _ = try await libraryVM.albumSongs(id: "missing")
            fatalError("Expected album fetch failure")
        } catch let error as NavidromeError {
            precondition(error.localizedDescription == "Album not found")
        }

        print("Passed album queue fetch checks")
    }
}
