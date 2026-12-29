import XCTest
@testable import SnipItCore

final class TimeParserTests: XCTestCase {
    func testAcceptedFormats() throws {
        let cases: [(String, Double)] = [
            ("0", 0), ("90", 90), ("90.5", 90.5),
            ("1:30", 90), ("01:30", 90), ("90:00", 5400),
            ("1:02:03", 3723), ("01:02:03.250", 3723.25), ("10:00:00", 36000),
            ("1h2m3s", 3723), ("1h 2m 3s", 3723), ("45m", 2700), ("2H", 7200), ("1m30.5s", 90.5),
            ("  12:34 ", 754),
        ]
        for (text, expected) in cases {
            XCTAssertEqual(try TimeParser.seconds(from: text), expected, accuracy: 0.0001, text)
        }
    }

    func testRejectedInput() {
        let bad = ["", "   ", "abc", "-5", "-1:00", "1:60", "1:75:00", "1:00:60", "1:2:3:4", "1:", ":30",
                   "1::2", "1.5:00", "5m2h", "1h1h", "1e3", "nan", "inf", "0x10", "1:-5", "+5", "12:34pm", "١"]
        for text in bad {
            XCTAssertThrowsError(try TimeParser.seconds(from: text), "'\(text)' should be rejected")
        }
    }

    func testFormatRoundTrips() throws {
        XCTAssertEqual(TimeParser.string(from: 0), "0:00")
        XCTAssertEqual(TimeParser.string(from: 754), "12:34")
        XCTAssertEqual(TimeParser.string(from: 3723), "1:02:03")
        XCTAssertEqual(TimeParser.string(from: 3723.25), "1:02:03.250")
        XCTAssertEqual(TimeParser.string(from: 59.9999), "1:00")
        for value in [0, 1, 59.5, 60, 3599.999, 3600, 86400.125] {
            XCTAssertEqual(try TimeParser.seconds(from: TimeParser.string(from: value)), value, accuracy: 0.0005)
        }
    }

    func testRangeNeedsEndAfterStart() throws {
        let range = try ClipRange(startText: "1:00", endText: "2:30")
        XCTAssertEqual(range.duration, 90)
        XCTAssertThrowsError(try ClipRange(startText: "2:00", endText: "2:00"))
        XCTAssertThrowsError(try ClipRange(startText: "3:00", endText: "2:00"))
        XCTAssertThrowsError(try ClipRange(startText: "1:00", endText: ""))
    }
}
