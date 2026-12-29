import XCTest
@testable import SnipItCore

final class LocalClipTests: MediaTestCase {
    func clip(_ file: URL, _ start: Double, _ end: Double, check: LengthCheck = LengthCheck()) async throws -> FinishedClip {
        try await ClipEngine(tools: tools, workRoot: work, check: check)
            .run(ClipRequest(source: .file(file), range: ClipRange(start: start, end: end), outputDirectory: output)) { _ in }
    }

    func testCutsTheRightStretch() async throws {
        let source = try await makeRecording("talk one.mp4", seconds: 60)
        let result = try await clip(source, 12.3, 42.3)
        XCTAssertEqual(result.measuredLength, 30, accuracy: 0.15)
        XCTAssertEqual(result.url.lastPathComponent, "talk one 0.12.300-0.42.300.mp4")
        let levels = try await brightness(of: result.url)
        XCTAssertEqual(levels.count, 300, accuracy: 1)
        // ffmpeg's limited-to-full range conversion: gray = (Y - 16) * 255 / 219
        func gray(at time: Double) -> Double { (40 + 160 * time / 60 - 16) * 255 / 219 }
        XCTAssertEqual(levels.first!, gray(at: 12.3), accuracy: 3)
        XCTAssertEqual(levels.last!, gray(at: 42.2), accuracy: 3)
        XCTAssertEqual(files(in: work), [], "work files are removed after success")
    }

    func testNeverOverwrites() async throws {
        let source = try await makeRecording("a.mp4", seconds: 10)
        let first = try await clip(source, 1, 4)
        let second = try await clip(source, 1, 4)
        XCTAssertNotEqual(first.url, second.url)
        XCTAssertEqual(files(in: output).count, 2)
    }

    func testEndPastTheRecordingIsRefused() async throws {
        let source = try await makeRecording("a.mp4", seconds: 10)
        do {
            _ = try await clip(source, 5, 20)
            XCTFail("should have thrown")
        } catch let error as ClipError {
            guard case .pastTheEnd = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(files(in: output), [])
    }

    func testSoundThatStopsEarlyIsNotComplete() async throws {
        let source = try await makeRecording("a.mp4", seconds: 20, audioSeconds: 8)
        do {
            _ = try await clip(source, 2, 18)
            XCTFail("should have thrown")
        } catch let error as LengthError {
            guard case .tooShort(track: "audio", _, _) = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(files(in: output), [], "a short file never reaches the output folder")
    }

    func testAudioOnlyAndSilentVideo() async throws {
        let voice = try await makeRecording("voice.m4a", seconds: 20, video: false)
        let audio = try await clip(voice, 3, 13)
        XCTAssertEqual(audio.url.pathExtension, "m4a")
        XCTAssertEqual(audio.measuredLength, 10, accuracy: 0.1)
        let silent = try await makeRecording("silent.mp4", seconds: 20, audio: false)
        let video = try await clip(silent, 3, 13)
        XCTAssertEqual(video.measuredLength, 10, accuracy: 0.15)
    }

    func testScreenRecordingThatSitsOnOneFrame() async throws {
        // Variable frame rate: nothing changes on screen between 2 and 18 seconds.
        let steady = try await makeRecording("steady.mp4", seconds: 20)
        let sparse = folder.appendingPathComponent("sparse.mp4")
        try await ToolRunner(environment: tools.environment).run(tools.ffmpeg,
            ["-v", "error", "-i", steady.path, "-vf", "select='lt(t,2)+gt(t,18)'", "-fps_mode", "vfr", "-c:a", "copy", sparse.path])
        let result = try await clip(sparse, 1, 12)
        XCTAssertEqual(result.measuredLength, 11, accuracy: 0.15)
    }

    func testCancelStopsQuicklyAndLeavesNoOutput() async throws {
        let source = try await makeRecording("long.mp4", seconds: 600)
        let task = Task { try await self.clip(source, 0, 600) }
        try await Task.sleep(nanoseconds: 400_000_000)
        let asked = Date()
        task.cancel()
        do { _ = try await task.value; XCTFail("should have thrown") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(asked), 6)
        XCTAssertEqual(files(in: output), [])
    }
}
