import XCTest
@testable import SnipItCore

/// Tests that run the real ffmpeg. The picture's brightness encodes the time, so a wrong cut shows up.
class MediaTestCase: XCTestCase {
    var folder: URL!
    var tools: Toolchain!
    var work: URL { folder.appendingPathComponent("work") }
    var output: URL { folder.appendingPathComponent("out") }

    override func setUp() async throws {
        let directories = Toolchain.homebrewDirectories + ["/usr/bin"]
        guard let found = try? Toolchain.locate(in: directories) else { throw XCTSkip("ffmpeg isn't installed") }
        tools = found
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("snipit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    /// Brightness ramps from 40 to 200 over the recording's length.
    func makeRecording(_ name: String, seconds: Double, fps: String = "10", video: Bool = true, audio: Bool = true,
                       audioSeconds: Double? = nil) async throws -> URL {
        let file = folder.appendingPathComponent(name)
        var arguments: [String] = ["-v", "error", "-y"]
        if video {
            arguments += ["-f", "lavfi", "-t", "\(seconds)", "-i",
                          "color=black:s=64x64:r=\(fps),format=yuv420p,geq=lum='40+160*T/\(seconds)':cb=128:cr=128"]
        }
        if audio { arguments += ["-f", "lavfi", "-t", "\(audioSeconds ?? seconds)", "-i", "sine=440:r=44100"] }
        if video { arguments += ["-c:v", "libx264", "-preset", "ultrafast", "-crf", "10", "-g", "50"] }
        try await ToolRunner(environment: tools.environment).run(tools.ffmpeg, arguments + [file.path])
        return file
    }

    /// Average brightness of every frame, in order.
    func brightness(of file: URL) async throws -> [Double] {
        let raw = try await ToolRunner(environment: tools.environment).run(tools.ffmpeg,
            ["-v", "error", "-i", file.path, "-vf", "scale=1:1:flags=area", "-f", "rawvideo", "-pix_fmt", "gray", "-"])
        return raw.map(Double.init)
    }

    func files(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }
}
