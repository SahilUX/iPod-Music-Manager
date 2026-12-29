import Foundation

@main
struct AppleScriptProcessTests {
    static func main() async throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            FileHandle.standardError.write(Data("Process test timed out\n".utf8))
            exit(1)
        }
        let shell = URL(fileURLWithPath: "/bin/sh")
        let payload = "head -c 262144 /dev/zero"
        let output = try await AppleMusicService.runScript(
            executable: shell, arguments: ["-c", "\(payload) >&2 & \(payload); wait"]
        )
        precondition(output.utf8.count == 262144)

        do {
            _ = try await AppleMusicService.runScript(
                executable: shell, arguments: ["-c", "\(payload) >&2; printf failure >&2; exit 1"]
            )
            fatalError("Expected a script failure")
        } catch AppleMusicError.scriptFailed(let diagnostic) {
            precondition(diagnostic.hasSuffix("failure"))
        }

        do {
            _ = try await AppleMusicService.runScript(
                executable: URL(fileURLWithPath: "/nonexistent-test-executable"), arguments: []
            )
            fatalError("Expected a launch failure")
        } catch let error as CocoaError {
            precondition(error.code == .fileNoSuchFile)
        }
        print("Passed 3 process tests")
    }
}
