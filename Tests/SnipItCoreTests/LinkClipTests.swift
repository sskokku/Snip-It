import XCTest
@testable import SnipItCore

/// Runs the real yt-dlp against a server on this machine. Parts are 20 seconds with a 4 second overlap to keep it quick.
final class LinkClipTests: MediaTestCase {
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

    func engine(_ tools: Toolchain) -> ClipEngine {
        ClipEngine(tools: tools, workRoot: work, planner: planner, retry: retry)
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

    func testJoinsPartsWithoutGapsOrRepeats() async throws {
        // One second is worth about 3 levels of brightness, and a wrong trim would be off by at least 2 seconds.
        _ = try await makeRecording("talk.mp4", seconds: 60, fps: "30000/1001")
        let request = try request("talk.mp4", 5.5, 55.5)
        XCTAssertEqual(planner.plan(request.range).count, 3)
        let result = try await engine(tools).run(request) { _ in }
        XCTAssertEqual(result.measuredLength, 50, accuracy: 0.1)
        try await assertSmoothRamp(result.url, start: 5.5, length: 50, total: 60, fps: 30000.0 / 1001)
        XCTAssertEqual(files(in: work), [])
    }

    func testSinglePart() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 30)
        let result = try await engine(tools).run(try request("talk.mp4", 7, 19)) { _ in }
        XCTAssertEqual(result.measuredLength, 12, accuracy: 0.15)
        try await assertSmoothRamp(result.url, start: 7, length: 12, total: 30, fps: 10)
    }

    func testAudioOnlyLink() async throws {
        _ = try await makeRecording("voice.m4a", seconds: 40, video: false)
        let result = try await engine(tools).run(try request("voice.m4a", 2, 36)) { _ in }
        XCTAssertEqual(result.url.pathExtension, "m4a")
        XCTAssertEqual(result.measuredLength, 34, accuracy: 0.1)
    }

    func testRetriesAFailedPart() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        let flaky = try wrapped("[ $n = 2 ] && { echo 'ERROR: HTTP Error 503' >&2; exit 1; }\nexec \"$real\" \"$@\"")
        let result = try await engine(flaky).run(try request("talk.mp4", 0, 40)) { _ in }
        XCTAssertEqual(calls, 4, "three parts and one retry")
        try await assertSmoothRamp(result.url, start: 0, length: 40, total: 44, fps: 10)
    }

    func testRetriesAPartThatComesBackShort() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        // The second download "succeeds", but with only its first 6 seconds.
        let short = try wrapped("""
        "$real" "$@" || exit 1
        [ $n = 2 ] && for f in *; do '\(tools.ffmpeg.path)' -v error -i "$f" -t 6 -c copy cut.mp4 && mv cut.mp4 "$f"; done
        exit 0
        """)
        let result = try await engine(short).run(try request("talk.mp4", 0, 40)) { _ in }
        XCTAssertEqual(calls, 4)
        try await assertSmoothRamp(result.url, start: 0, length: 40, total: 44, fps: 10)
    }

    func testGivesUpThenResumesFromFinishedParts() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        let request = try request("talk.mp4", 0, 40)
        let broken = try wrapped("[ $n -ge 2 ] && { echo 'ERROR: HTTP Error 503' >&2; exit 1; }\nexec \"$real\" \"$@\"")
        do {
            _ = try await engine(broken).run(request) { _ in }
            XCTFail("should have thrown")
        } catch {
            XCTAssertEqual(error as? ClipError, .partFailed(part: 2, of: 3, attempts: 3, reason: "yt-dlp failed: HTTP Error 503"))
        }
        XCTAssertEqual(files(in: output), [])
        try FileManager.default.removeItem(at: folder.appendingPathComponent("calls"))
        let result = try await engine(try wrapped("exec \"$real\" \"$@\"")).run(request) { _ in }
        XCTAssertEqual(calls, 2, "part 1 is reused")
        XCTAssertEqual(result.measuredLength, 40, accuracy: 0.15)
    }

    func testStalledDownloadIsStoppedAndRetried() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 20)
        let stuck = try wrapped("[ $n = 1 ] && exec sleep 300\nexec \"$real\" \"$@\"")
        let engine = ClipEngine(tools: stuck, workRoot: work, planner: planner,
                                retry: RetryPolicy(attempts: 2, firstDelay: 0.05, stallTimeout: 8))
        let result = try await engine.run(try request("talk.mp4", 2, 12)) { _ in }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(result.measuredLength, 10, accuracy: 0.15)
    }

    // MARK: Lost connection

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

    func fragileEngine(_ tools: Toolchain, attempts: Int = 1, freeRepeats: Int = 3) -> ClipEngine {
        ClipEngine(tools: tools, workRoot: work, planner: planner,
                   retry: RetryPolicy(attempts: attempts, firstDelay: 0.05, stallTimeout: 60, freeRepeats: freeRepeats),
                   connection: fakeConnection())
    }

    func testLostConnectionIsWaitedOutWithoutUsingATry() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        let offline = folder.appendingPathComponent("offline")
        let flaky = try wrapped("[ $n = 2 ] && { touch '\(offline.path)'; echo 'ERROR: Failed to resolve' >&2; exit 1; }\nexec \"$real\" \"$@\"")
        let stages = Stages()
        let result = try await fragileEngine(flaky).run(try request("talk.mp4", 0, 40)) { progress in
            stages.note(progress.stage)
            guard progress.stage == "Waiting for connection" else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { try? FileManager.default.removeItem(at: offline) }
        }
        XCTAssertEqual(calls, 4, "three parts and one free repeat, with only one try allowed")
        XCTAssertTrue(stages.all.contains("Waiting for connection"), "\(stages.all)")
        XCTAssertFalse(stages.all.contains { $0.contains("(try") }, "\(stages.all)")
        try await assertSmoothRamp(result.url, start: 0, length: 40, total: 44, fps: 10)
    }

    func testSleepAndShortDropsDoNotUseATry() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 20)
        let flaky = try wrapped("""
        [ $n = 1 ] && { echo x >> '\(folder.path)/naps'; exit 1; }
        [ $n = 2 ] && { echo x >> '\(folder.path)/drops'; exit 1; }
        exec "$real" "$@"
        """)
        let result = try await fragileEngine(flaky).run(try request("talk.mp4", 2, 12)) { _ in }
        XCTAssertEqual(calls, 3)
        XCTAssertEqual(result.measuredLength, 10, accuracy: 0.15)
    }

    func testReadingTheLinkSurvivesALostConnection() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 20)
        let script = folder.appendingPathComponent("yt-dlp")
        try """
        #!/bin/sh
        [ -e '\(folder.path)/failed' ] && exec '\(tools.ytdlp!.path)' "$@"
        touch '\(folder.path)/failed'; echo x >> '\(folder.path)/drops'; exit 1
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let fragile = Toolchain(ffmpeg: tools.ffmpeg, ffprobe: tools.ffprobe, ytdlp: script)
        let result = try await fragileEngine(fragile).run(try request("talk.mp4", 2, 12)) { _ in }
        XCTAssertEqual(result.measuredLength, 10, accuracy: 0.15)
    }

    func testRealErrorsStillCountWhileOnline() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 20)
        let broken = try wrapped("echo 'ERROR: HTTP Error 503' >&2; exit 1")
        let stages = Stages()
        do {
            _ = try await fragileEngine(broken, attempts: 3).run(try request("talk.mp4", 2, 12)) { stages.note($0.stage) }
            XCTFail("should have thrown")
        } catch {
            XCTAssertEqual(error as? ClipError, .partFailed(part: 1, of: 1, attempts: 3, reason: "yt-dlp failed: HTTP Error 503"))
        }
        XCTAssertEqual(calls, 3)
        XCTAssertFalse(stages.all.contains("Waiting for connection"), "\(stages.all)")
    }

    func testFreeRepeatsAreLimited() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 20)
        let hopeless = try wrapped("echo x >> '\(folder.path)/drops'; echo 'ERROR: Failed to resolve' >&2; exit 1")
        do {
            _ = try await fragileEngine(hopeless, attempts: 2, freeRepeats: 3).run(try request("talk.mp4", 2, 12)) { _ in }
            XCTFail("should have thrown")
        } catch {
            XCTAssertEqual(error as? ClipError, .partFailed(part: 1, of: 1, attempts: 2, reason: "yt-dlp failed: Failed to resolve"))
        }
        XCTAssertEqual(calls, 5, "three free repeats for the whole part, then two tries")
    }

    func testCancelWhileWaitingForTheConnection() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 20)
        let offline = try wrapped("touch '\(folder.path)/offline'; exit 1")
        let engine = fragileEngine(offline)
        let request = try request("talk.mp4", 2, 12)
        let waiting = expectation(description: "waiting")
        waiting.assertForOverFulfill = false
        let task = Task { try await engine.run(request) { if $0.stage == "Waiting for connection" { waiting.fulfill() } } }
        await fulfillment(of: [waiting], timeout: 30)
        let asked = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("should have thrown") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(asked), 1)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(files(in: output), [])
    }

    func testMissingPageFails() async throws {
        do {
            _ = try await engine(tools).run(try request("nothing.mp4", 0, 5)) { _ in }
            XCTFail("should have thrown")
        } catch let error as ToolError {
            XCTAssertTrue(error.localizedDescription.contains("404"), error.localizedDescription)
        }
    }

    func testCancelStopsYtdlpAndItsFFmpeg() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 1200, fps: "30")
        let engine = ClipEngine(tools: tools, workRoot: work)
        let request = try request("talk.mp4", 0, 800)
        let downloading = expectation(description: "download under way")
        downloading.assertForOverFulfill = false
        let task = Task { try await engine.run(request) { if $0.fraction > 0.001 { downloading.fulfill() } } }
        await fulfillment(of: [downloading], timeout: 60)
        let asked = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("should have thrown") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(asked), 4.5, "stopped by the interrupt, not by the forced kill")
        try await Task.sleep(nanoseconds: 500_000_000)
        let processes = try await ToolRunner(environment: tools.environment).run(URL(fileURLWithPath: "/bin/ps"), ["-axww", "-o", "args"])
        let left = String(decoding: processes, as: UTF8.self).split(separator: "\n").filter { $0.contains("ffmpeg") && $0.contains(site) }
        XCTAssertEqual(left, [], "no ffmpeg left running")
    }
}
