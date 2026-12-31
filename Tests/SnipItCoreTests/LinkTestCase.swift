import XCTest
@testable import SnipItCore

/// Tests that run the real yt-dlp against a server on this machine. Parts are 20 seconds with a 4 second overlap to keep it quick.
class LinkTestCase: MediaTestCase {
    var server: Process!
    var site: String!
    let lifeline = Pipe()
    let planner = PartPlanner(partLength: 20, overlap: 4)
    let retry = RetryPolicy(attempts: 3, firstDelay: 0.05, stallTimeout: 60)

    override func setUp() async throws {
        try await super.setUp()
        guard tools.ytdlp != nil else { throw XCTSkip("yt-dlp isn't installed") }
        let pythons = ["/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        guard let python = pythons.first(where: FileManager.default.isExecutableFile) else { throw XCTSkip("python3 isn't installed") }
        server = Process()
        server.executableURL = URL(fileURLWithPath: python)
        server.arguments = [Bundle.module.url(forResource: "Fixtures/range_server", withExtension: "py")!.path, folder.path]
        let pipe = Pipe()
        server.standardOutput = pipe
        server.standardInput = lifeline
        server.standardError = FileHandle.nullDevice
        try server.run()
        let port = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        site = "http://127.0.0.1:\(port)/"
    }

    override func tearDown() async throws {
        server?.terminate()
        try await super.tearDown()
    }

    /// yt-dlp with a script in front. `body` sees the call number in $n (link lookups not counted) and runs "$real" "$@".
    func wrapped(_ body: String) throws -> Toolchain {
        let script = folder.appendingPathComponent("yt-dlp")
        try """
        #!/bin/sh
        real='\(tools.ytdlp!.path)'
        for a in "$@"; do [ "$a" = "-J" ] && exec "$real" "$@"; done
        echo x >> '\(folder.path)/calls'
        n=$(wc -l < '\(folder.path)/calls' | tr -d ' ')
        \(body)
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return Toolchain(ffmpeg: tools.ffmpeg, ffprobe: tools.ffprobe, ytdlp: script)
    }

    var calls: Int { ((try? String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)) ?? "").filter { $0 == "x" }.count }

    func request(_ name: String, _ start: Double, _ end: Double) throws -> ClipRequest {
        ClipRequest(source: .link(URL(string: site + name)!), range: try ClipRange(start: start, end: end), outputDirectory: output)
    }

    /// The ramp must rise steadily through every join: no jump back, no skip, no frozen stretch.
    func assertSmoothRamp(_ file: URL, start: Double, length: Double, total: Double, fps: Double, line: UInt = #line) async throws {
        let levels = try await brightness(of: file)
        XCTAssertEqual(Double(levels.count), length * fps, accuracy: 2, line: line)
        for (i, level) in levels.enumerated() {
            let expected = (24 + 160 * (start + Double(i) / fps) / total) * 255 / 219
            XCTAssertEqual(level, expected, accuracy: 3, "frame \(i)", line: line)
            if abs(level - expected) > 3 { return }
        }
    }

    /// Offline while the file "offline" exists. Every line in "drops" is a lost connection, and in "naps" a minute asleep.
    func fakeConnection() -> Connection {
        let folder = folder!
        @Sendable func lines(_ name: String) -> Int {
            ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "").filter { $0 == "x" }.count
        }
        return Connection(isOnline: { !FileManager.default.fileExists(atPath: folder.appendingPathComponent("offline").path) },
                          drops: { lines("drops") }, secondsAsleep: { Double(lines("naps")) * 60 },
                          grace: 0, pollEvery: 0.05, settle: 0.1)
    }

    final class Stages: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        var all: [String] { lock.withLock { seen } }
        func note(_ stage: String) { lock.withLock { if seen.last != stage { seen.append(stage) } } }
    }
}
