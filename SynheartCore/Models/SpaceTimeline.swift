import Foundation

// The runtime's per-device HSI history, bucketed for charts
// (`synheart_core_space_timeline`, core-runtime 0.47.0 and later).
//
// One `SpaceTimelineSeries` per device in the sync space: this device, plus
// every other device whose windows arrived while sharing was on. A bucket with
// no windows is absent from `SpaceTimelineSeries.members`, not zero, so a chart
// should draw a gap there.

/// Bucket width the runtime picked for a query.
public enum SpaceTimelineTier: String, CaseIterable, Sendable {
    case minute
    case halfHour = "half_hour"
    case day
    /// A tier this SDK does not know yet. ``SpaceTimeline/bucketMs`` still
    /// holds the width.
    case unknown

    /// Reads the runtime's tier name; anything else is ``unknown``.
    public static func parse(_ raw: Any?) -> SpaceTimelineTier {
        guard let name = raw as? String, name != unknown.rawValue else { return .unknown }
        return SpaceTimelineTier(rawValue: name) ?? .unknown
    }
}

/// One bucket of one member: the windows that ended inside it.
public struct SpaceTimelinePoint: Equatable, Sendable {
    /// Bucket start.
    public let start: Date
    /// Number of windows in the bucket.
    public let count: Int
    public let mean: Double
    public let min: Double
    public let max: Double
    public let meanConfidence: Double

    public init(start: Date, count: Int, mean: Double, min: Double, max: Double, meanConfidence: Double) {
        self.start = start
        self.count = count
        self.mean = mean
        self.min = min
        self.max = max
        self.meanConfidence = meanConfidence
    }
}

/// One device's buckets, by member (for example `focus` or `stress`).
public struct SpaceTimelineSeries: Equatable, Sendable {
    /// The device's sync device id, or `local` on a device with neither a
    /// registered nor an HMAC device id.
    public let origin: String
    /// True for the device the query ran on.
    public let thisDevice: Bool
    /// Points per member, in time order.
    public let members: [String: [SpaceTimelinePoint]]

    public init(origin: String, thisDevice: Bool, members: [String: [SpaceTimelinePoint]]) {
        self.origin = origin
        self.thisDevice = thisDevice
        self.members = members
    }
}

/// Result of ``Synheart/spaceTimeline(from:to:origins:members:maxPoints:)``.
public struct SpaceTimeline: Equatable, Sendable {
    public let tier: SpaceTimelineTier
    /// Bucket width in milliseconds.
    public let bucketMs: Int64
    /// One entry per device.
    public let series: [SpaceTimelineSeries]

    public init(tier: SpaceTimelineTier, bucketMs: Int64, series: [SpaceTimelineSeries]) {
        self.tier = tier
        self.bucketMs = bucketMs
        self.series = series
    }

    static let defaultPointNames = ["bucket_start_ms", "n", "mean", "min", "max", "mean_confidence"]

    /// Parses the envelope's `data`. Point arrays are read by the names in its
    /// `point` list, so a reordered or longer point keeps working. A malformed
    /// point is skipped, never read as zero.
    public init(runtimeMap data: [String: Any]) {
        let names: [String?] = (data["point"] as? [Any])?.map { $0 as? String }
            ?? Self.defaultPointNames.map { Optional($0) }
        func at(_ name: String) -> Int { names.firstIndex(of: name) ?? -1 }
        let iStart = at("bucket_start_ms")
        let iN = at("n")
        let iMean = at("mean")
        let iMin = at("min")
        let iMax = at("max")
        let iConf = at("mean_confidence")

        func numberAt(_ p: [Any], _ i: Int) -> Double {
            guard i >= 0, i < p.count else { return 0 }
            return SpaceJSON.number(p[i]) ?? 0
        }

        func point(_ raw: Any) -> SpaceTimelinePoint? {
            guard let p = raw as? [Any], iStart >= 0, iStart < p.count,
                  let startMs = SpaceJSON.number(p[iStart]) else { return nil }
            return SpaceTimelinePoint(
                start: Date(timeIntervalSince1970: startMs / 1_000),
                count: Int(numberAt(p, iN)),
                mean: numberAt(p, iMean),
                min: numberAt(p, iMin),
                max: numberAt(p, iMax),
                meanConfidence: numberAt(p, iConf)
            )
        }

        var series: [SpaceTimelineSeries] = []
        for raw in data["series"] as? [Any] ?? [] {
            guard let entry = raw as? [String: Any] else { continue }
            var members: [String: [SpaceTimelinePoint]] = [:]
            if let rawMembers = entry["members"] as? [String: Any] {
                for (name, points) in rawMembers {
                    guard let points = points as? [Any] else { continue }
                    members[name] = points.compactMap(point)
                }
            }
            series.append(SpaceTimelineSeries(
                origin: SpaceJSON.string(entry["origin"]) ?? "local",
                thisDevice: SpaceJSON.isTrue(entry["this_device"]),
                members: members
            ))
        }

        self.init(
            tier: SpaceTimelineTier.parse(data["tier"]),
            bucketMs: SpaceJSON.number(data["bucket_ms"]).map { Int64($0) } ?? 0,
            series: series
        )
    }
}

/// Strict readers for the runtime's JSON (as decoded by `JSONSerialization`),
/// where a boolean and a number are both `NSNumber`.
enum SpaceJSON {
    static func isBoolean(_ value: Any?) -> Bool {
        guard let n = value as? NSNumber else { return false }
        return CFGetTypeID(n) == CFBooleanGetTypeID()
    }

    /// A JSON number (not a boolean) as a Double, else nil.
    static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, !isBoolean(n) else { return nil }
        return n.doubleValue
    }

    static func int(_ value: Any?) -> Int? {
        number(value).map { Int($0) }
    }

    /// True only for a JSON `true`.
    static func isTrue(_ value: Any?) -> Bool {
        isBoolean(value) && (value as? Bool) == true
    }

    /// A JSON string, or a scalar written as one; nil for null or absent.
    static func string(_ value: Any?) -> String? {
        switch value {
        case let s as String: return s
        case let n as NSNumber: return isBoolean(n) ? (n.boolValue ? "true" : "false") : n.stringValue
        default: return nil
        }
    }
}
