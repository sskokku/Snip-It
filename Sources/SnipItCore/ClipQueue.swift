import Foundation
import Observation

/// Stops the Mac from idling to sleep. Returns a closure that allows sleep again.
public typealias SleepBlocker = @MainActor () -> @MainActor () -> Void

@MainActor @Observable
public final class ClipQueue {
    public typealias Worker = @Sendable (ClipRequest, @escaping ClipEngine.Progress) async throws -> FinishedClip

    public enum State: Equatable {
        case waiting
        case running(ClipProgress)
        case done(FinishedClip)
        case failed(String)
        case cancelled

        public var isActive: Bool {
            switch self {
            case .waiting, .running: true
            default: false
            }
        }
    }

    public struct Item: Identifiable, Equatable {
        public let request: ClipRequest
        public internal(set) var state: State = .waiting
        public var id: UUID { request.id }
    }

    public private(set) var items: [Item] = []
    public var isRunning: Bool { pump != nil }

    @ObservationIgnored private let worker: Worker
    @ObservationIgnored private let discard: @Sendable (UUID) -> Void
    @ObservationIgnored private let keepRecordings: @Sendable (Set<URL>) -> Void
    @ObservationIgnored private let blockSleep: SleepBlocker
    private var pump: Task<Void, Never>?
    @ObservationIgnored private var current: (id: UUID, task: Task<FinishedClip, Error>)?

    /// `keepRecordings` hears which links unfinished clips still need, whenever that may have changed.
    public init(worker: @escaping Worker, discard: @escaping @Sendable (UUID) -> Void = { _ in },
                keepRecordings: @escaping @Sendable (Set<URL>) -> Void = { _ in }, blockSleep: @escaping SleepBlocker) {
        self.worker = worker
        self.discard = discard
        self.keepRecordings = keepRecordings
        self.blockSleep = blockSleep
    }

    public func add(_ requests: [ClipRequest]) {
        items += requests.map { Item(request: $0) }
        startIfNeeded()
    }

    public func cancel(_ id: UUID) {
        guard let state = items.first(where: { $0.id == id })?.state, state.isActive else { return }
        if current?.id == id {
            current?.task.cancel()
        } else {
            set(id, .cancelled)
            tidyRecordings()
        }
    }

    public func retry(_ id: UUID) {
        switch items.first(where: { $0.id == id })?.state {
        case .failed, .cancelled:
            set(id, .waiting)
            startIfNeeded()
        default: break
        }
    }

    /// Takes a clip that isn't running off the list. Finished clips stay on disk.
    public func remove(_ id: UUID) {
        guard current?.id != id, items.contains(where: { $0.id == id }) else { return }
        items.removeAll { $0.id == id }
        discard(id)
    }

    /// Cancels everything and returns once the running tool has stopped.
    public func stop() async {
        for item in items { cancel(item.id) }
        await finish()
    }

    func finish() async { await pump?.value }

    private func tidyRecordings() {
        keepRecordings(Set(items.filter(\.state.isActive).compactMap { item in
            if case .link(let link) = item.request.source { link } else { nil }
        }))
    }

    private func startIfNeeded() {
        guard pump == nil else { return }
        let allowSleep = blockSleep()
        pump = Task {
            while let next = items.first(where: { $0.state == .waiting }) {
                await run(next.request)
                tidyRecordings()
            }
            allowSleep()
            pump = nil
        }
    }

    private func run(_ request: ClipRequest) async {
        let id = request.id
        set(id, .running(ClipProgress(stage: "Starting", fraction: 0)))
        let report: ClipEngine.Progress = { [weak self] progress in
            Task { @MainActor [weak self] in self?.report(progress, for: id) }
        }
        let task = Task { [worker] in try await worker(request, report) }
        current = (id, task)
        let result = await task.result
        current = nil
        switch result {
        case .success(let clip): set(id, .done(clip))
        case .failure(is CancellationError): set(id, .cancelled)
        case .failure(let error): set(id, .failed(error.localizedDescription))
        }
    }

    /// Late or out-of-order reports must not move the bar backwards or revive a finished clip.
    private func report(_ progress: ClipProgress, for id: UUID) {
        guard current?.id == id, case .running(let shown) = items.first(where: { $0.id == id })?.state else { return }
        if progress.fraction >= shown.fraction || progress.stage != shown.stage { set(id, .running(progress)) }
    }

    private func set(_ id: UUID, _ state: State) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].state = state
    }
}
