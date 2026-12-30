import Foundation

/// One native stage that failed after or during a session stop.
public struct RuntimeSessionStopFailure: Codable, Equatable, Sendable {
    public let stage: String
    public let error: String
}

/// Structured native session-stop result.
///
/// `collectionStopped` is the lifecycle authority. A report may contain
/// finalization failures while still guaranteeing that collectors are off and
/// the native runtime no longer accepts session samples.
public struct RuntimeSessionStopReport: Codable, Equatable, Sendable {
    public let status: String
    public let sessionId: String?
    public let collectionStopped: Bool
    public let finalized: Bool
    public let catalogClosed: Bool
    public let failures: [RuntimeSessionStopFailure]

    enum CodingKeys: String, CodingKey {
        case status
        case sessionId = "session_id"
        case collectionStopped = "collection_stopped"
        case finalized
        case catalogClosed = "catalog_closed"
        case failures
    }

    static func legacy(
        succeeded: Bool,
        isRunning: Bool,
        sessionId: String?
    ) -> RuntimeSessionStopReport {
        if succeeded {
            return RuntimeSessionStopReport(
                status: "stopped",
                sessionId: sessionId,
                collectionStopped: true,
                finalized: true,
                catalogClosed: true,
                failures: []
            )
        }

        let collectionStopped = !isRunning
        return RuntimeSessionStopReport(
            status: collectionStopped ? "stopped_with_unknown_error" : "failed",
            sessionId: sessionId,
            collectionStopped: collectionStopped,
            finalized: false,
            catalogClosed: false,
            failures: [
                RuntimeSessionStopFailure(
                    stage: "legacy_stop",
                    error: "The linked runtime exposes only the legacy integer stop result"
                )
            ]
        )
    }

    static func unavailable(sessionId: String?) -> RuntimeSessionStopReport {
        RuntimeSessionStopReport(
            status: "failed",
            sessionId: sessionId,
            collectionStopped: false,
            finalized: false,
            catalogClosed: false,
            failures: [
                RuntimeSessionStopFailure(
                    stage: "abort",
                    error: "The linked runtime does not expose native session abort"
                )
            ]
        )
    }
}

/// Bridge to `libsynheart_core_runtime` via C ABI / dlsym.
///
/// This replaces the Swift-native storage, crypto, sync, consent, and pipeline
/// modules with a single native shared library that manages all of those concerns.
///
/// Library loading:
/// - macOS: `dlopen("libsynheart_core_runtime.dylib")`
/// - Linux: `dlopen("libsynheart_core_runtime.so")`
/// - iOS:   `RTLD_DEFAULT` (statically linked into the app binary)
///
/// The `synheart_core_*` C symbols are resolved at load time.
/// Complex types are exchanged as JSON strings; all returned C strings
/// must be freed with `synheart_core_free_string`.
public final class CoreRuntimeBridge {
    private let operationQueue = RuntimeOperationQueue()
    // Installed by isolated hosts before publishing the bridge. Released only
    // after pending closures have released their ownership of the native handle.
    var onNativeHandleReleased: (() -> Void)?

    /// Serializes blocking identity and sync work, retaining this native handle.
    func performAsync<T>(_ operation: @escaping (CoreRuntimeBridge) -> T) async -> T {
        await operationQueue.run { operation(self) }
    }

    // MARK: - Opaque handle

    private let handle: OpaquePointer

    /// Internal access for additive ABI capability extensions. The opaque
    /// handle never leaves the SDK module.
    var runtimeHandle: OpaquePointer { handle }

    /// Retained box holding the HSI callback closure. `Unmanaged.passRetained`
    /// adds +1 to the closure's refcount so the runtime's C user_data pointer
    /// stays valid; we must `release()` it when the callback is replaced,
    /// cleared, or when this bridge deinits.
    private var hsiCallbackBox: Unmanaged<AnyObject>?
    private var streamCallbackBox: Unmanaged<AnyObject>?

    /// True while HSI reaches Swift through the runtime's ring buffer
    /// (`synheart_core_init_hsi_buffered` + `synheart_core_drain_hsi`, runtime
    /// ≥ 0.31.1) instead of a C callback.
    ///
    /// Same class of problem the buffered logging path removed: a push
    /// callback is a function pointer plus a retained `user_data` box whose
    /// lifetime the runtime's tokio workers know nothing about. Releasing the
    /// box at the wrong moment, or having the Swift side torn down while the
    /// native runtime, its workers and the HSI listener survive in the
    /// process, means the next completed window is dispatched through a
    /// dangling pointer and the process aborts on a `tokio-rt-worker` thread.
    /// In buffered mode no function pointer ever crosses the boundary: the
    /// runtime buffers, this side polls, and the sink runs on a queue the SDK
    /// owns and cancels.
    private var hsiBufferedMode = false
    private var hsiDrainTimer: DispatchSourceTimer?
    private var hsiSink: ((String) -> Void)?
    private var lastReportedDroppedHsi: UInt64 = 0
    /// Serialises the drain so frames reach the sink oldest-first even when
    /// the pump and a host tick overlap.
    private let hsiDrainLock = NSLock()
    private static let hsiDrainQueue = DispatchQueue(label: "ai.synheart.core.hsi-drain", qos: .utility)

    /// Ring capacity handed to `init_hsi_buffered`. Frames arrive at ~1 Hz
    /// during an active session and the **oldest** is evicted when the ring
    /// is full, so size it for the worst gap between drains the host expects,
    /// not for typical operation. 64 covers a minute with nobody polling.
    /// Read when ``setHsiCallback(preferBuffered:_:)`` switches to buffered mode.
    public static var hsiBufferCapacity: Int32 = 64

    /// Drain cadence in buffered mode, in milliseconds. Frames are ~1 Hz, so
    /// polling faster buys nothing; slower adds that much latency to
    /// `onStateUpdate`. A host that ticks the engine itself gets its frames in
    /// the same call regardless — see ``drainHsi()``.
    public static var hsiDrainIntervalMs: Int = 1_000

    // MARK: - C function type aliases

    // Lifecycle
    private typealias NewFn               = @convention(c) (UnsafePointer<CChar>?) -> OpaquePointer?
    private typealias FreeFn              = @convention(c) (OpaquePointer?) -> Void
    private typealias FreeStringFn        = @convention(c) (UnsafeMutablePointer<CChar>?) -> Void
    private typealias LastInitErrorFn     = @convention(c) () -> UnsafeMutablePointer<CChar>?
    private typealias BuildInfoFn         = @convention(c) () -> UnsafeMutablePointer<CChar>?

    // Session
    private typealias StartSessionFn      = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias StopSessionFn       = @convention(c) (OpaquePointer?) -> Int32
    private typealias StopSessionV2Fn     = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias AbortSessionFn      = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    private typealias CurrentSessionFn    = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias IsRunningFn         = @convention(c) (OpaquePointer?) -> Int32

    // Sensor push
    // C ABI 4.0: every sample push ends in the source's `provider` and the
    // person's `utc_offset_min` at the sample. `dlsym` checks no signature, so
    // a typedef that disagrees with the runtime is a native crash, not an error.
    private typealias PushRrFn            = @convention(c) (OpaquePointer?, Int64, Double, UnsafePointer<CChar>?, Int32) -> Void
    private typealias PushHrFn            = @convention(c) (OpaquePointer?, Int64, Double, UnsafePointer<CChar>?, Int32) -> Void
    private typealias PushAccelFn         = @convention(c) (OpaquePointer?, Int64, Double, Double, Double, UnsafePointer<CChar>?, Int32) -> Void
    private typealias PushBehaviorFn      = @convention(c) (OpaquePointer?, Int64, Int32, Double) -> Void
    private typealias PushSleepStagesFn   = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Void
    private typealias IngestBatchFn       = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int64) -> UnsafeMutablePointer<CChar>?

    // Consent
    private typealias GrantConsentFn      = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias RevokeConsentFn     = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias HasConsentFn        = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias CurrentConsentFn    = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?

    // Research study
    private typealias ResearchStudyFn     = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    private typealias WithdrawStudyFn     = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias RequestStudyDeletionFn = @convention(c) (OpaquePointer?, Bool) -> UnsafeMutablePointer<CChar>?

    // Capabilities
    private typealias LoadCapTokenFn      = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32

    // Queries
    private typealias ListSessionsFn      = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias GetSummaryFn        = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    private typealias GetHsiWindowsFn     = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int64, Int64, Int32) -> UnsafeMutablePointer<CChar>?
    private typealias GetStorageUsageFn   = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?

    // Metrics
    private typealias RecordMetricFn      = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32

    // Deletion
    private typealias DeleteSessionFn     = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias CloseOrphanSessionFn = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias WipeLocalDataFn     = @convention(c) (OpaquePointer?) -> Int32
    private typealias SetRetentionDaysFn  = @convention(c) (OpaquePointer?, Int32) -> Int64

    // Sync
    private typealias SetSyncEnabledFn    = @convention(c) (OpaquePointer?, Int32) -> Void
    private typealias SyncNowFn           = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias SyncStatusFn        = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?

    // SRM / Baselines
    private typealias BaselinesJsonFn     = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias ExportBaselineFn    = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias LoadBaselineFn      = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias SrmOverallFn        = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?

    // Cloud
    private typealias EnqueueHsiFn        = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int64) -> Void
    private typealias UploadQueueLenFn    = @convention(c) (OpaquePointer?) -> Int32
    private typealias FlushUploadsFn      = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias UploadMetadataFn    = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?

    // Diagnostics
    private typealias DiagnosticsFn       = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias LastErrorCodeFn     = @convention(c) (OpaquePointer?) -> Int32
    private typealias IsRtAvailFn         = @convention(c) (OpaquePointer?) -> Int32
    private typealias IsNetReachFn        = @convention(c) (OpaquePointer?) -> Int32

    // Account deletion
    private typealias ReqAcctDelFn        = @convention(c) (OpaquePointer?) -> Int32
    private typealias CancelAcctDelFn     = @convention(c) (OpaquePointer?) -> Int32

    // Personal baselines: daily values and the wearable reference (C ABI 4.0
    // takes the person's calendar date as year, month, day).
    private typealias PushWearDailyFn     = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32, Int32, Int32, Double, Int32) -> Int32
    private typealias DateCallFn          = @convention(c) (OpaquePointer?, Int32, Int32, Int32) -> Int32
    private typealias DateJsonFn          = @convention(c) (OpaquePointer?, Int32, Int32, Int32) -> UnsafeMutablePointer<CChar>?
    private typealias SetDayTypeFn        = @convention(c) (OpaquePointer?, Int32, Int32, Int32, Int32) -> Int32
    private typealias LevelAtFn           = @convention(c) (OpaquePointer?, Int32, Int64) -> Int32
    private typealias TsCallFn            = @convention(c) (OpaquePointer?, Int64) -> Int32
    private typealias TsJsonFn            = @convention(c) (OpaquePointer?, Int64) -> UnsafeMutablePointer<CChar>?
    private typealias GetWearRefFn        = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias IngestStringJsonFn  = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?

    // Priority + Resilience — handle-less FFI (pure functions). Cached
    // here so SynheartPriority + SynheartResilience don't each need
    // their own dlsym machinery. They reach in via `internal` access.
    internal typealias PrioritySetProviderFn       = @convention(c) (UnsafePointer<CChar>?, Int32) -> Int32
    internal typealias PrioritySetMetricOverrideFn = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int32, Int32) -> Int32
    internal typealias PriorityEffectiveRankFn     = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    internal typealias PriorityResolveFn           = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    internal typealias ResilienceComputeV1Fn       = @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?

    // Ambient capture
    private typealias SetAmbientCaptureFn = @convention(c) (OpaquePointer?, Int32) -> Void
    private typealias GetAmbientCaptureFn = @convention(c) (OpaquePointer?) -> Int32

    // MARK: - Resolved function pointers

    private static let lib: UnsafeMutableRawPointer? = {
        #if os(macOS)
        if let h = dlopen("libsynheart_core_runtime.dylib", RTLD_LAZY) { return h }
        #elseif os(Linux)
        if let h = dlopen("libsynheart_core_runtime.so", RTLD_LAZY) { return h }
        #endif
        // iOS: library is statically linked; use RTLD_DEFAULT
        return UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
    }()

    static func lookupSymbol<T>(_ name: String, as type: T.Type = T.self) -> T? {
        guard let lib = lib, let p = dlsym(lib, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    private static func sym<T>(_ name: String) -> T? {
        lookupSymbol(name, as: T.self)
    }

    private static func hasSymbol(_ name: String) -> Bool {
        guard let lib else { return false }
        return dlsym(lib, name) != nil
    }

    // Lifecycle
    private static let _new:           NewFn?             = sym("synheart_core_new")
    private static let _free:          FreeFn?            = sym("synheart_core_free")
    private static let _freeString:    FreeStringFn?      = sym("synheart_core_free_string")
    private static let _lastInitError: LastInitErrorFn?   = sym("synheart_core_last_error")
    private static let _buildInfo:     BuildInfoFn?        = sym("synheart_core_build_info")
    // ABI 2.0 (runtime 0.38.0). Optional: nil on older runtimes.
    private static let _lastErrorJson: LastInitErrorFn?   = sym("synheart_core_last_error_json")

    // Session
    private static let _startSession:  StartSessionFn?    = sym("synheart_core_start_session")
    private static let _stopSession:   StopSessionFn?     = sym("synheart_core_stop_session")
    private static let _stopSessionV2: StopSessionV2Fn?   = sym("synheart_core_stop_session_v2")
    private static let _abortSession:  AbortSessionFn?    = sym("synheart_core_abort_session")
    private static let _curSession:    CurrentSessionFn?   = sym("synheart_core_current_session")
    private static let _isRunning:     IsRunningFn?       = sym("synheart_core_is_running")

    // Sensor push
    private static let _pushRr:        PushRrFn?          = sym("synheart_core_push_rr")
    private static let _pushHr:        PushHrFn?          = sym("synheart_core_push_hr")
    private static let _pushAccel:     PushAccelFn?       = sym("synheart_core_push_accel")
    private static let _pushBehavior:  PushBehaviorFn?    = sym("synheart_core_push_behavior")
    private static let _pushSleep:     PushSleepStagesFn? = sym("synheart_core_push_sleep_stages")
    private static let _ingestBatch:   IngestBatchFn?     = sym("synheart_core_ingest_batch")

    // Ambient capture
    private static let _setAmbient:    SetAmbientCaptureFn? = sym("synheart_core_set_ambient_capture")
    private static let _getAmbient:    GetAmbientCaptureFn? = sym("synheart_core_get_ambient_capture")

    // Consent
    private static let _grantConsent:  GrantConsentFn?    = sym("synheart_core_grant_consent")
    private static let _revokeConsent: RevokeConsentFn?   = sym("synheart_core_revoke_consent")
    private static let _hasConsent:    HasConsentFn?      = sym("synheart_core_has_consent")
    private static let _curConsent:    CurrentConsentFn?   = sym("synheart_core_current_consent")

    // Research study
    private static let _enrolStudy:    ResearchStudyFn?   = sym("synheart_core_enrol_study")
    private static let _validateStudy: ResearchStudyFn?   = sym("synheart_core_validate_study_codes")
    private static let _withdrawStudy: WithdrawStudyFn?   = sym("synheart_core_withdraw_study")
    private static let _requestStudyDeletion: RequestStudyDeletionFn? = sym("synheart_core_request_study_data_deletion")

    // Capabilities
    private static let _loadCapToken:  LoadCapTokenFn?    = sym("synheart_core_load_capability_token")

    // Queries
    private static let _listSessions:  ListSessionsFn?    = sym("synheart_core_list_sessions")
    private static let _getSummary:    GetSummaryFn?      = sym("synheart_core_get_session_summary")
    private static let _getHsiWin:     GetHsiWindowsFn?   = sym("synheart_core_get_hsi_windows")
    private static let _getStorUse:    GetStorageUsageFn?  = sym("synheart_core_get_storage_usage")

    // Metrics
    private static let _recordMetric:  RecordMetricFn?    = sym("synheart_core_record_metric")

    // Deletion
    private static let _deleteSession: DeleteSessionFn?   = sym("synheart_core_delete_session")
    private static let _closeOrphan:   CloseOrphanSessionFn? = sym("synheart_core_close_orphan_session")
    private static let _wipeLocal:     WipeLocalDataFn?   = sym("synheart_core_wipe_local_data")
    private static let _setRetention:  SetRetentionDaysFn? = sym("synheart_core_set_retention_days")

    // Sync
    private static let _setSyncOn:     SetSyncEnabledFn?  = sym("synheart_core_set_sync_enabled")
    private static let _syncNow:       SyncNowFn?         = sym("synheart_core_sync_now")
    private static let _syncStatus:    SyncStatusFn?      = sym("synheart_core_sync_status")

    // SRM / Baselines
    private static let _baselines:     BaselinesJsonFn?   = sym("synheart_core_baselines_json")
    private static let _exportBaseline: ExportBaselineFn? = sym("synheart_core_export_baseline_snapshot")
    private static let _loadBaseline:  LoadBaselineFn?    = sym("synheart_core_load_baseline_snapshot")
    private static let _srmStatus:     SrmOverallFn?      = sym("synheart_core_srm_overall_status")

    // Cloud
    private static let _enqueueHsi:    EnqueueHsiFn?      = sym("synheart_core_enqueue_hsi")
    private static let _uploadQLen:    UploadQueueLenFn?  = sym("synheart_core_upload_queue_length")
    private static let _flushUploads:  FlushUploadsFn?    = sym("synheart_core_flush_uploads")
    private static let _uploadMeta:    UploadMetadataFn?  = sym("synheart_core_upload_metadata")
    private typealias LastIngestSuccessAtMsFn = @convention(c) (OpaquePointer?) -> Int64
    private static let _lastIngestSuccessAtMs: LastIngestSuccessAtMsFn? =
        sym("synheart_core_last_ingest_success_at_ms")

    // Wellness Score
    private static let _wellnessJson:  DiagnosticsFn?     = sym("synheart_core_wellness_json")

    // Diagnostics
    private static let _diagnostics:   DiagnosticsFn?     = sym("synheart_core_diagnostics")
    private static let _lastErrCode:   LastErrorCodeFn?   = sym("synheart_core_last_error_code")
    private static let _isRtAvail:     IsRtAvailFn?       = sym("synheart_core_is_runtime_available")
    private static let _isNetReach:    IsNetReachFn?      = sym("synheart_core_is_network_reachable")

    // Account deletion
    private static let _reqAcctDel:    ReqAcctDelFn?      = sym("synheart_core_request_account_deletion")
    private static let _cancelAcctDel: CancelAcctDelFn?   = sym("synheart_core_cancel_account_deletion")

    // Personal baselines (all optional)
    private static let _pushWearDaily: PushWearDailyFn?     = sym("synheart_core_srm_push_wearable_daily")
    private static let _refreshWearRef: DateCallFn?         = sym("synheart_core_srm_refresh_wearable_reference")
    private static let _setDayType:    SetDayTypeFn?        = sym("synheart_core_srm_set_day_type")
    private static let _windowDigest:  DateJsonFn?          = sym("synheart_core_baseline_window_digest_json")
    private static let _drainEvents:   GetWearRefFn?        = sym("synheart_core_srm_drain_events_json")
    private static let _forgetBaselines: LoadBaselineFn?    = sym("synheart_core_srm_forget_baselines")
    private static let _registerDirection: IngestStringJsonFn? = sym("synheart_core_srm_register_direction")
    private static let _beginRestBlock: TsCallFn?           = sym("synheart_core_baseline_begin_rest_block")
    private static let _baselineProfile: GetWearRefFn?      = sym("synheart_core_baseline_profile_json")
    private static let _baselineRhythm: GetWearRefFn?       = sym("synheart_core_baseline_rhythm_json")
    private static let _baselineRequirements: TsJsonFn?     = sym("synheart_core_baseline_requirements_json")
    private static let _getWearRef:    GetWearRefFn?        = sym("synheart_core_wearable_reference_json")
    // C ABI 4.2: the daily scores' baselines, read after the reference refresh.
    private static let _dailyBaselineRefs: GetWearRefFn?    = sym("synheart_core_daily_baseline_refs_json")
    private static let _dailySleepBaselines: GetWearRefFn?  = sym("synheart_core_daily_sleep_baselines_json")

    // Priority + Resilience (handle-less, read by per-module utilities)
    internal static let _prioritySetProvider:       PrioritySetProviderFn?       = sym("synheart_core_priority_set_provider")
    internal static let _prioritySetMetricOverride: PrioritySetMetricOverrideFn? = sym("synheart_core_priority_set_metric_override")
    internal static let _priorityEffectiveRank:     PriorityEffectiveRankFn?     = sym("synheart_core_priority_effective_rank")
    internal static let _priorityResolve:           PriorityResolveFn?           = sym("synheart_core_priority_resolve")
    internal static let _resilienceComputeV1:       ResilienceComputeV1Fn?       = sym("synheart_core_resilience_compute_v1")

    // MARK: - Availability check

    /// Full audit of the required and optional symbols exported by the runtime.
    public static let symbolDiagnostics: RuntimeSymbolDiagnostics = {
        let resolved = Set(RuntimeSymbolManifest.all.filter(hasSymbol))
        return RuntimeSymbolManifest.audit(resolvedSymbols: resolved)
    }()

    /// Audit of host-provided native dependencies needed by the linked runtime.
    /// Stable/lab iOS runtimes require the app to link and force-load
    /// `onnxruntime-c`; edge runtimes do not.
    public static let dependencyDiagnostics: RuntimeDependencyDiagnostics = {
        #if os(iOS)
        RuntimeDependencyManifest.audit(
            runtimeEntrypointFound: hasSymbol("synheart_core_start_session"),
            edgeRuntimeFound: hasSymbol(RuntimeDependencyManifest.edgeRuntimeMarker),
            onnxRuntimeEntrypointFound: hasSymbol(RuntimeDependencyManifest.onnxRuntimeEntrypoint)
        )
        #else
        RuntimeDependencyDiagnostics(
            requiresExternalONNXRuntime: false,
            onnxRuntimeEntrypointFound: hasSymbol(RuntimeDependencyManifest.onnxRuntimeEntrypoint),
            missingRequiredDependencies: []
        )
        #endif
    }()

    /// Whether the linked runtime satisfies the SDK's minimum ABI contract.
    public static var isAvailable: Bool {
        symbolDiagnostics.isCompatible
    }

    // MARK: - Init / Deinit

    /// Create a new CoreRuntimeBridge from a JSON config string.
    ///
    /// Returns nil if the library is not linked or if configuration fails.
    ///
    /// Config JSON keys: `app_id`, `subject_id`, `mode` ("personal"|"insight"|"research"),
    /// `device_id`, `app_version`, `platform`, `storage`, `sync`, `privacy`,
    /// `capability_token`, `capability_secret`.
    public init?(configJson: String) {
        Self.setLastCreateError(nil)
        guard Self.isAvailable else { return nil }
        guard let newFn = Self._new else { return nil }
        guard let ptr = configJson.withCString({ newFn($0) }) else {
            Self.setLastCreateError(Self.readNativeLastError())
            return nil
        }
        self.handle = ptr
    }

    deinit {
        hsiDrainTimer?.cancel()
        hsiDrainTimer = nil
        Self._clearHsiCb?(handle)
        hsiCallbackBox?.release()
        if let clear = Self._clearStreamCb {
            clear(handle)
        } else {
            Self._setStreamCb?(handle, Self.streamNoopCallback, nil)
        }
        streamCallbackBox?.release()
        Self._free?(handle)
        onNativeHandleReleased?()
    }

    // MARK: - String Helpers

    /// Convert a C string pointer to a Swift String, freeing the C string afterward.
    /// Returns nil if the pointer is null.
    ///
    /// A nil result also reads the runtime's last error: nil is how most
    /// getters report failure, and also how some report "nothing to return",
    /// which the runtime tells apart by leaving no error behind.
    func consumeCString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard ptr != nil else {
            noteFailure()
            return nil
        }
        noteSuccess()
        return Self.consumeCString(ptr)
    }

    // MARK: - Structured last error

    private let lastErrorLock = NSLock()
    private var _lastError: SynheartNativeError?

    /// The structured error from the most recent runtime call made through
    /// this bridge that reports an outcome (a JSON result or a status code),
    /// or nil when that call succeeded. It describes the latest call, not the
    /// latest failure: a call that succeeds clears it, so a value here never
    /// belongs to an earlier, unrelated call. This mirrors the runtime, which
    /// clears its own per-thread slot on entry to every instrumented call.
    /// ``SynheartNativeError/op`` still names the call.
    ///
    /// Nil on runtimes before ABI 2.0, which lack `synheart_core_last_error_json`.
    public var lastError: SynheartNativeError? {
        lastErrorLock.lock()
        defer { lastErrorLock.unlock() }
        return _lastError
    }

    private func setLastError(_ error: SynheartNativeError?) {
        lastErrorLock.lock()
        _lastError = error
        lastErrorLock.unlock()
    }

    /// Record the runtime's last error after a call reported failure. Must run
    /// on the calling thread before any other native call: the runtime keeps
    /// the error per OS thread.
    ///
    /// Takes only the runtime's fresh error. A failure the runtime did not
    /// describe (an older runtime, or a getter whose nil means "nothing to
    /// return") leaves nil, never an older error.
    private func noteFailure() {
        setLastError(Self.readNativeLastError())
    }

    /// A call through this bridge succeeded: the last error no longer applies.
    private func noteSuccess() {
        setLastError(nil)
    }

    /// A status-code call: `0` is success; anything else reads the last error.
    private func ok(_ rc: Int32) -> Bool {
        let success = rc == 0
        if success { noteSuccess() } else { noteFailure() }
        return success
    }

    /// Read and free the runtime's structured last error for the calling OS
    /// thread, or nil when the last call succeeded or the runtime predates
    /// `synheart_core_last_error_json` (ABI 2.0). Call it on the same thread,
    /// straight after the failing call.
    public static func readNativeLastError() -> SynheartNativeError? {
        guard let read = _lastErrorJson, let json = consumeCString(read()) else { return nil }
        return SynheartNativeError(json: json)
    }

    private static let lastCreateErrorLock = NSLock()
    private static var _lastCreateError: SynheartNativeError?

    /// Why the most recent `init?(configJson:)` returned nil: the runtime's
    /// structured error (`CONFIGURATION_INVALID`, `INVALID_ARGUMENT`, …), or
    /// nil when it succeeded, the runtime is not linked, or it predates ABI 2.0.
    public static var lastCreateError: SynheartNativeError? {
        lastCreateErrorLock.lock()
        defer { lastCreateErrorLock.unlock() }
        return _lastCreateError
    }

    private static func setLastCreateError(_ error: SynheartNativeError?) {
        lastCreateErrorLock.lock()
        _lastCreateError = error
        lastCreateErrorLock.unlock()
    }

    /// Static variant — used by per-module utilities (Priority, Resilience)
    /// that own no handle and still need to consume runtime-allocated strings.
    internal static func consumeCString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr = ptr else { return nil }
        let result = String(cString: ptr)
        _freeString?(ptr)
        return result
    }

    /// Human-readable reason from the most recent `synheart_core_new` failure.
    public static func lastInitializationError() -> String? {
        consumeCString(_lastInitError?())
    }

    /// Version, exact source commit, build profile, and compiled feature set.
    public func buildInfo() -> String? {
        Self.consumeCString(Self._buildInfo?())
    }

    /// Whether the linked library exports `synheart_core_build_info`. A
    /// library without it is not a usable Synheart Core runtime build.
    public static var exportsBuildInfo: Bool { _buildInfo != nil }

    /// ``buildInfo()`` without a handle, parsed. Lets the init gate check the
    /// runtime before `synheart_core_new` runs.
    public static func handleFreeBuildInfo() -> [String: Any]? {
        guard let json = consumeCString(_buildInfo?()),
              let data = json.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // MARK: - Session Lifecycle

    /// Start a new session. Returns session handle JSON, or nil on failure.
    ///
    /// JSON: `{ "session_id": "...", "started_at_ms": 123, "mode": "personal" }`
    public func startSession() -> String? {
        // Calling an ONNX-backed runtime without OrtGetApiBase jumps through a
        // null function pointer inside `ort::setup_api`. Refuse the call so a
        // packaging mistake is reported as an SDK error instead of terminating
        // the host app.
        guard Self.dependencyDiagnostics.isCompatible else { return nil }
        return consumeCString(Self._startSession?(handle))
    }

    /// Stop the current session. Returns true on success.
    public func stopSession() -> Bool {
        let report = stopSessionDetailed()
        return report.collectionStopped && report.failures.isEmpty
    }

    /// Stop and retain native stage-level diagnostics when the linked runtime
    /// supports the v2 ABI. Older runtimes are represented honestly using the
    /// legacy integer result plus their post-stop running state.
    public func stopSessionDetailed() -> RuntimeSessionStopReport {
        let sessionId = currentSession().flatMap(Self.sessionId(from:))
        if let stopV2 = Self._stopSessionV2,
           let json = consumeCString(stopV2(handle)),
           let data = json.data(using: .utf8),
           let report = try? JSONDecoder().decode(RuntimeSessionStopReport.self, from: data) {
            return report
        }

        let succeeded = ok(Self._stopSession?(handle) ?? 1)
        return .legacy(
            succeeded: succeeded,
            isRunning: isRunning(),
            sessionId: sessionId
        )
    }

    /// Force an idempotent native shutdown and retry catalog closure.
    public func abortSession(sessionId: String?) -> RuntimeSessionStopReport {
        guard let abort = Self._abortSession else {
            return .unavailable(sessionId: sessionId)
        }
        let json: String?
        if let sessionId {
            json = sessionId.withCString { consumeCString(abort(handle, $0)) }
        } else {
            json = consumeCString(abort(handle, nil))
        }
        guard let json,
              let data = json.data(using: .utf8),
              let report = try? JSONDecoder().decode(RuntimeSessionStopReport.self, from: data) else {
            return .unavailable(sessionId: sessionId)
        }
        return report
    }

    private static func sessionId(from sessionJson: String) -> String? {
        guard let data = sessionJson.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return value["session_id"] as? String
    }

    /// Get the current session as JSON, or nil if none.
    public func currentSession() -> String? {
        consumeCString(Self._curSession?(handle))
    }

    /// Whether a session is currently running.
    public func isRunning() -> Bool {
        (Self._isRunning?(handle) ?? 0) != 0
    }

    // MARK: - Sensor Push

    /// The device's offset from UTC in minutes at `tsMs`, clamped to the
    /// runtime's ±840.
    ///
    /// The offset in force at the sample, not now: a sample from before a
    /// daylight-saving change or a flight files under its own local day.
    public static func utcOffsetMin(atMs tsMs: Int64, timeZone: TimeZone = .current) -> Int32 {
        let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
        let minutes = timeZone.secondsFromGMT(for: date) / 60
        return Int32(max(-840, min(840, minutes)))
    }

    /// Run `body` with `provider` as a C string, or nil when it is nil (the
    /// runtime then uses its default source).
    private func withProvider<R>(_ provider: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        guard let provider else { return body(nil) }
        return provider.withCString { body($0) }
    }

    /// Push an RR-interval sample.
    public func pushRr(tsMs: Int64, rrMs: Double, provider: String = "default_sensor") {
        let offset = Self.utcOffsetMin(atMs: tsMs)
        provider.withCString { Self._pushRr?(handle, tsMs, rrMs, $0, offset) }
    }

    /// Push a heart-rate sample. `provider` names the source; nil uses the
    /// runtime's default.
    public func pushHr(tsMs: Int64, bpm: Double, provider: String? = nil) {
        let offset = Self.utcOffsetMin(atMs: tsMs)
        withProvider(provider) { Self._pushHr?(handle, tsMs, bpm, $0, offset) }
    }

    /// Push a tri-axis accelerometer sample. `provider` names the source; nil
    /// uses the runtime's default.
    public func pushAccel(tsMs: Int64, x: Double, y: Double, z: Double, provider: String? = nil) {
        let offset = Self.utcOffsetMin(atMs: tsMs)
        withProvider(provider) { Self._pushAccel?(handle, tsMs, x, y, z, $0, offset) }
    }

    /// Push a behavior event.
    public func pushBehavior(tsMs: Int64, eventType: Int32, value: Double) {
        Self._pushBehavior?(handle, tsMs, eventType, value)
    }

    /// Push sleep stage data as JSON.
    public func pushSleepStages(json: String) {
        json.withCString { Self._pushSleep?(handle, $0) }
    }

    /// Batch ingest events JSON. Returns HSI JSON if a window completed, or nil.
    public func ingestBatch(batchJson: String, nowMs: Int64) -> String? {
        let ptr = batchJson.withCString { Self._ingestBatch?(handle, $0, nowMs) }
        return consumeCString(ptr)
    }

    // MARK: - Mobile host surface

    // Every symbol below is optional. A call degrades to a no-op (or returns
    // `nil`) when the linked runtime predates it, and `mobileHostAbiSupport`
    // says which ones resolved, so a host can pick a fallback path instead of
    // assuming the call did something.

    private typealias TickFn              = @convention(c) (OpaquePointer?, Int64) -> UnsafeMutablePointer<CChar>?
    private typealias PushJsonEventFn     = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias PushSpeedFn         = @convention(c) (OpaquePointer?, Int64, Double) -> Void
    private typealias SetAccelPlacementFn = @convention(c) (OpaquePointer?, Int32) -> Void
    private typealias DeclareRestWindowFn = @convention(c) (OpaquePointer?, Int64) -> Void
    private typealias ReadStringFn        = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias LoadStringFn        = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias PushWristAccelFn    = @convention(c) (OpaquePointer?, Int64, Double, Double, Double, UnsafePointer<CChar>?, Int32) -> Void
    private typealias PushWornAccelFn     = @convention(c) (OpaquePointer?, Int64, Double, Double, Double, Int32, UnsafePointer<CChar>?, Int32) -> Void

    private static let _tick:              TickFn?              = sym("synheart_core_tick")
    private static let _tickAll:           TickFn?              = sym("synheart_core_tick_all")
    private static let _flushPending:      TickFn?              = sym("synheart_core_flush_pending")
    private static let _pushBehaviorEvent: PushJsonEventFn?     = sym("synheart_core_push_behavior_event")
    private static let _pushContextEvent:  PushJsonEventFn?     = sym("synheart_core_push_context_event")
    private static let _pushSpeed:         PushSpeedFn?         = sym("synheart_core_push_speed")
    private static let _setAccelPlacement: SetAccelPlacementFn? = sym("synheart_core_set_accel_placement")
    private static let _declareRestWindow: DeclareRestWindowFn? = sym("synheart_core_declare_rest_window")
    private static let _pushWristAccel:    PushWristAccelFn?    = sym("synheart_core_push_wrist_accel")
    private static let _pushWornAccel:     PushWornAccelFn?     = sym("synheart_core_push_worn_accel")
    private static let _attachClosedDayStrain: ReadStringFn?    = sym("synheart_core_attach_closed_day_strain_json")
    private static let _setInputCapture:   LevelAtFn?           = sym("synheart_core_set_input_capture")
    private static let _setCallActive:     LevelAtFn?           = sym("synheart_core_set_call_active")
    private static let _pushInputsJson:    IngestStringJsonFn?  = sym("synheart_core_push_inputs_json")
    private static let _exportSessionState: ReadStringFn?       = sym("synheart_core_export_session_state")
    private static let _loadSessionState:  LoadStringFn?        = sym("synheart_core_load_session_state")
    private static let _configId:          ReadStringFn?        = sym("synheart_core_config_id")
    private static let _lastHsv:           ReadStringFn?        = sym("synheart_core_last_hsv")
    private static let _attachStrainScore: ReadStringFn?        = sym("synheart_core_attach_strain_score_json")

    /// Which mobile-host symbols the linked runtime exports. A `false` entry
    /// means the matching method is a no-op on this runtime.
    public var mobileHostAbiSupport: [String: Bool] {
        [
            "tick": Self._tick != nil,
            "tickAll": Self._tickAll != nil,
            "flushPending": Self._flushPending != nil,
            "pushBehaviorEvent": Self._pushBehaviorEvent != nil,
            "pushContextEvent": Self._pushContextEvent != nil,
            "pushSpeed": Self._pushSpeed != nil,
            "setAccelPlacement": Self._setAccelPlacement != nil,
            "declareRestWindow": Self._declareRestWindow != nil,
            "pushWristAccel": Self._pushWristAccel != nil,
            "pushWornAccel": Self._pushWornAccel != nil,
            "attachClosedDayStrainJson": Self._attachClosedDayStrain != nil,
            "setInputCapture": Self._setInputCapture != nil,
            "setCallActive": Self._setCallActive != nil,
            "pushInputsJson": Self._pushInputsJson != nil,
            "srmPushWearableDaily": Self._pushWearDaily != nil,
            "srmRefreshWearableReference": Self._refreshWearRef != nil,
            "srmSetDayType": Self._setDayType != nil,
            "exportBaselineSnapshot": Self._exportBaseline != nil,
            "dailyBaselineRefsJson": Self._dailyBaselineRefs != nil,
            "dailySleepBaselinesJson": Self._dailySleepBaselines != nil,
            "exportSessionState": Self._exportSessionState != nil,
            "loadSessionState": Self._loadSessionState != nil,
            "configId": Self._configId != nil,
            "lastHsv": Self._lastHsv != nil,
            "attachStrainScoreJson": Self._attachStrainScore != nil,
        ]
    }

    /// Advance the engine clock to `nowMs` and return the HSI document of a
    /// window that closed, or `nil` when none did (or the symbol is absent).
    ///
    /// Pushing samples does not advance the clock on its own: a host that
    /// wants windows to close on time must tick, once a second, for the whole
    /// session. `tick` polls a single window; after any gap prefer
    /// ``tickAll(nowMs:)``.
    public func tick(nowMs: Int64) -> String? {
        let out = consumeCString(Self._tick?(handle, nowMs))
        return (out?.isEmpty ?? true) ? nil : out
    }

    /// Drain every completed window as a JSON array, oldest first.
    ///
    /// `tick` polls one window, so a backgrounded stretch silently skips the
    /// windows it spanned; this returns all of them. Returns `nil` when the
    /// runtime predates `synheart_core_tick_all` — fall back to ``tick(nowMs:)``
    /// in that case rather than assuming there were no windows.
    public func tickAll(nowMs: Int64) -> String? {
        consumeCString(Self._tickAll?(handle, nowMs))
    }

    /// Emit every window the engine is still holding for its lateness budget.
    ///
    /// Call on backgrounding and at session end, or up to one budget's worth
    /// of completed windows is stranded. Same array shape as ``tickAll(nowMs:)``;
    /// `nil` when the symbol is absent. Safe to call routinely: with nothing
    /// pending it returns `[]`.
    public func flushPending(nowMs: Int64) -> String? {
        consumeCString(Self._flushPending?(handle, nowMs))
    }

    /// Push one typed behavior event as JSON (`{ "ts_ms", "kind", "value", "data"? }`).
    /// Returns the runtime status (`0` = accepted), or `nil` when the symbol is absent.
    public func pushBehaviorEventJson(_ eventJson: String) -> Int32? {
        guard let fn = Self._pushBehaviorEvent else { return nil }
        return eventJson.withCString { fn(handle, $0) }
    }

    /// Push one context event as externally-tagged JSON (`{ "Keyboard": {...} }`).
    /// Returns the runtime status (`0` = accepted), or `nil` when the symbol is absent.
    ///
    /// Send interaction evidence, never a context label: the engine derives the
    /// label itself, and two-letter application codes collide with live label codes.
    public func pushContextEventJson(_ eventJson: String) -> Int32? {
        guard let fn = Self._pushContextEvent else { return nil }
        return eventJson.withCString { fn(handle, $0) }
    }

    /// Push a GPS-derived ground speed sample in metres per second.
    ///
    /// The high-confidence input for `locomotion_state`; without it that axis
    /// runs on its low-confidence accelerometer-only fallback. Speed is drained
    /// by window range and reduced to a median, so out-of-order samples are
    /// never dropped.
    public func pushSpeed(tsMs: Int64, speedMps: Double) {
        Self._pushSpeed?(handle, tsMs, speedMps)
    }

    /// Declare where the accelerometer sits. See `AccelPlacement`.
    public func setAccelPlacement(_ placementCode: Int32) {
        Self._setAccelPlacement?(handle, placementCode)
    }

    /// Push one sample from a wrist-worn accelerometer, in g including
    /// gravity. The runtime keeps wrist motion separate from device motion.
    public func pushWristAccel(tsMs: Int64, x: Double, y: Double, z: Double, provider: String? = nil) {
        let offset = Self.utcOffsetMin(atMs: tsMs)
        withProvider(provider) { Self._pushWristAccel?(handle, tsMs, x, y, z, $0, offset) }
    }

    /// Push one sample from a body-worn accelerometer, in g, tagged with the
    /// placement it was worn at so the engine can pick the kinematic model for
    /// that mount. Unlike `setAccelPlacement`, which declares where the
    /// *device* sits, the placement here travels with every sample.
    public func pushWornAccel(
        tsMs: Int64, x: Double, y: Double, z: Double, placementCode: Int32, provider: String? = nil
    ) {
        let offset = Self.utcOffsetMin(atMs: tsMs)
        withProvider(provider) { Self._pushWornAccel?(handle, tsMs, x, y, z, placementCode, $0, offset) }
    }

    /// Declare that the window containing `tsMs` is a rest window.
    ///
    /// Rest is composite — screen off for a sustained stretch, no interaction
    /// and low motion — and the host is the only party that can see all three.
    /// Without it Focus is never zeroed on a break and Capacity never takes the
    /// recovery path. One-shot per rest *window*, not once per break.
    public func declareRestWindow(tsMs: Int64) {
        Self._declareRestWindow?(handle, tsMs)
    }

    /// Score the local day the engine closed last and queue it for the next
    /// frame: `{local_date, start_ms, end_ms, strain}`.
    ///
    /// The engine closes each local day itself at the first input of the next
    /// (C ABI 4.0 removed `roll_day`), so call this once a day after local
    /// midnight, once that day's vendor dailies (steps) are pushed. `nil`
    /// before any day has closed, when the closed day has nothing to score, or
    /// when the symbol is absent.
    public func attachClosedDayStrainJson() -> String? {
        let out = consumeCString(Self._attachClosedDayStrain?(handle))
        return (out?.isEmpty ?? true) ? nil : out
    }

    /// Report whether keyboard and pointer/touch capture is running from
    /// `tsMs` on. A still window counts as rest — and teaches the resting
    /// heart rate and HRV — only while capture is reported running. A level,
    /// not an event: it holds across sessions. `0` when accepted, `nil` when
    /// the symbol is absent.
    @discardableResult
    public func setInputCapture(running: Bool, tsMs: Int64) -> Int32? {
        guard let fn = Self._setInputCapture else { return nil }
        let rc = fn(handle, running ? 1 : 0, tsMs)
        if rc != 0 { noteFailure() }
        return rc
    }

    /// Report a call on or off from `tsMs`, as the OS microphone or camera
    /// indicator shows it. A level, like ``setInputCapture(running:tsMs:)``.
    @discardableResult
    public func setCallActive(_ active: Bool, tsMs: Int64) -> Int32? {
        guard let fn = Self._setCallActive else { return nil }
        let rc = fn(handle, active ? 1 : 0, tsMs)
        if rc != 0 { noteFailure() }
        return rc
    }

    /// Push a batch of typed inputs in the runtime's input envelope. Returns
    /// the batch account (what went in and why the rest did not), or `nil`.
    public func pushInputsJson(_ inputsJson: String) -> String? {
        guard let fn = Self._pushInputsJson else { return nil }
        return consumeCString(inputsJson.withCString { fn(handle, $0) })
    }

    /// Export the per-head session state as JSON, for restore on the next
    /// launch. Call before `stopSession`; `nil` when the symbol is absent.
    public func exportSessionState() -> String? {
        consumeCString(Self._exportSessionState?(handle))
    }

    /// Restore a previously exported session state. Must run before the first
    /// tick of the session, or the first window overwrites it. Returns `0` on
    /// success, `nil` when the symbol is absent.
    public func loadSessionState(_ json: String) -> Int32? {
        guard let fn = Self._loadSessionState else { return nil }
        return json.withCString { fn(handle, $0) }
    }

    /// Comparability key for anything the host caches. Opaque: compare for
    /// equality, never parse. `nil` when the symbol is absent.
    public func configId() -> String? {
        consumeCString(Self._configId?(handle))
    }

    /// The most recent human-state vector as JSON, or `nil` before the first
    /// window has closed (a normal early-session state) or when absent.
    public func lastHsv() -> String? {
        let out = consumeCString(Self._lastHsv?(handle))
        return (out?.isEmpty ?? true) ? nil : out
    }

    /// The day's Strain score as JSON, computed from what the engine
    /// accumulated. The engine closes each local day itself at the first input
    /// of the next, so call this before local midnight; after it,
    /// ``attachClosedDayStrainJson()`` scores the day that just closed. `nil`
    /// when nothing is available or the symbol is absent.
    public func attachStrainScoreJson() -> String? {
        let out = consumeCString(Self._attachStrainScore?(handle))
        return (out?.isEmpty ?? true) ? nil : out
    }

    // MARK: - Ambient Capture

    /// Enable/disable ambient capture mode (HSI windows forwarded
    /// regardless of session state).
    public func setAmbientCapture(_ enabled: Bool) {
        Self._setAmbient?(handle, enabled ? 1 : 0)
    }

    /// Read the ambient-capture flag.
    public func getAmbientCapture() -> Bool {
        return (Self._getAmbient?(handle) ?? 0) != 0
    }

    // MARK: - Consent

    /// Grant a consent type (e.g. "biosignals", "behavior", "phone_context",
    /// "cloud_upload", "focus_estimation", "emotion_estimation", "syni").
    /// Returns true on success.
    public func grantConsent(type: String) -> Bool {
        type.withCString { ok(Self._grantConsent?(handle, $0) ?? 1) }
    }

    /// Revoke a consent type. Returns true on success.
    public func revokeConsent(type: String) -> Bool {
        type.withCString { ok(Self._revokeConsent?(handle, $0) ?? 1) }
    }

    /// Check if a consent type is granted.
    public func hasConsent(type: String) -> Bool {
        type.withCString { (Self._hasConsent?(handle, $0) ?? 0) != 0 }
    }

    /// Get the full consent snapshot as JSON.
    public func currentConsent() -> String? {
        consumeCString(Self._curConsent?(handle))
    }

    // MARK: - Research study

    /// Enrol the device in a research study by redeeming an access + study code.
    /// Returns the service response JSON (enrolment on success, or an `error`),
    /// or nil if the runtime doesn't expose the symbol.
    public func enrolResearchStudy(accessCode: String, studyCode: String) -> String? {
        accessCode.withCString { ac in
            studyCode.withCString { sc in
                consumeCString(Self._enrolStudy?(handle, ac, sc))
            }
        }
    }

    /// Preview an access + study code pair without redeeming the code.
    public func validateResearchStudyCodes(accessCode: String, studyCode: String) -> String? {
        accessCode.withCString { ac in
            studyCode.withCString { sc in
                consumeCString(Self._validateStudy?(handle, ac, sc))
            }
        }
    }

    /// Withdraw from the device's active research study for this app. No codes —
    /// the participant + app come from the device's signed credential. Idempotent.
    public func withdrawResearchStudy() -> String? {
        consumeCString(Self._withdrawStudy?(handle))
    }

    /// Request erasure of the data the participant contributed to their study for
    /// this app — the deletion the consent copy promises alongside withdrawal. No
    /// identifiers are passed; the participant + app come from the device's signed
    /// credential. When `dryRun` is true the response is an inventory preview and
    /// nothing is deleted; a real request is accepted asynchronously and carries a
    /// `request_id`. Idempotent. Returns nil if the runtime doesn't expose the symbol.
    public func requestStudyDataDeletion(dryRun: Bool = false) -> String? {
        consumeCString(Self._requestStudyDeletion?(handle, dryRun))
    }

    // MARK: - Capabilities

    /// Load a capability token. Returns true on success.
    public func loadCapabilityToken(tokenJson: String, secret: String) -> Bool {
        tokenJson.withCString { tj in
            secret.withCString { sec in
                ok(Self._loadCapToken?(handle, tj, sec) ?? 1)
            }
        }
    }

    // MARK: - Queries

    /// List sessions as a JSON array.
    public func listSessions() -> String? {
        consumeCString(Self._listSessions?(handle))
    }

    /// Get decrypted session summary JSON, or nil.
    public func getSessionSummary(sessionId: String) -> String? {
        let ptr = sessionId.withCString { Self._getSummary?(handle, $0) }
        return consumeCString(ptr)
    }

    /// Get decrypted HSI windows as JSON array.
    /// Pass 0 for startMs/endMs/limit to indicate "no filter".
    public func getHsiWindows(sessionId: String, startMs: Int64 = 0, endMs: Int64 = 0, limit: Int32 = 0) -> String? {
        let ptr = sessionId.withCString { Self._getHsiWin?(handle, $0, startMs, endMs, limit) }
        return consumeCString(ptr)
    }

    /// Get storage usage as JSON.
    public func getStorageUsage() -> String? {
        consumeCString(Self._getStorUse?(handle))
    }

    // MARK: - Metrics

    /// Record a metric event from JSON. Returns true on success.
    ///
    /// JSON: `{ "name": "...", "timestamp_ms": 123, "value": ..., "tags": {...} }`
    public func recordMetric(json: String) -> Bool {
        json.withCString { ok(Self._recordMetric?(handle, $0) ?? 1) }
    }

    // MARK: - Deletion

    /// Delete a session and create a tombstone. Returns true on success.
    public func deleteSession(sessionId: String) -> Bool {
        sessionId.withCString { ok(Self._deleteSession?(handle, $0) ?? 1) }
    }

    /// Mark a stranded active session as closed. This is idempotent.
    public func closeOrphanSession(sessionId: String) -> Bool {
        sessionId.withCString { ok(Self._closeOrphan?(handle, $0) ?? -1) }
    }

    /// Wipe all local data. Returns true on success.
    public func wipeLocalData() -> Bool {
        ok(Self._wipeLocal?(handle) ?? 1)
    }

    /// Set retention days. Returns number of deleted artifacts, or -1 on error.
    public func setRetentionDays(days: Int32) -> Int64 {
        Self._setRetention?(handle, days) ?? -1
    }

    // MARK: - Sync

    /// Enable or disable sync.
    public func setSyncEnabled(enabled: Bool) {
        Self._setSyncOn?(handle, enabled ? 1 : 0)
    }

    /// Run a sync cycle. Returns result JSON, or nil on error.
    ///
    /// JSON: `{ "pushed": N, "pulled": N, "errors": [...] }`
    public func syncNow() -> String? {
        consumeCString(Self._syncNow?(handle))
    }

    /// Current native sync-engine state as JSON.
    public func syncStatus() -> String? {
        consumeCString(Self._syncStatus?(handle))
    }

    // MARK: - SRM / Baselines

    /// Get SRM baselines as JSON, or nil.
    public func baselinesJson() -> String? {
        consumeCString(Self._baselines?(handle))
    }

    /// Export every personal baseline as one opaque base64 snapshot, or nil.
    ///
    /// The runtime seals this snapshot to its own data directory at session
    /// end, after each reference refresh and every 15 minutes while windows
    /// close, and restores it at startup, so a host that keeps that directory
    /// needs neither this nor ``loadBaselineSnapshot(_:)``. Store the text as
    /// private health data; it is not meant to be read.
    public func exportBaselineSnapshot() -> String? {
        consumeCString(Self._exportBaseline?(handle))
    }

    /// Load a snapshot from ``exportBaselineSnapshot()``. `true` when loaded,
    /// `false` when refused (`3001` for an earlier build's snapshot: the
    /// baselines start cold), `nil` when the symbol is absent.
    public func loadBaselineSnapshot(_ snapshotB64: String) -> Bool? {
        guard let fn = Self._loadBaseline else { return nil }
        return snapshotB64.withCString { ok(fn(handle, $0)) }
    }

    /// Get SRM overall baseline status as JSON.
    ///
    /// JSON: `{ "status": "empty|warming|ready" }`
    public func srmOverallStatus() -> String? {
        consumeCString(Self._srmStatus?(handle))
    }

    // MARK: - Cloud / Upload Queue

    /// Enqueue an HSI snapshot for background upload.
    public func enqueueHsi(json: String, timestampMs: Int64) {
        json.withCString { Self._enqueueHsi?(handle, $0, timestampMs) }
    }

    /// Get the number of items in the upload queue.
    public func uploadQueueLength() -> Int {
        Int(Self._uploadQLen?(handle) ?? 0)
    }

    /// Flush the upload queue. Blocks. Returns result JSON, or nil on error.
    ///
    /// JSON: `{ "uploaded": N, "failed": N, "requeued": N }`
    public func flushUploads() -> String? {
        consumeCString(Self._flushUploads?(handle))
    }

    /// Get upload metadata summary as JSON.
    public func uploadMetadata() -> String? {
        consumeCString(Self._uploadMeta?(handle))
    }

    /// Unix milliseconds of the most recent successful automatic or manual
    /// ingest upload, or nil when unavailable/never uploaded.
    public func lastIngestSuccessAtMs() -> Int64? {
        guard let fn = Self._lastIngestSuccessAtMs else { return nil }
        let value = fn(handle)
        return value > 0 ? value : nil
    }

    // MARK: - Wellness Score

    /// Get the last Wellness Score as JSON, or nil if baselines are not ready.
    public func wellnessJson() -> String? {
        consumeCString(Self._wellnessJson?(handle))
    }

    // MARK: - Diagnostics

    /// Get runtime diagnostics as JSON, or nil.
    public func diagnostics() -> String? {
        consumeCString(Self._diagnostics?(handle))
    }

    /// Get the last runtime error code (0 = no error).
    public func lastErrorCode() -> Int {
        Int(Self._lastErrCode?(handle) ?? 0)
    }

    /// Whether the signal-processing runtime pipeline is available.
    public func isRuntimeAvailable() -> Bool {
        (Self._isRtAvail?(handle) ?? 0) != 0
    }

    /// Whether the network is reachable.
    public func isNetworkReachable() -> Bool {
        (Self._isNetReach?(handle) ?? 0) != 0
    }

    // MARK: - Account Deletion

    /// Request account deletion. Blocks. Returns true on success.
    public func requestAccountDeletion() -> Bool {
        ok(Self._reqAcctDel?(handle) ?? 1)
    }

    /// Cancel account deletion. Blocks. Returns true on success.
    public func cancelAccountDeletion() -> Bool {
        ok(Self._cancelAcctDel?(handle) ?? 1)
    }

    // MARK: - Personal baselines

    /// Write one night's or day's value of a daily `metric` (a ``DailyMetric``
    /// name, in the unit the name ends with) for the person's local date
    /// `year`-`month`-`day`, under `provider`.
    ///
    /// Returns `0` stored, `1004` refused (unknown metric, a date that does not
    /// exist, a value that is not finite), `5002` outside the metric's bounds
    /// or of a stream the person has not permitted, `-1` no pipeline — or
    /// `nil` when the symbol is absent. Pass `vendorSummary: false` only for a
    /// value computed from raw samples.
    @discardableResult
    public func srmPushWearableDaily(
        provider: String,
        metric: String,
        year: Int, month: Int, day: Int,
        value: Double,
        vendorSummary: Bool = true
    ) -> Int32? {
        guard let fn = Self._pushWearDaily else { return nil }
        let rc = provider.withCString { p in
            metric.withCString { m in
                fn(handle, p, m, Int32(year), Int32(month), Int32(day), value, vendorSummary ? 1 : 0)
            }
        }
        if rc != 0 { noteFailure() }
        return rc
    }

    /// Rebuild the wearable reference from the dates **before**
    /// `year`-`month`-`day`. Call with today after a batch of daily values, so
    /// every complete day is in and no day is in its own baseline.
    @discardableResult
    public func srmRefreshWearableReference(year: Int, month: Int, day: Int) -> Int32? {
        guard let fn = Self._refreshWearRef else { return nil }
        let rc = fn(handle, Int32(year), Int32(month), Int32(day))
        if rc != 0 { noteFailure() }
        return rc
    }

    /// Declare what kind of day `year`-`month`-`day` is: `0` workday, `1` free
    /// day, `2` leave, `3` sick, `4` travel, `5` on-call. Sick, leave and
    /// travel days teach a separate side reference.
    @discardableResult
    public func srmSetDayType(year: Int, month: Int, day: Int, dayType: Int32) -> Int32? {
        guard let fn = Self._setDayType else { return nil }
        let rc = fn(handle, Int32(year), Int32(month), Int32(day), dayType)
        if rc != 0 { noteFailure() }
        return rc
    }

    /// The per-window digest of one local date, as JSON.
    public func baselineWindowDigestJson(year: Int, month: Int, day: Int) -> String? {
        consumeCString(Self._windowDigest?(handle, Int32(year), Int32(month), Int32(day)))
    }

    /// Drain the baseline events (a baseline turning Ready, a candidate
    /// direction, …) queued since the last drain, as a JSON array.
    public func srmDrainEventsJson() -> String? {
        consumeCString(Self._drainEvents?(handle))
    }

    /// Forget part of the personal baselines, for a person who asks. `0` on
    /// success, `nil` when the symbol is absent.
    @discardableResult
    public func srmForgetBaselines(scopeJson: String) -> Int32? {
        guard let fn = Self._forgetBaselines else { return nil }
        let rc = scopeJson.withCString { fn(handle, $0) }
        if rc != 0 { noteFailure() }
        return rc
    }

    /// Register an episode direction. Returns the registration JSON, or nil.
    public func srmRegisterDirection(_ directionJson: String) -> String? {
        guard let fn = Self._registerDirection else { return nil }
        return consumeCString(directionJson.withCString { fn(handle, $0) })
    }

    /// Mark the start of a deliberate rest block at `tsMs`.
    @discardableResult
    public func baselineBeginRestBlock(tsMs: Int64) -> Int32? {
        guard let fn = Self._beginRestBlock else { return nil }
        let rc = fn(handle, tsMs)
        if rc != 0 { noteFailure() }
        return rc
    }

    /// What the baselines know about the person, as JSON.
    public func baselineProfileJson() -> String? {
        consumeCString(Self._baselineProfile?(handle))
    }

    /// The Recovery Score's `baselines` object as JSON (`hrv_rmssd_ms`,
    /// `hrv_confidence`, `resting_hr_bpm`, `rhr_confidence`), or `nil` until
    /// overnight RMSSD and resting HR both have a reference, or when the
    /// runtime predates C ABI 4.2.
    public func dailyBaselineRefsJson() -> String? {
        consumeCString(Self._dailyBaselineRefs?(handle))
    }

    /// The Sleep Score's `baselines` object as JSON (`midpoint_h`,
    /// `overnight_hr_bpm`, `deep_min`, `rem_min`, each `{value, confidence}` or
    /// null), or `nil` without a pipeline or before C ABI 4.2.
    public func dailySleepBaselinesJson() -> String? {
        consumeCString(Self._dailySleepBaselines?(handle))
    }

    /// The person's daily rhythm as the baselines learned it, as JSON.
    public func baselineRhythmJson() -> String? {
        consumeCString(Self._baselineRhythm?(handle))
    }

    /// Whether this host feeds the baselines what they need, requirement by
    /// requirement, as JSON.
    public func baselineRequirementsJson(nowMs: Int64) -> String? {
        consumeCString(Self._baselineRequirements?(handle, nowMs))
    }

    /// Get the current wearable reference JSON from the longitudinal SRM engine.
    public func getWearableReference() -> String? {
        consumeCString(Self._getWearRef?(handle))
    }

    // MARK: - Lab Protocol

    private typealias LabAvailFn         = @convention(c) (OpaquePointer?) -> Int32
    private typealias LabStartFn         = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int64) -> Int32
    private typealias LabOpenWindowFn    = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, Int64) -> UnsafeMutablePointer<CChar>?
    private typealias LabCloseWindowFn   = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int64) -> Int32
    private typealias LabSetWindowValFn  = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    private typealias LabMergeExtraFn    = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> Int32
    private typealias LabSetOverridesFn  = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    private typealias LabFinalizeFn      = @convention(c) (OpaquePointer?, Int64) -> UnsafeMutablePointer<CChar>?

    private static let _labAvail:        LabAvailFn?        = sym("synheart_core_is_lab_available")
    private static let _labStart:        LabStartFn?        = sym("synheart_core_lab_start")
    private static let _labOpenWin:      LabOpenWindowFn?   = sym("synheart_core_lab_open_window")
    private static let _labCloseWin:     LabCloseWindowFn?  = sym("synheart_core_lab_close_window")
    private static let _labSetWinVal:    LabSetWindowValFn? = sym("synheart_core_lab_set_window_values")
    private static let _labMergeExtra:   LabMergeExtraFn?   = sym("synheart_core_lab_merge_extra_data")
    private static let _labSetOverrides: LabSetOverridesFn? = sym("synheart_core_lab_set_state_overrides")
    private static let _labFinalize:     LabFinalizeFn?     = sym("synheart_core_lab_finalize")

    /// Whether the lab protocol engine is available in the linked runtime.
    public func isLabAvailable() -> Bool {
        (Self._labAvail?(handle) ?? 0) != 0
    }

    /// Start a lab protocol.
    /// - Parameters:
    ///   - protocolJson: JSON describing the protocol configuration.
    ///   - startedAtMs: epoch millis when the protocol started.
    /// - Returns: true on success.
    public func labStart(protocolJson: String, startedAtMs: Int64) -> Bool {
        protocolJson.withCString { ok(Self._labStart?(handle, $0, startedAtMs) ?? 1) }
    }

    /// Open a new window within a running lab protocol.
    /// - Returns: The window ID string, or nil on failure.
    public func labOpenWindow(parentId: String, windowType: String, label: String, startedAtMs: Int64) -> String? {
        let ptr = parentId.withCString { pid in
            windowType.withCString { wt in
                label.withCString { lb in
                    Self._labOpenWin?(handle, pid, wt, lb, startedAtMs)
                }
            }
        }
        return consumeCString(ptr)
    }

    /// Close an open lab window.
    /// - Returns: true on success.
    public func labCloseWindow(windowId: String, endedAtMs: Int64) -> Bool {
        windowId.withCString { ok(Self._labCloseWin?(handle, $0, endedAtMs) ?? 1) }
    }

    /// Set values on a lab window.
    /// - Returns: true on success.
    public func labSetWindowValues(windowId: String, valuesJson: String) -> Bool {
        windowId.withCString { wid in
            valuesJson.withCString { vj in
                ok(Self._labSetWinVal?(handle, wid, vj) ?? 1)
            }
        }
    }

    /// Merge extra data into the running lab protocol.
    /// - Returns: true on success.
    public func labMergeExtraData(patchJson: String) -> Bool {
        patchJson.withCString { ok(Self._labMergeExtra?(handle, $0) ?? 1) }
    }

    /// Set state overrides on a lab window.
    /// - Returns: true on success.
    public func labSetStateOverrides(windowId: String, overridesJson: String) -> Bool {
        windowId.withCString { wid in
            overridesJson.withCString { oj in
                ok(Self._labSetOverrides?(handle, wid, oj) ?? 1)
            }
        }
    }

    /// Finalize the lab protocol.
    /// - Returns: Result JSON string, or nil on failure.
    public func labFinalize(endedAtMs: Int64) -> String? {
        consumeCString(Self._labFinalize?(handle, endedAtMs))
    }

    // MARK: - Breathing (RFC-Breathing-001)

    // RR samples pushed via `pushRr` already feed the detector. These
    // configure the target / window / population and read back JSON
    // verdicts. JSON shape mirrors `synheart_breathing_runtime::ComplianceResult`.

    private typealias BreathSetTargetBpmFn  = @convention(c) (OpaquePointer?, Double) -> Void
    private typealias BreathSetWindowSecsFn = @convention(c) (OpaquePointer?, Int32)  -> Void
    private typealias BreathSetPopulationFn = @convention(c) (OpaquePointer?, Int32)  -> Void
    private typealias BreathEvaluateFn      = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias BreathResetFn         = @convention(c) (OpaquePointer?) -> Void

    private static let _breathSetTargetBpm:  BreathSetTargetBpmFn?  = sym("synheart_core_breathing_set_target_bpm")
    private static let _breathSetWindowSecs: BreathSetWindowSecsFn? = sym("synheart_core_breathing_set_window_secs")
    private static let _breathSetPopulation: BreathSetPopulationFn? = sym("synheart_core_breathing_set_population")
    private static let _breathEvaluate:      BreathEvaluateFn?      = sym("synheart_core_breathing_evaluate")
    private static let _breathReset:         BreathResetFn?         = sym("synheart_core_breathing_reset")

    /// Set the target breathing rate in breaths per minute (e.g. 6.0 for resonance).
    public func breathingSetTargetBpm(_ bpm: Double) {
        Self._breathSetTargetBpm?(handle, bpm)
    }

    /// Set the rolling-window length in seconds. Native side clamps to `[30, 120]`.
    public func breathingSetWindowSecs(_ secs: Int) {
        Self._breathSetWindowSecs?(handle, Int32(secs))
    }

    /// Set the population threshold profile.
    /// `0 = Beginner`, `1 = Experienced`, `2 = Clinical`.
    public func breathingSetPopulation(_ profile: Int) {
        Self._breathSetPopulation?(handle, Int32(profile))
    }

    /// Evaluate breathing compliance over the current RR window. Returns a
    /// JSON `ComplianceResult` string or nil when there isn't enough Tier-1
    /// data yet.
    public func breathingEvaluateJson() -> String? {
        return consumeCString(Self._breathEvaluate?(handle))
    }

    /// Clear the breathing detector's RR ring buffer.
    public func breathingReset() {
        Self._breathReset?(handle)
    }

    // MARK: - HSI State Callback

    private typealias SetHsiCallbackFn = @convention(c) (
        OpaquePointer?,
        @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void,
        UnsafeMutableRawPointer?
    ) -> Void
    private typealias ClearHsiCallbackFn = @convention(c) (OpaquePointer?) -> Void
    // Buffered (pull-based) HSI delivery — runtime ≥ 0.31.1. Optional: a
    // runtime that predates them keeps the push-callback path.
    //
    //   init_hsi_buffered(handle, capacity: c_int) -> c_int   0 ok, 1 null handle
    //   drain_hsi(handle) -> *mut c_char                      JSON array, oldest
    //                                                         first; NULL when
    //                                                         nothing pending
    //   dropped_hsi_frames(handle) -> u64                     monotonic; reset by
    //                                                         init_hsi_buffered
    private typealias InitHsiBufferedFn  = @convention(c) (OpaquePointer?, Int32) -> Int32
    private typealias DrainHsiFn         = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias DroppedHsiFramesFn = @convention(c) (OpaquePointer?) -> UInt64

    private static let _setHsiCb: SetHsiCallbackFn? = sym("synheart_core_set_hsi_callback")
    private static let _clearHsiCb: ClearHsiCallbackFn? = sym("synheart_core_clear_hsi_callback")
    private static let _initHsiBuffered: InitHsiBufferedFn? = sym("synheart_core_init_hsi_buffered")
    private static let _drainHsi: DrainHsiFn? = sym("synheart_core_drain_hsi")
    private static let _droppedHsiFrames: DroppedHsiFramesFn? = sym("synheart_core_dropped_hsi_frames")

    /// Whether the linked runtime exports the buffered HSI delivery symbols.
    public var supportsBufferedHsi: Bool {
        Self._initHsiBuffered != nil && Self._drainHsi != nil
    }

    /// Whether HSI is currently delivered by polling rather than by callback.
    public var isHsiBuffered: Bool { hsiDrainLock.synchronized { hsiBufferedMode } }

    /// Register a sink for real-time HSI state updates.
    ///
    /// Only one delivery path can be active. Call ``clearHsiCallback()`` to
    /// unregister. The sink fires on a background thread either way — the
    /// SDK's drain queue in buffered mode, a native tokio worker in push mode.
    /// Dispatch to the main thread if updating UI.
    ///
    /// Prefers **buffered (pull-based) delivery** when the runtime supports it
    /// (≥ 0.31.1): `init_hsi_buffered` retires any native callback, waits for
    /// an in-flight dispatch, and from then on the runtime queues frames in a
    /// ring this bridge drains every ``hsiDrainIntervalMs``. Falls back to the
    /// legacy push callback on an older runtime — same behaviour as before,
    /// including its callback-lifetime exposure, until the linked runtime is
    /// updated.
    public func setHsiCallback(preferBuffered: Bool = true, _ callback: @escaping (String) -> Void) {
        clearHsiCallback()
        if preferBuffered && initHsiBuffered(callback) { return }

        let previousBox = hsiCallbackBox
        let box = Unmanaged.passRetained(callback as AnyObject)
        let ud = box.toOpaque()

        let cCallback: @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void = { jsonPtr, userData in
            guard let jsonPtr else { return }
            defer {
                CoreRuntimeBridge._freeString?(
                    UnsafeMutablePointer(mutating: jsonPtr)
                )
            }
            guard let userData else { return }
            let json = String(cString: jsonPtr)
            let cb = Unmanaged<AnyObject>.fromOpaque(userData).takeUnretainedValue() as! (String) -> Void
            cb(json)
        }

        Self._setHsiCb?(handle, cCallback, ud)
        hsiCallbackBox = box
        previousBox?.release()
    }

    /// Unregister HSI delivery.
    ///
    /// Buffered mode: one final drain so a window completed since the last
    /// poll is not lost, then the pump stops — no callback was ever
    /// registered. Push mode: tells the runtime to stop dispatching and
    /// releases the callback box.
    public func clearHsiCallback() {
        let wasBuffered: Bool = hsiDrainLock.synchronized { hsiBufferedMode }
        if wasBuffered {
            drainHsi()
            hsiDrainLock.synchronized {
                hsiDrainTimer?.cancel()
                hsiDrainTimer = nil
                hsiBufferedMode = false
                hsiSink = nil
            }
        }
        Self._clearHsiCb?(handle)
        hsiCallbackBox?.release()
        hsiCallbackBox = nil
    }

    /// Switch the runtime to buffered delivery and start the drain pump.
    /// Returns false — with nothing changed — when the runtime lacks the
    /// symbols or refuses, so the caller can fall back to the push path.
    private func initHsiBuffered(_ callback: @escaping (String) -> Void) -> Bool {
        guard let initFn = Self._initHsiBuffered, Self._drainHsi != nil else { return false }
        guard initFn(handle, Self.hsiBufferCapacity) == 0 else { return false }
        let interval = max(Self.hsiDrainIntervalMs, 50)
        let timer = DispatchSource.makeTimerSource(queue: Self.hsiDrainQueue)
        timer.schedule(deadline: .now() + .milliseconds(interval), repeating: .milliseconds(interval), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in self?.drainHsi() }
        hsiDrainLock.synchronized {
            hsiDrainTimer?.cancel()
            hsiDrainTimer = timer
            hsiBufferedMode = true
            hsiSink = callback
            lastReportedDroppedHsi = 0 // the runtime resets its counter on init
        }
        timer.resume()
        return true
    }

    /// Deliver every frame pending in the runtime's ring to the registered
    /// sink, oldest first. No-op outside buffered mode.
    ///
    /// Safe — and cheap — to call from the host's own tick loop as well as
    /// from the periodic pump: an empty ring returns NULL (never an empty
    /// array) and costs one FFI call. Frames a host already received as a
    /// `tick` / `tick_all` return value are deduplicated downstream by `hsi_id`.
    public func drainHsi() {
        hsiDrainLock.lock()
        defer { hsiDrainLock.unlock() }
        guard hsiBufferedMode, let sink = hsiSink, let drain = Self._drainHsi else { return }
        guard let blob = consumeCString(drain(handle)), !blob.isEmpty else { return } // nothing pending
        guard let data = blob.data(using: .utf8),
              let frames = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else { return }
        for frame in frames {
            // The delivery path is string-based end to end (the deduper reads
            // `meta.ids.hsi_id` off the raw text and `HSIState` keeps the raw
            // JSON), so hand each element on as its own JSON document.
            guard JSONSerialization.isValidJSONObject(frame),
                  let d = try? JSONSerialization.data(withJSONObject: frame),
                  let s = String(data: d, encoding: .utf8) else { continue }
            sink(s)
        }
        reportDroppedHsiIfChanged()
    }

    /// Frames the runtime evicted from the ring (or lost to channel lag) since
    /// buffered mode was last initialised. Always `0` while something drains
    /// at least every ``hsiBufferCapacity`` frames; anything else is a gap in
    /// the host's drain loop, not back-pressure to tune.
    public func droppedHsiFrames() -> UInt64 {
        Self._droppedHsiFrames?(handle) ?? 0
    }

    private func reportDroppedHsiIfChanged() {
        let dropped = droppedHsiFrames()
        guard dropped != lastReportedDroppedHsi else { return }
        lastReportedDroppedHsi = dropped
        SynheartLogger.log(
            "[Synheart] HSI ring has dropped \(dropped) frame(s) in total — nothing "
            + "drained for longer than hsiBufferCapacity (\(Self.hsiBufferCapacity)) frames."
        )
    }

    // MARK: - Vendor Stream Callback

    private typealias SetStreamCallbackFn = @convention(c) (
        OpaquePointer?,
        @convention(c) (UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Void,
        UnsafeMutableRawPointer?
    ) -> Void

    private typealias ClearStreamCallbackFn = @convention(c) (OpaquePointer?) -> Void

    private static let _setStreamCb: SetStreamCallbackFn? = sym("synheart_core_set_stream_callback")
    /// Runtime ≥ 0.31.1. Returns only once the stream callback can no longer
    /// be invoked, so its box may be released immediately afterwards. Absent
    /// on older runtimes, where the registration is replaced with a no-op
    /// before the box is released.
    private static let _clearStreamCb: ClearStreamCallbackFn? = sym("synheart_core_clear_stream_callback")
    private static let streamNoopCallback: @convention(c) (
        UnsafePointer<CChar>?, UnsafeMutableRawPointer?
    ) -> Void = { jsonPointer, _ in
        guard let jsonPointer else { return }
        _freeString?(UnsafeMutablePointer(mutating: jsonPointer))
    }

    /// Registers a callback for raw vendor-stream event JSON.
    public func setStreamCallback(_ callback: @escaping (String) -> Void) {
        guard let setCallback = Self._setStreamCb else { return }
        let previousBox = streamCallbackBox
        let box = Unmanaged.passRetained(callback as AnyObject)
        let cCallback: @convention(c) (
            UnsafePointer<CChar>?, UnsafeMutableRawPointer?
        ) -> Void = { jsonPointer, userData in
            guard let jsonPointer else { return }
            defer { CoreRuntimeBridge._freeString?(UnsafeMutablePointer(mutating: jsonPointer)) }
            guard let userData else { return }
            let closure = Unmanaged<AnyObject>.fromOpaque(userData).takeUnretainedValue() as! (String) -> Void
            closure(String(cString: jsonPointer))
        }
        setCallback(handle, cCallback, box.toOpaque())
        streamCallbackBox = box
        previousBox?.release()
    }

    /// Unregister the stream callback.
    ///
    /// On a runtime ≥ 0.31.1 `synheart_core_clear_stream_callback` returns
    /// only once the callback can no longer be invoked, so the box is
    /// released on the spot. Older runtimes have no clear entrypoint, so the
    /// registration is replaced with a safe no-op first. Never call this from
    /// inside the stream callback itself: the runtime waits for the in-flight
    /// dispatch and deadlocks. The stream callback is still a pushed function
    /// pointer — 0.31.1 adds clear-only, no buffered mode.
    public func clearStreamCallback() {
        if let clear = Self._clearStreamCb {
            clear(handle)
        } else {
            Self._setStreamCb?(handle, Self.streamNoopCallback, nil)
        }
        streamCallbackBox?.release()
        streamCallbackBox = nil
    }

    // MARK: - Cloud Consent (token binding)

    private typealias ConsentConfigureCloudFn = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    private typealias ConsentEditableFormFn   = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias ConsentSubmitFormFn      = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    private typealias ConsentStatusFn          = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias ConsentEffectiveStateFn  = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias ConsentNeedsRefreshFn    = @convention(c) (OpaquePointer?) -> Int32
    private typealias ConsentClearStoredFn     = @convention(c) (OpaquePointer?) -> Int32

    private static let _consentConfigureCloud: ConsentConfigureCloudFn? = sym("synheart_core_consent_configure_cloud")
    private static let _consentEditableForm:   ConsentEditableFormFn?   = sym("synheart_core_consent_get_editable_form")
    private static let _consentSubmitForm:     ConsentSubmitFormFn?     = sym("synheart_core_consent_submit_form")
    private static let _consentStatus:         ConsentStatusFn?         = sym("synheart_core_consent_status")
    private static let _consentEffState:       ConsentEffectiveStateFn? = sym("synheart_core_consent_effective_state")
    private static let _consentNeedsRefresh:   ConsentNeedsRefreshFn?   = sym("synheart_core_consent_needs_token_refresh")
    private static let _consentClearStored:    ConsentClearStoredFn?    = sym("synheart_core_consent_clear_stored")

    /// Run `body` with a C string for `s`, or a null pointer when `s` is nil —
    /// for FFI params the runtime treats as optional.
    private func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        if let s = s { return s.withCString { body($0) } }
        return body(nil)
    }

    /// Configure the runtime's cloud consent client (base URL + app id) so a
    /// consent token can be minted. Returns true on success.
    public func consentConfigureCloud(baseUrl: String, appId: String) -> Bool {
        baseUrl.withCString { b in
            appId.withCString { a in
                ok(Self._consentConfigureCloud?(handle, b, a) ?? 1)
            }
        }
    }

    /// Get the editable consent form as JSON (fields incl. `allow_cloud`), or nil.
    public func consentEditableForm() -> String? {
        consumeCString(Self._consentEditableForm?(handle))
    }

    /// Submit a consent form. `deviceId` and `userId` are optional. Returns the
    /// result JSON `{ synced, accepted, token }` (or `{ error }`), or nil.
    public func consentSubmitForm(deviceId: String?, platform: String, userId: String?, formJson: String) -> String? {
        platform.withCString { p in
            formJson.withCString { fj in
                withOptionalCString(userId) { uid in
                    withOptionalCString(deviceId) { did in
                        consumeCString(Self._consentSubmitForm?(handle, did, p, uid, fj))
                    }
                }
            }
        }
    }

    /// Cloud consent status JSON `{ "status": "granted|pending|denied|expired" }`, or nil.
    public func consentStatus() -> String? {
        consumeCString(Self._consentStatus?(handle))
    }

    /// Effective (token-authoritative) consent snapshot JSON, or nil.
    public func consentEffectiveState() -> String? {
        consumeCString(Self._consentEffState?(handle))
    }

    /// Whether the stored consent token is absent or about to expire.
    public func consentNeedsTokenRefresh() -> Bool {
        (Self._consentNeedsRefresh?(handle) ?? 0) != 0
    }

    /// Clear any stored consent token. Returns true on success.
    public func consentClearStored() -> Bool {
        ok(Self._consentClearStored?(handle) ?? 1)
    }

    // MARK: - Device auth (crypto + storage callbacks + registration)

    private typealias SetCryptoCallbacksFn = @convention(c) (OpaquePointer?, UnsafeRawPointer?) -> Int32
    private typealias SetStorageCallbacksFn = @convention(c) (
        OpaquePointer?,
        @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32,
        @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?,
        @convention(c) (UnsafePointer<CChar>?, UnsafePointer<CChar>?) -> Int32
    ) -> Int32
    private typealias RegisterDeviceFn   = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    private typealias DeviceAuthStatusFn = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?

    private static let _setCryptoCb:    SetCryptoCallbacksFn?  = sym("synheart_core_sdk_set_crypto_callbacks")
    private static let _setStorageCb:   SetStorageCallbacksFn? = sym("synheart_core_set_storage_callbacks")
    private static let _registerDevice: RegisterDeviceFn?      = sym("synheart_core_sdk_register_device")
    private static let _deviceAuthStat: DeviceAuthStatusFn?    = sym("synheart_core_sdk_device_auth_status")
    private static let _reattestDevice: DeviceAuthStatusFn? = sym("synheart_core_sdk_reattest_device")
    private static let _logoutDevice: DeviceAuthStatusFn? = sym("synheart_core_sdk_logout")

    public var isDeviceReattestAvailable: Bool { Self._reattestDevice != nil }
    public var isDeviceLogoutAvailable: Bool { Self._logoutDevice != nil }

    public func reattestDevice() -> String? {
        guard let fn = Self._reattestDevice else { return nil }
        return consumeCString(fn(handle))
    }

    public func logoutDevice() -> String? {
        guard let fn = Self._logoutDevice else { return nil }
        return consumeCString(fn(handle))
    }

    /// Hand the runtime the Secure Enclave-backed crypto callbacks. Returns the
    /// runtime status (0 ok), or -2 if the symbol is absent in this build.
    ///
    /// On success it registers the key-agreement callback straight after (see
    /// ``setKeyAgreementCallback()``): the runtime wants it after the crypto
    /// callbacks, every time those are set. Its outcome never changes this
    /// call's result; ``isKeyAgreementAttached`` reports it.
    public func setSdkCryptoCallbacks() -> Int32 {
        guard let fn = Self._setCryptoCb else {
            setKeyAgreementAttached(false)
            return -2
        }
        var cb = DeviceAuthCallbacks.cryptoCallbacks()
        let rc = withUnsafePointer(to: &cb) { fn(handle, UnsafeRawPointer($0)) }
        if rc == 0 {
            let agreeRc = setKeyAgreementCallback()
            if agreeRc != 0 && agreeRc != -2 {
                SynheartLogger.log(
                    "[CoreRuntimeBridge] synheart_core_sdk_set_key_agreement_callback failed: "
                    + "\(agreeRc) — space sharing is unavailable")
            }
        } else {
            setKeyAgreementAttached(false)
        }
        return rc
    }

    // MARK: - Key agreement (space sharing, C ABI 4.3)

    private typealias SetKeyAgreementCallbackFn = @convention(c) (
        OpaquePointer?, DeviceAuthCallbacks.KeyAgreementFn?
    ) -> Int32

    /// `synheart_core_sdk_set_key_agreement_callback` (core-runtime 0.47.0).
    /// Optional: nil on an older runtime, which has no space sharing.
    private static let _setKeyAgreementCb: SetKeyAgreementCallbackFn? =
        sym("synheart_core_sdk_set_key_agreement_callback")

    private let keyAgreementLock = NSLock()
    private var _keyAgreementAttached = false

    private func setKeyAgreementAttached(_ attached: Bool) {
        keyAgreementLock.lock()
        _keyAgreementAttached = attached
        keyAgreementLock.unlock()
    }

    /// Whether the runtime exports `synheart_core_sdk_set_key_agreement_callback`.
    public var isKeyAgreementAvailable: Bool { Self._setKeyAgreementCb != nil }

    /// Whether the host's key-agreement function is registered with the
    /// runtime, which space sharing needs. Set by the last
    /// ``setSdkCryptoCallbacks()`` or ``setKeyAgreementCallback()``.
    public var isKeyAgreementAttached: Bool {
        keyAgreementLock.lock()
        defer { keyAgreementLock.unlock() }
        return _keyAgreementAttached
    }

    /// Register the Secure Enclave P-256 key agreement from synheart-auth-swift
    /// (`synheart_native_key_agreement`) for space sharing. Must follow
    /// ``setSdkCryptoCallbacks()``, and be repeated each time those are set;
    /// that call already does it.
    ///
    /// Returns `0` on success, `-2` when the runtime predates the call, else
    /// the runtime's code (``lastError`` has the reason).
    @discardableResult
    public func setKeyAgreementCallback() -> Int32 {
        guard let fn = Self._setKeyAgreementCb else {
            setKeyAgreementAttached(false)
            return -2
        }
        let rc = fn(handle, DeviceAuthCallbacks.keyAgreement)
        _ = ok(rc)
        setKeyAgreementAttached(rc == 0)
        return rc
    }

    /// Hand the runtime the Keychain-backed secure-storage callbacks so consent
    /// tokens + device records persist. Returns 0 on success, -2 if absent.
    public func setStorageCallbacks() -> Int32 {
        guard let fn = Self._setStorageCb else { return -2 }
        return fn(handle, DeviceAuthCallbacks.store, DeviceAuthCallbacks.load, DeviceAuthCallbacks.delete)
    }

    /// Register this device for `clientId` (the subject id). Returns the result
    /// JSON `{ subject_id, device_id, session_secret_b64 }` (or `{ error }`), or nil.
    public func registerDevice(clientId: String) -> String? {
        guard let fn = Self._registerDevice else { return nil }
        return clientId.withCString { consumeCString(fn(handle, $0)) }
    }

    /// Device-auth status JSON `{ "status": "registered|...", "device_id": "..." }`, or nil.
    public func deviceAuthStatus() -> String? {
        guard let fn = Self._deviceAuthStat else { return nil }
        return consumeCString(fn(handle))
    }

    // MARK: - Subject identity

    private typealias GetSubjectIdFn  = @convention(c) (OpaquePointer?) -> UnsafeMutablePointer<CChar>?
    private typealias RebindSubjectFn = @convention(c) (OpaquePointer?, UnsafePointer<CChar>?, Int32) -> Int32

    private static let _getSubjectId: GetSubjectIdFn?  = sym("synheart_core_get_subject_id")
    private static let _rebindSubject: RebindSubjectFn? = sym("synheart_core_rebind_subject_id")

    /// The runtime's canonical subject id (RFC-0008), or nil when unavailable
    /// (incl. a runtime build that predates the symbol — degrades softly).
    public func runtimeSubjectId() -> String? {
        guard let fn = Self._getSubjectId else { return nil }
        return consumeCString(fn(handle))
    }

    /// Atomically rebind the runtime subject id, re-pointing consent + the cloud
    /// connector without a full reinit. Returns 1 (re-mint required), 0 (valid
    /// token loaded), or -1 (error / symbol absent).
    public func rebindSubjectId(_ subjectId: String, invalidateToken: Bool = true) -> Int32 {
        guard let fn = Self._rebindSubject else { return -1 }
        return subjectId.withCString { fn(handle, $0, invalidateToken ? 1 : 0) }
    }
}

private extension NSLock {
    /// `NSLock.withLock` needs watchOS 9 / tvOS 16; this package still
    /// declares watchOS 8 and tvOS 15.
    func synchronized<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}
