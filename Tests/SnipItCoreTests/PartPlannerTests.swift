import XCTest
@testable import SnipItCore

final class PartPlannerTests: XCTestCase {
    let planner = PartPlanner()

    func testDefaultsAreFifteenMinutesWithThirtySecondOverlap() {
        XCTAssertEqual(planner.partLength, 900)
        XCTAssertEqual(planner.overlap, 30)
    }

    func testShortClipIsOnePart() throws {
        let parts = planner.plan(try ClipRange(start: 100, end: 400))
        XCTAssertEqual(parts, [PlannedPart(index: 0, start: 100, end: 400, keepStart: 100, keepEnd: 400)])
    }

    func testExactlyFifteenMinutesIsOnePart() throws {
        XCTAssertEqual(planner.plan(try ClipRange(start: 0, end: 900)).count, 1)
    }

    func testOneSecondOverFifteenMinutes() throws {
        let parts = planner.plan(try ClipRange(start: 0, end: 901))
        XCTAssertEqual(parts.map(\.start), [0, 870])
        XCTAssertEqual(parts.map(\.end), [900, 901])
    }

    func testOneHourStartingMidRecording() throws {
        let parts = planner.plan(try ClipRange(start: 1000, end: 4600))
        XCTAssertEqual(parts.map(\.start), [1000, 1870, 2740, 3610, 4480])
        XCTAssertEqual(parts.map(\.end), [1900, 2770, 3640, 4510, 4600])
        // Cuts fall mid-overlap, 15 seconds from either part's edge.
        XCTAssertEqual(parts.map(\.keepEnd), [1885, 2755, 3625, 4495, 4600])
    }

    func testInvariantsAcrossManyLengths() throws {
        for length in stride(from: 0.5, through: 15000, by: 61.37) {
            let range = try ClipRange(start: 12.25, end: 12.25 + length)
            for fps in [nil, 30000.0 / 1001, 25] {
                let parts = planner.plan(range, frameRate: fps)
                XCTAssertEqual(parts.first?.start, range.start)
                XCTAssertEqual(parts.last?.end, range.end)
                XCTAssertEqual(parts.first?.keepStart, range.start)
                XCTAssertEqual(parts.last?.keepEnd, range.end)
                for part in parts {
                    XCTAssertLessThanOrEqual(part.duration, 900 + 1e-6)
                    XCTAssertGreaterThanOrEqual(part.keepStart, part.start)
                    XCTAssertLessThanOrEqual(part.keepEnd, part.end)
                    XCTAssertGreaterThan(part.keepEnd, part.keepStart)
                }
                for (a, b) in zip(parts, parts.dropFirst()) {
                    XCTAssertEqual(a.end - b.start, 30, accuracy: 1e-6)
                    XCTAssertEqual(a.keepEnd, b.keepStart, "no gap and no repeat")
                }
                XCTAssertEqual(parts.reduce(0) { $0 + $1.keepEnd - $1.keepStart }, length, accuracy: 1e-6)
            }
        }
    }

    func testCutsLandOnFrameBoundaries() throws {
        // Otherwise sound and picture drift by a fraction of a frame at each join.
        let fps = 30000.0 / 1001
        for part in planner.plan(try ClipRange(start: 7, end: 9007), frameRate: fps).dropLast() {
            let frames = (part.keepEnd - 7) * fps
            XCTAssertEqual(frames, frames.rounded(), accuracy: 1e-6)
        }
    }
}
