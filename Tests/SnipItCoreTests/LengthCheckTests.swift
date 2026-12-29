import XCTest
@testable import SnipItCore

final class LengthCheckTests: XCTestCase {
    func info(_ duration: Double?, video: Double?, audio: Double?, hasVideo: Bool = true, hasAudio: Bool = true) -> MediaInfo {
        MediaInfo(duration: duration,
                  video: hasVideo ? .init(duration: video, frameRate: 30) : nil,
                  audio: hasAudio ? .init(duration: audio, frameRate: nil) : nil)
    }

    func testMatchingLengthPasses() throws {
        XCTAssertEqual(try LengthCheck().verify(info(60.02, video: 60, audio: 60.02), expected: 60), 60, accuracy: 0.03)
    }

    func testToleranceEdges() {
        let check = LengthCheck(tolerance: 0.5)
        XCTAssertNoThrow(try check.verify(info(59.6, video: 59.6, audio: 59.6), expected: 60))
        XCTAssertThrowsError(try check.verify(info(59.4, video: 59.4, audio: 59.4), expected: 60)) {
            XCTAssertEqual($0 as? LengthError, .tooShort(track: "video", actual: 59.4, expected: 60))
        }
        XCTAssertThrowsError(try check.verify(info(61, video: 61, audio: 61), expected: 60)) {
            XCTAssertEqual($0 as? LengthError, .tooLong(track: "video", actual: 61, expected: 60))
        }
    }

    func testToleranceDoesNotGrowWithLength() {
        XCTAssertThrowsError(try LengthCheck().verify(info(3598, video: 3598, audio: 3598), expected: 3600))
    }

    func testOneShortTrackFailsEvenWhenTheFileLooksFullLength() {
        XCTAssertThrowsError(try LengthCheck().verify(info(60, video: 60, audio: 31), expected: 60)) {
            XCTAssertEqual($0 as? LengthError, .tooShort(track: "audio", actual: 31, expected: 60))
        }
        XCTAssertThrowsError(try LengthCheck().verify(info(60, video: 12, audio: 60), expected: 60))
    }

    func testUnknownLengthIsNeverAPass() {
        XCTAssertThrowsError(try LengthCheck().verify(info(nil, video: nil, audio: nil), expected: 60))
        XCTAssertThrowsError(try LengthCheck().verify(info(60, video: nil, audio: 60), expected: 60))
        XCTAssertThrowsError(try LengthCheck().verify(info(.nan, video: .nan, audio: .nan), expected: 60))
        XCTAssertThrowsError(try LengthCheck().verify(info(60, video: nil, audio: nil, hasVideo: false, hasAudio: false), expected: 60))
    }

    func testMissingTrackFailsWhenTheSourceHadOne() {
        let silent = info(60, video: 60, audio: nil, hasAudio: false)
        XCTAssertNoThrow(try LengthCheck().verify(silent, expected: 60))
        XCTAssertThrowsError(try LengthCheck().verify(silent, expected: 60, needsAudio: true)) {
            XCTAssertEqual($0 as? LengthError, .missingTrack("audio"))
        }
    }

    func testReadsFFprobeJSON() throws {
        let json = #"""
        {"streams":[
          {"codec_type":"video","r_frame_rate":"30000/1001","duration":"12.5","disposition":{"attached_pic":0}},
          {"codec_type":"audio","r_frame_rate":"0/0","tags":{"DURATION":"00:00:12.480000000"}},
          {"codec_type":"video","r_frame_rate":"90000/1","disposition":{"attached_pic":1}}],
         "format":{"duration":"12.500000"}}
        """#
        let media = try MediaInfo(ffprobeJSON: Data(json.utf8))
        XCTAssertEqual(media.duration, 12.5)
        XCTAssertEqual(media.video?.duration, 12.5)
        XCTAssertEqual(media.video?.frameRate ?? 0, 29.97, accuracy: 0.001)
        XCTAssertEqual(media.audio?.duration ?? 0, 12.48, accuracy: 0.0001)
        XCTAssertThrowsError(try MediaInfo(ffprobeJSON: Data("{}".utf8)))
    }

    func testCoverArtIsNotVideo() throws {
        let json = #"{"streams":[{"codec_type":"audio","duration":"5"},{"codec_type":"video","disposition":{"attached_pic":1}}],"format":{"duration":"5"}}"#
        XCTAssertNil(try MediaInfo(ffprobeJSON: Data(json.utf8)).video)
    }
}
