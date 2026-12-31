import Foundation

/// Local HTTP stub for standalone tests. Runs a small Python server on 127.0.0.1
/// with a random port and serves the configured routes by Subsonic endpoint name.
final class StubHTTP {
    private let process = Process()
    private let configURL: URL
    private let ready = DispatchSemaphore(value: 0)
    private var portText = ""
    private(set) var baseURL = ""

    /// Each route: endpoint, optional exact query `match`, and `body` or `bodyBase64`,
    /// optional `status` and `contentType`.
    init(routes: [[String: Any]]) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stub-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        configURL = dir.appendingPathComponent("config.json")
        try JSONSerialization.data(withJSONObject: ["routes": routes]).write(to: configURL)

        let script = #"""
import base64, http.server, json, sys, urllib.parse
config = json.load(open(sys.argv[1]))
routes = config.get("routes", [])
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
            if "bodyBase64" in route:
                body = base64.b64decode(route["bodyBase64"])
            else:
                body = route.get("body", "").encode("utf-8")
            self.send_response(route.get("status", 200))
            self.send_header("Content-Type", route.get("contentType", "application/json"))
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
            throw NSError(domain: "StubHTTP", code: 1)
        }
        baseURL = "http://127.0.0.1:\(port)"
    }


    deinit {
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: configURL.deletingLastPathComponent())
    }
}

enum StubJSON {
    static func body(_ object: Any) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }

    static func subsonic(_ fields: [String: Any]) -> String {
        var body: [String: Any] = ["status": "ok", "version": "1.16.1"]
        for (key, value) in fields { body[key] = value }
        return self.body(["subsonic-response": body])
    }
}
