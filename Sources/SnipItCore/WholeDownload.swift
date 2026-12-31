import Foundation

/// Downloads a link's whole recording once, for every clip that needs it. Sites tend to send a whole file
/// much faster than they send a stretch of one.
extension ClipEngine {
    /// Space to leave free on the disk.
    static let spaceReserve = 2e9
    /// yt-dlp often gives the length in whole seconds, and not always rounded the same way.
    static let reportedLengthTolerance = 2.0

    @Sendable public static func freeSpace(at folder: URL) -> Int64? {
        let values = try? FileManager.default.attributesOfFileSystem(forPath: folder.path)
        return (values?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    /// Deletes downloaded recordings, except those from links that are still needed.
    public static func discardRecordings(keeping links: Set<URL>, in workRoot: URL = defaultWorkRoot) {
        let kept = Set(links.map(recordingFolderName))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: workRoot.path)) ?? []
        for name in names where name.hasPrefix("recording-") && !kept.contains(name) {
            try? FileManager.default.removeItem(at: workRoot.appendingPathComponent(name))
        }
    }

    /// The same link always gets the same name (64-bit FNV-1a).
    private static func recordingFolderName(for link: URL) -> String {
        let hash = link.absoluteString.utf8.reduce(0xcbf2_9ce4_8422_2325 as UInt64) { ($0 ^ UInt64($1)) &* 0x100_0000_01b3 }
        return "recording-" + String(hash, radix: 16)
    }

    /// Returns nil if the clip should be fetched in parts instead.
    func wholeRecording(_ link: URL, _ ytdlp: URL, info: LinkInfo, through end: Double,
                        _ progress: @escaping Progress) async throws -> (file: URL, media: MediaInfo)? {
        guard let bytes = info.expectedBytes, bytes > 0 else { return nil }
        let files = FileManager.default
        let folder = workRoot.appendingPathComponent(Self.recordingFolderName(for: link), isDirectory: true)
        let format = info.format_id ?? "b"
        let file = folder.appendingPathComponent(format.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined() + ".media")

        func measure(_ url: URL) async throws -> MediaInfo {
            let media = try await probe(url)
            try verifyWhole(media, info: info, through: end)
            return media
        }
        // Downloaded for an earlier clip. Measured again, because this clip may need a later stretch.
        if files.fileExists(atPath: file.path), let media = try? await measure(file) { return (file, media) }

        // Left when every try failed, so that other clips from this link don't go through it all again.
        let gaveUp = folder.appendingPathComponent("gave-up")
        if files.fileExists(atPath: gaveUp.path) { return nil }

        // Joining picture and sound needs room for a second copy.
        let copies = (info.requested_formats?.count ?? 1) > 1 ? 2.1 : 1.1
        guard let free = freeSpace(workRoot), Double(free) > bytes * copies + Self.spaceReserve else { return nil }

        let scratch = folder.appendingPathComponent("try", isDirectory: true)
        try? files.removeItem(at: scratch)
        defer { try? files.removeItem(at: scratch) }
        var repeats = retry.freeRepeats
        for attempt in 1...retry.attempts {
            let stage = "Downloading recording" + (attempt == 1 ? "" : " (try \(attempt) of \(retry.attempts))")
            let report: @Sendable (Double) -> Void = { done in
                progress(ClipProgress(stage: stage, fraction: min(done / bytes, 1) * 0.85))
            }
            do {
                return try await repeatingWhenInterrupted(&repeats) {
                    progress(ClipProgress(stage: "Waiting for connection", fraction: 0))
                } work: {
                    report(0)
                    // After a failed download the scratch folder stays, and yt-dlp carries on from what is there.
                    try files.createDirectory(at: scratch, withIntermediateDirectories: true)
                    try await runner.run(ytdlp, wholeArguments(link: link, format: format), in: scratch,
                                         stallTimeout: retry.stallTimeout, position: ByteCounter().position, onTime: report)
                    let made = try files.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)
                    do {
                        guard made.count == 1 else { throw ToolError.failed(tool: "yt-dlp", message: "it left \(made.count) files, not one") }
                        let media = try await measure(made[0])
                        try? files.removeItem(at: file)
                        try files.moveItem(at: made[0], to: file)
                        return (file, media)
                    } catch {
                        // yt-dlp believes this download is finished, so it has to go before the next try.
                        try? files.removeItem(at: scratch)
                        throw error
                    }
                }
            } catch {
                try Task.checkCancellation()
            }
            if attempt < retry.attempts {
                try await Task.sleep(nanoseconds: UInt64(retry.firstDelay * pow(2, Double(attempt - 1)) * 1e9))
            }
        }
        files.createFile(atPath: gaveUp.path, contents: nil)
        return nil
    }

    /// The recording must be as long as the site says, and picture and sound must both reach the end of the clip.
    private func verifyWhole(_ media: MediaInfo, info: LinkInfo, through end: Double) throws {
        if info.surelyHasVideo && media.video == nil { throw LengthError.missingTrack("video") }
        if info.surelyHasAudio && media.audio == nil { throw LengthError.missingTrack("audio") }
        if let expected = info.duration {
            guard let actual = media.duration else { throw LengthError.unknown(track: "file") }
            if actual < expected - Self.reportedLengthTolerance {
                throw LengthError.tooShort(track: "file", actual: actual, expected: expected)
            }
        }
        for (name, track) in [("video", media.video), ("audio", media.audio)] {
            guard let track else { continue }
            guard let actual = track.duration ?? media.duration else { throw LengthError.unknown(track: name) }
            if actual < end - check.tolerance { throw LengthError.tooShort(track: name, actual: actual, expected: end) }
        }
    }

    private func wholeArguments(link: URL, format: String) -> [String] {
        ["--ignore-config", "--no-playlist", "--no-warnings", "--no-mtime", "--no-simulate",
         "--newline", "--progress", "--progress-template", "download:bytes=%(progress.downloaded_bytes)s;",
         "-f", format,
         "--ffmpeg-location", tools.ffmpeg.deletingLastPathComponent().path,
         "--merge-output-format", "mkv",
         "-o", "recording.%(ext)s", "--", link.absoluteString]
    }
}
