import Foundation

public enum TimeParseError: LocalizedError, Equatable {
    case empty
    case unreadable(String)
    case endNotAfterStart

    public var errorDescription: String? {
        switch self {
        case .empty: "Enter a time."
        case .unreadable(let text): "\"\(text)\" isn't a time. Use 1:02:03, 12:34, 90 or 1h2m3s."
        case .endNotAfterStart: "The end time must be after the start time."
        }
    }
}

public enum TimeParser {
    /// Reads `1:02:03.5`, `12:34`, `90`, `90.5` and `1h2m3s`. Two fields always mean minutes:seconds.
    public static func seconds(from input: String) throws -> Double {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TimeParseError.empty }
        guard let value = text.contains(":") ? clock(text) : (plain(text) ?? units(text)) else {
            throw TimeParseError.unreadable(text)
        }
        return value
    }

    /// `1:02:03`, or `1:02:03.250` when there is a fraction. Rounds to the millisecond.
    public static func string(from seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1e12 else { return "?" }
        let total = Int((seconds * 1000).rounded())
        let (h, m, s, ms) = (total / 3_600_000, total / 60_000 % 60, total / 1000 % 60, total % 1000)
        let base = h > 0 ? "\(h):\(pad(m, 2)):\(pad(s, 2))" : "\(m):\(pad(s, 2))"
        return ms == 0 ? base : base + "." + pad(ms, 3)
    }

    static func pad(_ value: Int, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }

    private static func isDigits(_ text: Substring) -> Bool {
        !text.isEmpty && text.count <= 9 && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func plain(_ text: String) -> Double? {
        let halves = text.split(separator: ".", omittingEmptySubsequences: false)
        guard halves.count <= 2, halves.allSatisfy(isDigits) else { return nil }
        return Double(text)
    }

    private static func clock(_ text: String) -> Double? {
        let fields = text.split(separator: ":", omittingEmptySubsequences: false)
        guard (2...3).contains(fields.count),
              fields.dropLast().allSatisfy(isDigits),
              let seconds = plain(String(fields.last!)), seconds < 60 else { return nil }
        let whole = fields.dropLast().compactMap { Double($0) }
        if whole.count == 2 {
            guard whole[1] < 60 else { return nil }
            return whole[0] * 3600 + whole[1] * 60 + seconds
        }
        return whole[0] * 60 + seconds
    }

    private static func units(_ text: String) -> Double? {
        var rest = text.lowercased().filter { $0 != " " }[...]
        var total = 0.0
        for (unit, scale) in [("h", 3600.0), ("m", 60.0), ("s", 1.0)] {
            guard let mark = rest.range(of: unit) else { continue }
            guard let value = plain(String(rest[..<mark.lowerBound])) else { return nil }
            total += value * scale
            rest = rest[mark.upperBound...]
        }
        return rest.isEmpty ? total : nil
    }
}

public struct ClipRange: Equatable, Hashable, Sendable {
    public let start: Double
    public let end: Double
    public var duration: Double { end - start }

    public init(start: Double, end: Double) throws {
        guard start.isFinite, end.isFinite, start >= 0, end > start else { throw TimeParseError.endNotAfterStart }
        self.start = start
        self.end = end
    }

    public init(startText: String, endText: String) throws {
        try self.init(start: TimeParser.seconds(from: startText), end: TimeParser.seconds(from: endText))
    }
}
