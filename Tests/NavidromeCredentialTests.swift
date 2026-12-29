import Foundation
import CryptoKit

private final class MemoryKeychain: PasswordStorage {
    var stored: [String: String] = [:]
    var writable = false
    var readable = true
    func read(account: String) -> String? { readable ? stored[account] : nil }
    func write(_ password: String, account: String) -> Bool {
        guard writable else { return false }
        stored[account] = password
        return true
    }
}

@main
struct NavidromeCredentialTests {
    @MainActor
    static func main() {
        let suite = UUID().uuidString
        guard let preferences = UserDefaults(suiteName: suite) else { fatalError("Test preferences unavailable") }
        defer { preferences.removePersistentDomain(forName: suite) }
        let keychain = MemoryKeychain()
        let store = CredentialStore(defaults: preferences, keychain: keychain)
        preferences.set("fake-legacy", forKey: "navidrome_pass")
        precondition(store.loadPassword(url: "http://localhost:4533/test", username: "stub") == "fake-legacy")
        precondition(preferences.string(forKey: "navidrome_pass") == "fake-legacy")
        keychain.writable = true
        keychain.readable = false
        precondition(store.loadPassword(url: "http://localhost:4533/test", username: "stub") == "fake-legacy")
        precondition(preferences.string(forKey: "navidrome_pass") == "fake-legacy")
        keychain.readable = true
        precondition(store.loadPassword(url: "http://localhost:4533/test", username: "stub") == "fake-legacy")
        precondition(preferences.string(forKey: "navidrome_pass") == nil)

        let client = NavidromeClient(credentials: store)
        precondition(client.configure(url: "http://localhost:4533/test/", username: "stub", password: "fake-new"))
        keychain.readable = false
        precondition(!client.configure(url: "http://localhost:4534", username: "other", password: "different"))
        keychain.readable = true
        let restored = NavidromeClient(credentials: store)
        restored.loadSavedCredentials()
        precondition(restored.password == "fake-new")
        let urls = [restored.buildURL(endpoint: "ping"), restored.buildURL(endpoint: "download"), restored.coverArtURL(id: "art")]
        let salts = urls.compactMap { url -> String? in
            guard let url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let items = components.queryItems else { fatalError("Missing request URL") }
            precondition(components.scheme == "http")
            precondition(!items.contains { $0.name == "p" || $0.value == "fake-new" })
            guard let salt = items.first(where: { $0.name == "s" })?.value else { fatalError("Missing salt") }
            let expected = Insecure.MD5.hash(data: Data(("fake-new" + salt).utf8))
                .map { String(format: "%02x", $0) }.joined()
            precondition(items.first { $0.name == "t" }?.value == expected)
            return salt
        }
        precondition(Set(salts).count == 3)
        print("Passed migration, failed write and read-back, reload, and three request URL checks")
    }
}
