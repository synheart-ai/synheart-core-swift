// SPDX-License-Identifier: Apache-2.0

import XCTest
import Combine
@testable import SynheartCore

final class BaselinesTests: XCTestCase {

    // MARK: - Builders

    private func sleepScore(_ score: Int, priors: Int = 3) -> SleepScoreResult {
        return SleepScoreResult(
            score: score,
            confidence: 0.8,
            path: .stage,
            mode: .shortHistory,
            components: SleepScoreBreakdown(duration: 80, quality: 75),
            adjustments: SleepScoreAdjust(debtPenalty: 0, hrAdjustment: 0),
            effectiveWeights: ComponentWeights(),
            priorNightCount: priors,
            pipelineVersion: "v1",
            modelId: "sleep_v1",
            constantsHash: "abc"
        )
    }

    private func recoveryScore(_ score: Int = 65) -> RecoveryScoreResult {
        return RecoveryScoreResult(
            score: score,
            stage: .shortHistory,
            mode: .trended,
            components: RecoveryComponents(),
            confidence: 0.8,
            modelId: "recovery_v1",
            modelVersion: "1.0",
            pipelineVersion: "v1"
        )
    }

    private func readinessScore(_ score: Int = 72) -> ReadinessScoreResult {
        return ReadinessScoreResult(
            score: score,
            band: .normal,
            recoveryAnchor: 65,
            sleepAnchor: 70,
            components: ReadinessComponents(recovery: 65.0, sleep: 70.0),
            confidence: 0.85,
            modelId: "readiness_v1",
            modelVersion: "1.0",
            pipelineVersion: "v1"
        )
    }

    private func reference(status: String, recentMedian: Int? = nil) -> WearableReferenceView {
        return WearableReferenceView(
            status: status,
            recentSleepScoreMedian: recentMedian,
            dimensions: [:]
        )
    }

    // MARK: - Snapshot derived properties

    func testIsEmptyWithNoCachedData() {
        let snap = BaselinesSnapshot(reference: nil, latestSleepScore: nil, capturedAtMs: 0)
        XCTAssertTrue(snap.isEmpty)
        XCTAssertEqual(snap.nightsLoggedCount, 0)
        XCTAssertNil(snap.priorNightCount)
        XCTAssertNil(snap.recentMedian)
    }

    func testIsReadyMirrorsReferenceStatusCaseInsensitively() {
        let ready = BaselinesSnapshot(reference: reference(status: "READY"),
                                      latestSleepScore: nil, capturedAtMs: 0)
        XCTAssertTrue(ready.isReady)
        let warming = BaselinesSnapshot(reference: reference(status: "WARMING"),
                                        latestSleepScore: nil, capturedAtMs: 0)
        XCTAssertFalse(warming.isReady)
        let stale = BaselinesSnapshot(reference: reference(status: "STALE"),
                                      latestSleepScore: nil, capturedAtMs: 0)
        XCTAssertFalse(stale.isReady)
    }

    func testRecentMedianFromRingWinsOverReference() {
        let snap = BaselinesSnapshot(
            reference: reference(status: "READY", recentMedian: 99),
            latestSleepScore: nil,
            recentSleepScores: [70, 80, 60],
            capturedAtMs: 0
        )
        XCTAssertEqual(snap.recentMedian, 70)
        XCTAssertEqual(snap.nightsLoggedCount, 3)
    }

    func testRecentMedianFallsBackToReferenceWhenRingEmpty() {
        let snap = BaselinesSnapshot(
            reference: reference(status: "READY", recentMedian: 78),
            latestSleepScore: nil,
            capturedAtMs: 0
        )
        XCTAssertEqual(snap.recentMedian, 78)
    }

    // MARK: - Facade behavior

    func testCacheSleepScoreEmitsSnapshotWithLatestScoreAndSource() throws {
        let b = Baselines()
        let exp = expectation(description: "snapshot emitted")
        var captured: BaselinesSnapshot?
        let cancellable = b.updates.sink { snap in
            captured = snap
            exp.fulfill()
        }
        b.cacheSleepScore(sleepScore(75), source: "whoop")
        wait(for: [exp], timeout: 1)
        cancellable.cancel()

        XCTAssertEqual(captured?.latestSleepScore?.score, 75)
        XCTAssertEqual(b.lastSource, "whoop")
        XCTAssertEqual(captured?.recentSleepScores, [75])
    }

    func testCacheSleepScoreRollsIntoPathBRingCappedAt7() {
        let b = Baselines()
        for i in 1...10 {
            b.cacheSleepScore(sleepScore(i * 10))
        }
        let snap = b.current()
        XCTAssertEqual(snap.recentSleepScores.count, 7)
        XCTAssertEqual(snap.recentSleepScores, [40, 50, 60, 70, 80, 90, 100])
    }

    func testCacheReferenceAndRecoveryLandOnSameSnapshot() {
        let b = Baselines()
        b.cacheReference(reference(status: "READY"))
        b.cacheRecoveryScore(recoveryScore(60))
        let snap = b.current()
        XCTAssertEqual(snap.reference?.status, "READY")
        XCTAssertEqual(snap.latestRecoveryScore?.score, 60)
        XCTAssertNil(snap.latestSleepScore)
    }

    func testCacheReadinessEmitsAndPopulatesReadiness() {
        let b = Baselines()
        b.cacheReadinessScore(readinessScore(80))
        let snap = b.current()
        XCTAssertEqual(snap.latestReadinessScore?.score, 80)
        XCTAssertEqual(snap.latestReadinessScore?.band, .normal)
    }

    func testResetClearsAllCachedStateAndEmitsEmptySnapshot() {
        let b = Baselines()
        b.cacheSleepScore(sleepScore(70), source: "garmin")
        b.cacheRecoveryScore(recoveryScore())
        b.cacheReference(reference(status: "READY"))
        b.reset()
        let snap = b.current()
        XCTAssertNil(snap.latestSleepScore)
        XCTAssertNil(snap.latestRecoveryScore)
        XCTAssertNil(snap.reference)
        XCTAssertTrue(snap.recentSleepScores.isEmpty)
        XCTAssertNil(b.lastSource)
        XCTAssertTrue(snap.isEmpty)
    }

    func testMultipleCacheCallsProduceMultipleSnapshots() {
        let b = Baselines()
        let exp = expectation(description: "three snapshots emitted")
        exp.expectedFulfillmentCount = 3
        var collected: [BaselinesSnapshot] = []
        let cancellable = b.updates.sink { snap in
            collected.append(snap)
            exp.fulfill()
        }
        b.cacheSleepScore(sleepScore(70))
        b.cacheSleepScore(sleepScore(75))
        b.cacheSleepScore(sleepScore(80))
        wait(for: [exp], timeout: 1)
        cancellable.cancel()

        XCTAssertEqual(collected.count, 3)
        XCTAssertEqual(collected.last?.recentSleepScores, [70, 75, 80])
    }
    // MARK: - Ring keyed by wake day

    private func ringAndDays(_ b: Baselines) throws -> (ring: [Int], days: [Int]) {
        let data = try XCTUnwrap(b.exportStateJson().data(using: .utf8))
        let map = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return (
            try XCTUnwrap(map["recent_sleep_score_ring"] as? [Int]),
            try XCTUnwrap(map["recent_sleep_score_ring_days"] as? [Int])
        )
    }

    func testANightCachedAgainReplacesItsScoreInsteadOfAddingOne() throws {
        let b = Baselines()
        b.cacheSleepScore(sleepScore(70), wakeCalendarDate: 100)
        b.cacheSleepScore(sleepScore(80), wakeCalendarDate: 101)
        // A relaunch re-pulls and caches both nights again.
        b.cacheSleepScore(sleepScore(70), wakeCalendarDate: 100)
        b.cacheSleepScore(sleepScore(82), wakeCalendarDate: 101)

        let e = try ringAndDays(b)
        XCTAssertEqual(e.ring, [70, 82])
        XCTAssertEqual(e.days, [100, 101])
        XCTAssertEqual(b.current().recentSleepScores, [70, 82])
        XCTAssertEqual(b.recentSleepScoreDays, [100, 101])
    }

    func testNightsAreKeptInDayOrderWhateverOrderTheyArriveIn() throws {
        let b = Baselines()
        // A backfill that delivers the newest night first.
        for day in [105, 104, 103, 102, 101, 100, 99, 98, 97] {
            b.cacheSleepScore(sleepScore(day - 30), wakeCalendarDate: day)
        }
        let e = try ringAndDays(b)
        XCTAssertEqual(e.days, [99, 100, 101, 102, 103, 104, 105])
        XCTAssertEqual(e.ring, [69, 70, 71, 72, 73, 74, 75])
    }

    func testTheSavedDaysComeBackAfterARelaunch() throws {
        let first = Baselines()
        first.cacheSleepScore(sleepScore(70), wakeCalendarDate: 100)
        first.cacheSleepScore(sleepScore(80), wakeCalendarDate: 101)
        let saved = first.exportStateJson()

        let relaunched = Baselines()
        XCTAssertTrue(relaunched.loadStateJson(saved))
        relaunched.cacheSleepScore(sleepScore(81), wakeCalendarDate: 101)

        let e = try ringAndDays(relaunched)
        XCTAssertEqual(e.ring, [70, 81])
        XCTAssertEqual(e.days, [100, 101])
    }

    func testARingSavedWithoutDaysIsReplacedAsDatedNightsArrive() throws {
        let b = Baselines()
        XCTAssertTrue(b.loadStateJson(#"{"recent_sleep_score_ring":[60,61,62,63,64,65,66]}"#))
        XCTAssertEqual(try ringAndDays(b).days, Array(repeating: -1, count: 7))

        for day in 200..<207 {
            b.cacheSleepScore(sleepScore(day - 130), wakeCalendarDate: day)
        }
        let e = try ringAndDays(b)
        XCTAssertEqual(e.days, [200, 201, 202, 203, 204, 205, 206])
        XCTAssertEqual(e.ring, [70, 71, 72, 73, 74, 75, 76])
    }

    func testLoadDoesNotOverwriteNightsCachedThisLaunch() {
        let b = Baselines()
        b.cacheSleepScore(sleepScore(90), wakeCalendarDate: 300)
        XCTAssertFalse(b.loadStateJson(#"{"recent_sleep_score_ring":[50],"recent_sleep_score_ring_days":[299]}"#))
        XCTAssertEqual(b.current().recentSleepScores, [90])
        XCTAssertFalse(b.loadStateJson("not json"))
    }

    func testResetDropsTheSavedRing() throws {
        let b = Baselines()
        b.cacheSleepScore(sleepScore(70), wakeCalendarDate: 100)
        b.reset()
        let e = try ringAndDays(b)
        XCTAssertTrue(e.ring.isEmpty)
        XCTAssertTrue(e.days.isEmpty)
        XCTAssertTrue(b.recentSleepScoreDays.isEmpty)
    }

    // MARK: - Local wake date

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0, in tz: TimeZone) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    func testLocalEpochDayIsTheLocalDateAsDaysSince1970() {
        let utc = TimeZone(identifier: "UTC")!
        XCTAssertEqual(Baselines.localEpochDay(date(1970, 1, 1, in: utc), timeZone: utc), 0)
        XCTAssertEqual(Baselines.localEpochDay(date(2026, 12, 7, in: utc), timeZone: utc), 20794)
    }

    func testLocalEpochDayKeepsTheLocalDateFarFromUtc() {
        // +14: a 07:00 wake on 7 December is still 6 December in UTC.
        let kiritimati = TimeZone(identifier: "Pacific/Kiritimati")!
        let earlyWake = date(2026, 12, 7, 7, in: kiritimati)
        XCTAssertEqual(Baselines.localEpochDay(earlyWake, timeZone: kiritimati), 20794)
        // -11: a 23:30 bedtime-side time on 7 December is 8 December in UTC.
        let pagoPago = TimeZone(identifier: "Pacific/Pago_Pago")!
        let lateNight = date(2026, 12, 7, 23, 30, in: pagoPago)
        XCTAssertEqual(Baselines.localEpochDay(lateNight, timeZone: pagoPago), 20794)
        // Every local time of one day maps to that day.
        for (h, m) in [(0, 0), (0, 30), (12, 0), (23, 59)] {
            XCTAssertEqual(Baselines.localEpochDay(date(2026, 12, 7, h, m, in: kiritimati), timeZone: kiritimati), 20794)
        }
        XCTAssertEqual(Baselines.localEpochDay(date(2026, 12, 8, 0, 0, in: kiritimati), timeZone: kiritimati), 20795)
    }

    func testLocalEpochDayRoundTripsToTheSameCalendarDateAtMidnightUtc() {
        let tz = TimeZone(identifier: "Asia/Tokyo")!
        let day = Baselines.localEpochDay(date(2026, 3, 29, 9, in: tz), timeZone: tz)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let c = utc.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: Double(day) * 86_400))
        XCTAssertEqual([c.year, c.month, c.day], [2026, 3, 29])
    }
}
