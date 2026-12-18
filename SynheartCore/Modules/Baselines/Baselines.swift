// SPDX-License-Identifier: Apache-2.0
//
// Host-facing facade for typed baseline state — observable + sync
// getters: a live `updates` stream and `latestSleepScore` /
// `latestRecoveryScore` / `latestReadinessScore` / `reference` getters,
// without a vendor-ingest orchestration.
//
// A vendor-ingest pipeline (Whoop / Garmin / Apple Health / Health
// Connect → score → snapshot) is not part of this SDK — hosts wire those
// ingest paths themselves and
// call the `cache*` setters when results land. The facade owns only
// the in-memory cache + snapshot stream.

import Combine
import Foundation

/// Process-wide observable baseline state. Singleton instance via
/// the static `shared`; direct construction is allowed for tests.
///
/// ```swift
/// var cancellables = Set<AnyCancellable>()
/// Baselines.shared.updates
///     .sink { snap in render(snap) }
///     .store(in: &cancellables)
///
/// // From your vendor ingest code, with the night's local wake date:
/// let day = Baselines.localEpochDay(wakeTime)
/// Synheart.attachSleepScore(result, wakeCalendarDate: day)
/// Baselines.shared.cacheSleepScore(result, source: "whoop", wakeCalendarDate: day)
/// Baselines.shared.cacheReference(refView)
/// ```
///
/// The facade caches; it uploads nothing. A score reaches the cloud through
/// the attach calls (``Synheart/attachSleepScore(_:wakeCalendarDate:)``,
/// ``Synheart/attachRecoveryScore(_:)``, ``Synheart/attachReadinessScore(_:)``).
public final class Baselines: @unchecked Sendable {

    private var _latestSleepScore: SleepScoreResult?
    private var _latestRecoveryScore: RecoveryScoreResult?
    private var _latestReadinessScore: ReadinessScoreResult?
    private var _latestReference: WearableReferenceView?
    private var _recentSleepScores: [Int] = []
    /// The wake day of each entry in `_recentSleepScores`, parallel to it;
    /// ``unknownDay`` for an entry cached without one.
    private var _recentSleepScoreDays: [Int] = []
    private var _lastSource: String?
    private let lock = NSLock()

    private let subject = CurrentValueSubject<BaselinesSnapshot?, Never>(nil)

    public init() {}

    /// Broadcast stream of baseline snapshots; emits after every
    /// `cache*` call. Late subscribers receive the current snapshot
    /// immediately (CurrentValueSubject semantics).
    public var updates: AnyPublisher<BaselinesSnapshot, Never> {
        subject
            .compactMap { $0 }
            .eraseToAnyPublisher()
    }

    /// The most recent `SleepScoreResult`, or nil if none cached this session.
    public var latestSleepScore: SleepScoreResult? {
        lock.lock(); defer { lock.unlock() }
        return _latestSleepScore
    }

    /// The most recent `RecoveryScoreResult` computed alongside a sleep ingest, or nil.
    public var latestRecoveryScore: RecoveryScoreResult? {
        lock.lock(); defer { lock.unlock() }
        return _latestRecoveryScore
    }

    /// The most recent `ReadinessScoreResult`, or nil until first compute.
    public var latestReadinessScore: ReadinessScoreResult? {
        lock.lock(); defer { lock.unlock() }
        return _latestReadinessScore
    }

    /// The most recent `WearableReferenceView`, or nil if the engine has not yet produced one.
    public var reference: WearableReferenceView? {
        lock.lock(); defer { lock.unlock() }
        return _latestReference
    }

    /// The wake day (``localEpochDay(_:timeZone:)``) of each entry in the
    /// snapshot's `recentSleepScores`, parallel to it; `-1` for a night cached
    /// without one.
    public var recentSleepScoreDays: [Int] {
        lock.lock(); defer { lock.unlock() }
        return _recentSleepScoreDays
    }

    /// Provider id of the source that produced `latestSleepScore`.
    public var lastSource: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastSource
    }

    /// Current snapshot of cached state (synchronous).
    public func current() -> BaselinesSnapshot {
        lock.lock(); defer { lock.unlock() }
        return assembleSnapshotLocked()
    }

    // MARK: - Cache setters

    /// Cache a new sleep-score result and emit a snapshot.
    ///
    /// - Parameters:
    ///   - result: the score result (e.g. from a runtime sleep-score pipeline)
    ///   - source: provider id — `whoop`, `garmin`, `apple_health`,
    ///             `health_connect`, `self_report`, etc. Persisted on
    ///             the facade as `lastSource`.
    ///   - wakeCalendarDate: the night's local wake date as days since
    ///             1970-01-01 (``localEpochDay(_:timeZone:)``), the value
    ///             passed to ``Synheart/attachSleepScore(_:wakeCalendarDate:)``.
    ///             With it the 7-night ring keeps one entry per night, in day
    ///             order: a night cached again (a re-pull after a relaunch, a
    ///             re-scored night) replaces its entry instead of being
    ///             counted twice. Without it the score is appended.
    public func cacheSleepScore(
        _ result: SleepScoreResult,
        source: String? = nil,
        wakeCalendarDate: Int? = nil
    ) {
        lock.lock()
        _latestSleepScore = result
        if let s = source { _lastSource = s }
        if let score = result.score {
            recordRingNightLocked(score, day: wakeCalendarDate)
        }
        let snap = assembleSnapshotLocked()
        lock.unlock()
        subject.send(snap)
    }

    /// Cache a new recovery-score result and emit a snapshot.
    public func cacheRecoveryScore(_ result: RecoveryScoreResult) {
        lock.lock()
        _latestRecoveryScore = result
        let snap = assembleSnapshotLocked()
        lock.unlock()
        subject.send(snap)
    }

    /// Cache a new readiness-score result and emit a snapshot.
    public func cacheReadinessScore(_ result: ReadinessScoreResult) {
        lock.lock()
        _latestReadinessScore = result
        let snap = assembleSnapshotLocked()
        lock.unlock()
        subject.send(snap)
    }

    /// Cache a new wearable-reference view and emit a snapshot.
    public func cacheReference(_ reference: WearableReferenceView) {
        lock.lock()
        _latestReference = reference
        let snap = assembleSnapshotLocked()
        lock.unlock()
        subject.send(snap)
    }

    /// Forget every cached value and reset the recent-scores ring.
    /// Called on logout / user switch. Subscribers receive one empty
    /// snapshot so UI re-renders.
    public func reset() {
        lock.lock()
        _latestSleepScore = nil
        _latestRecoveryScore = nil
        _latestReadinessScore = nil
        _latestReference = nil
        // A host that persists `exportStateJson()` from `updates` saves the
        // empty ring with the snapshot below, so wiped nights don't return.
        _recentSleepScores.removeAll()
        _recentSleepScoreDays.removeAll()
        _lastSource = nil
        let snap = assembleSnapshotLocked()
        lock.unlock()
        subject.send(snap)
    }

    // MARK: - Persistence

    /// The 7-night ring and each entry's wake day, as JSON, for a host to
    /// persist and hand back to ``loadStateJson(_:)`` on the next launch:
    /// `{"recent_sleep_score_ring": [...], "recent_sleep_score_ring_days": [...]}`.
    /// Saving the days is what lets a relaunch that caches its re-pulled
    /// nights again replace them instead of counting them twice. Save it
    /// again after ``reset()``, which empties it.
    public func exportStateJson() -> String {
        lock.lock()
        let map: [String: Any] = [
            "recent_sleep_score_ring": _recentSleepScores,
            "recent_sleep_score_ring_days": _recentSleepScoreDays,
        ]
        lock.unlock()
        guard let data = try? JSONSerialization.data(withJSONObject: map, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }

    /// Restore the ring saved by ``exportStateJson()``. Call it at launch,
    /// before caching any night: it only fills an empty ring, so nights cached
    /// this launch are never overwritten by older saved ones. A ring saved
    /// without days (or with days that don't line up) loads with every day
    /// unknown; those entries are the first to go as dated nights arrive.
    /// Returns `false` when the JSON is not a saved state or the ring was
    /// already filled.
    @discardableResult
    public func loadStateJson(_ json: String) -> Bool {
        guard let data = json.data(using: .utf8),
              let map = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawRing = map["recent_sleep_score_ring"] as? [Any]
        else { return false }
        let ring = rawRing.compactMap { ($0 as? NSNumber)?.intValue }
        let rawDays = (map["recent_sleep_score_ring_days"] as? [Any])?
            .compactMap { ($0 as? NSNumber)?.intValue }
        let days = (rawDays?.count == ring.count) ? rawDays! : Array(repeating: Self.unknownDay, count: ring.count)

        lock.lock()
        guard _recentSleepScores.isEmpty else {
            lock.unlock()
            return false
        }
        // Normalise through the same ordering the ring keeps (day order, at
        // most 7, one entry per day).
        for (score, day) in zip(ring, days) {
            recordRingNightLocked(score, day: day == Self.unknownDay ? nil : day)
        }
        let snap = assembleSnapshotLocked()
        lock.unlock()
        subject.send(snap)
        return true
    }

    // MARK: - Wake dates

    /// The local calendar date of `date` in `timeZone` as days since
    /// 1970-01-01: the encoding of `wake_calendar_date` and of every day key
    /// the daily scores use. Pass a night's wake time to get its wake date.
    /// The value is the date itself, not the UTC day of the instant, so a
    /// night keeps its date in every time zone.
    public static func localEpochDay(_ date: Date, timeZone: TimeZone = .current) -> Int {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        let c = local.dateComponents([.year, .month, .day], from: date)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let midnight = utc.date(from: DateComponents(year: c.year, month: c.month, day: c.day)) ?? date
        return Int((midnight.timeIntervalSince1970 / 86_400).rounded(.down))
    }

    // MARK: - Internals

    /// Day tag of a ring entry cached without a wake date.
    static let unknownDay = -1

    /// Caller must hold `lock`.
    private func assembleSnapshotLocked() -> BaselinesSnapshot {
        return BaselinesSnapshot(
            reference: _latestReference,
            latestSleepScore: _latestSleepScore,
            latestRecoveryScore: _latestRecoveryScore,
            latestReadinessScore: _latestReadinessScore,
            recentSleepScores: _recentSleepScores,
            capturedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }

    /// Record `score` in the local mirror of the runtime's 7-night ring: the
    /// 7 latest nights, oldest first, one entry per night. Caller must hold
    /// `lock`.
    ///
    /// A night already in the ring has its score replaced: the runtime counts
    /// a night once however often it is attached, and a relaunch caches the
    /// nights it re-pulls again, so the mirror must not count them twice
    /// either. Entries without a day sort first, in arrival order, and are the
    /// first to go.
    private func recordRingNightLocked(_ score: Int, day: Int?) {
        if let day, let at = _recentSleepScoreDays.firstIndex(of: day), at < _recentSleepScores.count {
            _recentSleepScores[at] = score
            return
        }
        var entries: [(day: Int, order: Int, score: Int)] = []
        for i in 0..<_recentSleepScores.count {
            let d = i < _recentSleepScoreDays.count ? _recentSleepScoreDays[i] : Self.unknownDay
            entries.append((d, i, _recentSleepScores[i]))
        }
        entries.append((day ?? Self.unknownDay, entries.count, score))
        entries.sort { $0.day != $1.day ? $0.day < $1.day : $0.order < $1.order }
        let kept = entries.suffix(7)
        _recentSleepScores = kept.map(\.score)
        _recentSleepScoreDays = kept.map(\.day)
    }

    /// Process-wide instance. Wired by `Synheart` at SDK init; tests
    /// can construct their own.
    public static let shared = Baselines()
}
