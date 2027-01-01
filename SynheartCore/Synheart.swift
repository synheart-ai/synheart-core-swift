import Foundation
import Combine
import SynheartAuth
#if canImport(UIKit)
import UIKit
#endif
@_exported import SynheartSession // re-exports SessionEvent, SessionConfig, etc.

enum RuntimeVersionResolver {
    static func resolve(
        buildInfo: [String: Any]?,
        diagnostics: [String: Any]?
    ) -> String? {
        let candidates = [
            buildInfo?["core_runtime"] as? String,
            buildInfo?["runtime_version"] as? String,
            buildInfo?["version"] as? String,
            diagnostics?["version"] as? String,
        ]

        return candidates.compactMap { candidate in
            let normalized = candidate?.trimmingCharacters(in: .whitespacesAndNewlines)
            return normalized?.isEmpty == false ? normalized : nil
        }.first
    }
}

/**
 * Synheart Core SDK - Main Entry Point
 *
 * Orchestrates all core modules and the native core runtime bridge.
 *
 * Core modules:
 * - Capabilities Module (feature gating)
 * - Consent Module (permission management + scoped access tokens)
 * - Wear Module (biosignal collection)
 * - Phone Module (motion/context)
 * - Behavior Module (interaction patterns)
 * - Core Runtime Bridge (native FFI -- storage, crypto, sync, artifacts, HSI)
 *
 * Example usage:
 * ```swift
 * try await Synheart.initialize(config: SynheartConfig(
 *     appId: "com.example.app",
 *     subjectId: "anon_user_123",
 *     allowUnsignedCapabilities: true
 * ))
 *
 * var cancellables = Set<AnyCancellable>()
 * Synheart.onStateUpdate
 *     .sink { state in print("State: \(state)") }
 *     .store(in: &cancellables)
 *
 * try await Synheart.grantConsent("biosignals")
 * Synheart.activate(.wear)
 * try await Synheart.startSession()
 * try await Synheart.syncNow()
 * ```
 */
public class Synheart {
    public static let shared = Synheart()

    /// Version of the public Swift SDK surface.
    public static let sdkVersion = SynheartCoreVersion.current

    /// Latest typed baseline envelope per supported baseline kind.
    public static let baselineSnapshots = BaselineSnapshots()

    var coreRuntime: SynheartCoreShim?
    private let moduleManager = ModuleManager()
    private let initializationGate = InitializationGate()
    private let deviceRegistrationGate = DeviceRegistrationGate()

    private var capabilityModule: CapabilityModule?
    private var consentModule: ConsentModule?
    private var wearModule: WearModule?
    private var phoneModule: PhoneModule?
    private var behaviorModule: BehaviorModule?

    private var _activationManager: ActivationManager?

    private var isConfigured = false
    private var isRunning = false
    private var collectionModuleFailures: [String: String] = [:]
    private var userId: String?
    private var previousConsent: ConsentSnapshot?
    private var lastUploadBatchId: String?
    private var lastUploadAt: Date?
    private var lastUploadAttemptAt: Date?
    private var lastUploadFailure: NativeOperationFailure?
    var syniServiceClient: SyniServiceClient?
    private var _lastSessionStopReport: RuntimeSessionStopReport?
    private var _lastSessionStopPhase = "idle"

    private var _currentSessionHandle: SessionHandle?
    private var _synheartConfig: SynheartConfig?

    private var sessionModule: SessionModule?
    private var sessionSubscription: AnyCancellable?
    private var hsiToSessionCancellable: AnyCancellable?

    private let hsiSubject = CurrentValueSubject<String?, Never>(nil)
    private let hsiPayloadCache = HSIPayloadCache()
    private let typedHsiSubject = CurrentValueSubject<HSIState?, Never>(nil)
    private let vendorStreamSubject = PassthroughSubject<[String: Any], Never>()
    private let runtimeBehaviorEventSubject = PassthroughSubject<BehaviorEventInput, Never>()
    private let dataDeletionSubject = PassthroughSubject<DataDeletionEvent, Never>()
    private let hsiDeliveryDeduplicator = HSIDeliveryDeduplicator()
    private var cancellables = Set<AnyCancellable>()

    /// Subject the most recently issued cloud consent token was minted for.
    /// Used to detect a stale (different-subject) token after an account re-key.
    private var currentTokenSubject: String?

    /// Canonical subject reported by the native runtime, captured after init (the
    /// runtime may derive it from `client_id` per RFC-0008) and after a
    /// `rebindSubjectId`. Takes precedence over the configured value so the SDK
    /// agrees with what uploads are attributed under. Nil until the runtime loads.
    private var nativeSubjectIdOverride: String?

    private init() {}

    /// The subject id this SDK instance is bound to — the value uploads are
    /// attributed under and the consent token is minted for. Prefers the native
    /// runtime subject; falls back to the configured value before init. Nil when
    /// not configured.
    var subjectId: String? {
        if let native = nativeSubjectIdOverride, !native.isEmpty { return native }
        return _synheartConfig?.subjectId ?? userId
    }

    /// Capture the runtime's canonical subject so `subjectId` /
    /// `consentTokenSubjectStale` agree with the native source of truth. A
    /// null/empty value (e.g. an older runtime without the symbol) leaves the
    /// override unchanged, keeping the configured fallback.
    private func syncSubjectFromNative() {
        if let native = coreRuntime?.bridge?.runtimeSubjectId(), !native.isEmpty {
            nativeSubjectIdOverride = native
        }
    }

    /// Parse a JSON object string into a dictionary, or nil.
    private func parseDict(_ json: String) -> [String: Any]? {
        guard let data = json.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func installVendorStreamCallback(appId: String, userId: String) {
        coreRuntime?.bridge?.setStreamCallback { [weak self] raw in
            guard let self, let event = self.parseDict(raw) else { return }
            self.vendorStreamSubject.send(event)
            if let deletion = DataDeletionEvent(envelope: event, appId: appId, userId: userId) {
                self.dataDeletionSubject.send(deletion)
            }
        }
    }

    // MARK: - Public State

    /// Whether the SDK has been initialized.
    public static var isInitialized: Bool {
        shared.isConfigured
    }

    /// The currently active session, if any.
    public static var currentSession: SessionHandle? {
        shared._currentSessionHandle
    }

    /// Whether the SDK is currently running.
    public static var isRunning: Bool {
        shared.isRunning
    }

    /// Diagnostics from the most recent native stop or abort operation.
    public static var lastSessionStopReport: RuntimeSessionStopReport? {
        shared._lastSessionStopReport
    }

    /// Last completed checkpoint in the session-stop path. This is intended
    /// for integration diagnostics when UI, Swift, and native lifecycle state
    /// disagree on a physical device.
    public static var lastSessionStopPhase: String {
        shared._lastSessionStopPhase
    }

    /// Collection modules that could not start in the current session. Healthy
    /// independent modules remain operational when this dictionary is non-empty.
    public static var collectionStartupFailures: [String: String] {
        shared.collectionModuleFailures
    }

    /// Stream of HSI JSON frames produced by synheart-engine.
    public static var onHSIUpdate: AnyPublisher<String, Never> {
        shared.hsiSubject
            .compactMap { $0 }
            .eraseToAnyPublisher()
    }

    // MARK: - Typed State Subscription

    /// Stream of typed HSIState updates.
    public static var onStateUpdate: AnyPublisher<HSIState, Never> {
        shared.typedHsiSubject
            .compactMap { $0 }
            .eraseToAnyPublisher()
    }

    /// Consent-filtered interaction events accepted by the behavior module and
    /// forwarded to the native runtime during an active behavior session.
    public static var onBehaviorEvent: AnyPublisher<BehaviorEvent, Never> {
        shared.behaviorModule?.capturedEvents
            ?? Empty<BehaviorEvent, Never>().eraseToAnyPublisher()
    }

    /// Every behavior event in the rich form the personal runtime receives it —
    /// notification action, scroll and swipe payload — as it is pushed.
    ///
    /// For a host that feeds a second runtime (``SynheartInstance``), which has
    /// no collectors of its own: forward the events it needs with
    /// `SynheartInstance.pushBehaviorEvent`. Unlike ``onBehaviorEvent`` this is
    /// a facade-level publisher: it exists before `initialize` and survives the
    /// behavior module being rebuilt, so one subscription lasts the process.
    /// Events arrive only while behavior collection runs and its consent is
    /// granted.
    public static var onRuntimeBehaviorEvent: AnyPublisher<BehaviorEventInput, Never> {
        shared.runtimeBehaviorEventSubject.eraseToAnyPublisher()
    }

    /// Real, consent-filtered phone motion samples forwarded to the native runtime.
    public static var onPhoneMotionSample: AnyPublisher<MotionData, Never> {
        shared.phoneModule?.motionSamples
            ?? Empty<MotionData, Never>().eraseToAnyPublisher()
    }

    /// Consent-filtered raw wearable samples accepted by the wear module.
    /// A delivery is not necessarily data-bearing; inspect its optional fields.
    public static var onWearSample: AnyPublisher<WearSample, Never> {
        shared.wearModule?.rawSamplePublisher
            ?? Empty<WearSample, Never>().eraseToAnyPublisher()
    }

    /// Whether each collection module is actively running.
    public static var isWearCollecting: Bool { shared.wearModule?.isEnabled == true }
    public static var isPhoneCollecting: Bool { shared.phoneModule?.isEnabled == true }
    public static var isBehaviorCollecting: Bool { shared.behaviorModule?.isEnabled == true }

    /// Whether the linked runtime exposes its lab protocol engine.
    public static var isLabAvailable: Bool {
        shared.coreRuntime?.bridge?.isLabAvailable() == true
    }

    /// Raw events received from the configured vendor stream.
    public static var onVendorStreamEvent: AnyPublisher<[String: Any], Never> {
        shared.vendorStreamSubject.eraseToAnyPublisher()
    }

    /// Typed GDPR deletion lifecycle events received from the vendor stream.
    public static var onDataDeletionUpdate: AnyPublisher<DataDeletionEvent, Never> {
        shared.dataDeletionSubject.eraseToAnyPublisher()
    }

    /// Get the current HSI state as a typed object.
    public static var currentHSIState: HSIState? {
        shared.typedHsiSubject.value
    }

    /// The latest HSI payload exactly as the runtime emitted it, decoded, or
    /// `nil` before the first window. Use it where the whole payload must go
    /// on untouched (for example an agent's `hsi.current`), since a parsed
    /// ``HSIState`` cannot give it back. Decoded once per window and cached.
    public static var currentHSIPayload: [String: Any]? {
        shared.hsiPayloadCache.payload(for: shared.hsiSubject.value)
    }

    // MARK: - Metrics API

    /// Record a single metric event for the current session.
    public static func recordMetric(_ event: MetricEvent) throws {
        guard let cr = shared.coreRuntime, cr.isAvailable else { return }
        let _ = cr.recordMetric(event)
    }

    /// Record a batch of metric events for the current session.
    /// Loops over the singular path; useful for hosts that capture bursts.
    public static func recordMetrics(_ events: [MetricEvent]) throws {
        for event in events {
            try recordMetric(event)
        }
    }

    // MARK: - Wear Module — Vendor Events

    /// Process a vendor event from RAMEN into the SRM pipeline.
    ///
    /// The event is normalized to a `CanonicalWearableEvent`, stored, and
    /// pushed to the runtime for longitudinal baseline computation.
    ///
    /// - Returns: The canonical event the vendor payload was mapped to, or
    ///   `nil` if dropped (consent denied, no processor, mapping miss).
    @discardableResult
    public static func processVendorEvent(
        provider: String,
        eventType: String,
        payload: [String: Any],
        eventId: String,
        seq: Int
    ) -> CanonicalWearableEvent? {
        return shared.wearModule?.processVendorEvent(
            provider: provider,
            eventType: eventType,
            payload: payload,
            eventId: eventId,
            seq: seq
        )
    }

    // MARK: - Ambient Capture

    /// When enabled, the runtime forwards every closed HSI window to the
    /// host's HSI callback regardless of session state. When disabled
    /// (default), windows are forwarded only while a session is active.
    public static func setAmbientCapture(_ enabled: Bool) {
        shared.coreRuntime?.setAmbientCapture(enabled)
    }

    /// Returns the current ambient-capture flag (`false` if the runtime
    /// is unavailable or the call hasn't been made).
    public static func getAmbientCapture() -> Bool {
        return shared.coreRuntime?.getAmbientCapture() ?? false
    }

    // MARK: - Mobile host surface

    /// Which mobile-host runtime symbols resolved. A `false` entry means the
    /// matching call is a no-op on the linked runtime; check before relying on
    /// it, and pick a fallback path (e.g. ``tick(nowMs:)`` when `tickAll` is absent).
    public static var mobileHostAbiSupport: [String: Bool] {
        shared.coreRuntime?.mobileHostAbiSupport ?? [:]
    }

    /// Push one typed behavior event. Returns the runtime status (`0` =
    /// accepted), or `nil` when the runtime is unavailable, the symbol is
    /// absent, or the event could not be encoded.
    @discardableResult
    public static func pushBehaviorEvent(_ event: BehaviorEventInput) -> Int32? {
        guard let json = event.toJSONString() else { return nil }
        return shared.coreRuntime?.pushBehaviorEventJson(json)
    }

    /// Push one context event. Returns the runtime status (`0` = accepted), or
    /// `nil` when the runtime is unavailable, the symbol is absent, or the
    /// event could not be encoded.
    @discardableResult
    public static func pushContextEvent(_ event: ContextEventInput) -> Int32? {
        guard let json = event.toJSONString() else { return nil }
        return shared.coreRuntime?.pushContextEventJson(json)
    }

    /// Push a context event already in its externally-tagged JSON object form.
    /// Prefer ``pushContextEvent(_:)``; this exists for hosts that assemble the
    /// payload elsewhere.
    @discardableResult
    public static func pushContextEventJson(_ event: [String: Any]) -> Int32? {
        guard let json = JSONValue.encode(event) else { return nil }
        return shared.coreRuntime?.pushContextEventJson(json)
    }

    /// Push a GPS-derived ground speed sample in metres per second.
    public static func pushSpeed(tsMs: Int64, speedMps: Double) {
        shared.coreRuntime?.pushSpeed(tsMs: tsMs, speedMps: speedMps)
    }

    /// Declare where the accelerometer physically sits.
    ///
    /// The kinematic heads withhold entirely under ``AccelPlacement/unknown``,
    /// and only `pocket` and `waist` are inside the validated envelope.
    /// Placement on a handheld is dynamic — re-declare it as it changes rather
    /// than setting it once at startup.
    public static func setAccelPlacement(_ placement: AccelPlacement) {
        shared.coreRuntime?.setAccelPlacement(placement.code)
    }

    /// Push one sample from a wrist-worn accelerometer (a watch), in g
    /// including gravity, stamped with the sensor's own sample time. Kept
    /// apart from the device's motion; a no-op on a runtime without the symbol.
    public static func pushWristAccel(tsMs: Int64, x: Double, y: Double, z: Double, provider: String? = nil) {
        shared.coreRuntime?.pushWristAccel(tsMs: tsMs, x: x, y: y, z: z, provider: provider)
    }

    /// Push one sample from a body-worn accelerometer, in g, with the
    /// placement it was worn at. A no-op on a runtime without the symbol.
    public static func pushWornAccel(
        tsMs: Int64, x: Double, y: Double, z: Double, placement: AccelPlacement, provider: String? = nil
    ) {
        shared.coreRuntime?.pushWornAccel(
            tsMs: tsMs, x: x, y: y, z: z, placementCode: placement.code, provider: provider
        )
    }

    /// Declare the window containing `tsMs` to be a rest window. One-shot per
    /// rest window; see `CoreRuntimeBridge.declareRestWindow(tsMs:)`.
    public static func declareRestWindow(tsMs: Int64) {
        shared.coreRuntime?.declareRestWindow(tsMs: tsMs)
    }

    /// Advance the engine clock and return the HSI document of a window that
    /// closed, or `nil`. The document is also delivered through
    /// ``onHSIUpdate``. Tick once a second for the whole session.
    @discardableResult
    public static func tick(nowMs: Int64) -> String? {
        let json = shared.coreRuntime?.tick(nowMs: nowMs)
        shared.coreRuntime?.bridge?.drainHsi() // see ``tickAll(nowMs:)``
        guard let json else { return nil }
        shared._deliverHsi(json: json)
        return json
    }

    /// Drain every completed window, oldest first. Each document is also
    /// delivered through ``onHSIUpdate``. Returns `nil` when the runtime is
    /// unavailable or predates `synheart_core_tick_all` — fall back to
    /// ``tick(nowMs:)`` rather than assuming there were no windows.
    @discardableResult
    public static func tickAll(nowMs: Int64) -> [String]? {
        let array = shared.coreRuntime?.tickAll(nowMs: nowMs)
        // In buffered mode the runtime queued these same windows for the drain
        // pump; take them now so they reach the publishers in this call rather
        // than up to a drain interval later (deduplicated by `hsi_id` either way).
        shared.coreRuntime?.bridge?.drainHsi()
        guard let array else { return nil }
        return shared._deliverHsiArray(array)
    }

    /// Emit every window still held for the lateness budget. Call on
    /// backgrounding and at session end. Same delivery and return shape as
    /// ``tickAll(nowMs:)``.
    @discardableResult
    public static func flushPending(nowMs: Int64) -> [String]? {
        let array = shared.coreRuntime?.flushPending(nowMs: nowMs)
        shared.coreRuntime?.bridge?.drainHsi() // see ``tickAll(nowMs:)``
        guard let array else { return nil }
        return shared._deliverHsiArray(array)
    }

    /// Score the local day the engine closed last and attach it to the next
    /// frame: `{local_date, start_ms, end_ms, strain}`. The engine closes each
    /// local day itself at the first input of the next (runtime 0.42+), so
    /// call this once a day after local midnight, once that day's vendor
    /// dailies are pushed. `nil` before any day has closed or when the closed
    /// day has nothing to score. The runtime keeps the closed day until the
    /// next one closes, so remember its `local_date` and attach each once.
    public static func attachClosedDayStrain() -> String? {
        shared.coreRuntime?.attachClosedDayStrainJson()
    }

    /// Report whether keyboard and pointer/touch capture is running, from
    /// `tsMs` (default now) on. A still window counts as rest — and teaches
    /// the resting heart rate and HRV — only while capture is reported
    /// running. The SDK reports its own in-app capture (see
    /// ``BehaviorConfig/reportInputCapture``); call this when the host
    /// captures input elsewhere. A level: it holds across sessions.
    @discardableResult
    public static func setInputCapture(running: Bool, tsMs: Int64? = nil) -> Bool {
        let ts = tsMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        return shared.coreRuntime?.bridge?.setInputCapture(running: running, tsMs: ts) == 0
    }

    /// Report whether a call is on, from `tsMs` (default now) on, as the OS
    /// microphone or camera indicator shows it. A level, like
    /// ``setInputCapture(running:tsMs:)``.
    @discardableResult
    public static func setCallActive(_ active: Bool, tsMs: Int64? = nil) -> Bool {
        let ts = tsMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        return shared.coreRuntime?.bridge?.setCallActive(active, tsMs: ts) == 0
    }

    /// Push a batch of typed inputs in the runtime's input envelope. Returns
    /// the batch account, or `nil` on a runtime without the call. Send each
    /// interaction event one way only.
    public static func pushInputsJson(_ inputsJson: String) -> String? {
        shared.coreRuntime?.bridge?.pushInputsJson(inputsJson)
    }

    /// Export the per-head session state for restore on the next launch.
    public static func exportSessionState() -> String? {
        shared.coreRuntime?.exportSessionState()
    }

    /// Restore a previously exported session state. Must run before the first
    /// tick of the session.
    @discardableResult
    public static func loadSessionState(_ json: String) -> Int32? {
        shared.coreRuntime?.loadSessionState(json)
    }

    /// Opaque comparability key for cached scores; compare, never parse.
    public static var configId: String? {
        shared.coreRuntime?.configId()
    }

    /// The most recent human-state vector as JSON, or `nil` before the first
    /// window has closed.
    public static func lastHsv() -> String? {
        shared.coreRuntime?.lastHsv()
    }

    /// The day's Strain score as JSON. The engine closes each local day itself,
    /// so call this before local midnight; after it,
    /// ``attachClosedDayStrain()`` scores the day that just closed.
    public static func attachStrainScoreJson() -> String? {
        shared.coreRuntime?.attachStrainScoreJson()
    }

    // MARK: - Local Query API

    /// List stored sessions with optional filters.
    public static func listSessions(range: SessionRange? = nil) throws -> [SessionRecord] {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        return cr.listSessions()
            .compactMap(SessionRecord.init(runtimeMap:))
            .filter { session in
                if let startMs = range?.startMs, session.startUtc < startMs { return false }
                if let endMs = range?.endMs, session.startUtc > endMs { return false }
                if let mode = range?.mode, session.mode != mode { return false }
                return true
            }
    }

    /// Get a session summary (decrypted) for the given session.
    public static func getSessionSummary(_ sessionId: String) throws -> [String: Any]? {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        return cr.getSessionSummary(sessionId)
    }

    /// Mark a stranded active session as closed without replaying the normal
    /// stop-session lifecycle. The native operation is idempotent.
    @discardableResult
    public static func closeOrphanSession(_ sessionId: String) throws -> Bool {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        return cr.closeOrphanSession(sessionId)
    }

    /// Close active catalog sessions older than the supplied interval. Call at
    /// app startup to repair sessions stranded by process termination.
    @discardableResult
    public static func sweepOrphanSessions(
        olderThan: TimeInterval = 6 * 60 * 60,
        now: Date = Date()
    ) throws -> Int {
        guard olderThan >= 0 else {
            throw SynheartError.invalidArgument("Orphan-session age must be non-negative")
        }
        let cutoffMs = Int64((now.timeIntervalSince1970 - olderThan) * 1_000)
        let orphans = try listSessions().filter {
            $0.isActive && $0.startUtc > 0 && $0.startUtc < cutoffMs
        }
        return try orphans.reduce(into: 0) { closed, session in
            if try closeOrphanSession(session.sessionId) {
                closed += 1
            }
        }
    }

    // MARK: - Research Studies

    /// Enrol the device in a research study by redeeming an access + study code.
    /// Enrolment rides the device's signed cloud credential — no tokens are
    /// handled by the caller. Returns the service response (enrolment on success,
    /// or an `error` key), or nil if the runtime is unavailable.
    public static func enrolResearchStudy(accessCode: String, studyCode: String) async throws -> [String: Any]? {
        guard let cr = shared.coreRuntime, cr.isAvailable else { return nil }
        return await RuntimeWorkExecutor.run {
            cr.enrolResearchStudy(accessCode: accessCode, studyCode: studyCode)
        }
    }

    /// Preview an access + study code pair without redeeming the code.
    public static func validateResearchStudyCodes(accessCode: String, studyCode: String) async throws -> [String: Any]? {
        guard let cr = shared.coreRuntime, cr.isAvailable else { return nil }
        return await RuntimeWorkExecutor.run {
            cr.validateResearchStudyCodes(accessCode: accessCode, studyCode: studyCode)
        }
    }

    /// Withdraw from the device's active research study for this app. No codes —
    /// the participant + app come from the device's signed credential. Idempotent.
    public static func withdrawResearchStudy() async throws -> [String: Any]? {
        guard let cr = shared.coreRuntime, cr.isAvailable else { return nil }
        return await RuntimeWorkExecutor.run { cr.withdrawResearchStudy() }
    }

    /// Request erasure of the data the participant contributed to their study for
    /// this app — the deletion the consent copy promises alongside withdrawal. No
    /// identifiers are passed; the participant + app come from the device's signed
    /// credential. When `dryRun` is true the response is an inventory preview and
    /// nothing is deleted; a real request is accepted asynchronously and carries a
    /// `request_id`. Idempotent. Returns nil if the runtime is unavailable.
    public static func requestStudyDataDeletion(dryRun: Bool = false) async throws -> [String: Any]? {
        guard let cr = shared.coreRuntime, cr.isAvailable else { return nil }
        return await RuntimeWorkExecutor.run {
            cr.requestStudyDataDeletion(dryRun: dryRun)
        }
    }

    /// Get decrypted HSI window artifacts for a session.
    public static func getHSIWindows(_ sessionId: String, range: WindowRange? = nil) throws -> [[String: Any]] {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        return cr.getHSIWindows(sessionId, range: range)
    }

    // MARK: - Storage & Retention

    /// Get storage usage statistics.
    public static func getStorageUsage() throws -> StorageUsage {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        return cr.getStorageUsage()
    }

    /// Set retention policy. Nil leaves the existing native policy unchanged.
    public static func setRetentionDays(_ days: Int?) throws {
        guard let days else { return }
        guard days >= 0, days <= Int(Int32.max) else {
            throw SynheartError.invalidArgument("Retention days must be between 0 and \(Int32.max)")
        }
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        guard cr.setRetentionDays(days) >= 0 else {
            throw SynheartError.runtimeOperationFailed("Unable to apply retention policy")
        }
    }

    // MARK: - Deletion API

    /// Delete a session and all its artifacts locally.
    public static func deleteLocalSession(_ sessionId: String) throws {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        guard cr.deleteSession(sessionId) else {
            throw SynheartError.runtimeOperationFailed("Unable to delete local session \(sessionId)")
        }
    }

    /// Wipe all local data.
    public static func wipeLocalData() async throws {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        if shared.isRunning {
            try await shared._stopSession()
        }
        guard let bridge = cr.bridge else { throw SynheartError.notInitialized }
        let wiped = await bridge.performAsync { _ in cr.wipeLocalData() }
        guard wiped else {
            throw SynheartError.runtimeOperationFailed("Unable to wipe local data")
        }
        shared._currentSessionHandle = nil
        shared.isRunning = false
        shared.collectionModuleFailures = [:]
        shared.resetUploadDiagnostics()
        shared.hsiSubject.send(nil)
        shared.typedHsiSubject.send(nil)
    }

    /// Request account deletion -- requests server-side deletion (device-signed
    /// by the runtime) and wipes local data.
    public static func requestAccountDeletion() async throws -> DeletionRequestResult {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        let serverAccepted = await RuntimeWorkExecutor.run {
            cr.requestAccountDeletion().status == "accepted"
        }
        let localWiped: Bool
        do {
            try await wipeLocalData()
            localWiped = true
        } catch {
            SynheartLogger.log("[Synheart] Account deletion local wipe failed: \(error)")
            localWiped = false
        }
        return DeletionOutcome.accountResult(
            serverAccepted: serverAccepted,
            localWiped: localWiped
        )
    }

    /// Cancel a pending account deletion request (device-signed by the runtime).
    public static func cancelAccountDeletion() async throws -> DeletionRequestResult {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            return DeletionRequestResult(status: "error", message: "Runtime unavailable; cannot cancel deletion.")
        }
        if await RuntimeWorkExecutor.run({ cr.cancelAccountDeletion() }) {
            return DeletionRequestResult(
                status: "cancelled",
                message: "Account deletion cancelled."
            )
        }
        return DeletionRequestResult(status: "error", message: "Cancel request failed.")
    }

    /// Log out by revoking native consent, clearing the persisted native token,
    /// and only then updating the Swift consent snapshot.
    public static func logout() async throws {
        try await shared._logout()
    }

    private func _logout() async throws {
        // Preserve account credentials until Core has left the sync space and
        // removed the installed identity. A native failure must stop cleanup.
        try await Self.logoutDeviceAuth()
        try await Self.wipeLocalData()
        Baselines.shared.reset()
        Self.baselineSnapshots.reset()
        guard let consentModule, let coreRuntime, coreRuntime.isAvailable else {
            throw SynheartError.notInitialized
        }

        let current = consentModule.current()
        let nativeRevoked = current.copyWith(
            biosignals: false,
            behavior: false,
            phoneContext: false,
            cloudUpload: false,
            syni: false,
            focusEstimation: false,
            emotionEstimation: false,
            vendorSync: false
        )
        if let error = await RuntimeWorkExecutor.run({
            ConsentRuntimeCoordinator.apply(nativeRevoked, replacing: current, through: coreRuntime)
        }) {
            throw error
        }
        guard await RuntimeWorkExecutor.run({ coreRuntime.clearStoredConsent() }) else {
            _ = await RuntimeWorkExecutor.run {
                ConsentRuntimeCoordinator.apply(current, replacing: nativeRevoked, through: coreRuntime)
            }
            throw SynheartError.runtimeOperationFailed("Native consent token cleanup failed")
        }

        try await consentModule.updateConsent(.none())
        currentTokenSubject = nil
    }

    // MARK: - Sync API

    /// Enable or disable sync.
    public static func setSyncEnabled(_ enabled: Bool) async throws {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        guard let bridge = cr.bridge else { throw SynheartError.notInitialized }
        let map = await bridge.performAsync { _ in
            cr.setSyncEnabled(enabled)
            return cr.syncStatusMap()
        }
        guard let map else {
            throw SynheartError.runtimeOperationFailed("Unable to read sync status")
        }
        if let failure = SynheartCoreShim.syncFailure(map) { throw failure }
        guard SyncStatus(runtimeMap: map).enabled == enabled else {
            throw SynheartError.runtimeOperationFailed(
                enabled ? "Native sync prerequisites are not satisfied" : "Unable to disable native sync"
            )
        }
    }

    /// Execute a sync cycle (push + pull).
    public static func syncNow() async throws -> SyncResult {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        guard let bridge = cr.bridge else { throw SynheartError.notInitialized }
        let map = await bridge.performAsync { _ in cr.syncNowMap() }
        guard let map else {
            throw SynheartError.runtimeOperationFailed("Native sync cycle failed")
        }
        // A failed cycle throws the runtime's reason rather than reporting a
        // successful sync of zero records.
        if let failure = SynheartCoreShim.syncFailure(map) { throw failure }
        return SyncResult(runtimeMap: map)
    }

    /// Get current sync status.
    ///
    /// - Throws: ``NativeOperationFailure`` when the runtime reports a failure,
    ///   e.g. `STORAGE_UNAVAILABLE` in a build without local storage.
    public static func getSyncStatus() throws -> SyncStatus {
        guard let cr = shared.coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        guard let map = cr.syncStatusMap() else {
            throw SynheartError.runtimeOperationFailed("Unable to read sync status")
        }
        if let failure = SynheartCoreShim.syncFailure(map) { throw failure }
        return SyncStatus(runtimeMap: map)
    }

    // MARK: - Cloud Ingestion & Device Auth

    /// Observable outbound HSI queue state. The native runtime automatically
    /// enqueues closed HSI windows; hosts should not enqueue every callback again.
    public static var uploadQueueStatus: UploadQueueStatus {
        shared._uploadQueueStatus()
    }

    public static var uploadQueueLength: Int {
        shared.coreRuntime?.uploadQueueLength ?? 0
    }

    private func _uploadQueueStatus() -> UploadQueueStatus {
        guard let runtime = coreRuntime, runtime.isAvailable else {
            return UploadQueueStatus(
                state: .localOnly,
                queueLength: 0,
                lastUploadBatchId: lastUploadBatchId,
                lastUploadAt: lastUploadAt,
                lastUploadAttemptAt: lastUploadAttemptAt,
                lastFailure: lastUploadFailure
            )
        }
        let queueLength = runtime.uploadQueueLength
        let nativeSuccess = runtime.bridge?.lastIngestSuccessAtMs().map {
            Date(timeIntervalSince1970: TimeInterval($0) / 1_000)
        }
        let resolvedLastUpload = nativeSuccess ?? lastUploadAt
        let cloudChosen = _effectiveConsent()?.cloudUpload == true
        let cloudEnforceable = runtime.hasConsent(ConsentType.cloudUpload.rawValue)
        let state: CloudSyncState
        if !cloudChosen {
            state = .localOnly
        } else if !cloudEnforceable {
            state = .blocked
        } else if queueLength > 0 {
            state = .syncing
        } else if resolvedLastUpload != nil {
            state = .synced
        } else {
            state = .pending
        }
        return UploadQueueStatus(
            state: state,
            queueLength: queueLength,
            lastUploadBatchId: lastUploadBatchId,
            lastUploadAt: resolvedLastUpload,
            lastUploadAttemptAt: lastUploadAttemptAt,
            lastFailure: lastUploadFailure
        )
    }

    /// Force the native runtime to flush its automatically-managed HSI queue.
    @discardableResult
    public static func flushUploads(requireConsent: Bool = true) async -> UploadFlushResult {
        await shared._flushUploads(requireConsent: requireConsent)
    }

    private func _flushUploads(requireConsent: Bool) async -> UploadFlushResult {
        lastUploadAttemptAt = Date()
        guard let runtime = coreRuntime, runtime.isAvailable else {
            return recordUploadFailure(.init(
                reason: .misconfigured,
                message: "Core runtime bridge is unavailable"
            ))
        }
        if requireConsent && !runtime.hasConsent(ConsentType.cloudUpload.rawValue) {
            let locallyChosen = _effectiveConsent()?.cloudUpload == true
            return recordUploadFailure(.init(
                reason: .policy,
                message: locallyChosen
                    ? "Cloud upload is selected, but the runtime gate is closed. Check device registration and consent-token issuance."
                    : "Cloud upload consent is not granted"
            ))
        }
        guard let map = await RuntimeWorkExecutor.run({ runtime.flushUploads() }) else {
            return recordUploadFailure(.init(
                reason: .unknown,
                message: "Native upload flush returned no result"
            ))
        }
        let result = UploadFlushResult(runtimeMap: map)
        if let failure = result.failure {
            lastUploadFailure = failure
            return result
        }
        lastUploadFailure = nil
        if result.uploaded > 0 {
            let now = Date()
            lastUploadAt = now
            lastUploadBatchId = result.batchId
                ?? "flush_\(Int64(now.timeIntervalSince1970 * 1_000))"
        }
        return result
    }

    private func recordUploadFailure(_ failure: NativeOperationFailure) -> UploadFlushResult {
        lastUploadFailure = failure
        return UploadFlushResult(success: false, failure: failure)
    }

    private func resetUploadDiagnostics() {
        lastUploadBatchId = nil
        lastUploadAt = nil
        lastUploadAttemptAt = nil
        lastUploadFailure = nil
    }

    /// Native device-auth status, including the separate attestation provenance
    /// claim (`attested`, `unattested`, or `unknown`).
    public static var deviceAuthAvailable: Bool {
        let required = Set([
            "synheart_core_sdk_set_crypto_callbacks",
            "synheart_core_set_storage_callbacks",
            "synheart_core_sdk_register_device",
            "synheart_core_sdk_device_auth_status",
        ])
        return required.isDisjoint(with: CoreRuntimeBridge.symbolDiagnostics.missingOptionalSymbols)
    }

    public static var deviceAuthStatus: DeviceAuthStatus? {
        guard let json = shared.coreRuntime?.bridge?.deviceAuthStatus(),
              let map = shared.parseDict(json) else { return nil }
        return DeviceAuthStatus(runtimeMap: map)
    }

    /// Idempotently register the configured device through the native runtime.
    @discardableResult
    public static func ensureDeviceAuthRegistered() async -> DeviceRegistrationResult {
        await shared._ensureDeviceAuthRegistered()
    }

    @discardableResult
    public static func ensureDeviceAuthRegisteredOrThrow() async throws -> DeviceRegistrationResult {
        let result = await ensureDeviceAuthRegistered()
        if let failure = result.failure { throw failure }
        guard result.success else {
            throw NativeOperationFailure(code: "DEVICE_REGISTRATION_FAILED", reason: .unknown,
                                         message: "Device registration did not complete")
        }
        return result
    }

    /// Core v0.24 repair preserves the device key, identity, and sync membership.
    @discardableResult
    public static func reattestDeviceAuth() async throws -> DeviceRegistrationResult {
        guard let bridge = shared.coreRuntime?.bridge else { throw SynheartError.notInitialized }
        guard bridge.isDeviceReattestAvailable else {
            throw NativeOperationFailure(code: "DEVICE_REATTEST_UNSUPPORTED", reason: .unsupported,
                                         message: "Device re-attestation requires Core v0.24")
        }
        let result: Result<DeviceRegistrationResult, Error> = await bridge.performAsync { bridge in
            Result {
                let map = try DeviceIdentityResponse.decode(bridge.reattestDevice(), operation: "Re-attestation")
                let status = bridge.deviceAuthStatus().flatMap { shared.parseDict($0) }
                    .map(DeviceAuthStatus.init(runtimeMap:)) ?? DeviceAuthStatus(runtimeMap: map)
                guard status.isRegistered else {
                    throw NativeOperationFailure(code: "DEVICE_REATTEST_FAILED", reason: .unknown,
                                                 message: "Device is not registered after re-attestation")
                }
                return DeviceRegistrationResult(success: true, status: status)
            }
        }
        let registration = try result.get()
        shared.syncSubjectFromNative()
        _ = await ensureCloudConsentReady()
        return registration
    }

    /// Clear the installed native identity before the host clears its own login.
    /// Older runtimes retain the legacy local cleanup performed by logout().
    public static func logoutDeviceAuth() async throws {
        guard let bridge = shared.coreRuntime?.bridge else { throw SynheartError.notInitialized }
        if bridge.isDeviceLogoutAvailable {
            let result: Result<Void, Error> = await bridge.performAsync { bridge in
                Result { _ = try DeviceIdentityResponse.decode(bridge.logoutDevice(), operation: "Device logout") }
            }
            try result.get()
        }
        shared.currentTokenSubject = nil
        shared.nativeSubjectIdOverride = nil
    }

    private func _ensureDeviceAuthRegistered() async -> DeviceRegistrationResult {
        await _registerDevice(force: false)
    }

    /// Compatibility alias for identity-preserving repair. Never re-registers
    /// or rotates an installed identity, including on older runtimes.
    @discardableResult
    @available(*, deprecated, message: "Use reattestDeviceAuth(); registration is first-time setup only")
    public static func reregisterDeviceAuth() async -> DeviceRegistrationResult {
        do { return try await reattestDeviceAuth() }
        catch {
            let failure = (error as? NativeOperationFailure) ?? NativeOperationFailure(
                code: "DEVICE_REATTEST_FAILED", reason: .unknown, message: error.localizedDescription)
            return DeviceRegistrationResult(success: false, status: deviceAuthStatus ?? DeviceAuthStatus(status: "failed"), failure: failure)
        }
    }

    private func _registerDevice(force: Bool) async -> DeviceRegistrationResult {
        await deviceRegistrationGate.run { [weak self] in
            guard let self else {
                return DeviceRegistrationResult(
                    success: false,
                    status: DeviceAuthStatus(status: "unavailable"),
                    failure: NativeOperationFailure(
                        code: "SDK_DEALLOCATED",
                        reason: .unknown,
                        message: "The SDK instance was released during device registration"
                    )
                )
            }
            return await self._performDeviceRegistration(force: force)
        }
    }

    private func _performDeviceRegistration(force: Bool) async -> DeviceRegistrationResult {
        guard _synheartConfig?.deviceAuthConfig != nil,
              let bridge = coreRuntime?.bridge else {
            return DeviceRegistrationResult(success: false,
                status: DeviceAuthStatus(status: "not_configured"),
                failure: NativeOperationFailure(code: "DEVICE_AUTH_NOT_CONFIGURED",
                    reason: .misconfigured, message: "DeviceAuthConfig is required"))
        }
        let clientId = subjectId ?? ""
        let result = await bridge.performAsync { bridge -> DeviceRegistrationResult in
            do {
                let existing = bridge.deviceAuthStatus().flatMap { self.parseDict($0) }
                    .map(DeviceAuthStatus.init(runtimeMap:))
                if !force, let existing, existing.isRegistered,
                   existing.matchesSubject(bridge.runtimeSubjectId() ?? clientId) {
                    return DeviceRegistrationResult(success: true, status: existing)
                }
                guard !clientId.isEmpty else { throw SynheartError.invalidArgument("Subject is empty") }
                let map = try self._registerHandlingStoreUnavailable(
                    bridge, clientId: clientId, subject: bridge.runtimeSubjectId() ?? clientId)
                let status = bridge.deviceAuthStatus().flatMap { self.parseDict($0) }
                    .map(DeviceAuthStatus.init(runtimeMap:)) ?? DeviceAuthStatus(runtimeMap: map ?? [:])
                guard status.isRegistered else {
                    throw NativeOperationFailure(code: "DEVICE_REGISTRATION_FAILED", reason: .unknown,
                        message: "Device registration did not complete")
                }
                return DeviceRegistrationResult(success: true, status: status)
            } catch {
                let failure = (error as? NativeOperationFailure) ?? NativeOperationFailure(
                    code: "DEVICE_REGISTRATION_FAILED", reason: .unknown, message: error.localizedDescription)
                return DeviceRegistrationResult(success: false,
                    status: DeviceAuthStatus(status: "failed"), failure: failure)
            }
        }
        if result.success {
            syncSubjectFromNative()
            _ = await _ensureCloudConsentReady()
        }
        return result
    }

    // MARK: - Input capture

    /// Whether the SDK reports its in-app input capture to the runtime
    /// (runtime 0.42+). On by default; set before ``initialize`` to turn it
    /// off when the host captures input outside the app and reports it itself
    /// with ``setInputCapture(running:tsMs:)``. The reports decide rest only
    /// when ``HostDeclarations/inputObservable`` is `true`.
    nonisolated(unsafe) public static var reportsInputCapture = true

    private var inputCaptureGate: InputCaptureGate?
    private var inputCaptureObservers: [NSObjectProtocol] = []

    /// Report input capture running while the behaviour module collects with
    /// consent and the app is active. The interaction this SDK sees is the
    /// app's own, so outside it nothing is captured and the runtime must not
    /// read the person's quiet windows as input-free.
    private func _attachInputCaptureReporter() {
        guard inputCaptureGate == nil, let module = behaviorModule else { return }
        let gate = InputCaptureGate { [weak self] running in
            let ts = Int64(Date().timeIntervalSince1970 * 1000)
            let rc = self?.coreRuntime?.bridge?.setInputCapture(running: running, tsMs: ts)
            SynheartLogger.log("[Synheart] input capture \(running ? "running" : "stopped") (rc=\(rc.map(String.init) ?? "nil"))")
        }
        inputCaptureGate = gate
        module.onInputCaptureChanged = { gate.setTracking($0) }
        #if canImport(UIKit) && !os(watchOS)
        let center = NotificationCenter.default
        inputCaptureObservers = [
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
                gate.setForeground(true)
            },
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: nil) { _ in
                gate.setForeground(false)
            },
        ]
        // Initialized while already active, the first notification has passed.
        DispatchQueue.main.async {
            if UIApplication.shared.applicationState == .active { gate.setForeground(true) }
        }
        #else
        // No app lifecycle to gate on (macOS): the app's own capture runs
        // while the module does.
        gate.setForeground(true)
        #endif
    }

    private func _detachInputCaptureReporter() {
        inputCaptureObservers.forEach { NotificationCenter.default.removeObserver($0) }
        inputCaptureObservers = []
        behaviorModule?.onInputCaptureChanged = nil
        inputCaptureGate?.reset()
        inputCaptureGate = nil
    }

    /// Set when registration last failed with `STORAGE_UNAVAILABLE`, so the
    /// next attempt first tries to restore the stored identity.
    private var identityStoreWasUnavailable = false

    /// `sdk_register_device`, handling `STORAGE_UNAVAILABLE` (runtime 0.42.1+).
    ///
    /// That code means the Keychain did not answer (locked at boot, or waiting
    /// on a prompt), so the runtime cannot tell whether an identity is already
    /// stored. Registering anyway would mint a second device for the same
    /// install. The remedy is to wait, install the crypto callbacks again
    /// (which restores a stored identity), and register only if the device is
    /// still unregistered — twice, after 1 s and 3 s. Returns the registration
    /// map, or nil when the identity was restored instead. Runs on the
    /// runtime's work queue, so the waits block no UI.
    private func _registerHandlingStoreUnavailable(
        _ bridge: CoreRuntimeBridge, clientId: String, subject: String
    ) throws -> [String: Any]? {
        if identityStoreWasUnavailable {
            identityStoreWasUnavailable = false
            if bridge.setSdkCryptoCallbacks() == 0, _restoredRegistration(bridge, subject: subject) { return nil }
        }
        let waits: [TimeInterval] = [1, 3]
        var attempt = 0
        while true {
            do {
                return try DeviceIdentityResponse.decode(
                    bridge.registerDevice(clientId: clientId), operation: "Device registration")
            } catch let failure as NativeOperationFailure where failure.code == "STORAGE_UNAVAILABLE" {
                guard attempt < waits.count else {
                    identityStoreWasUnavailable = true
                    throw failure
                }
                SynheartLogger.log(
                    "[Synheart] Credential store unavailable during registration; "
                    + "retrying after \(Int(waits[attempt]))s."
                )
                Thread.sleep(forTimeInterval: waits[attempt])
                attempt += 1
                if bridge.setSdkCryptoCallbacks() == 0, _restoredRegistration(bridge, subject: subject) {
                    return nil
                }
            }
        }
    }

    /// Whether reinstalling the crypto callbacks restored a registration for
    /// `subject`.
    private func _restoredRegistration(_ bridge: CoreRuntimeBridge, subject: String) -> Bool {
        guard let status = bridge.deviceAuthStatus().flatMap({ parseDict($0) })
            .map(DeviceAuthStatus.init(runtimeMap:)) else { return false }
        return status.isRegistered && status.matchesSubject(subject)
    }

    // MARK: - Activation API

    /// Activate a feature. If all four authorities are satisfied
    /// (activation, consent, capability, session), the feature's module starts.
    public static func activate(_ feature: SynheartFeature) {
        shared._activationManager?.activate(feature)
        shared._reevaluateFeature(feature)
    }

    /// Deactivate a feature. Stops the feature's module if running.
    public static func deactivate(_ feature: SynheartFeature) {
        shared._activationManager?.deactivate(feature)
        shared._reevaluateFeature(feature)
    }

    /// Check whether a feature is currently activated by the developer.
    public static func isActivated(_ feature: SynheartFeature) -> Bool {
        shared._activationManager?.isActivated(feature) ?? false
    }

    /// Return the set of all currently activated features.
    public static func activatedFeatures() -> Set<SynheartFeature> {
        shared._activationManager?.activatedFeatures() ?? []
    }

    // MARK: - Initialization

    /**
     * Initialize Synheart Core SDK.
     *
     * Must be called before any other operations. Repeated calls after a
     * successful initialization are safe no-ops.
     *
     * Example:
     * ```swift
     * try await Synheart.initialize(config: SynheartConfig(
     *     appId: "com.example.app",
     *     subjectId: "anon_user_123",
     *     allowUnsignedCapabilities: true
     * ))
     * ```
     */
    public static func initialize(
        config: SynheartConfig? = nil,
        userId: String? = nil,
        autoStart: Bool = false
    ) async throws {
        if let config = config {
            try config.validate()
        }
        let resolvedUserId = userId ?? config?.subjectId ?? ""
        let appKey = config?.appId ?? "default"
        try await shared.initializationGate.run {
            try await shared._initialize(
                userId: resolvedUserId,
                config: config,
                appKey: appKey
            )
        }
        if autoStart {
            try await shared._startSession()
        }
    }

    private func _initialize(
        userId: String,
        config: SynheartConfig?,
        appKey: String
    ) async throws {
        guard !isConfigured else { return }

        do {
            try await _performInitialization(
                userId: userId,
                config: config,
                appKey: appKey
            )
        } catch {
            await _resetAfterInitializationFailure()
            throw error
        }
    }

    private func _performInitialization(
        userId: String,
        config: SynheartConfig?,
        appKey: String
    ) async throws {

        self.userId = userId
        let resolvedConfig = config ?? SynheartConfig()

        SynheartLogger.log("[Synheart] Initializing...")

        // Create the native runtime before accepting any legacy capability
        // token so signature verification can never be silently skipped.
        let dataDirectory = try RuntimeDataDirectory.prepare()

        // Version gate, run on the handle-free build info BEFORE
        // synheart_core_new, so an incompatible runtime never gets a handle (or
        // runs its init) at all. The C ABI is additive, so an old linked
        // library resolves fine and diverges silently; this is where it becomes
        // visible. A runtime that is not linked at all is reported by the shim
        // below (`runtimeIncompatible`).
        if CoreRuntimeBridge.symbolDiagnostics.runtimeEntrypointFound {
            guard CoreRuntimeBridge.exportsBuildInfo else {
                // The library links but lacks synheart_core_build_info, so
                // nothing else it exports can be trusted either.
                throw SynheartRuntimeError.unidentified(cause: "synheart_core_build_info not exported")
            }
            let compat = RuntimeCompat.check(buildInfo: CoreRuntimeBridge.handleFreeBuildInfo())
            runtimeCompatibility = compat
            SynheartLogger.log(compat.message)
            if !compat.isAcceptable {
                throw SynheartRuntimeError.incompatible(compat)
            }
        }

        self.coreRuntime = try SynheartCoreShim(
            config: resolvedConfig,
            dataDir: dataDirectory
        )
        let endpoints = ServiceEndpointResolver.resolve(resolvedConfig)

        if resolvedConfig.deviceAuthConfig != nil {
            SynheartAuth.shared.configure(baseUrl: endpoints.authBaseURL)
        }

        // Native consent persistence depends on host storage/crypto callbacks.
        // Install them before reading the authoritative consent snapshot.
        if let bridge = coreRuntime?.bridge {
            _configureNativeBridge(bridge, config: resolvedConfig, endpoints: endpoints)
        }

        capabilityModule = CapabilityModule(bridge: coreRuntime?.bridge)
        if resolvedConfig.deviceAuthConfig != nil {
            // Device-auth registrations and verified consent tokens are owned by
            // the native runtime. Defaults are provisional SDK-side gates until
            // that runtime authority is established.
            capabilityModule!.loadDefaults()
        } else if let token = resolvedConfig.legacyCapabilityToken,
           let secret = resolvedConfig.legacyCapabilitySecret {
            try capabilityModule!.loadVerifiedToken(token, secret: secret)
        } else if resolvedConfig.allowUnsignedCapabilities {
            SynheartLogger.log("[Synheart] WARNING: Running with unsigned default capabilities. Do not use in production.")
            capabilityModule!.loadDefaults()
        } else {
            throw SynheartError.capabilityTokenRequired
        }

        consentModule = ConsentModule(bridge: coreRuntime?.bridge)

        let capturedAppId = resolvedConfig.appId
        consentModule!.setDeviceSigner { method, path, bodyData in
            do {
                return try SynheartAuth.shared.signRequest(
                    appId: capturedAppId,
                    method: method,
                    path: path,
                    bodyBytes: bodyData
                ).dictionary
            } catch {
                SynheartLogger.log("[Synheart] Device signing unavailable for consent: \(error)")
                return [:]
            }
        }

        try moduleManager.registerModule(capabilityModule!)
        try moduleManager.registerModule(consentModule!)

        wearModule = WearModule(
            capabilities: capabilityModule!,
            consent: consentModule!
        )
        phoneModule = PhoneModule(
            capabilities: capabilityModule!,
            consent: consentModule!,
            motionCollector: CoreMotionCollector(
                updateInterval: resolvedConfig.resolvedEmitRawMotionSamples
                    ? CoreMotionCollector.rawSampleInterval
                    : CoreMotionCollector.defaultInterval
            ),
            runtimeSink: coreRuntime
        )
        behaviorModule = BehaviorModule(
            capabilities: capabilityModule!,
            consent: consentModule!,
            runtimeSink: coreRuntime,
            sessionIdProvider: { [weak self] in self?._currentSessionHandle?.sessionId }
        )
        // Republish every rich event the personal runtime receives, so a host
        // feeding a second instance (which has no collectors) can forward them.
        behaviorModule?.onRuntimeBehaviorEvent = { [weak self] event in
            self?.runtimeBehaviorEventSubject.send(event)
        }
        if Synheart.reportsInputCapture { _attachInputCaptureReporter() }

        try moduleManager.registerModule(wearModule!, dependsOn: ["capabilities", "consent"])
        try moduleManager.registerModule(phoneModule!, dependsOn: ["capabilities", "consent"])
        try moduleManager.registerModule(behaviorModule!, dependsOn: ["capabilities", "consent"])

        try await moduleManager.initializeAll()

        if let restored = await RuntimeWorkExecutor.run({
            ConsentRuntimeCoordinator.restore(from: self.coreRuntime!)
        }) {
            try await consentModule!.updateConsent(restored)
        }

        // The editable/current snapshot represents what was requested. Modules
        // and sessions consume the runtime's policy-intersected effective state.
        if let effective = _effectiveConsent() {
            try await consentModule!.updateConsent(effective.snapshot)
        }

        previousConsent = consentModule!.current()
        consentModule!.addListener { [weak self] newConsent in
            self?.handleConsentChange(newConsent)
        }

        let biosignalAdapter = WearModuleBiosignalAdapter(
            rawSamplePublisher: wearModule?.rawSamplePublisher ?? Empty<WearSample, Never>().eraseToAnyPublisher()
        )
        let behaviorAdapter: BehaviorModuleAdapter? = behaviorModule.map { BehaviorModuleAdapter(behaviorModule: $0) }
        sessionModule = SessionModule(
            biosignalProvider: biosignalAdapter,
            behaviorProvider: behaviorAdapter
        )

        hsiToSessionCancellable = hsiSubject
            .compactMap { $0 }
            .sink { [weak self] hsiJson in
                guard let self = self, self.sessionModule?.isActive == true else { return }
                if let data = hsiJson.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    self.sessionModule?.ingestHsiMetrics(parsed)
                }
            }

        _activationManager = ActivationManager()
        _activationManager!.activateFromConfig(resolvedConfig)

        _synheartConfig = resolvedConfig

        if let cr = coreRuntime, let bridge = cr.bridge {
            SynheartLogger.log("[Synheart] Core runtime bridge loaded")

            // Capture the canonical subject the runtime resolved (a device-auth
            // derive may have changed it) so SDK subject checks match native.
            syncSubjectFromNative()

            _installHSICallback(on: bridge)

            // Self-heal: if cloud upload is already in the effective state (e.g. a
            // persisted grant), re-ensure a token for the current subject. Best-effort.
            if let effJson = bridge.consentEffectiveState(),
               let eff = parseDict(effJson),
               (eff["cloud_upload"] as? Bool) == true {
                _ = await _ensureCloudConsentReady()
            }
        }

        isConfigured = true

        SynheartLogger.log("[Synheart] Initialization complete. Call startSession() to begin.")
    }

    private func _configureNativeBridge(
        _ bridge: CoreRuntimeBridge,
        config: SynheartConfig,
        endpoints: ServiceEndpoints
    ) {
        let storageRc = bridge.setStorageCallbacks()
        if storageRc != 0 {
            SynheartLogger.log("[Synheart] set_storage_callbacks rc=\(storageRc); state will not persist")
        }
        let cryptoRc = bridge.setSdkCryptoCallbacks()
        if cryptoRc != 0 {
            SynheartLogger.log("[Synheart] set_crypto_callbacks rc=\(cryptoRc); device auth unavailable")
        }
        if config.consentConfig != nil || config.cloudConfig != nil {
            _ = bridge.consentConfigureCloud(
                baseUrl: endpoints.consentBaseURL,
                appId: config.appId
            )
        }
    }

    private func _installHSICallback(on bridge: CoreRuntimeBridge) {
        bridge.setHsiCallback { [weak self] json in
            self?._deliverHsi(json: json)
        }
        SynheartLogger.log(
            bridge.isHsiBuffered
                ? "[Synheart] HSI delivery: buffered (ring \(CoreRuntimeBridge.hsiBufferCapacity), "
                    + "drain \(CoreRuntimeBridge.hsiDrainIntervalMs) ms)"
                : "[Synheart] HSI delivery: push callback — runtime predates 0.31.1 buffered "
                    + "delivery; the callback-lifetime exposure remains until the linked runtime is updated."
        )
    }

    /// Single delivery path for HSI documents, whether they arrive through the
    /// native callback or are drained explicitly by `tick` / `tickAll` /
    /// `flushPending`. Consent-gated and de-duplicated by `meta.ids.hsi_id`, so
    /// a window that reaches us on both paths is published once.
    private func _deliverHsi(json: String) {
        guard let consent = _effectiveConsent(),
              consent.biosignals || consent.behavior || consent.phoneContext else { return }
        guard hsiDeliveryDeduplicator.shouldDeliver(json: json) else { return }
        let typed = HSIState.fromJson(json, subjectId: subjectId ?? "")
        typedHsiSubject.send(typed)
        hsiSubject.send(json)
    }

    /// Split a `tick_all` / `flush_pending` JSON array into one document per
    /// window, deliver each, and return them. A malformed array is returned
    /// as a single element rather than dropped.
    private func _deliverHsiArray(_ arrayJson: String) -> [String] {
        guard let data = arrayJson.data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            if arrayJson.isEmpty { return [] }
            _deliverHsi(json: arrayJson)
            return [arrayJson]
        }
        var out: [String] = []
        for element in decoded {
            guard JSONSerialization.isValidJSONObject(element),
                  let d = try? JSONSerialization.data(withJSONObject: element),
                  let s = String(data: d, encoding: .utf8) else { continue }
            _deliverHsi(json: s)
            out.append(s)
        }
        return out
    }

    /// Clears every partially-created component so a failed initialization can
    /// be retried without duplicate module registrations or stale callbacks.
    private func _resetAfterInitializationFailure() async {
        await moduleManager.disposeAll()

        sessionModule?.dispose()
        sessionModule = nil
        sessionSubscription?.cancel()
        sessionSubscription = nil
        hsiToSessionCancellable?.cancel()
        hsiToSessionCancellable = nil
        cancellables.removeAll()

        coreRuntime?.bridge?.clearHsiCallback()
        coreRuntime = nil

        capabilityModule = nil
        consentModule = nil
        wearModule = nil
        phoneModule = nil
        behaviorModule = nil
        _activationManager = nil
        previousConsent = nil
        _synheartConfig = nil
        nativeSubjectIdOverride = nil
        currentTokenSubject = nil
        userId = nil
        hsiDeliveryDeduplicator.reset()
        hsiSubject.send(nil)
        typedHsiSubject.send(nil)
        isConfigured = false
        isRunning = false
        collectionModuleFailures = [:]
        resetUploadDiagnostics()
    }

    // MARK: - Session Lifecycle

    /**
     * Start a session -- activates permitted modules and begins signal collection.
     *
     * Must be called after initialize(). No data collection occurs until
     * this method is called.
     */
    public static func startSession() async throws {
        try await shared._startSession()
    }

    private func _startSession() async throws {
        guard isConfigured else {
            throw SynheartError.notInitialized
        }
        guard !isRunning else { return }
        guard let consent = _effectiveConsent() else {
            throw SynheartError.runtimeOperationFailed(
                "Native runtime did not provide an effective consent state"
            )
        }
        let collectionFeatures = SessionStartPolicy.operationalCollectionFeatures(
            consent: consent,
            activated: _activationManager?.activatedFeatures() ?? [],
            capabilityAllowed: { [weak self] feature in
                self?._isCapabilityAllowed(feature) ?? false
            }
        )
        guard !collectionFeatures.isEmpty else {
            throw SynheartError.consentRequired(
                "Activate at least one capable collection feature and grant its matching consent before starting a session"
            )
        }
        guard let cr = coreRuntime, cr.isAvailable else {
            throw SynheartError.notInitialized
        }
        let dependencyDiagnostics = CoreRuntimeBridge.dependencyDiagnostics
        guard dependencyDiagnostics.isCompatible else {
            throw SynheartError.runtimeDependencyMissing(
                dependencies: dependencyDiagnostics.missingRequiredDependencies
            )
        }

        SynheartLogger.log("[Synheart] Starting session...")
        _lastSessionStopReport = nil
        collectionModuleFailures = [:]
        hsiDeliveryDeduplicator.reset()
        hsiSubject.send(nil)
        typedHsiSubject.send(nil)

        guard let nativeHandle = cr.startSession() else {
            throw SynheartError.runtimeOperationFailed("Native session creation failed")
        }
        _currentSessionHandle = nativeHandle

        let sessionId = nativeHandle.sessionId
        let durationSec = 86400

        let config = SessionConfig(
            sessionId: sessionId,
            mode: .focus,
            durationSec: durationSec
        )

        do {
            if let module = sessionModule {
                let stream = module.startSession(config: config)
                sessionSubscription = stream
                    .sink(
                        receiveCompletion: { [weak self] _ in
                            guard let self = self else { return }
                            if self.isRunning {
                                Task { try? await self._stopSession() }
                                SynheartLogger.log("[Synheart] Main session ended (duration or stream closed)")
                            }
                        },
                        receiveValue: { _ in }
                    )
            }

            let requestedModuleIds = Set(collectionFeatures.map(moduleId))
            let report = try await moduleManager.startModulesResiliently(requestedModuleIds)
            collectionModuleFailures = report.failures.filter { requestedModuleIds.contains($0.key) }
            let runningCollectors = report.runningModuleIds.intersection(requestedModuleIds)
            guard !runningCollectors.isEmpty else {
                let detail = collectionModuleFailures
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key): \($0.value)" }
                    .joined(separator: "; ")
                throw SynheartError.runtimeOperationFailed(
                    detail.isEmpty
                        ? "No requested collection module became operational"
                        : "No requested collection module became operational (\(detail))"
                )
            }
            isRunning = true
            if !collectionModuleFailures.isEmpty {
                SynheartLogger.log("[Synheart] Session started with degraded collectors: \(collectionModuleFailures)")
            }
            SynheartLogger.log("[Synheart] Session started")
        } catch {
            try await _handleFailedSessionStart(error, runtime: cr)
        }
    }

    /**
     * Stop the current session -- halts module streaming and clears ephemeral buffers.
     *
     * Modules remain initialized and can be restarted with startSession().
     */
    public static func stopSession() async throws {
        try await shared._stopSession()
    }

    private func _stopSession(using runtimeOverride: NativeSessionStopping? = nil) async throws {
        _lastSessionStopPhase = "request_received"

        let stateRuntime = runtimeOverride ?? coreRuntime
        let nativeRunning = stateRuntime?.isRunning ?? false
        let nativeSession = stateRuntime?.currentSession
        guard isRunning || nativeRunning || _currentSessionHandle != nil || nativeSession != nil else {
            _lastSessionStopPhase = "ignored_no_active_session"
            return
        }

        SynheartLogger.log("[Synheart] Stopping session...")

        let stoppedSessionHandle = _currentSessionHandle ?? nativeSession
        let nativeStopper: NativeSessionStopping?
        if let runtimeOverride {
            nativeStopper = runtimeOverride
        } else if let cr = coreRuntime, cr.isAvailable {
            nativeStopper = cr
        } else {
            nativeStopper = nil
        }

        var nativeResolution: SessionStopResolution?
        if let nativeStopper {
            // The native runtime owns the authoritative engine, artifact
            // pipeline, and session catalog. Stop it before awaiting any Swift
            // collector teardown so a slow or suspended module can never
            // prevent the catalog from closing. The state-safe v2 runtime
            // guarantees collection is off before it attempts fallible
            // finalization, and the coordinator invokes native abort when
            // repair is required.
            _lastSessionStopPhase = "native_stop_started"
            nativeResolution = await RuntimeWorkExecutor.run {
                SessionStopCoordinator.stop(nativeStopper)
            }
            _lastSessionStopPhase = "native_stop_returned"
        }

        if let resolution = nativeResolution {
            _lastSessionStopReport = resolution.effectiveReport
            if !resolution.mayClearLocalState {
                _lastSessionStopPhase = "native_shutdown_failed"
                throw SynheartError.runtimeOperationFailed(
                    "Native session shutdown failed (\(nativeShutdownFailureDescription(resolution))). "
                        + "The active session was preserved so shutdown can be retried."
                )
            }

            // Only publish a stopped local state after the native coordinator
            // proves that collection is off. A failed stop/abort must retain
            // the handle and collectors so callers can see and retry the
            // still-active session.
            _lastSessionStopPhase = "local_teardown_started"
            await _finishLocalSessionStop()
            _lastSessionStopPhase = "local_teardown_returned"

            let warnings = (resolution.stopReport.failures
                + (resolution.abortReport?.failures ?? []))
                .map { "\($0.stage): \($0.error)" }
                .joined(separator: "; ")
            if !warnings.isEmpty {
                SynheartLogger.log("[Synheart] Session stopped with native warnings: \(warnings)")
            }

            if let piConfig = _synheartConfig?.labIngestConfig,
               piConfig.autoIngest,
               resolution.stopReport.finalized,
               resolution.effectiveReport.catalogClosed,
               let handle = stoppedSessionHandle {
                await _autoIngestSession(handle)
            }
            SynheartLogger.log("[Synheart] Session stopped (\(resolution.effectiveReport.status))")
            _lastSessionStopPhase = "completed_\(resolution.effectiveReport.status)"
            return
        }

        _lastSessionStopPhase = "local_teardown_started"
        await _finishLocalSessionStop()
        _lastSessionStopPhase = "local_teardown_returned"

        if let piConfig = _synheartConfig?.labIngestConfig,
           piConfig.autoIngest,
           let handle = stoppedSessionHandle {
            await _autoIngestSession(handle)
        }
        SynheartLogger.log("[Synheart] Session stopped")
        _lastSessionStopPhase = "completed_without_native_runtime"
    }

    private func _handleFailedSessionStart(
        _ startupError: Error,
        runtime: NativeSessionStopping
    ) async throws -> Never {
        // A failed facade startup can still leave a native session alive.
        // Stop partial Swift collectors first, then use the same native
        // stop/abort coordinator as the public stop path.
        if let activeId = sessionModule?.currentSessionId {
            sessionModule?.stopSession(sessionId: activeId)
        }
        sessionSubscription?.cancel()
        sessionSubscription = nil
        await moduleManager.stopAll()

        _lastSessionStopPhase = "startup_rollback_native_stop_started"
        let resolution = await RuntimeWorkExecutor.run {
            SessionStopCoordinator.stop(runtime)
        }
        _lastSessionStopReport = resolution.effectiveReport
        _lastSessionStopPhase = "startup_rollback_native_stop_returned"

        guard resolution.mayClearLocalState else {
            // Native ownership is unresolved. Preserve the handle and report
            // the session as active even though partial Swift collectors were
            // stopped, allowing stopSession() to retry native shutdown.
            isRunning = true
            _lastSessionStopPhase = "startup_rollback_native_shutdown_failed"
            throw SynheartError.runtimeOperationFailed(
                "Session startup failed (\(startupError.localizedDescription)); "
                    + "native rollback also failed (\(nativeShutdownFailureDescription(resolution))). "
                    + "The native session remains active and stopSession() must be retried."
            )
        }

        _currentSessionHandle = nil
        isRunning = false
        collectionModuleFailures = [:]
        _reevaluateAllFeatures()
        _lastSessionStopPhase = "startup_rollback_completed"
        throw startupError
    }

    private func nativeShutdownFailureDescription(_ resolution: SessionStopResolution) -> String {
        var parts = ["stop=\(resolution.stopReport.status)"]
        if let abortReport = resolution.abortReport {
            parts.append("abort=\(abortReport.status)")
        }
        let failures = (resolution.stopReport.failures
            + (resolution.abortReport?.failures ?? []))
            .map { "\($0.stage): \($0.error)" }
        parts.append(contentsOf: failures)
        return parts.joined(separator: "; ")
    }

    private func _finishLocalSessionStop() async {
        isRunning = false
        collectionModuleFailures = [:]

        if let activeId = sessionModule?.currentSessionId {
            sessionModule?.stopSession(sessionId: activeId)
        }
        sessionSubscription?.cancel()
        sessionSubscription = nil

        _currentSessionHandle = nil

        await moduleManager.stopAll()
        _reevaluateAllFeatures()
    }

    private func _autoIngestSession(_: SessionHandle) async {
        _ = await _flushUploads(requireConsent: true)
    }

    // Internal facade hooks keep failure-path tests at the public state
    // boundary without exposing test controls as SDK API.
    static func _setSessionStateForTesting(handle: SessionHandle?, running: Bool) {
        shared._currentSessionHandle = handle
        shared.isRunning = running
        shared._lastSessionStopReport = nil
        shared._lastSessionStopPhase = "idle"
    }

    static func _resetSessionStateForTesting() {
        shared._currentSessionHandle = nil
        shared.isRunning = false
        shared._lastSessionStopReport = nil
        shared._lastSessionStopPhase = "idle"
        shared.collectionModuleFailures = [:]
    }

    static func _stopSessionForTesting(using runtime: NativeSessionStopping) async throws {
        try await shared._stopSession(using: runtime)
    }

    static func _failSessionStartForTesting(
        _ error: Error,
        runtime: NativeSessionStopping
    ) async throws {
        try await shared._handleFailedSessionStart(error, runtime: runtime)
    }

    // MARK: - Session Module Access

    /// Stream of typed session events from the active session.
    public static var onSessionEvent: AnyPublisher<SessionEvent, Never> {
        shared.sessionModule?.events ?? Empty<SessionEvent, Never>().eraseToAnyPublisher()
    }

    /// Get the status of the current session from the session engine.
    public static func getSessionStatus() -> [String: Any]? {
        shared.sessionModule?.getStatus()
    }

    // MARK: - Consent API

    /// Check if user has granted a specific consent.
    ///
    /// - Parameter consentType: One of `"biosignals"`, `"behavior"`,
    ///   `"phoneContext"`, `"cloudUpload"`. Unknown values return `false`.
    public static func hasConsent(_ consentType: String) async -> Bool {
        await shared._hasConsent(consentType)
    }

    private func _hasConsent(_ consentType: String) async -> Bool {
        guard let type = nativeConsentType(for: consentType),
              let runtime = coreRuntime,
              runtime.isAvailable else { return false }
        return runtime.hasConsent(type.rawValue)
    }

    /// Grant consent for a specific data type.
    ///
    /// - Parameter consentType: One of `"biosignals"`, `"behavior"`,
    ///   `"phoneContext"`, `"cloudUpload"`, `"syni"`. Unknown values are
    ///   silently ignored.
    /// - Throws: `SynheartError.notInitialized` if the consent module
    ///   hasn't been initialized.
    public static func grantConsent(_ consentType: String) async throws {
        try await shared._grantConsent(consentType)
    }

    private func _grantConsent(_ consentType: String) async throws {
        guard let consentModule = consentModule else {
            throw SynheartError.notInitialized
        }
        guard nativeConsentType(for: consentType) != nil else { return }
        guard let coreRuntime, coreRuntime.isAvailable else {
            throw SynheartError.notInitialized
        }

        let current = consentModule.current()
        let updated: ConsentSnapshot

        switch consentType {
        case "biosignals":  updated = current.copyWith(biosignals: true)
        case "behavior":    updated = current.copyWith(behavior: true)
        case "phoneContext": updated = current.copyWith(phoneContext: true)
        case "cloudUpload": updated = current.copyWith(cloudUpload: true)
        case "syni":        updated = current.copyWith(syni: true)
        default:            updated = current
        }

        if let error = await RuntimeWorkExecutor.run({
            ConsentRuntimeCoordinator.apply(updated, replacing: current, through: coreRuntime)
        }) {
            throw error
        }
        try await _refreshEffectiveConsent()

        // Granting cloud upload should immediately mint a consent token for the
        // current subject so pending data can flush. Best-effort.
        if consentType == "cloudUpload" {
            _ = await _ensureCloudConsentReady()
            try await _refreshEffectiveConsent()
        }
    }

    /// Revoke consent for a specific data type. Any modules gated on this
    /// consent are stopped and queued data discarded per retention policy.
    ///
    /// - Parameter consentType: One of `"biosignals"`, `"behavior"`,
    ///   `"phoneContext"`, `"cloudUpload"`, `"syni"`. Unknown values are
    ///   silently ignored.
    /// - Throws: `SynheartError.notInitialized` if the consent module
    ///   hasn't been initialized.
    public static func revokeConsent(_ consentType: String) async throws {
        try await shared._revokeConsent(consentType)
    }

    private func _revokeConsent(_ consentType: String) async throws {
        guard let consentModule = consentModule else {
            throw SynheartError.notInitialized
        }
        guard nativeConsentType(for: consentType) != nil else { return }
        guard let coreRuntime, coreRuntime.isAvailable else {
            throw SynheartError.notInitialized
        }

        let current = consentModule.current()
        let updated: ConsentSnapshot

        switch consentType {
        case "biosignals":  updated = current.copyWith(biosignals: false)
        case "behavior":    updated = current.copyWith(behavior: false)
        case "phoneContext": updated = current.copyWith(phoneContext: false)
        case "cloudUpload": updated = current.copyWith(cloudUpload: false)
        case "syni":        updated = current.copyWith(syni: false)
        default:            updated = current
        }

        if let error = await RuntimeWorkExecutor.run({
            ConsentRuntimeCoordinator.apply(updated, replacing: current, through: coreRuntime)
        }) {
            throw error
        }
        try await _refreshEffectiveConsent()
    }

    private func nativeConsentType(for publicName: String) -> ConsentType? {
        switch publicName {
        case "biosignals": return .biosignals
        case "behavior": return .behavior
        case "phoneContext": return .phoneContext
        case "cloudUpload": return .cloudUpload
        case "syni": return .syni
        default: return nil
        }
    }

    // MARK: - Cloud Consent Token

    /// The subject id this SDK instance is configured for — the value uploads
    /// are attributed under and the consent token is minted for. Nil when not
    /// configured.
    public static var subjectId: String? { shared.subjectId }

    /// Ensure a cloud consent token exists for the current subject so pending
    /// data can upload. Short-circuits when a valid, subject-matched token is
    /// already granted; otherwise reissues it by submitting the current consent
    /// form with cloud upload enabled. Returns true when a usable token is in
    /// place. Safe to call repeatedly; never throws.
    @discardableResult
    public static func ensureCloudConsentReady() async -> Bool {
        await shared._ensureCloudConsentReady()
    }

    private func _ensureCloudConsentReady() async -> Bool {
        guard let bridge = coreRuntime?.bridge else { return false }

        // Cloud upload must be requested in the effective (token-authoritative)
        // state before there is anything to mint a token for.
        guard let effJson = bridge.consentEffectiveState(),
              let eff = parseDict(effJson),
              (eff["cloud_upload"] as? Bool) == true else {
            return false
        }

        // Short-circuit when a usable, subject-matched token is already in place.
        let status = bridge.consentStatus().flatMap { parseDict($0)?["status"] as? String }
        let needsRefresh = bridge.consentNeedsTokenRefresh()
        if CloudConsentLogic.isReadyWithoutReissue(
            status: status,
            needsRefresh: needsRefresh,
            subjectStale: consentTokenSubjectStale()
        ) {
            return true
        }

        let subject = subjectId

        // The runtime can only mint once the device is registered (device-signed).
        // Register on first use; idempotent — skip when already registered.
        let authStatus = bridge.deviceAuthStatus().flatMap { parseDict($0)?["status"] as? String }
        if authStatus != "registered", let clientId = subject, !clientId.isEmpty {
            let reg = bridge.registerDevice(clientId: clientId).flatMap { parseDict($0) }
            let deviceId = reg?["device_id"] as? String
            if reg?["error"] is String || deviceId == nil {
                SynheartLogger.log("[Synheart] device registration failed: \(reg?["error"] as? String ?? "no device_id")")
                return false
            }
        }

        // Reissue: fetch the editable form, opt into cloud upload, resubmit.
        guard let formJson = bridge.consentEditableForm(),
              var form = parseDict(formJson) else { return false }
        form["allow_cloud"] = true
        guard let formData = try? JSONSerialization.data(withJSONObject: form),
              let formStr = String(data: formData, encoding: .utf8) else { return false }

        guard let resultJson = bridge.consentSubmitForm(
            deviceId: _synheartConfig?.deviceId,
            platform: "ios",
            userId: subject,
            formJson: formStr
        ), let result = parseDict(resultJson) else { return false }

        if let err = result["error"] as? String {
            SynheartLogger.log("[Synheart] cloud consent submit failed: \(err)")
            return false
        }
        let synced = (result["synced"] as? Bool) ?? false
        let hasToken = result["token"] is [String: Any]
        guard CloudConsentLogic.submitIssuedToken(synced: synced, hasToken: hasToken) else {
            SynheartLogger.log("[Synheart] cloud consent not synced; token not issued")
            return false
        }
        // The token is minted under the `user_id` we submitted, so its subject
        // is `subject`. Record it to detect staleness after a future re-key.
        currentTokenSubject = subject

        let newStatus = bridge.consentStatus().flatMap { parseDict($0)?["status"] as? String }
        return newStatus?.lowercased() == "granted"
    }

    /// True when the issued cloud consent token was minted for a DIFFERENT
    /// subject than the current one (e.g. after an account re-key). Conservative:
    /// false when there's no token or the subject is unknown.
    public static func consentTokenSubjectStale() -> Bool {
        shared.consentTokenSubjectStale()
    }

    func consentTokenSubjectStale() -> Bool {
        CloudConsentLogic.isTokenSubjectStale(tokenUserId: currentTokenSubject, currentSubject: subjectId)
    }

    /// Rebind the runtime subject id when the signed-in identity changes, then
    /// re-mint cloud consent for the new subject if needed — without a full
    /// dispose/reinit. Prefer this over re-initializing the SDK on sign-in.
    ///
    /// The native runtime atomically re-points consent (`cached_subject_id` +
    /// token slot) and the cloud connector; this syncs the SDK subject and runs
    /// the self-heal so a stale token is reissued before the next upload. Returns
    /// true when the rebind was applied (false on a runtime that lacks the symbol).
    @discardableResult
    public static func rebindSubjectId(_ subjectId: String) async -> Bool {
        await shared._rebindSubjectId(subjectId)
    }

    private func _rebindSubjectId(_ subjectId: String) async -> Bool {
        guard let bridge = coreRuntime?.bridge else { return false }
        let trimmed = subjectId.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return false }
        let rc = bridge.rebindSubjectId(trimmed)
        if rc < 0 {
            SynheartLogger.log("[Synheart] rebindSubjectId failed (rc=\(rc))")
            return false
        }
        // Keep the SDK subject in lockstep with the native runtime.
        syncSubjectFromNative()
        // rc == 1 => re-mint required; rc == 0 => valid token already loaded.
        // Self-heal regardless: cheap no-op when ready, reissues otherwise.
        _ = await _ensureCloudConsentReady()
        return true
    }

    /// Get current HSI state (latest JSON frame).
    public static var currentState: String? {
        shared.hsiSubject.value
    }

    /// Get current consent snapshot.
    public static var currentConsent: ConsentSnapshot? {
        shared.consentModule?.current()
    }

    /// Runtime-owned editable consent form. Hosts should edit this value and
    /// submit it with ``submitConsentForm(_:deviceId:platform:userId:)``.
    public static var editableConsentForm: ConsentForm? {
        guard let json = shared.coreRuntime?.bridge?.consentEditableForm(),
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ConsentForm.self, from: data)
    }

    /// Consent state currently enforced by the native runtime after local
    /// choices, app policy, and any cloud token are reconciled.
    public static var effectiveConsent: ConsentEffectiveState? {
        shared._effectiveConsent()
    }

    private func _effectiveConsent() -> ConsentEffectiveState? {
        guard let json = coreRuntime?.bridge?.consentEffectiveState(),
              let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ConsentEffectiveState.self, from: data)
    }

    private func _refreshEffectiveConsent() async throws {
        guard let consentModule else { throw SynheartError.notInitialized }
        guard let effective = _effectiveConsent() else {
            try await consentModule.updateConsent(.none())
            throw SynheartError.runtimeOperationFailed(
                "Native runtime did not provide an effective consent state"
            )
        }
        try await consentModule.updateConsent(effective.snapshot)
    }

    /// Submit a category-level consent form using the native runtime's
    /// offline-first flow, then refresh the Swift consent snapshot from the
    /// runtime's effective state.
    @discardableResult
    public static func submitConsentForm(
        _ form: ConsentForm,
        deviceId: String? = nil,
        platform: String? = nil,
        userId: String? = nil
    ) async throws -> ConsentSubmissionResult {
        try await shared._submitConsentForm(
            form,
            deviceId: deviceId,
            platform: platform,
            userId: userId
        )
    }

    private func _submitConsentForm(
        _ form: ConsentForm,
        deviceId: String?,
        platform: String?,
        userId: String?
    ) async throws -> ConsentSubmissionResult {
        guard let bridge = coreRuntime?.bridge, consentModule != nil else {
            throw SynheartError.notInitialized
        }
        if form.allowCloud, _synheartConfig?.deviceAuthConfig != nil {
            let registration = await _ensureDeviceAuthRegistered()
            if !registration.success {
                SynheartLogger.log(
                    "[Synheart] Cloud consent saved locally; device registration is not ready: "
                        + (registration.failure?.message ?? registration.status.status)
                )
            }
        }
        let data = try JSONEncoder().encode(form)
        guard let formJSON = String(data: data, encoding: .utf8) else {
            throw SynheartError.invalidArgument("Consent form could not be encoded")
        }
        let configuredConsent = _synheartConfig?.consentConfig
        let resolvedDeviceId = deviceId ?? configuredConsent?.deviceId ?? _synheartConfig?.deviceId
        let resolvedPlatform = platform ?? configuredConsent?.platform ?? _synheartConfig?.platform ?? "ios"
        let resolvedUserId = userId ?? configuredConsent?.userId ?? subjectId

        guard let resultJSON = await RuntimeWorkExecutor.run({
            bridge.consentSubmitForm(
                deviceId: resolvedDeviceId,
                platform: resolvedPlatform,
                userId: resolvedUserId,
                formJson: formJSON
            )
        }) else {
            throw SynheartError.runtimeOperationFailed("Native consent submission returned no result")
        }
        let result = try ConsentSubmissionResult(json: resultJSON)
        if let error = result.error {
            throw SynheartError.runtimeOperationFailed("Native consent submission failed: \(error)")
        }
        try await _refreshEffectiveConsent()
        return result
    }

    /// Update consent.
    public static func updateConsent(_ consent: ConsentSnapshot) async throws {
        try await shared._updateConsent(consent)
    }

    private func _updateConsent(_ consent: ConsentSnapshot) async throws {
        guard let consentModule, let coreRuntime, coreRuntime.isAvailable else {
            throw SynheartError.notInitialized
        }
        let current = consentModule.current()
        if let error = await RuntimeWorkExecutor.run({
            ConsentRuntimeCoordinator.apply(consent, replacing: current, through: coreRuntime)
        }) {
            throw error
        }
        try await _refreshEffectiveConsent()
    }

    // MARK: - SRM API

    /// Get baseline summary from the native synheart-engine (if available).
    public static var runtimeBaselineSummary: String? {
        shared.coreRuntime?.bridge?.srmOverallStatus()
    }

    /// Get all native runtime baselines as JSON, or `nil`.
    public static var runtimeBaselinesJson: String? {
        shared.coreRuntime?.bridge?.baselinesJson()
    }

    /// Every personal baseline as one opaque base64 snapshot, or `nil`.
    ///
    /// The runtime seals the same snapshot to its own data directory at
    /// session end, after every reference refresh and every 15 minutes while
    /// windows close, and restores it at startup, so a host that keeps that
    /// directory needs neither this nor ``loadBaselineSnapshot(_:)``. Store the
    /// text as private health data; never parse it.
    public static func exportBaselineSnapshot() -> String? {
        // Without a pipeline the runtime has no baselines to export and returns
        // nil, which a host would persist as "nothing", silently.
        shared.coreRuntime?.bridge?.ensurePipeline()
        return shared.coreRuntime?.bridge?.exportBaselineSnapshot()
    }

    /// Restore a snapshot from ``exportBaselineSnapshot()``. `false` when the
    /// runtime refused it (damaged, from a newer build, or another subject's);
    /// the baselines are then left as they were. A snapshot from a runtime
    /// before 0.42 is always refused, and the baselines start cold once.
    @discardableResult
    public static func loadBaselineSnapshot(_ snapshotB64: String) -> Bool {
        // A host restores at startup, before any session has built the
        // pipeline; the load needs one. A no-op when one exists.
        shared.coreRuntime?.bridge?.ensurePipeline()
        return shared.coreRuntime?.bridge?.loadBaselineSnapshot(snapshotB64) ?? false
    }

    /// Write one night's or day's value of a daily `metric` into the personal
    /// baselines, for the person's local `date` under `provider`.
    ///
    /// `metric` is a ``DailyMetric`` name, and the value is in the unit the
    /// name ends with. A night belongs to the date the person woke on. Returns
    /// `0` stored, `1004` refused (unknown metric or a value that is not
    /// finite), `5002` outside the metric's bounds or of a stream the person
    /// has not permitted, `-1` without a runtime or when no pipeline could be
    /// built. Call ``srmRefreshWearableReference(asOf:)`` once after a batch.
    ///
    /// Builds the pipeline first when none is running: daily values arrive
    /// from health-store pulls and vendor syncs with no session open, and the
    /// runtime drops them (`-1`) without one.
    @discardableResult
    public static func srmPushWearableDaily(
        provider: String,
        metric: String,
        date: Date,
        value: Double,
        vendorSummary: Bool = true,
        timeZone: TimeZone = .current
    ) -> Int32 {
        let d = localDate(date, timeZone)
        shared.coreRuntime?.bridge?.ensurePipeline()
        return shared.coreRuntime?.bridge?.srmPushWearableDaily(
            provider: provider, metric: metric,
            year: d.year, month: d.month, day: d.day,
            value: value, vendorSummary: vendorSummary
        ) ?? -1
    }

    /// Rebuild the wearable reference from the daily values of the local dates
    /// before `asOf` (default: now), so no day is in its own baseline. Returns
    /// `0`, `1004`, `-1` (no pipeline), or `nil` without the call. Builds the
    /// pipeline first when none is running, as ``srmPushWearableDaily(provider:metric:date:value:vendorSummary:timeZone:)``
    /// does.
    @discardableResult
    public static func srmRefreshWearableReference(asOf: Date = Date(), timeZone: TimeZone = .current) -> Int32? {
        let d = localDate(asOf, timeZone)
        shared.coreRuntime?.bridge?.ensurePipeline()
        return shared.coreRuntime?.bridge?.srmRefreshWearableReference(year: d.year, month: d.month, day: d.day)
    }

    /// Declare what kind of day `date` is: `0` workday, `1` free day, `2`
    /// leave, `3` sick, `4` travel, `5` on-call.
    @discardableResult
    public static func srmSetDayType(_ date: Date, dayType: Int32, timeZone: TimeZone = .current) -> Int32? {
        let d = localDate(date, timeZone)
        return shared.coreRuntime?.bridge?.srmSetDayType(year: d.year, month: d.month, day: d.day, dayType: dayType)
    }

    /// Forget part of the personal baselines at the person's request, e.g.
    /// `{"scope":"everything"}`. `0` on success, `nil` without the call.
    @discardableResult
    public static func forgetBaselines(scopeJson: String) -> Int32? {
        shared.coreRuntime?.bridge?.srmForgetBaselines(scopeJson: scopeJson)
    }

    /// Baseline events queued since the last drain, as a JSON array.
    public static func drainBaselineEventsJson() -> String? {
        shared.coreRuntime?.bridge?.srmDrainEventsJson()
    }

    /// Whether this host feeds the baselines what they need, requirement by
    /// requirement, as JSON.
    public static func baselineRequirementsJson(nowMs: Int64? = nil) -> String? {
        let ts = nowMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        return shared.coreRuntime?.bridge?.baselineRequirementsJson(nowMs: ts)
    }

    /// The Recovery Score's personal baselines: overnight RMSSD and resting HR
    /// with the runtime's confidence in each. Read it after
    /// ``srmRefreshWearableReference(asOf:timeZone:)``. `nil` until both have a
    /// reference; pass `nil` on ``RecoveryScoreInput/baselines`` then. Its
    /// ``BaselineRefs/maturity`` is the Readiness input's `baselineMaturity`.
    public static func dailyBaselineRefs() -> BaselineRefs? {
        guard let json = shared.coreRuntime?.bridge?.dailyBaselineRefsJson(),
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return BaselineRefs.fromJson(obj)
    }

    /// The Sleep Score's personal baselines (midpoint, overnight HR, deep and
    /// REM minutes). Read it after
    /// ``srmRefreshWearableReference(asOf:timeZone:)`` and pass it on
    /// ``SleepScoreInput/baselines``; without it the score stays in cold start.
    public static func dailySleepBaselines() -> SleepBaselines? {
        guard let json = shared.coreRuntime?.bridge?.dailySleepBaselinesJson(),
              let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return SleepBaselines.fromJson(obj)
    }

    /// What the baselines know about the person, as JSON.
    public static func baselineProfileJson() -> String? {
        shared.coreRuntime?.bridge?.baselineProfileJson()
    }

    /// The person's daily rhythm as the baselines learned it, as JSON.
    public static func baselineRhythmJson() -> String? {
        shared.coreRuntime?.bridge?.baselineRhythmJson()
    }

    /// The per-window digest of one local date, as JSON.
    public static func baselineWindowDigestJson(_ date: Date, timeZone: TimeZone = .current) -> String? {
        let d = localDate(date, timeZone)
        return shared.coreRuntime?.bridge?.baselineWindowDigestJson(year: d.year, month: d.month, day: d.day)
    }

    /// Register an episode direction. Returns the registration JSON, or `nil`.
    public static func registerBaselineDirection(_ directionJson: String) -> String? {
        shared.coreRuntime?.bridge?.srmRegisterDirection(directionJson)
    }

    /// Mark the start of a deliberate rest block at `tsMs` (default now).
    @discardableResult
    public static func beginBaselineRestBlock(tsMs: Int64? = nil) -> Int32? {
        let ts = tsMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        return shared.coreRuntime?.bridge?.baselineBeginRestBlock(tsMs: ts)
    }

    /// The calendar date of `date` in `timeZone`.
    static func localDate(_ date: Date, _ timeZone: TimeZone) -> (year: Int, month: Int, day: Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return (c.year ?? 1970, c.month ?? 1, c.day ?? 1)
    }

    /// Result of the runtime gate run at initialisation: the linked runtime's
    /// ABI against ``RuntimeCompat/abiRange``, and its version against
    /// ``RuntimeCompat/minimum`` / ``RuntimeCompat/writtenAgainst``. `nil`
    /// before initialisation. When it is not acceptable ``initialize`` throws
    /// ``SynheartRuntimeError`` (kind `incompatible`) carrying the same
    /// message; between minimum and written-against it logs a warning once.
    public static var runtimeCompatibility: RuntimeCompatResult? { shared.runtimeCompatibility }
    private var runtimeCompatibility: RuntimeCompatResult?

    /// The structured error from the most recent runtime call that reported an
    /// outcome, or `nil` when that call succeeded: `code`, `message`,
    /// `retryable`, plus `ownerKind`, `recoveryKind`, `recoveryCall`, `reason`,
    /// `argument`, `hint`, `op`, `errorId` and `report`. Read it straight after
    /// the failing call. Requires a runtime with ABI 2.0
    /// (`synheart_core_last_error_json`); on older runtimes it stays `nil`.
    public static var lastNativeError: SynheartNativeError? { shared.coreRuntime?.bridge?.lastError }

    /// Get the native core runtime version, or `nil` if unavailable.
    ///
    /// Build metadata is authoritative. Diagnostics is retained as a fallback
    /// for older runtimes that exposed the version only in that payload.
    public static var runtimeVersion: String? {
        RuntimeVersionResolver.resolve(
            buildInfo: runtimeBuildInfo,
            diagnostics: shared.coreRuntime?.diagnostics()
        )
    }

    /// True when HSI frames are delivered by polling the runtime's ring buffer
    /// (runtime ≥ 0.31.1) rather than through a native callback. In buffered
    /// mode no function pointer crosses the FFI boundary, so no callback can
    /// dangle; see `CoreRuntimeBridge.setHsiCallback`. Tune the ring and
    /// cadence through `CoreRuntimeBridge.hsiBufferCapacity` /
    /// `CoreRuntimeBridge.hsiDrainIntervalMs` before ``initialize``.
    public static var isHsiDeliveryBuffered: Bool {
        shared.coreRuntime?.bridge?.isHsiBuffered ?? false
    }

    /// Frames evicted from the HSI ring since buffered delivery was
    /// initialised. `0` unless the host stopped draining for longer than the
    /// ring holds; log it beside your frame count for field visibility.
    public static var droppedHsiFrames: UInt64 {
        shared.coreRuntime?.bridge?.droppedHsiFrames() ?? 0
    }

    /// Exact native runtime build provenance when supported by the linked ABI.
    public static var runtimeBuildInfo: [String: Any]? {
        guard let json = shared.coreRuntime?.bridge?.buildInfo() else { return nil }
        return shared.parseDict(json)
    }

    // MARK: - Sensor Push

    /// Push an RR interval to the core runtime with its sensor provider label.
    public static func pushRr(
        tsMs: Int64,
        rrMs: Double,
        provider: String = "default_sensor"
    ) {
        shared.coreRuntime?.pushRr(tsMs: tsMs, rrMs: rrMs, provider: provider)
    }

    /// Push a heart rate sample to the core runtime. `provider` names the
    /// source; nil uses the runtime's default.
    public static func pushHr(tsMs: Int64, bpm: Double, provider: String? = nil) {
        shared.coreRuntime?.pushHr(tsMs: tsMs, bpm: bpm, provider: provider)
    }

    /// Push an accelerometer sample to the core runtime. `provider` names the
    /// source; nil uses the runtime's default.
    public static func pushAccel(tsMs: Int64, x: Double, y: Double, z: Double, provider: String? = nil) {
        shared.coreRuntime?.pushAccel(tsMs: tsMs, x: x, y: y, z: z, provider: provider)
    }

    /// Push a behavior event to the core runtime.
    public static func pushBehavior(tsMs: Int64, eventType: Int32, value: Double) {
        shared.coreRuntime?.pushBehavior(tsMs: tsMs, eventType: eventType, value: value)
    }

    /// Push sleep stages JSON to the core runtime.
    public static func pushSleepStages(json: String) {
        shared.coreRuntime?.pushSleepStages(json: json)
    }

    // MARK: - Consent Change Handling

    private func handleConsentChange(_ newConsent: ConsentSnapshot) {
        previousConsent = newConsent
        _reevaluateAllFeatures()
    }

    // MARK: - Feature Reevaluation

    private func _reevaluateFeature(_ feature: SynheartFeature) {
        let activated = _activationManager?.isActivated(feature) ?? false
        let hasConsent = _hasConsentForFeature(feature)
        let capabilityAllowed = _isCapabilityAllowed(feature)
        let isOperational = activated && hasConsent && capabilityAllowed && isRunning

        switch feature {
        case .wear:
            if isOperational && wearModule?.status != .running {
                Task { do { try await wearModule?.start() } catch { SynheartLogger.log("[Synheart] Failed to start wear module: \(error)") } }
            } else if !isOperational && wearModule?.status == .running {
                Task { do { try await wearModule?.stop() } catch { SynheartLogger.log("[Synheart] Failed to stop wear module: \(error)") } }
            }
        case .behavior:
            if isOperational && behaviorModule?.status != .running {
                Task { do { try await behaviorModule?.start() } catch { SynheartLogger.log("[Synheart] Failed to start behavior module: \(error)") } }
            } else if !isOperational && behaviorModule?.status == .running {
                Task { do { try await behaviorModule?.stop() } catch { SynheartLogger.log("[Synheart] Failed to stop behavior module: \(error)") } }
            }
        case .phoneContext:
            if isOperational && phoneModule?.status != .running {
                Task { do { try await phoneModule?.start() } catch { SynheartLogger.log("[Synheart] Failed to start phone module: \(error)") } }
            } else if !isOperational && phoneModule?.status == .running {
                Task { do { try await phoneModule?.stop() } catch { SynheartLogger.log("[Synheart] Failed to stop phone module: \(error)") } }
            }
        case .cloud, .synsync, .syni:
            break
        }
    }

    private func _reevaluateAllFeatures() {
        for feature in SynheartFeature.allCases {
            _reevaluateFeature(feature)
        }
    }

    private func _hasConsentForFeature(_ feature: SynheartFeature) -> Bool {
        guard let consent = _effectiveConsent() else { return false }
        switch feature.requiredConsent {
        case "biosignals":  return consent.allows(.biosignals)
        case "behavior":    return consent.allows(.behavior)
        case "phoneContext": return consent.allows(.phoneContext)
        case "cloudUpload": return consent.allows(.cloudUpload)
        case "syni":        return consent.allows(.syni)
        default:            return false
        }
    }

    func _isCapabilityAllowed(_ feature: SynheartFeature) -> Bool {
        guard _synheartConfig?.deviceRole.supportedFeatures.contains(feature) == true else {
            return false
        }
        guard let cap = capabilityModule else { return false }
        switch feature {
        case .wear:         return cap.capability(.wear) != .none
        case .behavior:     return cap.capability(.behavior) != .none
        case .phoneContext: return cap.capability(.phone) != .none
        case .cloud:        return cap.capability(.cloud) != .none
        case .synsync:      return cap.capability(.cloud) != .none
        case .syni:         return true
        }
    }

    private func moduleId(for feature: SynheartFeature) -> String {
        switch feature {
        case .wear: return "wear"
        case .behavior: return "behavior"
        case .phoneContext: return "phone"
        case .cloud: return "cloud"
        case .synsync: return "synsync"
        case .syni: return "syni"
        }
    }

    // MARK: - Stop & Dispose

    /// Stop Synheart Core SDK (stops session).
    public static func stop() async throws {
        try await shared._stopSession()
    }

    /// Dispose all resources.
    public static func dispose() async throws {
        try await shared._dispose()
    }

    private func _dispose() async throws {
        try await _stopSession()
        if let bridge = coreRuntime?.bridge {
            await bridge.performAsync { _ in () }
        }
        await moduleManager.disposeAll()

        sessionModule?.dispose()
        sessionModule = nil
        sessionSubscription?.cancel()
        sessionSubscription = nil
        hsiToSessionCancellable?.cancel()
        hsiToSessionCancellable = nil

        cancellables.removeAll()

        _currentSessionHandle = nil
        _synheartConfig = nil
        nativeSubjectIdOverride = nil
        currentTokenSubject = nil

        coreRuntime?.bridge?.clearHsiCallback()
        _detachInputCaptureReporter()
        coreRuntime = nil

        hsiDeliveryDeduplicator.reset()
        hsiSubject.send(nil)
        typedHsiSubject.send(nil)

        consentModule = nil
        capabilityModule = nil
        wearModule = nil
        phoneModule = nil
        behaviorModule = nil
        _activationManager = nil
        previousConsent = nil
        isConfigured = false
        isRunning = false
        collectionModuleFailures = [:]
        resetUploadDiagnostics()

        SynheartLogger.log("[Synheart] Disposed")
    }
}

// MARK: - Errors

public enum SynheartError: Error {
    case notInitialized
    case alreadyConfigured
    case runtimeIncompatible(missingSymbols: [String])
    /// The linked runtime reports a version below `RuntimeCompat.minimum`.
    /// No longer thrown: ``Synheart/initialize(userId:config:)`` reports an
    /// incompatible runtime as ``SynheartRuntimeError``. Kept so existing
    /// exhaustive switches compile.
    case runtimeVersionTooOld(version: String, minimum: String)
    case runtimeCreationFailed(message: String?)
    case runtimeDependencyMissing(dependencies: [String])
    case invalidArgument(String)
    case runtimeOperationFailed(String)
    case consentRequired(String)
    case notImplemented(String)
    case capabilityTokenRequired
}

extension SynheartError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "Synheart is not initialized"
        case .alreadyConfigured:
            return "Synheart is already configured"
        case let .runtimeIncompatible(missingSymbols):
            return "Native runtime is missing required symbols: \(missingSymbols.joined(separator: ", "))"
        case let .runtimeVersionTooOld(version, minimum):
            return "Native runtime \(version) is below the minimum \(minimum) these bindings support. Update the linked runtime with `synheart install runtime`."
        case let .runtimeCreationFailed(message):
            return message.map { "Native runtime initialization failed: \($0)" }
                ?? "Native runtime initialization failed"
        case let .runtimeDependencyMissing(dependencies):
            return "Native runtime dependency is missing: \(dependencies.joined(separator: ", ")). Link and force-load it in the host app before starting a session."
        case let .invalidArgument(message):
            return "Invalid argument: \(message)"
        case let .runtimeOperationFailed(message):
            return message
        case let .consentRequired(message):
            return message
        case let .notImplemented(message):
            return "Not implemented: \(message)"
        case .capabilityTokenRequired:
            return "A verified capability token or device authentication is required"
        }
    }
}
