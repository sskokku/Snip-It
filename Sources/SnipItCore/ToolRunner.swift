import Foundation

public enum ToolError: LocalizedError, Equatable {
    case notInstalled([String])
    case failed(tool: String, message: String)
    case stalled(tool: String, seconds: Double)

    public var errorDescription: String? {
        switch self {
        case .notInstalled(let names):
            "Not found: \(names.joined(separator: ", ")). Install with: brew install yt-dlp ffmpeg"
        case let .failed(tool, message): "\(tool) failed: \(message)"
        case let .stalled(tool, seconds): "\(tool) made no progress for \(Int(seconds)) seconds."
        }
    }
}

/// The Homebrew tools. Apps opened from Finder don't get the shell's PATH, so look in fixed places.
public struct Toolchain: Sendable {
    public static let homebrewDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

    public let ffmpeg: URL
    public let ffprobe: URL
    /// Only links need this, so local files still work without it.
    public let ytdlp: URL?

    public init(ffmpeg: URL, ffprobe: URL, ytdlp: URL?) {
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
        self.ytdlp = ytdlp
    }

    public static func locate(in directories: [String] = homebrewDirectories) throws -> Toolchain {
        func find(_ name: String) -> URL? {
            directories.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
                .first { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
        let missing = ["ffmpeg", "ffprobe"].filter { find($0) == nil }
        guard missing.isEmpty else { throw ToolError.notInstalled(missing) }
        return Toolchain(ffmpeg: find("ffmpeg")!, ffprobe: find("ffprobe")!, ytdlp: find("yt-dlp"))
    }

    /// yt-dlp finds its own helpers, such as deno, through PATH.
    var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let own = [ytdlp, ffmpeg].compactMap { $0?.deletingLastPathComponent().path }
        env["PATH"] = (own + Self.homebrewDirectories + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        return env
    }
}

struct ToolRunner: Sendable {
    let environment: [String: String]

    /// Runs a tool and returns its standard output. Throws on a non-zero exit, a stall or cancellation.
    /// `position` reads how far the tool has got from its output: ffmpeg's time in seconds, unless told otherwise.
    /// `onTime` hears about every step forward, and the stall timeout counts from the last one.
    @discardableResult
    func run(_ tool: URL, _ arguments: [String], in directory: URL? = nil, stallTimeout: Double? = nil,
             position: @escaping @Sendable (String) -> Double? = ToolRunner.ffmpegTime,
             onTime: (@Sendable (Double) -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        let run = ToolRun(tool: tool, arguments: arguments, environment: environment, directory: directory,
                          position: position, onTime: onTime)
        return try await withTaskCancellationHandler {
            let watchdog = stallTimeout.map { limit in
                Task {
                    while !Task.isCancelled {
                        try await Task.sleep(nanoseconds: UInt64(min(limit / 4, 5) * 1e9))
                        run.stopIfStalled(limit: limit)
                    }
                }
            }
            defer { watchdog?.cancel() }
            return try await run.start()
        } onCancel: {
            run.stop(.cancelled)
        }
    }

    /// Matches both `out_time=00:00:12.34` from `-progress` and `time=00:00:12.34` from ffmpeg's status line.
    @Sendable static func ffmpegTime(in text: String) -> Double? {
        guard let mark = text.range(of: "time=", options: .backwards) else { return nil }
        let value = text[mark.upperBound...].prefix { $0.isNumber || $0 == ":" || $0 == "." }
        return value.contains(":") ? try? TimeParser.seconds(from: String(value)) : nil
    }
}

/// Adds up the `bytes=123;` lines of a yt-dlp download. Picture and sound come one after the other, each from zero.
final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = 0.0
    private var current = 0.0

    @Sendable func position(in text: String) -> Double? {
        // The semicolon proves that the number wasn't cut off halfway.
        let counts = text.components(separatedBy: "bytes=").dropFirst().compactMap { piece in
            piece.firstIndex(of: ";").flatMap { Double(piece[..<$0]) }
        }
        guard !counts.isEmpty else { return nil }
        return lock.withLock {
            for count in counts {
                if count < current { finished += current }
                current = count
            }
            return finished + current
        }
    }
}

/// One child process. All mutable state is guarded by `lock`.
private final class ToolRun: @unchecked Sendable {
    enum StopReason { case cancelled, stalled(Double) }

    private let process = Process()
    private let lock = NSLock()
    private let position: @Sendable (String) -> Double?
    private let onTime: (@Sendable (Double) -> Void)?
    private var output = Data()
    private var errorTail = ""
    private var stopReason: StopReason?
    private var started = false
    private var bestTime = -1.0
    private var lastAdvance = Date()

    init(tool: URL, arguments: [String], environment: [String: String], directory: URL?,
         position: @escaping @Sendable (String) -> Double?, onTime: (@Sendable (Double) -> Void)?) {
        process.executableURL = tool
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = directory
        process.standardInput = FileHandle.nullDevice
        self.position = position
        self.onTime = onTime
    }

    func start() async throws -> Data {
        let name = process.executableURL!.lastPathComponent
        let (out, err) = (Pipe(), Pipe())
        process.standardOutput = out
        process.standardError = err
        let drained = DispatchGroup()
        for (pipe, isError) in [(out, false), (err, true)] {
            drained.enter()
            pipe.fileHandleForReading.readabilityHandler = { [self] handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    drained.leave()
                } else {
                    receive(data, isError: isError)
                }
            }
        }

        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            process.terminationHandler = { process in
                let status = process.terminationStatus
                DispatchQueue.global().async {
                    // A leftover grandchild can hold the pipes open, so don't wait for it forever.
                    _ = drained.wait(timeout: .now() + 3)
                    continuation.resume(returning: status)
                }
            }
            lock.lock()
            defer { lock.unlock() }
            if stopReason != nil {
                process.terminationHandler = nil
                continuation.resume(throwing: CancellationError())
                return
            }
            do {
                try Self.withSignalsUnblocked { try process.run() }
                started = true
                lastAdvance = Date()
            } catch {
                process.terminationHandler = nil
                continuation.resume(throwing: ToolError.failed(tool: name, message: error.localizedDescription))
            }
        }

        return try lock.withLock {
            switch stopReason {
            case .cancelled: throw CancellationError()
            case .stalled(let seconds): throw ToolError.stalled(tool: name, seconds: seconds)
            case nil: break
            }
            guard status == 0 else { throw ToolError.failed(tool: name, message: Self.reason(in: errorTail, status: status)) }
            return output
        }
    }

    /// A child inherits the signal mask of the thread that starts it. Background threads can have
    /// signals blocked, and then the child would never see our interrupt.
    private static func withSignalsUnblocked(_ body: () throws -> Void) rethrows {
        var none = sigset_t(), previous = sigset_t()
        sigemptyset(&none)
        pthread_sigmask(SIG_SETMASK, &none, &previous)
        defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
        try body()
    }

    func stopIfStalled(limit: Double) {
        let stalled = lock.withLock { started && Date().timeIntervalSince(lastAdvance) > limit }
        if stalled { stop(.stalled(limit)) }
    }

    func stop(_ reason: StopReason) {
        let running = lock.withLock { () -> Bool in
            guard stopReason == nil else { return false }
            stopReason = reason
            return started && process.isRunning
        }
        guard running else { return }
        // yt-dlp stops its own ffmpeg when interrupted. It would leave it running if killed outright.
        process.interrupt()
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [process] in
            guard process.isRunning else { return }
            let pid = process.processIdentifier
            kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
        }
    }

    private func receive(_ data: Data, isError: Bool) {
        let text = String(decoding: data, as: UTF8.self)
        let time = position(text)
        let advanced: Double? = lock.withLock {
            if isError { errorTail = String((errorTail + text).suffix(8000)) } else { output.append(data) }
            guard let time, time > bestTime else { return nil }
            bestTime = time
            lastAdvance = Date()
            return time
        }
        if let advanced { onTime?(advanced) }
    }

    static func reason(in errors: String, status: Int32) -> String {
        let lines = errors.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let line = lines.last { $0.hasPrefix("ERROR:") } ?? lines.last ?? "exit code \(status)"
        return String(line.replacingOccurrences(of: "ERROR: ", with: "").prefix(400))
    }
}
