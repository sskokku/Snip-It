import Foundation

public struct RetryPolicy: Sendable {
    public let attempts: Int
    /// Doubles after every failure.
    public let firstDelay: Double
    public let stallTimeout: Double
    /// How often one part may start again without using a try, after a lost connection or sleep.
    public let freeRepeats: Int

    public init(attempts: Int = 4, firstDelay: Double = 3, stallTimeout: Double = 180, freeRepeats: Int = 20) {
        self.attempts = attempts
        self.firstDelay = firstDelay
        self.stallTimeout = stallTimeout
        self.freeRepeats = freeRepeats
    }
}

/// What yt-dlp says about a link.
struct LinkInfo: Decodable, Equatable {
    var _type: String?
    var title: String?
    var duration: Double?
    var is_live: Bool?
    var live_status: String?
    var format_id: String?
    var vcodec: String?
    var acodec: String?
    var filesize: Double?
    var filesize_approx: Double?
    /// Thousands of bits per second.
    var tbr: Double?
    /// Picture and sound, when the site keeps them apart.
    var requested_formats: [Stream]?

    struct Stream: Decodable, Equatable {
        var filesize: Double?
        var filesize_approx: Double?
    }

    /// The size of the whole recording. When the site gives none, it is worked out from the length, on the high side.
    var expectedBytes: Double? {
        if let size = filesize ?? filesize_approx { return size }
        let sizes = (requested_formats ?? []).compactMap { $0.filesize ?? $0.filesize_approx }
        if !sizes.isEmpty, sizes.count == requested_formats?.count { return sizes.reduce(0, +) }
        return duration.map { $0 * (tbr ?? 8000) * 125 }
    }

    // A nil codec means "unknown", which is common for direct file links.
    var surelyHasVideo: Bool { vcodec != nil && vcodec != "none" }
    var surelyHasAudio: Bool { acodec != nil && acodec != "none" }
}

extension ClipEngine {
    /// Up to 1080p. Every part is re-encoded, and 4K would make that several times slower.
    static let formatChoice = "bv*[height<=1080]+ba/b[height<=1080]/bv*+ba/b/ba"

    func fetchLink(_ link: URL, _ range: ClipRange, in work: URL, _ progress: @escaping Progress) async throws -> Draft {
        guard let ytdlp = tools.ytdlp else { throw ToolError.notInstalled(["yt-dlp"]) }
        var linkRepeats = retry.freeRepeats
        let info = try await repeatingWhenInterrupted(&linkRepeats) {
            progress(ClipProgress(stage: "Waiting for connection", fraction: 0))
        } work: {
            progress(ClipProgress(stage: "Reading link", fraction: 0))
            return try await describe(link, ytdlp)
        }
        if let length = info.duration, range.end > length + check.tolerance { throw ClipError.pastTheEnd(length: length) }

        if let recording = try await wholeRecording(link, ytdlp, info: info, through: range.end, progress) {
            return try await cut(recording.file, recording.media, range, title: info.title ?? "Clip", in: work) { done in
                progress(ClipProgress(stage: "Cutting clip", fraction: 0.85 + done * 0.13))
            }
        }
        return try await fetchInParts(link, ytdlp, info: info, range, in: work, progress)
    }

    // MARK: Overlapping parts

    /// The backup, for when the whole recording can't be downloaded or won't fit on the disk.
    private func fetchInParts(_ link: URL, _ ytdlp: URL, info: LinkInfo, _ range: ClipRange, in work: URL,
                              _ progress: @escaping Progress) async throws -> Draft {
        // Parts are filed by format, so a retry never joins two different formats.
        let format = info.format_id ?? "b"
        let partsFolder = work.appendingPathComponent("parts-" + format.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined())
        try FileManager.default.createDirectory(at: partsFolder, withIntermediateDirectories: true)

        let plan = planner.plan(range)
        var files: [URL] = []
        var measured: [MediaInfo] = []
        for part in plan {
            let file = partsFolder.appendingPathComponent("part-\(part.index).mp4")
            let stage = plan.count == 1 ? "Downloading" : "Downloading part \(part.index + 1) of \(plan.count)"
            let report: @Sendable (Double, String) -> Void = { done, note in
                let share = (Double(part.index) + min(done / part.duration, 1)) / Double(plan.count)
                progress(ClipProgress(stage: stage + note, fraction: share * 0.85))
            }
            let waiting = {
                progress(ClipProgress(stage: "Waiting for connection", fraction: Double(part.index) / Double(plan.count) * 0.85))
            }
            measured.append(try await fetch(part, of: plan.count, from: link, ytdlp, format: format, info: info, to: file,
                                            waiting: waiting, report))
            files.append(file)
        }

        let draft = work.appendingPathComponent("draft.mp4")
        let (hasVideo, hasAudio) = (measured[0].video != nil, measured[0].audio != nil)
        if plan.count == 1 {
            try? FileManager.default.removeItem(at: draft)
            try FileManager.default.copyItem(at: files[0], to: draft)
        } else {
            let fps = measured[0].video?.frameRate
            try await join(files, planner.plan(range, frameRate: fps), fps: fps, hasVideo: hasVideo, hasAudio: hasAudio, to: draft) { time in
                progress(ClipProgress(stage: "Joining \(plan.count) parts", fraction: 0.85 + min(time / range.duration, 1) * 0.13))
            }
        }
        return Draft(file: draft, title: info.title ?? "Clip", hasVideo: hasVideo, hasAudio: hasAudio)
    }

    /// Runs `work`, and runs it again if it failed because the connection went away or the Mac slept.
    /// Each repeat uses up one of `repeats`. After that, and for any other failure, the error is passed on.
    func repeatingWhenInterrupted<T>(_ repeats: inout Int, waiting: () -> Void, work: () async throws -> T) async throws -> T {
        while true {
            let start = connection.mark()
            do {
                return try await work()
            } catch {
                try Task.checkCancellation()
                if !connection.interrupted(since: start) { try await Task.sleep(nanoseconds: UInt64(connection.grace * 1e9)) }
                guard repeats > 0, connection.interrupted(since: start) else { throw error }
                repeats -= 1
                waiting()
                try await connection.waitUntilSteady()
            }
        }
    }

    private func describe(_ link: URL, _ ytdlp: URL) async throws -> LinkInfo {
        let json = try await runner.run(ytdlp, ["--ignore-config", "--no-playlist", "--flat-playlist", "--no-warnings",
                                                "-f", Self.formatChoice, "-J", "--", link.absoluteString])
        guard let info = try? JSONDecoder().decode(LinkInfo.self, from: json) else { throw ClipError.unreadableLink }
        if info._type == "playlist" || info._type == "multi_video" { throw ClipError.playlist }
        if info.is_live == true || info.live_status == "is_upcoming" { throw ClipError.liveStream }
        return info
    }

    /// Downloads one part, with retries, until ffprobe agrees it is the right length.
    private func fetch(_ part: PlannedPart, of total: Int, from link: URL, _ ytdlp: URL, format: String, info: LinkInfo,
                       to file: URL, waiting: () -> Void, _ report: @escaping @Sendable (Double, String) -> Void) async throws -> MediaInfo {
        func measure(_ url: URL) async throws -> MediaInfo {
            let media = try await probe(url)
            try check.verify(media, expected: part.duration, needsVideo: info.surelyHasVideo, needsAudio: info.surelyHasAudio)
            return media
        }
        // Left by an earlier run of this clip. Measured again before it is trusted.
        if FileManager.default.fileExists(atPath: file.path), let media = try? await measure(file) {
            report(part.duration, "")
            return media
        }

        var lastError: Error = ClipError.unreadableLink
        var repeats = retry.freeRepeats
        for attempt in 1...retry.attempts {
            let note = attempt == 1 ? "" : " (try \(attempt) of \(retry.attempts))"
            let scratch = file.deletingPathExtension().appendingPathExtension("try")
            do {
                return try await repeatingWhenInterrupted(&repeats, waiting: waiting) {
                    report(0, note)
                    try? FileManager.default.removeItem(at: scratch)
                    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
                    defer { try? FileManager.default.removeItem(at: scratch) }
                    try await runner.run(ytdlp, arguments(for: part, link: link, format: format), in: scratch,
                                         stallTimeout: retry.stallTimeout, onTime: { report($0, note) })
                    let made = try FileManager.default.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
                    guard made.count == 1 else { throw ToolError.failed(tool: "yt-dlp", message: "it left \(made.count) files, not one") }
                    let media = try await measure(made[0])
                    try? FileManager.default.removeItem(at: file)
                    try FileManager.default.moveItem(at: made[0], to: file)
                    return media
                }
            } catch {
                try Task.checkCancellation()
                lastError = error
            }
            if attempt < retry.attempts {
                try await Task.sleep(nanoseconds: UInt64(retry.firstDelay * pow(2, Double(attempt - 1)) * 1e9))
            }
        }
        throw ClipError.partFailed(part: part.index + 1, of: total, attempts: retry.attempts, reason: lastError.localizedDescription)
    }

    private func arguments(for part: PlannedPart, link: URL, format: String) -> [String] {
        // --force-keyframes-at-cuts makes ffmpeg re-encode, so a part starts exactly where it was asked to
        // and not at the nearest keyframe. The joins depend on that.
        let encoding = Self.encoding.joined(separator: " ") + " -fps_mode cfr -fpsmax 60 -f mp4"
        return ["--ignore-config", "--no-playlist", "--no-warnings", "--no-mtime", "--no-simulate",
                "-f", format,
                "--download-sections", "*\(TimeParser.string(from: part.start))-\(TimeParser.string(from: part.end))",
                "--force-keyframes-at-cuts",
                "--ffmpeg-location", tools.ffmpeg.deletingLastPathComponent().path,
                "--merge-output-format", "mp4",
                "--downloader-args", "ffmpeg_o:" + encoding,
                "-o", "part.%(ext)s", "--", link.absoluteString]
    }

    /// Trims each overlap and joins what is left, in one encode.
    private func join(_ files: [URL], _ plan: [PlannedPart], fps: Double?, hasVideo: Bool, hasAudio: Bool,
                      to output: URL, onTime: @escaping @Sendable (Double) -> Void) async throws {
        var chains: [String] = []
        // Video cuts sit half a frame early so that rounding can't drop or repeat the frame on the cut.
        let nudge = fps.map { 0.5 / $0 } ?? 0
        for (kind, prefix, wanted, early) in [("v", "", hasVideo, nudge), ("a", "a", hasAudio, 0)] where wanted {
            for (i, part) in plan.enumerated() {
                let from = i == 0 ? 0 : part.keepStart - part.start - early
                let to = i == plan.count - 1 ? part.duration + 1 : part.keepEnd - part.start - early
                chains.append("[\(i):\(kind):0]\(prefix)trim=start=\(Self.number(from)):end=\(Self.number(to)),\(prefix)setpts=PTS-STARTPTS[\(kind)\(i)]")
            }
            // Sound and picture are joined separately. Joined together, ffmpeg pads the sound at every cut.
            let inputs = plan.indices.map { "[\(kind)\($0)]" }.joined()
            chains.append("\(inputs)concat=n=\(plan.count):v=\(kind == "v" ? 1 : 0):a=\(kind == "a" ? 1 : 0)[\(kind)]")
        }
        var arguments = files.flatMap { ["-i", $0.path] } + ["-filter_complex", chains.joined(separator: ";")]
        if hasVideo { arguments += ["-map", "[v]"] }
        if hasAudio { arguments += ["-map", "[a]"] }
        if let fps, hasVideo { arguments += ["-r", Self.number(fps)] }
        try await encode(arguments, to: output, onTime: onTime)
    }
}
