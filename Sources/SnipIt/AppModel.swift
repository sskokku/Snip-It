import Foundation
import SnipItCore

@MainActor @Observable
final class AppModel {
    struct Row: Identifiable {
        let id = UUID()
        var start = ""
        var end = ""
        var isBlank: Bool { (start + end).trimmingCharacters(in: .whitespaces).isEmpty }
    }

    let queue: ClipQueue
    var source = ""
    var rows = [Row()]
    var outputFolder: URL {
        didSet { UserDefaults.standard.set(outputFolder.path, forKey: Self.folderKey) }
    }
    private(set) var missingTools: [String] = []

    private static let folderKey = "outputFolder"

    init() {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
        outputFolder = UserDefaults.standard.string(forKey: Self.folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? movies.appendingPathComponent("Snip It", isDirectory: true)
        // The queue isn't kept between launches, so neither are its partial files.
        try? FileManager.default.removeItem(at: ClipEngine.defaultWorkRoot)
        queue = ClipQueue(
            worker: { request, progress in
                try await ClipEngine(tools: Toolchain.locate()).run(request, progress: progress)
            },
            discard: { id in
                try? FileManager.default.removeItem(at: ClipEngine.defaultWorkRoot.appendingPathComponent(id.uuidString))
            },
            keepRecordings: { ClipEngine.discardRecordings(keeping: $0) },
            blockSleep: {
                let activity = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled], reason: "Making clips")
                return { ProcessInfo.processInfo.endActivity(activity) }
            })
        checkTools()
    }

    func checkTools() {
        do {
            missingTools = try Toolchain.locate().ytdlp == nil ? ["yt-dlp"] : []
        } catch ToolError.notInstalled(let names) {
            missingTools = names
        } catch {}
    }

    var parsedSource: ClipSource? { ClipSource(source) }

    var sourceProblem: String? {
        source.trimmingCharacters(in: .whitespaces).isEmpty || parsedSource != nil ? nil
            : "Paste a web link that starts with http, or choose a file."
    }

    func range(of row: Row) -> Result<ClipRange, Error> {
        Result { try ClipRange(startText: row.start, endText: row.end) }
    }

    /// Only once both times are in, so nobody is told off halfway through typing.
    func problem(with row: Row) -> String? {
        guard !row.start.isEmpty, !row.end.isEmpty, case .failure(let error) = range(of: row) else { return nil }
        return error.localizedDescription
    }

    private var filledRanges: [ClipRange]? {
        let filled = rows.filter { !$0.isBlank }
        let ranges = filled.compactMap { try? range(of: $0).get() }
        return ranges.isEmpty || ranges.count != filled.count ? nil : ranges
    }

    /// Takes an id, not a row: a row read from the form reads `rows` again, and Swift stops the app
    /// if that happens while `rows` is being changed.
    func removeRow(_ id: Row.ID) { rows = rows.filter { $0.id != id } }

    var canAdd: Bool { parsedSource != nil && filledRanges != nil }

    func addToQueue() {
        guard let source = parsedSource, let ranges = filledRanges else { return }
        queue.add(ranges.map { ClipRequest(source: source, range: $0, outputDirectory: outputFolder) })
        rows = [Row()]
    }
}
