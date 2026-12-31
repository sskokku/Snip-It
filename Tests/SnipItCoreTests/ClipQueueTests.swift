import XCTest
@testable import SnipItCore

@MainActor
final class ClipQueueTests: XCTestCase {
    final class SleepLog { var blocks = 0; var releases = 0 }

    func request(_ end: Double) -> ClipRequest {
        ClipRequest(source: .file(URL(fileURLWithPath: "/a.mp4")), range: try! ClipRange(start: 0, end: end),
                    outputDirectory: URL(fileURLWithPath: "/out"))
    }

    func queue(_ log: SleepLog, _ worker: @escaping ClipQueue.Worker) -> ClipQueue {
        ClipQueue(worker: worker, blockSleep: { log.blocks += 1; return { log.releases += 1 } })
    }

    func waitUntil(_ condition: @escaping () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(condition(), "timed out")
    }

    func testRunsInOrderAndBlocksSleepOnlyWhileRunning() async throws {
        let log = SleepLog()
        let q = queue(log) { request, progress in
            progress(ClipProgress(stage: "Cutting", fraction: 0.5))
            try await Task.sleep(nanoseconds: 50_000_000)
            if request.range.end == 2 { throw LengthError.tooShort(track: "video", actual: 1, expected: 2) }
            return FinishedClip(url: URL(fileURLWithPath: "/out/x"), measuredLength: request.range.end)
        }
        XCTAssertEqual(log.blocks, 0)
        q.add([request(1), request(2), request(3)])
        XCTAssertEqual([log.blocks, log.releases], [1, 0])
        try await waitUntil { q.items[0].state == .running(ClipProgress(stage: "Cutting", fraction: 0.5)) }
        XCTAssertEqual(q.items[1].state, .waiting)
        try await waitUntil { !q.isRunning }
        XCTAssertEqual([log.blocks, log.releases], [1, 1])
        guard case .done = q.items[0].state, case .failed(let why) = q.items[1].state, case .done = q.items[2].state else {
            return XCTFail("\(q.items.map(\.state))")
        }
        XCTAssertTrue(why.contains("short"), why)
    }

    func testCancelRetryAndRemove() async throws {
        let log = SleepLog()
        let q = queue(log) { request, _ in
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return FinishedClip(url: URL(fileURLWithPath: "/out/x"), measuredLength: 1)
        }
        let (a, b) = (request(1), request(2))
        q.add([a, b])
        try await waitUntil { q.items[0].state != .waiting }
        q.remove(a.id)
        XCTAssertEqual(q.items.count, 2, "a running clip has to be cancelled first")
        q.cancel(b.id)
        XCTAssertEqual(q.items[1].state, .cancelled)
        q.cancel(a.id)
        try await waitUntil { !q.isRunning }
        XCTAssertEqual(q.items[0].state, .cancelled)
        q.retry(a.id)
        XCTAssertTrue(q.isRunning)
        XCTAssertEqual(log.blocks, 2)
        await q.stop()
        XCTAssertEqual(log.releases, 2)
        q.remove(a.id)
        XCTAssertEqual(q.items.map(\.id), [b.id])
    }

    func testSaysWhichLinksAreStillWanted() async throws {
        let (a, b) = (URL(string: "http://x/a")!, URL(string: "http://x/b")!)
        final class Wanted: @unchecked Sendable { let lock = NSLock(); var all: [Set<URL>] = [] }
        let wanted = Wanted()
        let q = ClipQueue(worker: { _, _ in throw LengthError.unknown(track: "file") },
                          keepRecordings: { links in wanted.lock.withLock { wanted.all.append(links) } }, blockSleep: { {} })
        func clip(_ link: URL) throws -> ClipRequest {
            ClipRequest(source: .link(link), range: try ClipRange(start: 0, end: 1), outputDirectory: URL(fileURLWithPath: "/out"))
        }
        let last = try clip(b)
        q.add([try clip(a), try clip(a), try clip(b), last])
        q.cancel(last.id)
        try await waitUntil { !q.isRunning }
        XCTAssertEqual(wanted.lock.withLock { wanted.all }, [[a, b], [a, b], [b], []], "after the cancel, then after each clip")
    }
}
