import XCTest
@testable import SnipItCore

/// The usual way to fetch a link: download the whole recording once, then cut it here.
final class WholeDownloadTests: LinkTestCase {
    let plenty: @Sendable (URL) -> Int64? = { _ in 1 << 40 }

    /// Like `wrapped`, but link lookups answer with a length and size, which a plain file link doesn't have.
    /// `$whole` is 1 for a whole download and 0 for a part.
    func site(_ name: String, seconds: Double?, size: Int? = 1_000_000, format: String = "mp4", _ body: String = "exec \"$real\" \"$@\"") throws -> Toolchain {
        let script = folder.appendingPathComponent("yt-dlp")
        let info = ["\"title\": \"\(name)\"", "\"format_id\": \"\(format)\"", seconds.map { "\"duration\": \($0)" }, size.map { "\"filesize\": \($0)" }]
        try """
        #!/bin/sh
        real='\(tools.ytdlp!.path)'
        whole=1
        for a in "$@"; do
          [ "$a" = "-J" ] && { echo '{\(info.compactMap { $0 }.joined(separator: ", "))}'; exit 0; }
          [ "$a" = "--download-sections" ] && whole=0
        done
        echo x >> '\(folder.path)/calls'
        [ $whole = 1 ] && echo x >> '\(folder.path)/whole-calls'
        n=$(wc -l < '\(folder.path)/calls' | tr -d ' ')
        \(body)
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return Toolchain(ffmpeg: tools.ffmpeg, ffprobe: tools.ffprobe, ytdlp: script)
    }

    var wholeCalls: Int {
        ((try? String(contentsOf: folder.appendingPathComponent("whole-calls"), encoding: .utf8)) ?? "").filter { $0 == "x" }.count
    }

    func engine(_ tools: Toolchain, attempts: Int = 3, freeSpace: (@Sendable (URL) -> Int64?)? = nil) -> ClipEngine {
        ClipEngine(tools: tools, workRoot: work, planner: planner,
                   retry: RetryPolicy(attempts: attempts, firstDelay: 0.05, stallTimeout: 60, freeRepeats: 3),
                   connection: fakeConnection(), freeSpace: freeSpace ?? plenty)
    }

    func testCutsTheRightStretchFromOneDownload() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 60, fps: "30000/1001")
        let stages = Stages()
        let result = try await engine(try site("talk", seconds: 60)).run(try request("talk.mp4", 5.5, 55.5)) { stages.note($0.stage) }
        XCTAssertEqual([calls, wholeCalls], [1, 1])
        XCTAssertEqual(result.measuredLength, 50, accuracy: 0.1)
        XCTAssertEqual(result.url.lastPathComponent, "talk 0.05.500-0.55.500.mp4")
        XCTAssertEqual(stages.all, ["Reading link", "Downloading recording", "Cutting clip", "Checking length"])
        try await assertSmoothRamp(result.url, start: 5.5, length: 50, total: 60, fps: 30000.0 / 1001)
    }

    func testAudioOnly() async throws {
        _ = try await makeRecording("voice.m4a", seconds: 40, video: false)
        let result = try await engine(try site("voice", seconds: 40, format: "m4a")).run(try request("voice.m4a", 2, 36)) { _ in }
        XCTAssertEqual(wholeCalls, 1)
        XCTAssertEqual(result.url.pathExtension, "m4a")
        XCTAssertEqual(result.measuredLength, 34, accuracy: 0.1)
    }

    func testRetriesAWholeDownloadThatComesBackShort() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        // The first download covers the clip but not the recording. It must not be trusted.
        let short = try site("talk", seconds: 44, """
        "$real" "$@" || exit 1
        [ $n = 1 ] && for f in *; do '\(tools.ffmpeg.path)' -v error -i "$f" -t 30 -c copy cut.mp4 && mv cut.mp4 "$f"; done
        exit 0
        """)
        let result = try await engine(short).run(try request("talk.mp4", 2, 22)) { _ in }
        XCTAssertEqual([calls, wholeCalls], [2, 2])
        try await assertSmoothRamp(result.url, start: 2, length: 20, total: 44, fps: 10)
    }

    func testRetriesWhenOnlyTheSoundIsShort() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        let muted = try site("talk", seconds: 44, """
        "$real" "$@" || exit 1
        [ $n = 1 ] && for f in *; do '\(tools.ffmpeg.path)' -v error -i "$f" -t 10 -i "$f" -map 1:v -map 0:a -c copy cut.mp4 && mv cut.mp4 "$f"; done
        exit 0
        """)
        let result = try await engine(muted).run(try request("talk.mp4", 2, 22)) { _ in }
        XCTAssertEqual(result.measuredLength, 20, accuracy: 0.15)
        XCTAssertEqual([calls, wholeCalls], [2, 2])
    }

    func testFallsBackToPartsAfterEveryTryFails() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        let blocked = try site("talk", seconds: 44, "[ $whole = 1 ] && { echo 'ERROR: HTTP Error 403' >&2; exit 1; }\nexec \"$real\" \"$@\"")
        let engine = engine(blocked)
        let result = try await engine.run(try request("talk.mp4", 0, 40)) { _ in }
        XCTAssertEqual([calls, wholeCalls], [6, 3], "three whole tries, then three parts")
        try await assertSmoothRamp(result.url, start: 0, length: 40, total: 44, fps: 10)
        _ = try await engine.run(try request("talk.mp4", 0, 10)) { _ in }
        XCTAssertEqual([calls, wholeCalls], [7, 3], "the next clip from this link goes straight to parts")
    }

    func testFallsBackToPartsWhenItWillNotFit() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        let engine = engine(try site("talk", seconds: 44, size: 5_000_000_000), freeSpace: { _ in 6_000_000_000 })
        let result = try await engine.run(try request("talk.mp4", 0, 40)) { _ in }
        XCTAssertEqual([calls, wholeCalls], [3, 0])
        try await assertSmoothRamp(result.url, start: 0, length: 40, total: 44, fps: 10)
    }

    func testFallsBackToPartsWhenNothingIsKnown() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        _ = try await engine(try site("talk", seconds: nil, size: nil)).run(try request("talk.mp4", 0, 10)) { _ in }
        XCTAssertEqual([calls, wholeCalls], [1, 0])
    }

    func testLostConnectionNeitherUsesATryNorFallsBack() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        let flaky = try site("talk", seconds: 44, "[ $n = 1 ] && { echo x >> '\(folder.path)/drops'; exit 1; }\nexec \"$real\" \"$@\"")
        let stages = Stages()
        _ = try await engine(flaky, attempts: 1).run(try request("talk.mp4", 0, 40)) { stages.note($0.stage) }
        XCTAssertEqual([calls, wholeCalls], [2, 2])
        XCTAssertTrue(stages.all.contains("Waiting for connection"), "\(stages.all)")
    }

    @MainActor
    func testTwoClipsShareOneDownloadAndCleanUp() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        let engine = engine(try site("talk", seconds: 44))
        let root = work
        let q = ClipQueue(worker: { try await engine.run($0, progress: $1) },
                          keepRecordings: { ClipEngine.discardRecordings(keeping: $0, in: root) }, blockSleep: { {} })
        q.add([try request("talk.mp4", 1, 11), try request("talk.mp4", 20, 40)])
        await q.finish()
        let results = q.items.compactMap { if case .done(let clip) = $0.state { clip } else { nil } }
        XCTAssertEqual(results.map { $0.measuredLength.rounded() }, [10, 20], "\(q.items.map(\.state))")
        XCTAssertEqual([calls, wholeCalls], [1, 1])
        XCTAssertEqual(files(in: root), [])
    }

    @MainActor
    func testCleansUpAfterFailureAndCancel() async throws {
        _ = try await makeRecording("talk.mp4", seconds: 44)
        let slow = try site("talk", seconds: 44, "echo half > part.mp4.part; [ $whole = 1 ] && exec sleep 60\nexit 1")
        let slowEngine = engine(slow)
        let root = work
        let q = ClipQueue(worker: { try await slowEngine.run($0, progress: $1) },
                          discard: { slowEngine.discardWork(for: $0) },
                          keepRecordings: { ClipEngine.discardRecordings(keeping: $0, in: root) }, blockSleep: { {} })
        q.add([try request("talk.mp4", 1, 11)])
        for _ in 0..<500 where wholeCalls == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
        await q.stop()
        XCTAssertEqual(q.items[0].state, .cancelled)
        q.remove(q.items[0].id)
        XCTAssertEqual(files(in: root), [], "after a cancel")

        let failing = engine(try site("talk", seconds: 44, "exit 1"), attempts: 1)
        let r = ClipQueue(worker: { try await failing.run($0, progress: $1) },
                          discard: { failing.discardWork(for: $0) },
                          keepRecordings: { ClipEngine.discardRecordings(keeping: $0, in: root) }, blockSleep: { {} })
        r.add([try request("talk.mp4", 1, 11)])
        await r.finish()
        guard case .failed = r.items[0].state else { return XCTFail("\(r.items[0].state)") }
        r.remove(r.items[0].id)
        XCTAssertEqual(files(in: root), [], "after a failure")
    }

    func testCountsBytesAcrossPictureAndSound() {
        let counter = ByteCounter()
        XCTAssertEqual(counter.position(in: "[download] x\nbytes=100;\nbytes=900;\n"), 900)
        XCTAssertNil(counter.position(in: "bytes=NA;\nbytes=12"), "a line that was cut off is not a number yet")
        XCTAssertEqual(counter.position(in: "bytes=50;\n"), 950, "the second file starts again from zero")
        XCTAssertEqual(counter.position(in: "bytes=200;\n"), 1100)
    }
}
