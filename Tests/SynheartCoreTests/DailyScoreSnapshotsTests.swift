// SPDX-License-Identifier: Apache-2.0

import XCTest
@testable import SynheartCore

/// The daily scores are uploaded as their own snapshots, filed under the day
/// the attach names, so that day has to travel with each attach.
final class DailyScoreSnapshotsTests: XCTestCase {

    private let result = try! SleepScoreResult.fromJsonString("""
    {
      "score": 78,
      "score_normalized": 0.78,
      "confidence": 0.6,
      "path": "aggregated",
      "mode": "stable",
      "components": {
        "duration": 0.9, "quality": null, "continuity": null, "consistency": null,
        "personalization": null, "vendor_score": null, "proxy_hr": null
      },
      "adjustments": {"debt_penalty": 0, "hr_adjustment": 0},
      "effective_weights": {
        "duration": 1.0, "quality": 0.0, "continuity": 0.0, "consistency": 0.0,
        "personalization": 0.0
      },
      "reason": null,
      "prior_night_count": 0,
      "pipeline_version": "sleep_score/1.0.0",
      "model_id": "rulepack://sleep_score_v1",
      "constants_hash": "deadbeefcafef00d"
    }
    """)

    private func decode(_ json: String) throws -> [String: Any] {
        let data = try XCTUnwrap(json.data(using: .utf8))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - Sleep attach

    func testSleepAttachCarriesTheWakeDateWhenGiven() throws {
        let json = try decode(result.attachJsonString(wakeCalendarDate: 20797))
        XCTAssertEqual(json["wake_calendar_date"] as? Int, 20797)
        XCTAssertEqual(json["score"] as? Int, 78)
        XCTAssertEqual(json["path"] as? String, "aggregated")
    }

    func testSleepAttachLeavesTheWakeDateOutWhenNotGiven() throws {
        let json = try decode(result.attachJsonString(wakeCalendarDate: nil))
        XCTAssertNil(json["wake_calendar_date"])
        XCTAssertEqual(json["score"] as? Int, 78)
        // Otherwise the same wire format the result serialises to.
        XCTAssertEqual(json.keys.sorted(), try decode(result.toJsonString()).keys.sorted())
    }

    // MARK: - Readiness input

    func testReadinessInputCarriesTheWakeDateWhenGiven() throws {
        let input = ReadinessScoreInput(recoveryScore: 70, sleepScore: 80, wakeCalendarDate: 20797)
        XCTAssertEqual(input.toJson()["wake_calendar_date"] as? Int, 20797)
        XCTAssertEqual(try decode(input.toJsonString())["wake_calendar_date"] as? Int, 20797)
    }

    func testReadinessInputLeavesTheWakeDateOutByDefault() {
        let input = ReadinessScoreInput(recoveryScore: 70, sleepScore: 80)
        XCTAssertNil(input.wakeCalendarDate)
        XCTAssertNil(input.toJson()["wake_calendar_date"])
    }

    // MARK: - Without a runtime

    func testDailyScoreUploadIsInertWithoutARuntime() {
        XCTAssertEqual(Synheart.attachSleepScore(result, wakeCalendarDate: 20797), -1)
        XCTAssertEqual(Synheart.attachSleepScore(result), -1)
        XCTAssertFalse(Synheart.attachRecoveryScoreAvailable)
        XCTAssertFalse(Synheart.attachReadinessScoreAvailable)
        XCTAssertNil(Synheart.attachReadinessScore(ReadinessScoreInput(recoveryScore: 70, sleepScore: 80)))
        XCTAssertFalse(Synheart.drainDailySnapshotsAvailable)
        XCTAssertTrue(Synheart.drainDailySnapshots().isEmpty)
    }

    func testDailySnapshotSymbolsAreOptional() {
        for name in [
            "synheart_core_attach_recovery_score_json",
            "synheart_core_attach_readiness_score_json",
            "synheart_core_drain_daily_snapshots",
        ] {
            XCTAssertTrue(RuntimeSymbolManifest.optional.contains(name), name)
            XCTAssertFalse(RuntimeSymbolManifest.required.contains(name), name)
        }
    }
}
