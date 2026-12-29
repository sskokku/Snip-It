import Foundation

/// One download. All times are positions in the original recording.
public struct PlannedPart: Equatable, Sendable {
    public let index: Int
    public let start: Double
    public let end: Double
    /// The stretch of this part that survives once the overlaps are trimmed.
    public let keepStart: Double
    public let keepEnd: Double
    public var duration: Double { end - start }
}

public struct PartPlanner: Sendable {
    public let partLength: Double
    public let overlap: Double

    public init(partLength: Double = 900, overlap: Double = 30) {
        precondition(overlap > 0 && partLength > 2 * overlap)
        self.partLength = partLength
        self.overlap = overlap
    }

    /// Each part starts `overlap` seconds before the previous one ends. The cut goes in the middle
    /// of the overlap, away from both ragged edges, and on a frame boundary when the rate is known.
    public func plan(_ range: ClipRange, frameRate: Double? = nil) -> [PlannedPart] {
        var starts = [range.start]
        while starts.last! + partLength < range.end - 1e-6 {
            starts.append(starts.last! + partLength - overlap)
        }
        let cuts = starts.dropFirst().map { start -> Double in
            let cut = start + overlap / 2
            guard let fps = frameRate, fps > 0 else { return cut }
            return range.start + ((cut - range.start) * fps).rounded() / fps
        }
        return starts.enumerated().map { i, start in
            PlannedPart(index: i, start: start,
                        end: i == starts.count - 1 ? range.end : start + partLength,
                        keepStart: i == 0 ? range.start : cuts[i - 1],
                        keepEnd: i == starts.count - 1 ? range.end : cuts[i])
        }
    }
}
