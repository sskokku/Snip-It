import XCTest
@testable import SnipItCore

/// The backup way to fetch a link, in overlapping parts. "No free space" rules out downloading the whole recording.
final class LinkClipTests: LinkTestCase {
    func engine(_ tools: Toolchain) -> ClipEngine {
        ClipEngine(tools: tools, workRoot: work, planner: planner, retry: retry, freeSpace: { _ in 0 })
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
                                retry: RetryPolicy(attempts: 2, firstDelay: 0.05, stallTimeout: 8), freeSpace: { _ in 0 })
        let result = try await engine.run(try request("talk.mp4", 2, 12)) { _ in }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(result.measuredLength, 10, accuracy: 0.15)
    }

    // MARK: Lost connection

    func fragileEngine(_ tools: Toolchain, attempts: Int = 1, freeRepeats: Int = 3) -> ClipEngine {
        ClipEngine(tools: tools, workRoot: work, planner: planner,
                   retry: RetryPolicy(attempts: attempts, firstDelay: 0.05, stallTimeout: 60, freeRepeats: freeRepeats),
                   connection: fakeConnection(), freeSpace: { _ in 0 })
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
        let engine = ClipEngine(tools: tools, workRoot: work, freeSpace: { _ in 0 })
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
