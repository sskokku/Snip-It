import Foundation

public struct MediaInfo: Equatable, Sendable {
    public struct Track: Equatable, Sendable {
        public var duration: Double?
        public var frameRate: Double?
        public init(duration: Double?, frameRate: Double?) {
            self.duration = duration
            self.frameRate = frameRate
        }
    }

    public var duration: Double?
    public var video: Track?
    public var audio: Track?

    public init(duration: Double?, video: Track?, audio: Track?) {
        self.duration = duration
        self.video = video
        self.audio = audio
    }

    /// Output of `ffprobe -show_format -show_streams -of json`.
    public init(ffprobeJSON data: Data) throws {
        struct Probe: Decodable {
            struct Stream: Decodable {
                var codec_type: String?
                var r_frame_rate: String?
                var duration: String?
                var tags: [String: String]?
                var disposition: [String: Int]?
            }
            struct Format: Decodable { var duration: String? }
            var streams: [Stream]?
            var format: Format?
        }
        let probe = try JSONDecoder().decode(Probe.self, from: data)
        func track(_ kind: String) -> Track? {
            // Cover art is reported as a video stream; it isn't one.
            guard let s = probe.streams?.first(where: { $0.codec_type == kind && $0.disposition?["attached_pic"] != 1 })
            else { return nil }
            let tagged = s.tags?.first { $0.key.uppercased() == "DURATION" }
                .flatMap { try? TimeParser.seconds(from: String($0.value.prefix(12))) }
            let rate = (s.r_frame_rate ?? "").split(separator: "/").compactMap { Double($0) }
            let fps = rate.count == 2 && rate[0] > 0 && rate[1] > 0 ? rate[0] / rate[1] : nil
            return Track(duration: s.duration.flatMap(Double.init) ?? tagged, frameRate: fps)
        }
        self.init(duration: probe.format?.duration.flatMap(Double.init), video: track("video"), audio: track("audio"))
        if video == nil && audio == nil { throw LengthError.missingTrack("video or audio") }
    }
}

public enum LengthError: LocalizedError, Equatable {
    case tooShort(track: String, actual: Double, expected: Double)
    case tooLong(track: String, actual: Double, expected: Double)
    case unknown(track: String)
    case missingTrack(String)

    public var errorDescription: String? {
        switch self {
        case let .tooShort(track, actual, expected):
            "The \(track) is short: \(TimeParser.string(from: actual)) instead of \(TimeParser.string(from: expected))."
        case let .tooLong(track, actual, expected):
            "The \(track) is too long: \(TimeParser.string(from: actual)) instead of \(TimeParser.string(from: expected))."
        case let .unknown(track): "ffprobe couldn't measure the \(track), so its length can't be confirmed."
        case let .missingTrack(track): "The file has no \(track)."
        }
    }
}

public struct LengthCheck: Sendable {
    /// Fixed, whatever the clip length. A percentage would let long clips lose whole minutes.
    public let tolerance: Double
    public init(tolerance: Double = 0.5) { self.tolerance = tolerance }

    /// Returns the measured length, or throws. Every track must be the right length, because a file
    /// whose sound stops early still reports a full-length container.
    @discardableResult
    public func verify(_ media: MediaInfo, expected: Double, needsVideo: Bool = false, needsAudio: Bool = false) throws -> Double {
        if needsVideo && media.video == nil { throw LengthError.missingTrack("video") }
        if needsAudio && media.audio == nil { throw LengthError.missingTrack("audio") }
        let tracks = [("video", media.video), ("audio", media.audio)].compactMap { name, t in t.map { (name, $0.duration) } }
        guard !tracks.isEmpty else { throw LengthError.missingTrack("video or audio") }
        for (name, duration) in tracks + [("file", media.duration)] {
            guard let duration, duration.isFinite else { throw LengthError.unknown(track: name) }
            if duration < expected - tolerance { throw LengthError.tooShort(track: name, actual: duration, expected: expected) }
            if duration > expected + tolerance { throw LengthError.tooLong(track: name, actual: duration, expected: expected) }
        }
        return media.duration!
    }
}
