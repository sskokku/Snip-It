import SnipItCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var model: AppModel
    @State private var choosingFile = false
    @State private var choosingFolder = false
    @State private var isDropTarget = false

    /// Formats that ffmpeg reads but macOS may not know as audio or video are added by filename extension.
    private static let recordingTypes: [UTType] = [.audiovisualContent]
        + ["mkv", "webm", "ts", "avi", "flv", "opus", "ogg"].compactMap { UTType(filenameExtension: $0) }

    var body: some View {
        VStack(spacing: 0) {
            if !model.missingTools.isEmpty { missingTools }
            form
            Divider()
            queue
        }
        .frame(minWidth: 520, minHeight: 480)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            model.source = url.isFileURL ? url.path : url.absoluteString
            return true
        } isTargeted: { isDropTarget = $0 }
        .overlay {
            if isDropTarget { RoundedRectangle(cornerRadius: 8).strokeBorder(.tint, lineWidth: 3).padding(4) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.checkTools() }
    }

    private var missingTools: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("Not installed: \(model.missingTools.joined(separator: ", ")). In Terminal, run")
            Text("brew install yt-dlp ffmpeg").monospaced().textSelection(.enabled)
            Spacer()
        }
        .padding(10)
        .background(.orange.opacity(0.12))
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Recording").font(.headline)
                HStack {
                    TextField("Recording", text: $model.source, prompt: Text("Paste a link, or drop a file here"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                    Button("Choose File…") { choosingFile = true }
                        .fileImporter(isPresented: $choosingFile, allowedContentTypes: Self.recordingTypes) { result in
                            if case .success(let url) = result { model.source = url.path }
                        }
                }
                if let problem = model.sourceProblem { ProblemText(problem) }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Clips").font(.headline)
                ForEach($model.rows) { $row in
                    HStack {
                        TextField("Start", text: $row.start, prompt: Text("Start, like 12:30"))
                        Text("to").foregroundStyle(.secondary)
                        TextField("End", text: $row.end, prompt: Text("End, like 1:02:00"))
                        Button {
                            model.removeRow(row.id)
                        } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .disabled(model.rows.count == 1)
                            .help("Remove this clip")
                            .accessibilityLabel("Remove this clip")
                    }
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .monospacedDigit()
                    if let problem = model.problem(with: row) { ProblemText(problem) }
                }
                Button("Add Another Clip", systemImage: "plus") { model.rows.append(.init()) }
                    .buttonStyle(.borderless)
            }

            HStack {
                Text("Save to")
                Button(model.outputFolder.lastPathComponent, systemImage: "folder") { choosingFolder = true }
                    .help(model.outputFolder.path)
                    .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
                        if case .success(let url) = result { model.outputFolder = url }
                    }
                Spacer()
                Button("Add to Queue") { model.addToQueue() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canAdd)
            }
        }
        .padding(16)
    }

    @ViewBuilder private var queue: some View {
        if model.queue.items.isEmpty {
            ContentUnavailableView("No clips yet", systemImage: "scissors",
                                   description: Text("Add a recording and the times you want."))
                .frame(maxHeight: .infinity)
        } else {
            List(model.queue.items) { item in QueueRow(item: item, queue: model.queue) }
            if model.queue.isRunning {
                Text("Your Mac will stay awake until the queue finishes. Closing the lid still puts it to sleep.")
                    .font(.caption).foregroundStyle(.secondary).padding(8)
            }
        }
    }
}

private struct ProblemText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.caption).foregroundStyle(.red) }
}

private struct QueueRow: View {
    let item: ClipQueue.Item
    let queue: ClipQueue

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            icon.frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.request.source.label).lineLimit(1).truncationMode(.middle)
                Text("\(TimeParser.string(from: item.request.range.start)) to \(TimeParser.string(from: item.request.range.end))")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                detail
            }
            Spacer()
            actions.buttonStyle(.borderless)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder private var icon: some View {
        switch item.state {
        case .waiting: Image(systemName: "clock").foregroundStyle(.secondary).accessibilityLabel("Waiting")
        case .running: Image(systemName: "scissors").foregroundStyle(.tint).accessibilityLabel("Running")
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Done")
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).accessibilityLabel("Failed")
        case .cancelled: Image(systemName: "slash.circle").foregroundStyle(.secondary).accessibilityLabel("Cancelled")
        }
    }

    @ViewBuilder private var detail: some View {
        switch item.state {
        case .waiting: Text("Waiting").font(.caption).foregroundStyle(.secondary)
        case .cancelled: Text("Cancelled").font(.caption).foregroundStyle(.secondary)
        case .running(let progress):
            ProgressView(value: progress.fraction) {
                Text("\(progress.stage), \(Int(progress.fraction * 100))%").font(.caption).monospacedDigit()
            }
        case .done(let clip):
            Text("Length checked: \(TimeParser.string(from: clip.measuredLength))").font(.caption).foregroundStyle(.secondary)
        case .failed(let reason):
            Text(reason).font(.caption).foregroundStyle(.red).textSelection(.enabled)
        }
    }

    @ViewBuilder private var actions: some View {
        switch item.state {
        case .waiting, .running:
            Button("Cancel") { queue.cancel(item.id) }
        case .done(let clip):
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([clip.url]) }
            removeButton
        case .failed, .cancelled:
            Button("Try Again") { queue.retry(item.id) }
            removeButton
        }
    }

    private var removeButton: some View {
        Button { queue.remove(item.id) } label: { Image(systemName: "xmark") }
            .help("Remove from the list")
            .accessibilityLabel("Remove from the list")
    }
}
