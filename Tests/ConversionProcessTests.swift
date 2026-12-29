import Foundation

@main
struct ConversionProcessTests {
    static func main() async throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
            FileHandle.standardError.write(Data("Conversion process test timed out\n".utf8))
            exit(1)
        }
        let pipeline = ConversionPipeline()
        let payload = "head -c 262144 /dev/zero >&2"
        try await pipeline.run("/bin/sh", ["-c", payload])

        do {
            try await pipeline.run("/bin/sh", ["-c", "\(payload); printf failure >&2; exit 3"])
            fatalError("Expected a conversion failure")
        } catch ConversionError.processFailed(_, let status, let diagnostic) {
            precondition(status == 3)
            precondition(diagnostic.hasSuffix("failure"))
        }

        do {
            try await pipeline.run("/nonexistent-test-executable", [])
            fatalError("Expected a launch failure")
        } catch let error as CocoaError {
            precondition(error.code == .fileNoSuchFile)
        }
        print("Passed 3 conversion process tests")
    }
}
