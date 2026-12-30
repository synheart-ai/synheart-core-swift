import XCTest
@testable import SynheartCore

/// Space sharing, the space timeline and space insights: query building,
/// answer parsing and the envelope (core-runtime 0.47.0 / 0.49.0).
final class SpaceTimelineTests: XCTestCase {

    private func decode(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private var halfHourAnswer: [String: Any] {
        get throws {
            try decode("""
            {
              "tier": "half_hour",
              "bucket_ms": 1800000,
              "point": ["bucket_start_ms", "n", "mean", "min", "max", "mean_confidence"],
              "series": [
                {"origin": "dev_7f3a", "this_device": true, "members": {"focus": [
                  [1795564800000, 30, 0.62, 0.41, 0.80, 0.71],
                  [1795566600000, 12, 0.5, 0.3, 0.7, 0.6]
                ]}},
                {"origin": "dev_91bc", "this_device": false, "members": {"stress": [
                  [1795564800000, 4, 0.18, 0.05, 0.33, 0.88]
                ]}}
              ]
            }
            """)
        }
    }

    func testReadsTierBucketAndOneSeriesPerDevice() throws {
        let t = SpaceTimeline(runtimeMap: try halfHourAnswer)
        XCTAssertEqual(t.tier, .halfHour)
        XCTAssertEqual(t.bucketMs, 1_800_000)
        XCTAssertEqual(t.series.map(\.origin), ["dev_7f3a", "dev_91bc"])
        XCTAssertTrue(t.series[0].thisDevice)
        XCTAssertFalse(t.series[1].thisDevice)
    }

    func testReadsAPointByTheNamesInPoint() throws {
        let p = try XCTUnwrap(SpaceTimeline(runtimeMap: try halfHourAnswer).series[0].members["focus"]?.first)
        // 2026-11-25T00:00:00Z
        XCTAssertEqual(p.start, Date(timeIntervalSince1970: 1_795_564_800))
        XCTAssertEqual(p.count, 30)
        XCTAssertEqual(p.mean, 0.62)
        XCTAssertEqual(p.min, 0.41)
        XCTAssertEqual(p.max, 0.80)
        XCTAssertEqual(p.meanConfidence, 0.71)
    }

    func testAReorderedPointListStillMapsEachValue() throws {
        let t = SpaceTimeline(runtimeMap: try decode("""
        {
          "tier": "minute", "bucket_ms": 60000,
          "point": ["mean", "bucket_start_ms", "n", "min", "max", "mean_confidence"],
          "series": [{"origin": "local", "this_device": true, "members": {"focus": [
            [0.4, 1795564800000, 1, 0.4, 0.4, 0.9]
          ]}}]
        }
        """))
        let p = try XCTUnwrap(t.series.first?.members["focus"]?.first)
        XCTAssertEqual(p.mean, 0.4)
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p.start.timeIntervalSince1970 * 1_000, 1_795_564_800_000)
    }

    func testSkipsMalformedPointsAndKeepsAGapNeverAZero() throws {
        let t = SpaceTimeline(runtimeMap: try decode("""
        {
          "tier": "day", "bucket_ms": 86400000,
          "series": [{"origin": "dev_a", "this_device": true, "members": {"focus": [
            "not a point",
            [null, 1, 0.5, 0.5, 0.5, 0.5],
            [1795564800000, 2, 0.5, 0.4, 0.6, 0.7]
          ]}}]
        }
        """))
        XCTAssertEqual(t.series.first?.members["focus"]?.count, 1)
    }

    func testAnUnknownTierParsesAsUnknown() throws {
        let t = SpaceTimeline(runtimeMap: try decode(#"{"tier": "week", "bucket_ms": 1, "series": []}"#))
        XCTAssertEqual(t.tier, .unknown)
        XCTAssertEqual(SpaceTimelineTier.parse("unknown"), .unknown)
    }

    func testAMissingOriginReadsAsLocalAndANonBooleanIsNotThisDevice() throws {
        let t = SpaceTimeline(runtimeMap: try decode(#"{"series": [{"this_device": 1, "members": {}}]}"#))
        XCTAssertEqual(t.series.first?.origin, "local")
        XCTAssertEqual(t.series.first?.thisDevice, false)
        XCTAssertEqual(t.bucketMs, 0)
    }

    func testTimelineQueryCarriesTheRuntimeFieldNamesAndLeavesOutWhatWasNotGiven() {
        let from = Date(timeIntervalSince1970: 1_795_564_800)
        let to = Date(timeIntervalSince1970: 1_795_651_200)
        let bare = Synheart.spaceTimelineQuery(from: from, to: to, origins: nil, members: nil, maxPoints: nil)
        XCTAssertEqual(bare.count, 2)
        XCTAssertEqual(bare["from_ms"] as? Int64, 1_795_564_800_000)
        XCTAssertEqual(bare["to_ms"] as? Int64, 1_795_651_200_000)

        let full = Synheart.spaceTimelineQuery(
            from: from, to: to, origins: ["dev_a"], members: ["focus", "stress"], maxPoints: 96
        )
        XCTAssertEqual(full["origins"] as? [String], ["dev_a"])
        XCTAssertEqual(full["members"] as? [String], ["focus", "stress"])
        XCTAssertEqual(full["max_points"] as? Int, 96)
    }
}

final class SpaceInsightsQueryTests: XCTestCase {

    private let utc = TimeZone(identifier: "UTC")!

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        return calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    func testAWeekQueryCarriesTheRuntimeFieldNames() throws {
        let query = try SpaceInsightsQuery(
            span: .week,
            utcOffsetMin: 180,
            lastDay: date(2026, 11, 27, 23, 10),
            experiments: [
                SpaceInsightExperiment(id: "hard-stop", member: "stress", start: date(2026, 11, 21), days: 7),
            ],
            weights: ["interruption_pressure": 0.5],
            maxFacts: 12,
            timeZone: utc
        ).toJSON()
        let expected: [String: Any] = [
            "period": "week",
            "utc_offset_min": 180,
            "last_day": "2026-11-27",
            "experiments": [
                ["id": "hard-stop", "member": "stress", "start": "2026-11-21", "days": 7],
            ],
            "weights": ["interruption_pressure": 0.5],
            "max_facts": 12,
        ]
        XCTAssertEqual(NSDictionary(dictionary: query), NSDictionary(dictionary: expected))
    }

    func testLeavesOutWhatWasNotGiven() throws {
        let query = try SpaceInsightsQuery(span: .now, utcOffsetMin: -300).toJSON()
        XCTAssertEqual(
            NSDictionary(dictionary: query),
            NSDictionary(dictionary: ["period": "now", "utc_offset_min": -300])
        )
    }

    func testTheDayIsTheCalendarDateInTheGivenZone() {
        let lateUtc = date(2026, 11, 27, 23, 10)
        XCTAssertEqual(SpaceInsightsQuery.day(lateUtc, timeZone: utc), "2026-11-27")
        XCTAssertEqual(SpaceInsightsQuery.day(lateUtc, timeZone: TimeZone(secondsFromGMT: 3 * 3_600)!), "2026-11-28")
        XCTAssertEqual(SpaceInsightsQuery.day(date(9, 1, 2), timeZone: utc), "0009-01-02")
    }

    func testRefusesWhatTheRuntimeWouldRefuse() {
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .now, utcOffsetMin: 0, lastDay: date(2026, 11, 27))) {
            XCTAssertEqual($0 as? SpaceQueryError, .nowTakesNoLastDayOrExperiments)
        }
        XCTAssertThrowsError(try SpaceInsightsQuery(
            span: .now, utcOffsetMin: 0,
            experiments: [SpaceInsightExperiment(id: "x", member: "stress", start: date(2026, 11, 21), days: 3)]
        )) {
            XCTAssertEqual($0 as? SpaceQueryError, .nowTakesNoLastDayOrExperiments)
        }
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .day, utcOffsetMin: 900)) {
            XCTAssertEqual($0 as? SpaceQueryError, .utcOffsetOutOfRange(900))
        }
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .day, utcOffsetMin: -841)) {
            XCTAssertEqual($0 as? SpaceQueryError, .utcOffsetOutOfRange(-841))
        }
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .week, utcOffsetMin: 0, maxFacts: 51)) {
            XCTAssertEqual($0 as? SpaceQueryError, .maxFactsOutOfRange(51))
        }
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .week, utcOffsetMin: 0, maxFacts: 0)) {
            XCTAssertEqual($0 as? SpaceQueryError, .maxFactsOutOfRange(0))
        }
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .week, utcOffsetMin: 0, weights: ["stress": 2.5])) {
            XCTAssertEqual($0 as? SpaceQueryError, .weightOutOfRange(member: "stress", value: 2.5))
        }
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .week, utcOffsetMin: 0, weights: ["stress": -0.1]))
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .week, utcOffsetMin: 0, weights: ["stress": .nan]))
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .unknown, utcOffsetMin: 0)) {
            XCTAssertEqual($0 as? SpaceQueryError, .unknownSpan)
        }
        let seventeen = (0..<17).map {
            SpaceInsightExperiment(id: "e\($0)", member: "stress", start: date(2026, 11, 1), days: 7)
        }
        XCTAssertThrowsError(try SpaceInsightsQuery(span: .month, utcOffsetMin: 0, experiments: seventeen)) {
            XCTAssertEqual($0 as? SpaceQueryError, .tooManyExperiments(17))
        }
    }

    func testAcceptsTheEdgesOfEachRange() {
        XCTAssertNoThrow(try SpaceInsightsQuery(span: .day, utcOffsetMin: 840, maxFacts: 50))
        XCTAssertNoThrow(try SpaceInsightsQuery(span: .day, utcOffsetMin: -840, maxFacts: 1))
        XCTAssertNoThrow(try SpaceInsightsQuery(span: .week, utcOffsetMin: 0, weights: ["a": 0, "b": 2]))
    }

    func testBackfillRefusesMoreThanAThousandDocs() throws {
        let doc: [String: Any] = ["axes": [:]]
        XCTAssertNoThrow(try Synheart.spaceTimelineBackfillRequest(docs: Array(repeating: doc, count: 1_000), replace: false))
        XCTAssertThrowsError(try Synheart.spaceTimelineBackfillRequest(
            docs: Array(repeating: doc, count: 1_001), replace: false
        )) {
            XCTAssertEqual($0 as? SpaceQueryError, .tooManyDocs(1_001))
        }
    }

    func testBackfillSendsReplaceOnlyWhenSet() throws {
        let plain = try Synheart.spaceTimelineBackfillRequest(docs: [["a": 1]], replace: false)
        XCTAssertNil(plain["replace"])
        XCTAssertEqual((plain["docs"] as? [[String: Any]])?.count, 1)
        let replacing = try Synheart.spaceTimelineBackfillRequest(docs: [], replace: true)
        XCTAssertEqual(replacing["replace"] as? Bool, true)
    }

    func testBackfillRefusesADocThatIsNotJSON() {
        XCTAssertThrowsError(try Synheart.spaceTimelineBackfillRequest(docs: [["when": Date()]], replace: false)) {
            XCTAssertEqual($0 as? SpaceQueryError, .docsNotJSON)
        }
    }
}

final class SpaceInsightsAnswerTests: XCTestCase {

    private func decode(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    func testParsesTheBookExampleOfAWeekAnswer() throws {
        let insights = SpaceInsights(runtimeMap: try decode("""
        {
          "period": {"kind": "week", "from": "2026-11-24", "to": "2026-11-27",
                     "days": 4, "counted_days": 4, "complete": false},
          "counted_days": 4,
          "facts": [{
            "id": "w2026-11-27:streak:stress:you",
            "kind": "streak", "member": "stress", "scope": "you",
            "band": "higher", "z": 1.8, "direction": "unfavourable",
            "maturity": "beta", "meaning": "stress.higher",
            "confidence": 0.81, "salience": 0.29,
            "evidence": {"days": ["2026-11-25", "2026-11-26", "2026-11-27"], "devices": ["d3f1a9c0"]},
            "detail": {"days": 3}
          }]
        }
        """))
        XCTAssertEqual(insights.period.span, .week)
        XCTAssertFalse(insights.period.complete)
        XCTAssertEqual(insights.period.from, "2026-11-24")
        XCTAssertEqual(insights.period.to, "2026-11-27")
        XCTAssertEqual(insights.period.days, 4)
        XCTAssertEqual(insights.period.countedDays, 4)
        XCTAssertEqual(insights.countedDays, 4)
        let fact = try XCTUnwrap(insights.facts.first)
        XCTAssertEqual(insights.facts.count, 1)
        XCTAssertEqual(fact.id, "w2026-11-27:streak:stress:you")
        XCTAssertEqual(fact.kind, "streak")
        XCTAssertEqual(fact.member, "stress")
        XCTAssertEqual(fact.scope, "you")
        XCTAssertEqual(fact.band, "higher")
        XCTAssertEqual(fact.z, 1.8)
        XCTAssertEqual(fact.direction, "unfavourable")
        XCTAssertEqual(fact.meaning, "stress.higher")
        XCTAssertEqual(fact.confidence, 0.81)
        XCTAssertEqual(fact.salience, 0.29)
        XCTAssertTrue(fact.isBeta)
        XCTAssertTrue(fact.shouldHedge)
        XCTAssertEqual(fact.evidence.days.count, 3)
        XCTAssertEqual(fact.evidence.devices, ["d3f1a9c0"])
        XCTAssertEqual(fact.detail["days"] as? Int, 3)
    }

    func testANowFactWithNoUsualYetKeepsBandAndZNil() throws {
        let insights = SpaceInsights(runtimeMap: try decode("""
        {
          "period": {"kind": "now", "day": "2026-11-30"},
          "counted_days": 2,
          "facts": [{
            "id": "now:focus_quality:this", "kind": "now", "member": "focus_quality", "scope": "this",
            "band": null, "z": null, "direction": null, "maturity": "stable", "meaning": null,
            "confidence": 0.7, "salience": 0.1,
            "evidence": {"days": ["2026-11-30"], "devices": ["this"]},
            "detail": {"age_min": 0, "mean": 0.4, "usual": null, "usual_days": 2, "this_device": true}
          }]
        }
        """))
        XCTAssertEqual(insights.period.span, .now)
        XCTAssertEqual(insights.period.day, "2026-11-30")
        XCTAssertTrue(insights.period.complete)
        let fact = try XCTUnwrap(insights.facts.first)
        XCTAssertNil(fact.band)
        XCTAssertNil(fact.z)
        XCTAssertNil(fact.direction)
        XCTAssertNil(fact.meaning)
        XCTAssertFalse(fact.isBeta)
        XCTAssertTrue(fact.shouldHedge, "usual on fewer than 7 days")
    }

    func testAStableFactOnASevenDayUsualIsNotHedged() throws {
        let fact = SpaceInsightFact(runtimeMap: try decode("""
        {"id": "x", "kind": "level", "member": "stress", "maturity": "stable", "detail": {"usual_days": 7}}
        """))
        XCTAssertFalse(fact.shouldHedge)
    }

    func testAnEmptySpaceHasNoFactsAndNoCountedDays() throws {
        let insights = SpaceInsights(runtimeMap: try decode("""
        {"period": {"kind": "week", "days": 0, "complete": false}, "counted_days": 0, "facts": []}
        """))
        XCTAssertTrue(insights.facts.isEmpty)
        XCTAssertEqual(insights.countedDays, 0)
    }

    func testAnUnknownKindStillArrives() throws {
        let insights = SpaceInsights(runtimeMap: try decode("""
        {"period": {"kind": "quarter"}, "facts": [{"id": "x", "kind": "trend", "member": "focus"}]}
        """))
        XCTAssertEqual(insights.period.span, .unknown)
        let fact = try XCTUnwrap(insights.facts.first)
        XCTAssertEqual(fact.kind, "trend")
        XCTAssertEqual(fact.scope, "you")
        XCTAssertEqual(fact.maturity, "stable")
        XCTAssertEqual(fact.confidence, 0)
        XCTAssertTrue(fact.evidence.days.isEmpty)
    }

    func testAMissingPeriodIsUnknown() throws {
        let insights = SpaceInsights(runtimeMap: [:])
        XCTAssertEqual(insights.period.span, .unknown)
        XCTAssertEqual(insights.countedDays, 0)
        XCTAssertTrue(insights.facts.isEmpty)
    }

    func testKeepsTheAnswerAsTheRuntimeGaveIt() throws {
        let raw = try decode("""
        {"period": {"kind": "day", "days": 1, "complete": true}, "counted_days": 1, "facts": [],
         "extra": {"kept": true}}
        """)
        XCTAssertEqual(NSDictionary(dictionary: SpaceInsights(runtimeMap: raw).data), NSDictionary(dictionary: raw))
    }

    func testBackfillResult() {
        let result = SpaceTimelineBackfillResult(runtimeMap: ["folded": 6_840, "skipped": 12])
        XCTAssertEqual(result, SpaceTimelineBackfillResult(folded: 6_840, skipped: 12))
    }
}

final class SpaceEnvelopeTests: XCTestCase {

    func testAnOkEnvelopeYieldsItsData() throws {
        let data = try CoreRuntimeBridge.parseSpaceEnvelope(#"{"ok": true, "data": {"sharing": true}}"#, op: "t")
        XCTAssertEqual(data["sharing"] as? Bool, true)
        XCTAssertTrue(try CoreRuntimeBridge.parseSpaceEnvelope(#"{"ok": true, "data": {}}"#, op: "t").isEmpty)
    }

    func testAFailureEnvelopeThrowsTheFirstUnmetCondition() {
        let raw = """
        {"ok": false, "error": {"code": "DEVICE_REGISTRATION_REQUIRED", "reason": "misconfigured",
         "message": "register the device first", "retryable": false}}
        """
        XCTAssertThrowsError(try CoreRuntimeBridge.parseSpaceEnvelope(raw, op: "t")) { error in
            let failure = error as? NativeOperationFailure
            XCTAssertEqual(failure?.code, "DEVICE_REGISTRATION_REQUIRED")
            XCTAssertEqual(failure?.reason, .misconfigured)
            XCTAssertEqual(failure?.message, "register the device first")
            XCTAssertEqual(failure?.retryable, false)
        }
    }

    func testARetryableStorageFailureStaysRetryable() {
        let raw = #"{"ok": false, "error": {"code": "STORAGE_UNAVAILABLE", "reason": "transient", "#
            + #""message": "locked", "retryable": true, "detail": {"reason": "credential_store_locked"}}}"#
        XCTAssertThrowsError(try CoreRuntimeBridge.parseSpaceEnvelope(raw, op: "t")) { error in
            let failure = error as? NativeOperationFailure
            XCTAssertEqual(failure?.code, "STORAGE_UNAVAILABLE")
            XCTAssertEqual(failure?.retryable, true)
            XCTAssertEqual(failure?.detail?.contains("credential_store_locked"), true)
        }
    }

    func testAnUnreadableOrErrorlessResponseStillThrows() {
        XCTAssertThrowsError(try CoreRuntimeBridge.parseSpaceEnvelope("not json", op: "t"))
        XCTAssertThrowsError(try CoreRuntimeBridge.parseSpaceEnvelope(#"{"ok": false}"#, op: "t")) {
            XCTAssertEqual(($0 as? NativeOperationFailure)?.message, "t failed")
        }
    }

    func testSpaceSymbolsAreOptional() {
        let symbols: Set<String> = [
            "synheart_core_sdk_set_key_agreement_callback",
            "synheart_core_space_timeline",
            "synheart_core_space_set_sharing",
            "synheart_core_space_sync_now",
            "synheart_core_space_insights",
            "synheart_core_space_timeline_backfill",
        ]
        XCTAssertTrue(symbols.isSubset(of: RuntimeSymbolManifest.optional))
        XCTAssertTrue(symbols.isDisjoint(with: RuntimeSymbolManifest.required))
    }

    func testWithoutARuntimeSpaceCallsReportUnavailable() async throws {
        // No runtime is linked in the test process.
        XCTAssertFalse(Synheart.spaceSharingSupported)
        XCTAssertFalse(Synheart.spaceInsightsSupported)
        XCTAssertFalse(try Synheart.spaceSyncNow())
        XCTAssertNil(try Synheart.spaceTimeline(from: Date(), to: Date()))
        let sharing = try await Synheart.setSpaceSharing(true)
        XCTAssertNil(sharing)
        let insights = try await Synheart.spaceInsights(span: .week)
        XCTAssertNil(insights)
        let backfill = try await Synheart.spaceTimelineBackfill(docs: [])
        XCTAssertNil(backfill)
    }

    func testAnInvalidQueryIsRefusedEvenWithoutARuntime() async {
        do {
            _ = try await Synheart.spaceInsights(span: .now, lastDay: Date())
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(error as? SpaceQueryError, .nowTakesNoLastDayOrExperiments)
        }
    }
}

final class HSIPayloadCacheTests: XCTestCase {

    func testDecodesOncePerWindowAndKeepsThePayloadWhole() throws {
        let cache = HSIPayloadCache()
        XCTAssertNil(cache.payload(for: nil))
        let json = #"{"axes": {"focus": {"value": 0.6}}, "meta": {"ids": {"hsi_id": "w1"}}}"#
        let first = try XCTUnwrap(cache.payload(for: json))
        XCTAssertNotNil(first["meta"], "the payload is kept as emitted, not reduced")
        let again = try XCTUnwrap(cache.payload(for: json))
        XCTAssertEqual(NSDictionary(dictionary: first), NSDictionary(dictionary: again))
        let next = try XCTUnwrap(cache.payload(for: #"{"axes": {}, "meta": {"ids": {"hsi_id": "w2"}}}"#))
        XCTAssertEqual((next["meta"] as? [String: Any]).flatMap { ($0["ids"] as? [String: Any])?["hsi_id"] as? String }, "w2")
    }

    func testMalformedOrNonObjectJSONIsNil() {
        let cache = HSIPayloadCache()
        XCTAssertNil(cache.payload(for: "not json"))
        XCTAssertNil(cache.payload(for: "[1, 2]"))
    }

    func testCurrentHSIPayloadIsNilBeforeTheFirstWindow() {
        XCTAssertNil(Synheart.currentHSIPayload)
    }
}
