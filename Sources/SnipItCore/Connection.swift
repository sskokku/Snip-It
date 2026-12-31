import Foundation
#if canImport(Network)
import Network
#endif

/// Tells a lost connection, or a Mac that went to sleep, from a real download error.
public struct Connection: Sendable {
    let isOnline: @Sendable () -> Bool
    /// How often the connection has gone away so far.
    let drops: @Sendable () -> Int
    /// Total time this Mac has spent asleep.
    let secondsAsleep: @Sendable () -> Double
    /// A download can fail a moment before the system reports that the connection is gone.
    let grace: Double
    let pollEvery: Double
    /// How long the connection has to hold. A sleeping Mac wakes for a few seconds now and then, too briefly to use.
    let settle: Double

    struct Mark: Equatable {
        let drops: Int
        let secondsAsleep: Double
    }

    func mark() -> Mark { Mark(drops: drops(), secondsAsleep: secondsAsleep()) }

    func interrupted(since mark: Mark) -> Bool {
        !isOnline() || drops() != mark.drops || secondsAsleep() - mark.secondsAsleep > 1
    }

    /// Returns once the connection has held for `settle` seconds. Throws only if cancelled.
    func waitUntilSteady() async throws {
        var start = mark()
        var steady = 0.0
        while steady < settle || !isOnline() {
            try await Task.sleep(nanoseconds: UInt64(pollEvery * 1e9))
            if interrupted(since: start) {
                start = mark()
                steady = 0
            } else {
                steady += pollEvery
            }
        }
    }
}

extension Connection {
    public static let system: Connection = {
        // One clock runs on during sleep and the other stops, so the gap between them is time asleep.
        let (running, stopping) = (ContinuousClock.now, SuspendingClock.now)
        let asleep: @Sendable () -> Double = {
            let gap = running.duration(to: .now) - stopping.duration(to: .now)
            return Double(gap.components.seconds) + Double(gap.components.attoseconds) / 1e18
        }
        #if canImport(Network)
        let watcher = PathWatcher()
        return Connection(isOnline: { watcher.isOnline }, drops: { watcher.drops }, secondsAsleep: asleep,
                          grace: 1, pollEvery: 1, settle: 8)
        #else
        return Connection(isOnline: { true }, drops: { 0 }, secondsAsleep: asleep, grace: 0, pollEvery: 1, settle: 8)
        #endif
    }()
}

#if canImport(Network)
/// Counts as online until the system says otherwise. All mutable state is guarded by `lock`.
private final class PathWatcher: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var online = true
    private var dropCount = 0

    var isOnline: Bool { lock.withLock { online } }
    var drops: Int { lock.withLock { dropCount } }

    init() {
        monitor.pathUpdateHandler = { [weak self] path in self?.update(path.status == .satisfied) }
        monitor.start(queue: DispatchQueue(label: "SnipIt.connection"))
    }

    private func update(_ nowOnline: Bool) {
        lock.withLock {
            if online && !nowOnline { dropCount += 1 }
            online = nowOnline
        }
    }
}
#endif
