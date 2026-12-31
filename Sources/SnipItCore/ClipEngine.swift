import Foundation

public struct ClipEngine: Sendable {
    public typealias Progress = @Sendable (ClipProgress) -> Void

    let tools: Toolchain
    let workRoot: URL
    let check: LengthCheck
    let runner: ToolRunner
    let planner: PartPlanner
    let retry: RetryPolicy
    let connection: Connection
    let freeSpace: @Sendable (URL) -> Int64?

    public init(tools: Toolchain, workRoot: URL = ClipEngine.defaultWorkRoot, check: LengthCheck = LengthCheck(),
                planner: PartPlanner = PartPlanner(), retry: RetryPolicy = RetryPolicy(),
                connection: Connection = .system,
                freeSpace: @escaping @Sendable (URL) -> Int64? = ClipEngine.freeSpace) {
        self.tools = tools
        self.workRoot = workRoot
        self.check = check
        self.planner = planner
        self.retry = retry
        self.connection = connection
        self.freeSpace = freeSpace
        self.runner = ToolRunner(environment: tools.environment)
    }

    public static var defaultWorkRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("SnipIt", isDirectory: true)
    }

    public func run(_ request: ClipRequest, progress: @escaping Progress) async throws -> FinishedClip {
        let work = workDirectory(for: request.id)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let draft: Draft
        switch request.source {
        case .file(let file): draft = try await cutLocal(file, request.range, in: work, progress)
        case .link(let link): draft = try await fetchLink(link, request.range, in: work, progress)
        }
        progress(ClipProgress(stage: "Checking length", fraction: 0.99))
        return try await deliver(draft, for: request)
    }

    /// Removes a request's partial files. They are kept after a failure so that a retry can resume.
    public func discardWork(for id: UUID) {
        try? FileManager.default.removeItem(at: workDirectory(for: id))
    }

    func workDirectory(for id: UUID) -> URL { workRoot.appendingPathComponent(id.uuidString, isDirectory: true) }

    // MARK: Local files

    struct Draft {
        let file: URL
        let title: String
        let hasVideo: Bool
        let hasAudio: Bool
    }

    private func cutLocal(_ file: URL, _ range: ClipRange, in work: URL, _ progress: @escaping Progress) async throws -> Draft {
        guard FileManager.default.fileExists(atPath: file.path) else { throw ClipError.fileMissing(file.lastPathComponent) }
        progress(ClipProgress(stage: "Reading file", fraction: 0))
        let source = try await probe(file)
        if let length = source.duration, range.end > length + check.tolerance { throw ClipError.pastTheEnd(length: length) }
        return try await cut(file, source, range, title: file.deletingPathExtension().lastPathComponent, in: work) { done in
            progress(ClipProgress(stage: "Cutting clip", fraction: done * 0.98))
        }
    }

    /// Cuts exactly at the times asked for. `onProgress` goes from 0 to 1.
    func cut(_ file: URL, _ source: MediaInfo, _ range: ClipRange, title: String, in work: URL,
             onProgress: @escaping @Sendable (Double) -> Void) async throws -> Draft {
        let draft = work.appendingPathComponent("draft.mp4")
        var arguments = ["-ss", Self.number(range.start), "-i", file.path, "-t", Self.number(range.duration),
                         "-map", "0:V:0?", "-map", "0:a:0?", "-map_chapters", "-1"]
        if let video = source.video {
            // A fixed frame rate keeps the picture full length when a screen recording sits on one frame.
            let fps = Self.number(min(video.frameRate ?? 30, 60))
            arguments += ["-vf", "fps=\(fps),scale=trunc(iw/2)*2:trunc(ih/2)*2"]
        }
        if source.audio != nil { arguments += ["-af", "aresample=async=1:first_pts=0"] }
        try await encode(arguments, to: draft) { onProgress(min($0 / range.duration, 1)) }
        return Draft(file: draft, title: title, hasVideo: source.video != nil, hasAudio: source.audio != nil)
    }

    // MARK: Shared steps

    static let encoding = ["-c:v", "libx264", "-preset", "veryfast", "-crf", "18", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "256k"]

    func encode(_ arguments: [String], to output: URL, onTime: @escaping @Sendable (Double) -> Void) async throws {
        try await runner.run(tools.ffmpeg,
            ["-nostdin", "-hide_banner", "-v", "error", "-nostats", "-progress", "pipe:1", "-y"]
                + arguments + Self.encoding + ["-movflags", "+faststart", output.path],
            onTime: onTime)
    }

    func probe(_ file: URL) async throws -> MediaInfo {
        let json = try await runner.run(tools.ffprobe, ["-v", "error", "-show_format", "-show_streams", "-of", "json", file.path])
        return try MediaInfo(ffprobeJSON: json)
    }

    /// Checks the draft, moves it to the output folder under an unused name, then checks what landed there.
    private func deliver(_ draft: Draft, for request: ClipRequest) async throws -> FinishedClip {
        let expected = request.range.duration
        try check.verify(await probe(draft.file), expected: expected, needsVideo: draft.hasVideo, needsAudio: draft.hasAudio)
        try Task.checkCancellation()

        let files = FileManager.default
        try files.createDirectory(at: request.outputDirectory, withIntermediateDirectories: true)
        let name = Self.fileName(title: draft.title, range: request.range)
        let ext = draft.hasVideo ? "mp4" : "m4a"
        var destination = request.outputDirectory.appendingPathComponent("\(name).\(ext)")
        var copy = 2
        while files.fileExists(atPath: destination.path) {
            destination = request.outputDirectory.appendingPathComponent("\(name) (\(copy)).\(ext)")
            copy += 1
        }
        do {
            try files.moveItem(at: draft.file, to: destination)
            let length = try check.verify(await probe(destination), expected: expected,
                                          needsVideo: draft.hasVideo, needsAudio: draft.hasAudio)
            discardWork(for: request.id)
            return FinishedClip(url: destination, measuredLength: length)
        } catch {
            // This name was unused a moment ago, so whatever is there now is our own bad copy.
            try? files.removeItem(at: destination)
            throw error
        }
    }

    static func fileName(title: String, range: ClipRange) -> String {
        let safe = title.map { "/:\\\0\n\r".contains($0) ? "-" : $0 }
        let short = String(String(safe).trimmingCharacters(in: .whitespaces).drop { $0 == "." }.prefix(80))
        let times = [range.start, range.end].map { TimeParser.string(from: $0).replacingOccurrences(of: ":", with: ".") }
        return "\(short.isEmpty ? "Clip" : short) \(times[0])-\(times[1])"
    }

    static func number(_ value: Double) -> String { String(format: "%.6f", value) }
}
