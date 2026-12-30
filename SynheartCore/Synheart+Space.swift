import Foundation

public extension Synheart {
    // MARK: - Space sharing (core-runtime 0.47.0)
    //
    // Devices in a sync space can share their HSI: each device seals its
    // windows per UTC quarter hour into one end-to-end encrypted, signed chunk
    // and fetches the others'. `spaceTimeline` then returns one series per
    // device. Pairing, the roster, keys and the exchange all run in the runtime.

    /// Whether this build can share HSI across the sync space: the runtime has
    /// the space calls (0.47.0+) and the Secure Enclave key agreement from
    /// synheart-auth-swift is registered with it. Sharing still needs sync set
    /// up, a registered device and an entitled account;
    /// ``setSpaceSharing(_:)`` reports which is missing.
    static var spaceSharingSupported: Bool {
        guard let bridge = shared.coreRuntime?.bridge else { return false }
        return bridge.spaceSharingAvailable && bridge.isKeyAgreementAttached
    }

    /// Turns HSI sharing with the other devices in the sync space on or off.
    ///
    /// The runtime does not remember it: call it with `true` at every launch,
    /// once sync is set up, while the person has sharing on. Off stops sending
    /// and receiving; what was received stays. Turning sync off or logging out
    /// turns sharing off; logout also removes what the other devices sent.
    ///
    /// Runs off the caller's thread.
    ///
    /// - Returns: The runtime's sharing state, or `nil` when the runtime bridge
    ///   isn't ready or the runtime predates sharing.
    /// - Throws: ``NativeOperationFailure`` with the first unmet condition:
    ///   `CONFIGURATION_MISSING` (no sync or no space),
    ///   `DEVICE_REGISTRATION_REQUIRED`, a missing key-agreement callback, or
    ///   an account the sync service does not entitle.
    @discardableResult
    static func setSpaceSharing(_ enabled: Bool) async throws -> Bool? {
        guard let bridge = shared.coreRuntime?.bridge else { return nil }
        let result = await bridge.performAsync { bridge in
            Result { try bridge.spaceSetSharing(enabled) }
        }
        guard let data = try result.get() else { return nil }
        return SpaceJSON.isTrue(data["sharing"])
    }

    /// Runs sharing now instead of at its next minute: on foreground, after a
    /// sync push, or on wake. Returns at once; the exchange runs in the
    /// background.
    ///
    /// - Returns: `false` (a no-op) when the runtime bridge isn't ready or the
    ///   runtime predates sharing.
    /// - Throws: ``NativeOperationFailure`` (`CONFIGURATION_MISSING` while
    ///   sharing is off).
    @discardableResult
    static func spaceSyncNow() throws -> Bool {
        guard let bridge = shared.coreRuntime?.bridge, bridge.spaceSharingAvailable else { return false }
        _ = try bridge.spaceSyncNow()
        return true
    }

    /// HSI over `from`–`to`, one series per device in the sync space, bucketed
    /// for a chart (minute, half hour or day, the finest that fits
    /// `maxPoints`). Reads only the local database, so it is cheap on every
    /// redraw. `origins` limits it to those devices and `members` to those
    /// members (for example `focus`, `stress`).
    ///
    /// - Returns: `nil` when the runtime bridge isn't ready or the runtime
    ///   predates the timeline (0.47.0).
    /// - Throws: ``NativeOperationFailure``: `INVALID_ARGUMENT`,
    ///   `STORAGE_UNAVAILABLE` (retryable before the first unlock), or
    ///   `CRYPTO`.
    static func spaceTimeline(
        from: Date,
        to: Date,
        origins: [String]? = nil,
        members: [String]? = nil,
        maxPoints: Int? = nil
    ) throws -> SpaceTimeline? {
        guard let bridge = shared.coreRuntime?.bridge else { return nil }
        let query = spaceTimelineQuery(from: from, to: to, origins: origins, members: members, maxPoints: maxPoints)
        guard let data = try bridge.spaceTimeline(queryJson: try jsonString(query)) else { return nil }
        return SpaceTimeline(runtimeMap: data)
    }

    // MARK: - Space insights (core-runtime 0.49.0)

    /// Whether the loaded runtime has
    /// ``spaceInsights(span:utcOffsetMin:lastDay:experiments:weights:maxFacts:)``
    /// and ``spaceTimelineBackfill(docs:replace:)`` (core-runtime 0.49.0).
    static var spaceInsightsSupported: Bool {
        shared.coreRuntime?.bridge?.spaceInsightsAvailable ?? false
    }

    /// Ranked facts about `span` across the devices of the sync space, read
    /// from the local timeline: what stood out against the person's usual,
    /// streaks, changes, devices that differ, links between members,
    /// experiments, and for ``SpaceInsightsSpan/now`` each device's latest
    /// half-hour against its usual for this time of day. No network and no
    /// model.
    ///
    /// `utcOffsetMin` is the person's offset now (defaults to this device's);
    /// days are their local days. `lastDay` ends the period (today when nil).
    /// `experiments` and `weights` (0 to 2 per member, from the person's
    /// feedback) come from the host, which keeps them. `maxFacts` is 1 to 50.
    ///
    /// Runs off the caller's thread.
    ///
    /// - Returns: `nil` when the runtime bridge isn't ready or the runtime
    ///   predates insights.
    /// - Throws: ``SpaceQueryError`` for a query the runtime would refuse, and
    ///   ``NativeOperationFailure`` for `INVALID_ARGUMENT` or
    ///   `STORAGE_UNAVAILABLE`.
    static func spaceInsights(
        span: SpaceInsightsSpan,
        utcOffsetMin: Int? = nil,
        lastDay: Date? = nil,
        experiments: [SpaceInsightExperiment] = [],
        weights: [String: Double] = [:],
        maxFacts: Int? = nil
    ) async throws -> SpaceInsights? {
        let query = try SpaceInsightsQuery(
            span: span,
            utcOffsetMin: utcOffsetMin ?? TimeZone.current.secondsFromGMT() / 60,
            lastDay: lastDay,
            experiments: experiments,
            weights: weights,
            maxFacts: maxFacts
        )
        guard let bridge = shared.coreRuntime?.bridge else { return nil }
        let json = try jsonString(query.toJSON())
        let result = await bridge.performAsync { bridge in
            Result { try bridge.spaceInsights(queryJson: json) }
        }
        guard let data = try result.get() else { return nil }
        return SpaceInsights(runtimeMap: data)
    }

    /// Folds HSI documents the host kept into this device's timeline, so
    /// ``spaceInsights(span:utcOffsetMin:lastDay:experiments:weights:maxFacts:)``
    /// can compare with a usual from the first day instead of waiting for new
    /// windows. Send this device's own documents only, as the runtime emitted
    /// them, oldest first, at most 1000 per call. Set `replace` on the first
    /// batch when the host's history holds every window the runtime emitted;
    /// windows already held are skipped, so a repeat is safe.
    ///
    /// Runs off the caller's thread.
    ///
    /// - Returns: `nil` when the runtime bridge isn't ready or the runtime
    ///   predates the call.
    /// - Throws: ``SpaceQueryError/tooManyDocs(_:)`` for more than 1000
    ///   documents, ``SpaceQueryError/docsNotJSON`` for a document that is not
    ///   JSON, and ``NativeOperationFailure`` on a runtime failure.
    static func spaceTimelineBackfill(
        docs: [[String: Any]],
        replace: Bool = false
    ) async throws -> SpaceTimelineBackfillResult? {
        let request = try spaceTimelineBackfillRequest(docs: docs, replace: replace)
        guard let bridge = shared.coreRuntime?.bridge else { return nil }
        let json = try jsonString(request)
        let result = await bridge.performAsync { bridge in
            Result { try bridge.spaceTimelineBackfill(requestJson: json) }
        }
        guard let data = try result.get() else { return nil }
        return SpaceTimelineBackfillResult(runtimeMap: data)
    }
}

// MARK: - Request builders (internal for tests)

extension Synheart {
    static func spaceTimelineQuery(
        from: Date,
        to: Date,
        origins: [String]?,
        members: [String]?,
        maxPoints: Int?
    ) -> [String: Any] {
        var query: [String: Any] = [
            "from_ms": Int64((from.timeIntervalSince1970 * 1_000).rounded(.down)),
            "to_ms": Int64((to.timeIntervalSince1970 * 1_000).rounded(.down)),
        ]
        if let origins { query["origins"] = origins }
        if let members { query["members"] = members }
        if let maxPoints { query["max_points"] = maxPoints }
        return query
    }

    static func spaceTimelineBackfillRequest(docs: [[String: Any]], replace: Bool) throws -> [String: Any] {
        if docs.count > 1_000 { throw SpaceQueryError.tooManyDocs(docs.count) }
        var request: [String: Any] = ["docs": docs]
        if replace { request["replace"] = true }
        guard JSONSerialization.isValidJSONObject(request) else { throw SpaceQueryError.docsNotJSON }
        return request
    }

    private static func jsonString(_ object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object) else { throw SpaceQueryError.docsNotJSON }
        let data = try JSONSerialization.data(withJSONObject: object)
        return String(decoding: data, as: UTF8.self)
    }
}
