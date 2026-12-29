import Foundation

public enum ClipSource: Equatable, Hashable, Sendable {
    case file(URL)
    case link(URL)

    /// Reads what a person typed or pasted: a web address, a file address, or a path.
    public init?(_ input: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: text), let scheme = url.scheme?.lowercased() {
            if ["http", "https"].contains(scheme), url.host?.isEmpty == false { self = .link(url); return }
            if url.isFileURL { self = .file(url); return }
        }
        guard text.hasPrefix("/") || text.hasPrefix("~/") else { return nil }
        self = .file(URL(fileURLWithPath: NSString(string: text).expandingTildeInPath))
    }

    public var label: String {
        switch self {
        case .file(let url): url.lastPathComponent
        case .link(let url): url.absoluteString
        }
    }
}

public struct ClipRequest: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let source: ClipSource
    public let range: ClipRange
    public let outputDirectory: URL

    public init(id: UUID = UUID(), source: ClipSource, range: ClipRange, outputDirectory: URL) {
        self.id = id
        self.source = source
        self.range = range
        self.outputDirectory = outputDirectory
    }
}

public struct ClipProgress: Equatable, Sendable {
    public let stage: String
    public let fraction: Double
}

/// Only the engine can make one, and only after ffprobe has confirmed the length.
public struct FinishedClip: Equatable, Sendable {
    public let url: URL
    public let measuredLength: Double
    init(url: URL, measuredLength: Double) {
        self.url = url
        self.measuredLength = measuredLength
    }
}

public enum ClipError: LocalizedError, Equatable {
    case fileMissing(String)
    case pastTheEnd(length: Double)
    case partFailed(part: Int, of: Int, attempts: Int, reason: String)
    case liveStream
    case playlist
    case unreadableLink

    public var errorDescription: String? {
        switch self {
        case .fileMissing(let name): "\(name) isn't there any more."
        case .pastTheEnd(let length): "The recording ends at \(TimeParser.string(from: length)), before this clip does."
        case let .partFailed(part, total, attempts, reason): "Part \(part) of \(total) failed \(attempts) times. \(reason)"
        case .liveStream: "This stream is still live. Try again once the recording is up."
        case .playlist: "This link has several videos. Use a link to just one."
        case .unreadableLink: "yt-dlp returned nothing usable for this link."
        }
    }
}
