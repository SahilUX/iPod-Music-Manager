import Foundation

private final class MemoryKeychain: PasswordStorage {
    var stored: String?
    var writable = false
    var readable = true
    func read() -> String? { readable ? stored : nil }
    func write(_ password: String) -> Bool {
        guard writable else { return false }
        stored = password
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
        precondition(store.loadPassword() == "fake-legacy")
        precondition(preferences.string(forKey: "navidrome_pass") == "fake-legacy")
        keychain.writable = true
        keychain.readable = false
        precondition(store.loadPassword() == "fake-legacy")
        precondition(preferences.string(forKey: "navidrome_pass") == "fake-legacy")
        keychain.readable = true
        precondition(store.loadPassword() == "fake-legacy")
        precondition(preferences.string(forKey: "navidrome_pass") == nil)

        let client = NavidromeClient(credentials: store)
        precondition(client.configure(url: "http://localhost:4533/test/", username: "stub", password: "fake-new"))
        let restored = NavidromeClient(credentials: store)
        restored.loadSavedCredentials()
        precondition(restored.password == "fake-new")
        let urls = [restored.buildURL(endpoint: "ping"), restored.buildURL(endpoint: "download"), restored.coverArtURL(id: "art")]
        let salts = urls.compactMap { url -> String? in
            guard let url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let items = components.queryItems else { fatalError("Missing request URL") }
            precondition(components.scheme == "http")
            precondition(!items.contains { $0.name == "p" || $0.value == "fake-new" })
            precondition(items.first { $0.name == "t" }?.value?.count == 32)
            return items.first { $0.name == "s" }?.value
        }
        precondition(Set(salts).count == 3)
        print("Passed migration, failed write and read-back, reload, and three request URL checks")
    }
}
