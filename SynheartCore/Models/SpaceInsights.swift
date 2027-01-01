import Foundation

// Facts about a person's state across the devices of their sync space
// (`synheart_core_space_insights`, core-runtime 0.49.0 and later).
//
// The runtime finds the facts from the space timeline and ships no words: the
// host decides which to show and words them itself, keyed by
// `SpaceInsightFact.kind` and `SpaceInsightFact.meaning`. Nothing leaves the
// device and no model is involved.

/// The span an insights query covers.
public enum SpaceInsightsSpan: String, CaseIterable, Sendable {
    case day
    /// Seven days ending on the last day.
    case week
    /// 28 days ending on the last day.
    case month
    /// The latest half-hour on each device, against that device's usual for
    /// this time of day.
    case now
    /// A kind this SDK does not know yet (answers only).
    case unknown

    /// Reads the runtime's period kind; anything else is ``unknown``.
    public static func parse(_ raw: Any?) -> SpaceInsightsSpan {
        guard let name = raw as? String, name != unknown.rawValue else { return .unknown }
        return SpaceInsightsSpan(rawValue: name) ?? .unknown
    }
}

/// A query the runtime would refuse, caught before it is sent.
public enum SpaceQueryError: Error, Equatable, LocalizedError, Sendable {
    /// ``SpaceInsightsSpan/unknown`` is not a span the runtime knows.
    case unknownSpan
    /// The UTC offset is outside -840…840 minutes.
    case utcOffsetOutOfRange(Int)
    /// A ``SpaceInsightsSpan/now`` query takes no last day or experiments.
    case nowTakesNoLastDayOrExperiments
    /// More than 16 experiments.
    case tooManyExperiments(Int)
    /// `maxFacts` is outside 1…50.
    case maxFactsOutOfRange(Int)
    /// A weight is outside 0…2.
    case weightOutOfRange(member: String, value: Double)
    /// More than 1000 documents in one timeline backfill.
    case tooManyDocs(Int)
    /// A backfill document that cannot be encoded as JSON.
    case docsNotJSON

    public var errorDescription: String? {
        switch self {
        case .unknownSpan:
            return "span: not a span the runtime knows"
        case .utcOffsetOutOfRange(let value):
            return "utcOffsetMin: \(value) is outside -840...840"
        case .nowTakesNoLastDayOrExperiments:
            return "a \"now\" query takes no lastDay or experiments"
        case .tooManyExperiments(let count):
            return "experiments: \(count) is more than 16"
        case .maxFactsOutOfRange(let value):
            return "maxFacts: \(value) is outside 1...50"
        case .weightOutOfRange(let member, let value):
            return "weights[\(member)]: \(value) is outside 0...2"
        case .tooManyDocs(let count):
            return "docs: \(count) is more than 1000"
        case .docsNotJSON:
            return "docs: not valid JSON"
        }
    }
}

/// A change the person tries for some days, judged on one member. The host
/// stores it and passes it with each query; the runtime keeps nothing.
public struct SpaceInsightExperiment: Equatable, Sendable {
    /// 1 to 64 letters, digits, `-` or `_`; unique in a query.
    public let id: String
    /// The member it should move, for example `stress`.
    public let member: String
    /// First day (local date; the time of day is ignored).
    public let start: Date
    /// 3 to 28.
    public let days: Int

    public init(id: String, member: String, start: Date, days: Int) {
        self.id = id
        self.member = member
        self.start = start
        self.days = days
    }

    /// Wire form, with `start` as the local `YYYY-MM-DD` in `timeZone`.
    public func toJSON(timeZone: TimeZone = .current) -> [String: Any] {
        [
            "id": id,
            "member": member,
            "start": SpaceInsightsQuery.day(start, timeZone: timeZone),
            "days": days,
        ]
    }
}

/// The runtime's insights query, refusing what the runtime would refuse so the
/// mistake shows at the call site.
public struct SpaceInsightsQuery: Sendable {
    public let span: SpaceInsightsSpan
    public let utcOffsetMin: Int
    public let lastDay: Date?
    public let experiments: [SpaceInsightExperiment]
    public let weights: [String: Double]
    public let maxFacts: Int?
    /// Zone whose calendar dates `lastDay` and each experiment's `start` are
    /// read in.
    public let timeZone: TimeZone

    /// - Throws: ``SpaceQueryError`` for an unknown span, an offset outside
    ///   ±840, a `now` query with a last day or experiments, more than 16
    ///   experiments, `maxFacts` outside 1–50, or a weight outside 0–2.
    public init(
        span: SpaceInsightsSpan,
        utcOffsetMin: Int,
        lastDay: Date? = nil,
        experiments: [SpaceInsightExperiment] = [],
        weights: [String: Double] = [:],
        maxFacts: Int? = nil,
        timeZone: TimeZone = .current
    ) throws {
        if span == .unknown { throw SpaceQueryError.unknownSpan }
        if utcOffsetMin < -840 || utcOffsetMin > 840 {
            throw SpaceQueryError.utcOffsetOutOfRange(utcOffsetMin)
        }
        if span == .now && (lastDay != nil || !experiments.isEmpty) {
            throw SpaceQueryError.nowTakesNoLastDayOrExperiments
        }
        if experiments.count > 16 { throw SpaceQueryError.tooManyExperiments(experiments.count) }
        if let maxFacts, maxFacts < 1 || maxFacts > 50 {
            throw SpaceQueryError.maxFactsOutOfRange(maxFacts)
        }
        // Sorted so the first offending member is the same on every run. A NaN
        // is refused too: it is not JSON.
        for member in weights.keys.sorted() {
            let value = weights[member] ?? 0
            if !(0...2).contains(value) {
                throw SpaceQueryError.weightOutOfRange(member: member, value: value)
            }
        }
        self.span = span
        self.utcOffsetMin = utcOffsetMin
        self.lastDay = lastDay
        self.experiments = experiments
        self.weights = weights
        self.maxFacts = maxFacts
        self.timeZone = timeZone
    }

    /// The query JSON object, with the runtime's field names. Fields not given
    /// are left out.
    public func toJSON() -> [String: Any] {
        var out: [String: Any] = [
            "period": span.rawValue,
            "utc_offset_min": utcOffsetMin,
        ]
        if let lastDay { out["last_day"] = Self.day(lastDay, timeZone: timeZone) }
        if !experiments.isEmpty {
            out["experiments"] = experiments.map { $0.toJSON(timeZone: timeZone) }
        }
        if !weights.isEmpty { out["weights"] = weights }
        if let maxFacts { out["max_facts"] = maxFacts }
        return out
    }

    /// `YYYY-MM-DD` for the calendar date of `date` in `timeZone`, as the
    /// runtime expects.
    public static func day(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}

/// What the facts cover.
public struct SpaceInsightsPeriod: Equatable, Sendable {
    public let span: SpaceInsightsSpan
    /// First and last local day (`YYYY-MM-DD`); nil for ``SpaceInsightsSpan/now``.
    public let from: String?
    public let to: String?
    /// The local day of a ``SpaceInsightsSpan/now`` answer.
    public let day: String?
    public let days: Int?
    public let countedDays: Int?
    /// False when the period was cut to the first day with data: say "your
    /// first N days", not "this week".
    public let complete: Bool

    public init(
        span: SpaceInsightsSpan,
        from: String? = nil,
        to: String? = nil,
        day: String? = nil,
        days: Int? = nil,
        countedDays: Int? = nil,
        complete: Bool = true
    ) {
        self.span = span
        self.from = from
        self.to = to
        self.day = day
        self.days = days
        self.countedDays = countedDays
        self.complete = complete
    }

    public init(runtimeMap map: [String: Any]) {
        let complete = map["complete"]
        self.init(
            span: SpaceInsightsSpan.parse(map["kind"]),
            from: map["from"] as? String,
            to: map["to"] as? String,
            day: map["day"] as? String,
            days: SpaceJSON.int(map["days"]),
            countedDays: SpaceJSON.int(map["counted_days"]),
            complete: !(SpaceJSON.isBoolean(complete) && (complete as? Bool) == false)
        )
    }
}

/// The local days and device aliases behind a fact.
public struct SpaceInsightEvidence: Equatable, Sendable {
    public let days: [String]
    /// `this` for this device, `d` plus eight hex digits for another.
    public let devices: [String]

    public init(days: [String] = [], devices: [String] = []) {
        self.days = days
        self.devices = devices
    }

    public init(runtimeValue raw: Any?) {
        guard let map = raw as? [String: Any] else {
            self.init()
            return
        }
        func strings(_ list: Any?) -> [String] {
            (list as? [Any])?.compactMap { $0 as? String } ?? []
        }
        self.init(days: strings(map["days"]), devices: strings(map["devices"]))
    }
}

/// One fact. Kinds, bands, directions and meanings are kept as the runtime's
/// strings, so a kind added in a later runtime still arrives.
public struct SpaceInsightFact {
    /// Stable for the same kind, member, scope and period: use it to remember
    /// what was shown.
    public let id: String
    /// `observed`, `level`, `streak`, `change`, `split`, `pattern`, `record`,
    /// `recovery`, `link`, `experiment`, `coverage` or `now`.
    public let kind: String
    /// The HSI member, for example `stress` or `focus_quality`.
    public let member: String
    /// `you` for the person, or a device alias.
    public let scope: String
    /// `much_higher` … `much_lower` against the usual; nil for kinds that do
    /// not compare with the usual.
    public let band: String?
    public let z: Double?
    /// `favourable`, `unfavourable` or `neutral`.
    public let direction: String?
    /// `stable` or `beta`.
    public let maturity: String
    /// A key such as `stress.higher` for the host's copy, or nil.
    public let meaning: String?
    public let confidence: Double
    /// Ranks facts, 0 to 1.
    public let salience: Double
    public let evidence: SpaceInsightEvidence
    /// Kind-specific numbers (see the runtime book, Sync → Insights).
    public let detail: [String: Any]

    public init(
        id: String,
        kind: String,
        member: String,
        scope: String,
        band: String? = nil,
        z: Double? = nil,
        direction: String? = nil,
        maturity: String,
        meaning: String? = nil,
        confidence: Double,
        salience: Double,
        evidence: SpaceInsightEvidence,
        detail: [String: Any] = [:]
    ) {
        self.id = id
        self.kind = kind
        self.member = member
        self.scope = scope
        self.band = band
        self.z = z
        self.direction = direction
        self.maturity = maturity
        self.meaning = meaning
        self.confidence = confidence
        self.salience = salience
        self.evidence = evidence
        self.detail = detail
    }

    /// A `beta` fact should be hedged ("seems").
    public var isBeta: Bool { maturity == "beta" }

    /// A usual resting on fewer than seven days should be hedged too.
    public var shouldHedge: Bool {
        if isBeta { return true }
        guard let usualDays = SpaceJSON.number(detail["usual_days"]) else { return false }
        return usualDays < 7
    }

    public init(runtimeMap map: [String: Any]) {
        self.init(
            id: SpaceJSON.string(map["id"]) ?? "",
            kind: SpaceJSON.string(map["kind"]) ?? "",
            member: SpaceJSON.string(map["member"]) ?? "",
            scope: SpaceJSON.string(map["scope"]) ?? "you",
            band: map["band"] as? String,
            z: SpaceJSON.number(map["z"]),
            direction: map["direction"] as? String,
            maturity: SpaceJSON.string(map["maturity"]) ?? "stable",
            meaning: map["meaning"] as? String,
            confidence: SpaceJSON.number(map["confidence"]) ?? 0,
            salience: SpaceJSON.number(map["salience"]) ?? 0,
            evidence: SpaceInsightEvidence(runtimeValue: map["evidence"]),
            detail: map["detail"] as? [String: Any] ?? [:]
        )
    }
}

/// Result of ``Synheart/spaceInsights(span:utcOffsetMin:lastDay:experiments:weights:maxFacts:)``.
public struct SpaceInsights {
    /// The envelope's `data` as the runtime returned it, for a consumer that
    /// takes the answer untouched (syni-runtime's `state.period` and
    /// `state.now`).
    public let data: [String: Any]
    public let period: SpaceInsightsPeriod
    /// Days of data the runtime found up to the last day (within the four
    /// months it reads).
    public let countedDays: Int
    /// Highest salience first. Empty means nothing stood out: say so.
    public let facts: [SpaceInsightFact]

    public init(
        period: SpaceInsightsPeriod,
        countedDays: Int,
        facts: [SpaceInsightFact],
        data: [String: Any] = [:]
    ) {
        self.period = period
        self.countedDays = countedDays
        self.facts = facts
        self.data = data
    }

    /// Parses the envelope's `data`.
    public init(runtimeMap data: [String: Any]) {
        let period = (data["period"] as? [String: Any]).map(SpaceInsightsPeriod.init(runtimeMap:))
            ?? SpaceInsightsPeriod(span: .unknown)
        let facts = (data["facts"] as? [Any] ?? [])
            .compactMap { $0 as? [String: Any] }
            .map(SpaceInsightFact.init(runtimeMap:))
        self.init(
            period: period,
            countedDays: SpaceJSON.int(data["counted_days"]) ?? 0,
            facts: facts,
            data: data
        )
    }
}

/// Result of ``Synheart/spaceTimelineBackfill(docs:replace:)``.
public struct SpaceTimelineBackfillResult: Equatable, Sendable {
    /// Windows added to this device's series.
    public let folded: Int
    /// Windows already held, past retention, or ending in the future.
    public let skipped: Int

    public init(folded: Int, skipped: Int) {
        self.folded = folded
        self.skipped = skipped
    }

    public init(runtimeMap data: [String: Any]) {
        self.init(
            folded: SpaceJSON.int(data["folded"]) ?? 0,
            skipped: SpaceJSON.int(data["skipped"]) ?? 0
        )
    }
}
