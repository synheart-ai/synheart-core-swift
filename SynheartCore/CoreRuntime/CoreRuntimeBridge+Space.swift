import Foundation

/// Space sharing, the space timeline and space insights (core-runtime 0.47.0
/// and 0.49.0). Every symbol is optional: on an older runtime it resolves to
/// nil and the call reports itself unavailable.
private enum SpaceRuntimeSymbols {
    typealias HandleJson = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    typealias HandleStringJson = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    typealias HandleInt32Json = @convention(c) (OpaquePointer?, Int32) -> UnsafeMutablePointer<CChar>?

    // C ABI 4.3 (runtime 0.47.0).
    static let timeline: HandleStringJson? = CoreRuntimeBridge.lookupSymbol("synheart_core_space_timeline")
    static let setSharing: HandleInt32Json? = CoreRuntimeBridge.lookupSymbol("synheart_core_space_set_sharing")
    static let syncNow: HandleJson? = CoreRuntimeBridge.lookupSymbol("synheart_core_space_sync_now")
    // Runtime 0.49.0.
    static let insights: HandleStringJson? = CoreRuntimeBridge.lookupSymbol("synheart_core_space_insights")
    static let timelineBackfill: HandleStringJson? =
        CoreRuntimeBridge.lookupSymbol("synheart_core_space_timeline_backfill")
}

extension CoreRuntimeBridge {
    /// Whether the loaded runtime has space sharing and the space timeline
    /// (core-runtime 0.47.0, C ABI 4.3).
    public var spaceSharingAvailable: Bool {
        SpaceRuntimeSymbols.timeline != nil
            && SpaceRuntimeSymbols.setSharing != nil
            && SpaceRuntimeSymbols.syncNow != nil
    }

    /// Whether the loaded runtime has space insights and the timeline backfill
    /// (core-runtime 0.49.0).
    public var spaceInsightsAvailable: Bool {
        SpaceRuntimeSymbols.insights != nil && SpaceRuntimeSymbols.timelineBackfill != nil
    }

    /// Per-device HSI buckets for charts (`synheart_core_space_timeline`).
    /// `queryJson` is `{from_ms, to_ms, origins?, members?, max_points?}`.
    /// Local only, cheap enough for every redraw. Returns the envelope's
    /// `data` (`{tier, bucket_ms, point, series}`), nil when the runtime
    /// predates the call.
    ///
    /// - Throws: ``NativeOperationFailure`` on a runtime failure.
    public func spaceTimeline(queryJson: String) throws -> [String: Any]? {
        guard let fn = SpaceRuntimeSymbols.timeline else { return nil }
        return try queryJson.withCString { try spaceEnvelope(fn(runtimeHandle, $0), op: "space timeline") }
    }

    /// Turns HSI sharing with the other devices in the sync space on or off
    /// (`synheart_core_space_set_sharing`). Not remembered across launches.
    /// Returns `{sharing: bool}`, nil when the runtime predates the call.
    /// Blocking: call it off the main thread.
    ///
    /// - Throws: ``NativeOperationFailure`` with the first unmet condition
    ///   (`CONFIGURATION_MISSING`, `DEVICE_REGISTRATION_REQUIRED`, …).
    public func spaceSetSharing(_ enabled: Bool) throws -> [String: Any]? {
        guard let fn = SpaceRuntimeSymbols.setSharing else { return nil }
        return try spaceEnvelope(fn(runtimeHandle, enabled ? 1 : 0), op: "space set sharing")
    }

    /// Runs sharing now rather than at its next minute
    /// (`synheart_core_space_sync_now`); returns at once. Nil when the
    /// runtime predates the call.
    ///
    /// - Throws: ``NativeOperationFailure`` (`CONFIGURATION_MISSING` while
    ///   sharing is off).
    public func spaceSyncNow() throws -> [String: Any]? {
        guard let fn = SpaceRuntimeSymbols.syncNow else { return nil }
        return try spaceEnvelope(fn(runtimeHandle), op: "space sync now")
    }

    /// Ranked facts about a period across the space's devices
    /// (`synheart_core_space_insights`). `queryJson` is the runtime's insights
    /// query. Holds the runtime lock for tens of milliseconds or more: call it
    /// off the main thread. Returns the envelope's `data`
    /// (`{period, counted_days, facts}`), nil when the runtime predates the
    /// call.
    ///
    /// - Throws: ``NativeOperationFailure`` (`INVALID_ARGUMENT`,
    ///   `STORAGE_UNAVAILABLE`).
    public func spaceInsights(queryJson: String) throws -> [String: Any]? {
        guard let fn = SpaceRuntimeSymbols.insights else { return nil }
        return try queryJson.withCString { try spaceEnvelope(fn(runtimeHandle, $0), op: "space insights") }
    }

    /// Folds HSI documents the host kept into this device's timeline
    /// (`synheart_core_space_timeline_backfill`). `requestJson` is
    /// `{docs, replace?}`, at most 1000 documents. Call it off the main
    /// thread. Returns `{folded, skipped}`, nil when the runtime predates the
    /// call.
    ///
    /// - Throws: ``NativeOperationFailure`` on a runtime failure.
    public func spaceTimelineBackfill(requestJson: String) throws -> [String: Any]? {
        guard let fn = SpaceRuntimeSymbols.timelineBackfill else { return nil }
        return try requestJson.withCString {
            try spaceEnvelope(fn(runtimeHandle, $0), op: "space timeline backfill")
        }
    }

    /// Reads a sync envelope: its `data` on `ok: true`, else the runtime's
    /// error as a ``NativeOperationFailure``.
    private func spaceEnvelope(_ pointer: UnsafeMutablePointer<CChar>?, op: String) throws -> [String: Any] {
        guard let raw = consumeCString(pointer) else {
            // The runtime always returns an envelope; nil means it failed
            // before writing one.
            let native = lastError
            throw NativeOperationFailure(
                code: native?.code ?? "INTERNAL",
                reason: native?.reason.flatMap(NativeFailureReason.init(rawValue:)) ?? .unknown,
                message: native?.message ?? "\(op) returned nothing"
            )
        }
        return try Self.parseSpaceEnvelope(raw, op: op)
    }

    /// Envelope parsing, separate from the native call so it can be tested.
    static func parseSpaceEnvelope(_ raw: String, op: String) throws -> [String: Any] {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] else {
            throw NativeOperationFailure(code: "INTERNAL", reason: .unknown, message: "\(op): unreadable response")
        }
        if SpaceJSON.isTrue(object["ok"]) {
            return object["data"] as? [String: Any] ?? [:]
        }
        if let failure = NativeOperationFailure.fromRuntimeMap(
            ["error": object["error"] as? [String: Any] ?? [:], "ok": false],
            fallback: "\(op) failed"
        ) {
            throw failure
        }
        throw NativeOperationFailure(code: "UNKNOWN", reason: .unknown, message: "\(op) failed")
    }
}
