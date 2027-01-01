# Synheart Core SDK — Swift

[![Version](https://img.shields.io/badge/version-0.9.0-blue.svg)](https://github.com/synheart-ai/synheart-core-swift)
[![Swift](https://img.shields.io/badge/Swift-5.9%2B-FA7343.svg)](https://swift.org)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)

> **Source-available.** This repository is open for reading, auditing, and
> filing issues. We do **not** accept pull requests — see
> [CONTRIBUTING.md](CONTRIBUTING.md) for the rationale and how to contribute
> via issues. Security reports go through [SECURITY.md](SECURITY.md).

iOS/macOS/watchOS platform SDK for Synheart. This is a thin wrapper around the Synheart runtime — a native binary that owns the on-device business logic and is loaded by this SDK at startup.

Human state inference is computed on-device by a deterministic signal-processing pipeline that runs inside the runtime. This SDK communicates with the runtime via `dlsym` / static linking (`libsynheart_core_runtime`).

This SDK handles platform-specific concerns only: sensor collection (HealthKit, WatchConnectivity), Secure Enclave key management, Keychain storage, Combine reactive streams, and SwiftUI integration.

## Architecture

```
Swift App
    |
synheart-core-swift (this SDK)
    |-- Wear/Phone/Behavior modules (platform sensor collection)
    |-- CoreRuntimeBridge (loads the runtime native binary)
    |
Synheart runtime native binary
    |-- HSI computation
    |-- Storage, Crypto, Sync, Auth, Consent, Capabilities
```

## Overview

The Synheart Core SDK consolidates all Synheart signal channels into one SDK:

- **Wear Module** → Biosignals (HR, HRV, sleep, motion)
- **Phone Module** → Motion + context signals
- **Behavior Module** → Digital interaction patterns
- **HSI Runtime** → Signal fusion + state computation (via the runtime native binary)
- **Consent Module** → User permission management
- **Capabilities Module** → Feature gating (core/extended/research)
- **Cloud Connector** → Secure HSI snapshot uploads

**Key principle:**
> One SDK, many modules, unified human-state model

## Architecture

### Core Principle

> **All inference is computed by synheart-engine.**
>
> **SDKs coordinate data collection and distribution.**

The Core SDK strictly separates:
- **Computation** — synheart-engine computes HSV
- **Collection** — Core SDK modules (Wear, Phone, Behavior, Consent, Capability)
- **Distribution** — HSI JSON export, cloud upload, raw HSV diagnostics

### Core Modules

1. **Capabilities Module** — Feature gating (core/extended/research)
2. **Consent Module** — User permission management
3. **Wear Module** — Biosignal collection from wearables
4. **Phone Module** — Device motion and context signals
5. **Behavior Module** — User-device interaction patterns
6. **HSI Runtime** — Signal fusion and state computation (via the runtime native binary)
7. **Cloud Connector** — Secure HSI snapshot uploads

### Optional Modules

These ship in the same target and are wired through the runtime, but only become useful once you've granted the relevant consent / capabilities. Each is a thin Swift facade around an existing FFI surface.

| Module | Purpose | Entry point |
|---|---|---|
| **Baselines** | Reactive snapshot of the user's wearable-baseline state — `AnyPublisher<BaselinesSnapshot, Never>` with `latestSleepScore` / `latestRecoveryScore` / `latestReadinessScore` / `reference` / 7-night recent-scores ring. | `Baselines.shared` |
| **Breathing** | 4-pillar breathing-compliance detector. RR samples from `pushRr` feed it automatically; module configures target BPM / population / window. | `BreathingModule(bridge:)` |
| **Syni** | Consent-gated facade around the [`SyniSwift`](https://github.com/synheart-ai/syni-swift) on-device agent SDK. Wraps `SyniAgent` install lifecycle + chat with a `consent.syni` check. | `SyniModule(consent:)` |
| **HealthKit backfill** | Cold-start SRM seeding from HealthKit sleep + overnight HR/HRV history. Pushes `sleep.duration_s` / `sleep.deep_min` / `sleep.rem_min` / `cardiac.overnight_sdnn_ms` / `cardiac.overnight_hr_bpm` / `cardiac.resting_hr_bpm` under each local wake date, provider `apple_health`. Resting HR is HealthKit's resting-heart-rate sample, or the mean HR asleep on a day without one. | `HealthKitRuntimeSink(reader:, bridge:)` |
| **Scoring models** | Typed input + result types for the runtime's Sleep / Recovery / Readiness scorers, plus a self-report `SleepQuestionnaireAnswers`. | `Models/{SleepScore,RecoveryScore,ReadinessScore,SleepQuestionnaire}.swift` |
| **Cloud upload models** | Typed `UploadRequest` / `UploadResponse` / `UploadErrorResponse` for the snapshot-upload protocol. Byte-equivalent JSON with the sibling platform SDKs. | `Modules/Cloud/UploadModels.swift` |

Examples:

```swift
// Baselines — react to every score / reference update
Baselines.shared.updates
    .sink { snap in
        if let s = snap.latestSleepScore { render(s.score) }
        if let r = snap.latestRecoveryScore { render(r.score) }
    }
    .store(in: &cancellables)

// Breathing — configure once, evaluate per UI frame
let breathing = BreathingModule(bridge: coreRuntime)
breathing.setTargetBpm(6.0)
breathing.setPopulation(.beginner)
switch breathing.evaluate() {
case let .compliant(metrics):
    showCompliant(metrics)
case let .notCompliant(_, reason):
    showCoaching(BreathingGuidanceCopy.copyFor(reason))
case let .insufficient(reason):
    showWarming(reason)
}

// HealthKit backfill — call on first launch after authorization
// (read access to sleep, heart rate, resting heart rate and HRV)
let reader = HealthKitHistoryReader() // from synheart-wear-swift
let sink = HealthKitRuntimeSink(reader: reader, bridge: coreRuntime)
let result = try await sink.backfill(daysBack: 365)
print("seeded \(result.daysIngested) days, \(result.dimensionsPushed) values")

// Syni — consent-gated agent
let syni = SyniModule(consent: consentModule)
try await syni.install(
    persona: try await SyniSpecPersona.load("focus.coach.v1"),
    model: SyniModels.qwen25_15bInstructQ4
)
let reply = try await syni.chat("how should I focus right now?")
```

### Data Flow

```
Wear, Phone, Behavior Modules (raw samples)
    ↓
CoreRuntimeBridge → runtime native binary
    ↓                       ↓
    ↓             session → state → HSI 1.3 JSON
    ↓                       ↓
    ←──── HSI JSON ←────────┘
    ↓
Synheart.onHSIUpdate (raw JSON) / Synheart.onStateUpdate (typed)
```

## Installation

### Swift Package Manager

Add Synheart Core SDK to your project using Swift Package Manager:

```swift
dependencies: [
    .package(url: "https://github.com/synheart-ai/synheart-core-swift", from: "0.9.0")
]
```

The SDK requires runtime 0.50.0 or newer on C ABI 4.x
(`RuntimeCompat.minimum`, `RuntimeCompat.requiredAbi`); older runtimes are
refused at initialization. Install the recommended release with
`synheart install runtime --version 0.51.0`.

The SDK validates the linked native runtime ABI during initialization. If a
required symbol is missing, initialization throws
`SynheartError.runtimeIncompatible(missingSymbols:)`; optional symbols remain
visible through `CoreRuntimeBridge.symbolDiagnostics` for support diagnostics.

The stable/lab iOS runtime also requires the host app to link and force-load
`onnxruntime-c`. The runnable example provides a CocoaPods integration that
does this automatically. `CoreRuntimeBridge.dependencyDiagnostics` exposes the
result, and `Synheart.startSession()` reports a missing dependency instead of
entering an unsafe native call. Edge runtimes are detected automatically and
do not require ONNX Runtime.

### Personal baselines on runtime 0.42+

- **The runtime persists them.** It seals every personal baseline to its own
  data directory and restores it at startup, so a host that keeps that
  directory needs no snapshot calls. `Synheart.exportBaselineSnapshot()` /
  `loadBaselineSnapshot(_:)` are for a host that persists elsewhere; the text
  is opaque base64, to be stored as private health data.
- **Daily values carry a date and a source.** Push them with
  `Synheart.srmPushWearableDaily(provider:metric:date:value:)`, using a
  `DailyMetric` name (the unit is in the name) and the local date the person
  woke on. Call `srmRefreshWearableReference()` once after a batch.
- **The daily scores read the runtime's baselines (runtime 0.45+).** After the
  refresh, `Synheart.dailySleepBaselines()` goes on `SleepScoreInput.baselines`
  with the night's `tonightMidpointH`, and `Synheart.dailyBaselineRefs()` on
  `RecoveryScoreInput.baselines`; its `maturity` is the Readiness input's
  `baselineMaturity`. Push `sleep.midpoint_h`, `sleep.deep_min`,
  `sleep.rem_min` and `cardiac.overnight_hr_bpm` each night so the Sleep Score
  leaves cold start.
- **Each day's score is uploaded as its own snapshot (runtime 0.50+).**
  `Synheart.attachSleepScore(_:wakeCalendarDate:)`,
  `attachRecoveryScore(_:)` and `attachReadinessScore(_:)` queue the score
  for upload under its local day, with no session or emitted frame needed.
  Pass the night's wake date (`Baselines.localEpochDay(wakeTime)`) with the
  sleep attach and on `ReadinessScoreInput.wakeCalendarDate`: a sleep score
  attached without it is counted but not uploaded. Frames no longer carry
  these scores; keep the returned results, or read the snapshots with
  `Synheart.drainDailySnapshots()` (runtime 0.51). After a background attach,
  call `Synheart.flushUploads()`.
- **The engine closes days itself.** There is no `rollDay`. Attach Strain
  before local midnight with `attachStrainScoreJson()`, or after it with
  `attachClosedDayStrain()`.
- **Rest needs known input.** The SDK declares `input_observable: false`
  unless you set `HostDeclarations.inputObservable`, so a still window can
  teach the resting heart rate and HRV on every host. Declare `true` when the
  behaviour feature runs: the SDK then reports its in-app capture while it
  collects and the app is active (`Synheart.reportsInputCapture`), and a host
  that captures input elsewhere reports it with `Synheart.setInputCapture`.

### Runnable iOS example

After installing its local runtime and running `pod install`, open
`ExampleApp/SynheartExample.xcworkspace`
to run the SwiftUI integration app. It demonstrates local-only initialization,
requested versus runtime-enforced consent, real collection counters, typed/raw
HSI 1.3 delivery, upload queue/device-auth state, storage, orphan repair, and
copyable runtime ABI diagnostics. The project references this
repository as a local Swift package, so local SDK changes are reflected
immediately.

See [`ExampleApp/README.md`](ExampleApp/README.md) for native-runtime linking,
the command-line build, and the temporary iOS deployment-target workaround for
`synheart-wear-swift` 0.4.1.

## Usage

### Basic Setup

The Core SDK publishes **HSI 1.3 JSON** as its public output. Apps subscribe via `Synheart.onHSIUpdate` (raw JSON) or `Synheart.onStateUpdate` (typed `HSIState`). There are no separate Focus / Emotion streams.

```swift
import SynheartCore
import Combine

// Initialize the Core SDK
try await Synheart.initialize(config: SynheartConfig(
    appId: "com.example.app",
    subjectId: "anon_user_123",
    allowUnsignedCapabilities: true  // Debug only; use DeviceAuthConfig in production
))

// Grant consent for biosignal collection
try await Synheart.grantConsent("biosignals")

// Declare which consented collector the app intends to run
Synheart.activate(.wear)

// Subscribe to HSI updates (core state representation)
var cancellables = Set<AnyCancellable>()

Synheart.onHSIUpdate
    .sink { hsiJson in
        print("HSI JSON: \(hsiJson)")
    }
    .store(in: &cancellables)

// Subscribe to typed state updates
Synheart.onStateUpdate
    .sink { state in
        print("State: \(state)")
    }
    .store(in: &cancellables)

// Start session — at least one activated collector must have matching consent
// and capability, and native runtime session creation must succeed.
try await Synheart.startSession()

// Later, stop when done
try await Synheart.stopSession()
try await Synheart.dispose()
```

### Module-Based Architecture

The SDK exposes individual modules for hosts that need finer-grained lifecycle control. Most apps use the `Synheart.initialize` entry point above and don't need to wire modules by hand.

```swift
import SynheartCore

let capabilities = CapabilityModule()
capabilities.loadDefaults() // Development-only modular setup

let consent = ConsentModule()

let wearModule = WearModule(capabilities: capabilities, consent: consent)
let phoneModule = PhoneModule(capabilities: capabilities, consent: consent)
let behaviorModule = BehaviorModule(capabilities: capabilities, consent: consent)

try await capabilities.initialize()
try await consent.initialize()
try await consent.grantAll()
try await wearModule.initialize()
try await phoneModule.initialize()
try await behaviorModule.initialize()

try await wearModule.start()
try await phoneModule.start()
try await behaviorModule.start()
```

### Accessing Current State

```swift
// currentState returns the latest raw HSI JSON frame (String?).
if let currentJson = Synheart.currentState {
    print("Latest HSI JSON: \(currentJson)")
}

// For typed access, use currentHSIState:
if let state = Synheart.currentHSIState {
    print("Current state: \(state)")
}
```


### Device identity lifecycle

With `DeviceAuthConfig` configured, register once and use re-attestation for
repair. Core v0.24 re-attestation preserves the installed device identity, key,
and sync membership. It does not repeat first-time registration.

```swift
let registration = try await Synheart.ensureDeviceAuthRegisteredOrThrow()
let repaired = try await Synheart.reattestDeviceAuth()

// Run before clearing your app's account credentials.
try await Synheart.logout()
```

Handle `NativeOperationFailure` to distinguish account mismatch
(`isAccountMismatch`), policy refusal, and retryable errors. Do not automatically
erase an identity or retry registration when an account mismatch is reported.

`reregisterDeviceAuth()` is a deprecated compatibility alias for re-attestation.
On older runtimes, repair reports unsupported rather than rotating identity.
`logout()` retains local cleanup on older runtimes; native identity removal and
sync-membership cleanup require Core v0.24. Independent instances expose
`reattestDevice()` and `logoutDevice()` with typed failures.

## Error Handling

The SDK uses Swift's native error handling with typed errors:

```swift
do {
    try await Synheart.initialize(config: SynheartConfig(
        appId: "com.example.app",
        subjectId: "user_123",
        allowUnsignedCapabilities: true
    ))
    try await Synheart.grantConsent("biosignals")
    Synheart.activate(.wear)
    try await Synheart.startSession()
} catch SynheartError.alreadyConfigured {
    print("SDK already initialized")
} catch SynheartError.capabilityTokenRequired {
    print("Configure device auth, or enable unsigned capabilities for Debug-only local use")
} catch SynheartError.notInitialized {
    print("Call initialize() first")
} catch {
    print("Unexpected error: \(error)")
}
```

### Error Types

| Error | When |
|-------|------|
| `SynheartError.notInitialized` | Method called before `initialize()` |
| `SynheartError.alreadyConfigured` | `initialize()` called twice |
| `SynheartError.capabilityTokenRequired` | No `deviceAuthConfig` or verified legacy token provided and `allowUnsignedCapabilities` is false |
| `SynheartError.notImplemented(String)` | Feature not yet available |


## Architecture Details

### Modular Architecture (`SynheartCore/Modules/`)

A module-based system for data collection and processing:

- **WearModule**: Collects biosignal features from wearables
- **PhoneModule**: Collects phone context features (motion, app switches, screen time)
- **BehaviorModule**: Extracts behavioral patterns (typing, scrolling, interactions)
- **CapabilityModule**: Handles feature flags and capability levels
- **ConsentModule**: Manages user consent for data collection

## Data Models

The runtime emits **HSI 1.3 JSON** as its public output. Apps subscribe via `Synheart.onHSIUpdate` (raw JSON) or `Synheart.onStateUpdate` (typed `HSIState`). Internal types (`Hsv` and friends) are not part of the public SDK API.

### Window Features (`SynheartCore/Modules/Interfaces/FeatureProviders.swift`)

For the modular architecture, features are collected in time windows:

- **WearWindowFeatures**: HR, HRV, motion, sleep stage, respiration
- **PhoneWindowFeatures**: Motion level, app switch rate, screen on ratio, notification rate
- **BehaviorWindowFeatures**: Typing cadence, scroll velocity, burstiness, distraction score, focus hints

## API Reference

The complete runtime-backed capability map—including sync spaces, typed
baselines and scores, privacy operations, vendor inputs, HSI history,
personalization, Syni, and independent instances—is documented in
[`CAPABILITIES.md`](CAPABILITIES.md).

### Synheart (Main Entry Point)

| Method | Description |
|--------|-------------|
| `initialize(config:userId:autoStart:)` | Initialize the SDK (must be called first) |
| `startSession()` | Start data collection |
| `stopSession()` | Stop data collection |
| `activate(_:)` | Enable a feature (wear, behavior, phoneContext, etc.) |
| `deactivate(_:)` | Disable a feature |
| `syncNow()` | Execute a sync cycle (push + pull) |
| `syncPairingStatus(token:)` | Whether a pairing code this device minted was redeemed; poll every 2–3 s while it is shown |
| `setSpaceSharing(_:)` | Turn HSI sharing with the other devices in the sync space on or off (`async throws -> Bool?`). Not remembered: call it at every launch once sync is set up. Throws `NativeOperationFailure` with the first unmet condition (`CONFIGURATION_MISSING`, `DEVICE_REGISTRATION_REQUIRED`, …) |
| `spaceSyncNow()` | Run the sharing exchange now instead of at its next minute (foreground, sync push); `false` when the runtime predates sharing |
| `spaceTimeline(from:to:origins:members:maxPoints:)` | Typed `SpaceTimeline`: one series per device in the space, bucketed by minute, half hour or day. Local database only, cheap on every redraw; a bucket with no windows is absent, not zero |
| `spaceInsights(span:utcOffsetMin:lastDay:experiments:weights:maxFacts:)` | Typed `SpaceInsights`: ranked facts (`SpaceInsightFact`) about a day, week, month or right now across the space's devices; `data` keeps the runtime's answer untouched. Runs off the caller's thread; throws `SpaceQueryError` for a query the runtime would refuse |
| `spaceTimelineBackfill(docs:replace:)` | Fold HSI documents the host kept (at most 1000 per call) into this device's timeline; returns `SpaceTimelineBackfillResult` (`folded`, `skipped`) |
| `enrolResearchStudy(accessCode:studyCode:)` | Asynchronously enrol using the device-signed credential |
| `validateResearchStudyCodes(accessCode:studyCode:)` | Asynchronously validate study codes without redeeming them |
| `withdrawResearchStudy()` | Asynchronously withdraw the current study enrolment |
| `requestStudyDataDeletion(dryRun:)` | Asynchronously preview or request study-data erasure |
| `grantConsent(_:)` | Grant consent for a data type |
| `revokeConsent(_:)` | Revoke consent for a data type |
| `hasConsent(_:)` | Check if consent is granted |
| `stop()` | Stop the session |
| `dispose()` | Release all resources |

### Properties

| Property | Type | Description |
|----------|------|-------------|
| `onHSIUpdate` | `AnyPublisher<String, Never>` | HSI JSON frames from synheart-engine |
| `onStateUpdate` | `AnyPublisher<HSIState, Never>` | Typed HSI state updates |
| `currentState` | `String?` | Latest HSI JSON frame |
| `currentHSIState` | `HSIState?` | Latest typed HSI state |
| `currentHSIPayload` | `[String: Any]?` | Latest HSI payload exactly as the runtime emitted it, decoded once per window and cached |
| `spaceSharingSupported` | `Bool` | The runtime has the space calls (0.47.0+) and the Secure Enclave key agreement is registered |
| `spaceInsightsSupported` | `Bool` | The runtime has `spaceInsights` and `spaceTimelineBackfill` (0.49.0+) |
| `isHsiDeliveryBuffered` | `Bool` | HSI is polled from the runtime's ring (runtime ≥ 0.31.1) instead of pushed through a callback |
| `runtimeCompatibility` | `RuntimeCompatResult?` | Runtime gate result: the linked runtime's ABI against `requiredAbi` (4.2, within `RuntimeCompat.abiRange` 4.x) and its version against `writtenAgainst` (0.51.0) and `minimum` (0.50.0); `initialize` throws `SynheartRuntimeError` (kind `.incompatible`, with `installCommand`) when it is not acceptable |
| `lastNativeError` | `SynheartNativeError?` | Structured error from the most recent runtime call (`code`, `message`, `retryable`, `ownerKind`, `recoveryKind`, `recoveryCall`, `reason`, `argument`, `hint`, `op`, `errorId`, `report`), or `nil` when it succeeded |
| `droppedHsiFrames` | `UInt64` | Frames the ring evicted since buffered delivery started |
| `currentConsent` | `ConsentSnapshot?` | Current consent state |
| `isInitialized` | `Bool` | Whether SDK is initialized |
| `isRunning` | `Bool` | Whether a session is active |

### Mobile-host runtime surface

The runtime does not advance its clock when samples are pushed. A host that
wants windows to close on time ticks it, once a second, for the whole session,
and drains any windows still held for the lateness budget when it backgrounds:

```swift
// Once a second while a session is running. Each closed window is also
// delivered through `Synheart.onHSIUpdate`.
Synheart.tickAll(nowMs: Int64(Date().timeIntervalSince1970 * 1000))

// On backgrounding / session end.
Synheart.flushPending(nowMs: nowMs)
```

Typed events replace the payload-less `pushBehavior(ts, code, value)`:

```swift
Synheart.pushBehaviorEvent(.appForeground(nowMs, app: "com.example.reader"))
Synheart.pushBehaviorEvent(.scroll(nowMs, velocity: 1.8, direction: .down))
Synheart.pushContextEvent(.keyboard(nowMs, .typingTap))
Synheart.setAccelPlacement(.pocket)          // re-declare as it changes
Synheart.declareRestWindow(tsMs: nowMs)      // once per rest window
```

Every one of these symbols is optional in the runtime. Check
`Synheart.mobileHostAbiSupport` before relying on a call; an absent symbol
makes the call a no-op (or `nil`) rather than an error.

Engine configuration that changes output is opt-in on `SynheartConfig`:
`windowMs`, `extraHeads` (kinematic heads, which also need a body-worn
`AccelPlacement`), `emitDiagnostics` (per-head evidence terms in
`meta.synheart.diagnostics`; validation builds only), `researchBaseline`
(single-visit baseline profile) and `hostDeclarations`.

## Project Structure

```
SynheartCore/
├── Config/                  # SynheartConfig, CloudConfig, etc.
├── CoreRuntime/             # Bridge to the runtime native binary
├── Models/                  # Internal data models (HSI 1.3 typed projection)
├── Modules/
│   ├── Base/               # Module base classes and manager
│   ├── Wear/               # Wearable data collection
│   ├── Phone/              # Phone context collection
│   ├── Behavior/            # Behavior event collection
│   ├── Capabilities/       # Feature flags and capabilities
│   ├── Consent/            # Consent management
│   ├── Cloud/              # Cloud connector
│   ├── SRM/                # Self-Reference Model (baseline persistence)
│   └── Interfaces/         # Module contracts and data types
└── Synheart.swift          # Public SDK facade / main entry point
```

## Platform Integration

### HealthKit (via synheart-wear-swift)

The Wear Module collects biosignals from HealthKit via synheart-wear-swift:

- Heart rate monitoring
- Heart rate variability (HRV)
- Respiratory rate
- Sleep stage detection
- Motion/activity data

### CoreMotion (via synheart-behavior-swift)

The Phone Module collects device motion via CoreMotion:

- Accelerometer data
- Gyroscope data
- Device motion (attitude, rotation rate)

### Behavior Tracking (via synheart-behavior-swift)

The Behavior Module captures user-device interaction patterns:

- Tap events
- Scroll gestures
- Typing/keystroke events

## Privacy & Security

- All processing is **on-device by default**
- **No raw biosignals** stored or transmitted
- **HSI stream is consent-gated** — `onHSIUpdate` only emits frames when `biosignals` consent is granted
- Cloud sync only for aggregated HSI (with consent)
- **SRM baseline persistence** — Learned baselines are encrypted and persisted to Keychain, restored automatically on next launch
- Consent management via `ConsentModule`
- Capability-based feature access control
- Non-medical use only

## Requirements

- iOS 16.0+ / macOS 13.0+ / watchOS 8.0+ / tvOS 15.0+
- Swift 5.9+

## Testing

### Running Tests

```bash
swift test
```

### Testing the Session Lifecycle

The production facade does not inject synthetic wearable data. Use this flow to
smoke-test initialization and the native session lifecycle; inject an explicit
`MockWearSourceHandler` only in module-level tests that need generated samples.

To test your integration without hardware:

```swift
// Initialize with default capabilities (no real token needed)
try await Synheart.initialize(config: SynheartConfig(
    appId: "com.example.test",
    subjectId: "test_user",
    allowUnsignedCapabilities: true
))

try await Synheart.grantConsent("biosignals")
Synheart.activate(.wear)

// Start a native session. Data flows only from explicitly configured sources.
try await Synheart.startSession()

// Subscribe and verify
Synheart.onHSIUpdate
    .sink { hsiJson in
        // Verify HSI JSON from synheart-engine
        print("HSI: \(hsiJson)")
    }
    .store(in: &cancellables)
```

## Edge ingest (watch → phone)

`EdgeIngest` is the canonical phone-side consumer of the Synheart **edge wire
contract** (watch → phone). It is the counterpart to the watch producer and
exists so apps stop re-implementing watch→phone ingest: parse, hash-verify
(`payload_hash_sha256`), HSI-version validate, dedupe by `artifact_id`,
and ACK all live here once. The core holds **no** `WatchConnectivity` import,
so it compiles and unit-tests on any platform (`swift test` runs on macOS). The
canonical message shapes are defined by the Synheart edge wire contract.

```swift
import Combine
import SynheartCore

// 1. Construct (optionally with a Delegate).
let ingest = EdgeIngest()

// 2. Observe the broadcast `events` publisher.
let cancellable = ingest.events.sink { event in
    switch event {
    case .hr(let s):        // …
    case .bio(let s):       // …
    case .artifact(let a):  render(a.payloadJson)  // verified + non-duplicate
    case .sessionEvent(let type, let body): break
    }
}

// 3. Feed decoded bodies in; then drain + send the artifact_ack.
let outcome = ingest.ingest(body)           // [String: Any] from the adapter
if let ack = ingest.drainAck() {            // { "command":"artifact_ack", … }
    session.sendMessage(ack, replyHandler: nil)  // → docs.synheart.ai/synheart-core/edge
}
```

**Three notification mechanisms — pick what fits.** `EdgeIngest` surfaces every
parsed body three ways, all firing in lock-step, so you wire only what you need:

- **`delegate` (`EdgeIngest.Delegate`)** — classic protocol callbacks
  (`edgeIngestDidReceiveHrSample`, `…DidAcceptArtifact`, etc.). Use when you have
  a single, long-lived owner object (e.g. a coordinator) that wants push
  callbacks. All methods are optional.
- **`events: AnyPublisher<EdgeEvent, Never>`** — a Combine publisher. Use for
  reactive/SwiftUI pipelines or when multiple subscribers need the stream.
- **`@discardableResult Outcome` return from `ingest(_:)`** — a synchronous,
  per-body result (`.artifactAccepted` / `.artifactDuplicate` /
  `.artifactHashMismatch` / `.artifactDeadLettered` / `.sessionEvent` /
  `.dropped(reason:)`). Use in the
  transport adapter or tests when you want to branch on the result of a single
  body without holding state.

Unsupported HSI versions and hash mismatches surface through the `Outcome`
return value (`.artifactHashMismatch`) and logging rather than separate hooks.

**Delivery hardening.** Because the watch outbox is delete-on-ACK, ingest is
hardened against two failure modes:

- **Duplicate re-ack.** A duplicate `artifact_id` (already accepted) is **not**
  re-surfaced — `ingest(_:)` returns `.artifactDuplicate(artifactId:)` — but it
  **is** re-queued for ACK. A lost ACK would otherwise make the watch resend
  forever; re-acking duplicates clears the outbox. The dedupe set is a bounded
  LRU (capacity `EdgeIngest.seenLruCapacity`), so memory stays flat.
- **Poison-pill dead-letter.** A deterministically-corrupt artifact whose
  `payload_hash_sha256` keeps mismatching is detected per `artifact_id`: after
  `EdgeIngest.poisonPillThreshold` (3) mismatches it is **dead-lettered** —
  `ingest(_:)` returns `.artifactDeadLettered(artifactId:)`, the optional
  delegate hook `edgeIngestDidDeadLetterArtifact(artifactId:expected:actual:attempts:)`
  fires, and the id is ack-to-discarded so it stops blocking the outbox. The
  first/normal mismatch still returns `.artifactHashMismatch` without acking.

**Opt-in transport adapter.** `EdgeIngestSessionAdapter` is a thin, opt-in
`WCSession` adapter that routes incoming bodies into an `EdgeIngest` core by the
body `type` and sends the produced `artifact_ack` back. Nothing in the SDK wires
it in by default.

## Local Development with `synheart local`

For offline SDK development and testing, use the **Synheart CLI** local platform server. It replicates the cloud consent and ingest APIs locally.

### Setup

1. Install the Synheart CLI:

```bash
# macOS / Linux
curl -fsSL https://synheart.sh/install | sh

# Windows (PowerShell)
iwr -useb https://synheart.sh/install.ps1 | iex
```

See [docs.synheart.ai/setup/install-cli](https://docs.synheart.ai/setup/install-cli) for details.

2. Start the local platform:

```bash
synheart local
```

This starts an HTTP server on `localhost:8083` with mock consent profiles, token issuance, and ingest endpoints.

### Connecting your iOS app

Point the SDK at the local server:

```swift
let config = SynheartConfig(
    appId: "your_app_id",
    subjectId: "user_123",
    allowUnsignedCapabilities: true,
    labIngestConfig: LabIngestConfig(
        baseUrl: "http://localhost:8083",  // Simulator can reach host localhost
        apiKey: "mock-dev-api-key-2026"
    )
)
```

For a physical device on the same network:

```swift
baseUrl: "http://192.168.1.100:8083"  // your machine's LAN IP
```

**Note:** For physical devices, add an App Transport Security exception in `Info.plist` to allow HTTP:

```xml
<key>NSAppTransportSecurity</key>
<dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
</dict>
```

### Available endpoints

| Method | Path | Description |
|--------|------|-------------|
| `GET` | `/api/v1/apps/{id}/consent-profiles` | Fetch consent profiles |
| `POST` | `/api/v1/sdk/consent-token` | Issue consent token |
| `POST` | `/api/v1/sdk/consent-revoke` | Revoke consent |
| `POST` | `/v1/ingest/hsi` | Ingest HSI snapshots |
| `POST` | `/v1/platform/session/ingest` | Ingest session data |
| `POST` | `/v1/platform/metadata/ingest` | Ingest metadata |
| `GET` | `/status` | Server status and stats |

### Default credentials

Production cloud ingest is device-signed and consent-gated. The `synheart local`
server ships development-only mock keys for offline iteration.

- **API Key:** `mock-dev-api-key-2026` (mock platform only)
- **Mock dev secret:** `mock-dev-hmac-secret-2026` (local testing only)

Ingested payloads are persisted as JSON files in the local server's data directory.

## 📄 License

Apache 2.0 License - see [LICENSE](LICENSE) for details.

Copyright 2025-2026 Synheart AI Inc.

## Author

Synheart AI Team

## Patent Pending Notice

This project is provided under an open-source license. Certain underlying systems, methods, and architectures described or implemented herein may be covered by one or more pending patent applications.

Nothing in this repository grants any license, express or implied, to any patents or patent applications, except as provided by the applicable open-source license.
