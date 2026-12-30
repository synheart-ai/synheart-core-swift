# Changelog

All notable changes to this package will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.9.0] - 2026-12-30

Requires runtime 0.50.0 or newer, as 0.8.0 does; written against 0.51.0.

### Added

- `CloudConfig.dataHostUrl`: an optional origin for data calls when a
  project's data lives in another region. Uploads (HSI, lab sessions, lab
  metadata) and HSI window reads go there; device registration, consent and
  platform calls stay on the main API origin. It reaches the runtime as
  `enterprise.cloud_url`, with trailing slashes trimmed. Leave it `nil` for a
  single-region project: the runtime config is then unchanged.

### Added — HSI sharing across a sync space (core-runtime 0.47.0)
- **`Synheart.spaceTimeline(from:to:origins:members:maxPoints:)`** returns a
  typed `SpaceTimeline`: one `SpaceTimelineSeries` per device in the sync
  space, bucketed by minute, half hour or day (the finest that fits
  `maxPoints`). It reads only the local database, so it is cheap on every
  chart redraw. A bucket with no windows is absent, not zero. Points are read
  by the names in the answer's `point` list, so a reordered or longer point
  keeps working.
- **`Synheart.setSpaceSharing(_:)`** turns sharing with the other devices on
  or off. The runtime doesn't remember it: call it at every launch once sync
  is set up. It throws `NativeOperationFailure` with the first unmet condition
  (`CONFIGURATION_MISSING`, `DEVICE_REGISTRATION_REQUIRED`, …). Runs off the
  caller's thread.
- **`Synheart.spaceSyncNow()`** runs the exchange now instead of at its next
  minute, for foreground and sync pushes.
- **`Synheart.spaceSharingSupported`** says whether this build can share:
  runtime 0.47.0 or later, and the key-agreement function registered.
- The SDK registers synheart-auth-swift's Secure Enclave
  `synheart_native_key_agreement` with
  `synheart_core_sdk_set_key_agreement_callback` right after the crypto
  callbacks, every time they are set
  (`CoreRuntimeBridge.setSdkCryptoCallbacks()`). On an older runtime only
  sharing is unavailable. `CoreRuntimeBridge.isKeyAgreementAttached` reports
  the outcome.

### Added — insights across a person's devices (core-runtime 0.49.0)
- **`Synheart.spaceInsights(span:utcOffsetMin:lastDay:experiments:weights:maxFacts:)`**
  returns a typed `SpaceInsights`: ranked facts about a day, week, month or
  right now, across the devices of the sync space, read from the local
  timeline. Each `SpaceInsightFact` carries the runtime's `kind`, `member`,
  `scope`, `band`, `z`, `direction`, `maturity`, `meaning`, `confidence`,
  `salience`, `evidence` and `detail`; the runtime ships no words, so the host
  words each fact itself. `shouldHedge` is true for a `beta` fact or a usual
  on fewer than seven days. `SpaceInsights.data` keeps the answer exactly as
  the runtime returned it, for a consumer that takes it untouched. Runs off
  the caller's thread.
- **`SpaceInsightsQuery`** builds the runtime query and throws
  `SpaceQueryError` for anything the runtime would refuse: an unknown span, a
  `now` query with a last day or experiments, an offset outside ±840, more
  than 16 experiments, a weight outside 0–2 (or NaN), `maxFacts` outside
  1–50.
- **`Synheart.spaceTimelineBackfill(docs:replace:)`** folds HSI documents the
  host kept into this device's timeline, so comparisons work from the first
  day. At most 1000 documents per call (`SpaceQueryError.tooManyDocs`);
  returns `SpaceTimelineBackfillResult` (`folded`, `skipped`). Runs off the
  caller's thread.
- **`Synheart.spaceInsightsSupported`** says whether the loaded runtime has
  both calls.

### Added
- **`Synheart.currentHSIPayload`**: the latest HSI payload exactly as the
  runtime emitted it, decoded once per window and cached, or `nil` before the
  first window. Pass it where the whole payload must go on untouched, such as
  an on-device agent's `hsi.current`.
- **`TypingSessionData`** gains `activeTypingSec`, `keysPerActiveMin`,
  `ikiMedianMs` and `holdMedianMs`, sent as `active_typing_sec`,
  `keys_per_active_min`, `iki_median_ms` and `hold_median_ms`. core-runtime
  already reads these from a typing event; without them a mobile host's
  `keyboard.press_per_active_min`, `keyboard.iki_median_ms` and
  `keyboard.hold_median_ms` baselines never receive a window and stay empty.
  Compute them as the engine does from raw keys: active time is the sum of
  inter-key gaps each capped at 2 s; keys per active minute is
  keys × 60 / active seconds; the IKI median is over gaps under 2 s, from 5
  such gaps up; the hold median is over holds of 10 ms to 2 s, from 5 up.
  All optional; unset fields are left out, as before.

### Changed
- **Requires `synheart-auth-swift` 0.1.5** (was 0.1.0), which exports the
  Secure Enclave key agreement space sharing uses.

## [0.8.0] - 2026-12-18

Requires runtime 0.50.0 or newer (C ABI 4.x); written against 0.51.0. Install
it with `synheart install runtime --version 0.51.0`.

### Changed — each day's score is uploaded as its own snapshot
- **The runtime minimum is 0.50.0 (it was 0.45.0).** From 0.50 the sleep,
  recovery and readiness attaches queue their score for upload at once, as a
  daily snapshot under its local day, and emitted frames no longer carry
  `sleep_score`, `recovery`, `readiness` or a closed day's `strain`. The upload
  queue and consent token are also kept per `app_id`, so an app that moves a
  person to another project never sends one project's queue with the other's
  credentials. 0.49 reports the same ABI, so the version decides. Install
  hints recommend 0.51.0.
- After a background attach, call `Synheart.flushUploads()` so the day's
  snapshot leaves before the process is suspended.
- `HSIAxes.sleep` is `nil` on these runtimes. Read the scores from the attach
  or compute result, or from `Synheart.drainDailySnapshots()`.

### Added
- **`Synheart.attachRecoveryScore(_:)` and `Synheart.attachReadinessScore(_:)`:
  recovery and readiness reach the cloud.** Each computes the score, as
  `computeRecoveryScore` / `computeReadinessScore` do, and queues it for upload
  as the daily snapshot of its day. Until now nothing queued them: the compute
  calls are stateless, and `attachRecoveryScoreToday` only feeds
  personalization. Check `attachRecoveryScoreAvailable` /
  `attachReadinessScoreAvailable`; a runtime built without the physiological
  feature set returns `nil`.
- `Synheart.attachSleepScore(_:wakeCalendarDate:)` takes the night's local wake
  date (days since 1970-01-01). Without it the runtime counts the night in the
  7-night median but never queues it for upload, so no sleep score left the
  device on runtime 0.50 or later. Its return codes are documented: `-1` when
  the SDK is not initialized or no pipeline could be built, `-2` for a result
  the runtime does not accept.
- `ReadinessScoreInput.wakeCalendarDate` names the day a Readiness Score is
  for. Without it the runtime files the score under today.
- `Synheart.drainDailySnapshots()` returns every daily snapshot built since the
  last call, oldest first, for hosts that keep daily scores in their own
  history (runtime 0.51.0; `drainDailySnapshotsAvailable` says whether the
  runtime has it). Store them by `meta.ids.hsi_id`: a day attached again keeps
  its id.
- `Baselines.localEpochDay(_:timeZone:)` turns a wake time into its
  `wake_calendar_date`: the local date as days since 1970-01-01, not the UTC
  day of the instant, so a night keeps its date in every time zone.
- `Baselines.cacheSleepScore(_:source:wakeCalendarDate:)` keys the local
  7-night ring by night: one entry per night, in day order, whatever order
  nights arrive in, and a night cached again replaces its entry.
  `Baselines.exportStateJson()` / `loadStateJson(_:)` persist the ring with each
  entry's day (`recent_sleep_score_ring_days`), so a relaunch that caches its
  re-pulled nights again replaces them instead of counting them twice.
  `reset()` empties the exported state too.

### Fixed
- **Daily values are no longer dropped when no session is running.**
  `srmPushWearableDaily` and `srmRefreshWearableReference`, and the HealthKit
  backfill and vendor-event pushes into the personal baselines, build the
  pipeline first. Health-store pulls and vendor syncs usually run with no
  session open, and the runtime refused every value with `-1`.

## [0.7.4] - 2026-11-19

Requires runtime 0.45.0 or newer (C ABI 4.2), as 0.7.3 does.

### Security
- **Requires `synheart-wear-swift` 0.4.5**, which opens vendor sign-in pages
  (Oura, Fitbit, WHOOP, Garmin) only over `https` and refuses any other
  authorization URL the backend returns.

## [0.7.3] - 2026-11-17

Requires runtime 0.45.0 or newer (C ABI 4.2), as 0.7.2 does.

### Fixed
- **HealthKit backfill pushes the real resting heart rate.** It pushed the
  mean heart rate asleep as both `cardiac.overnight_hr_bpm` and
  `cardiac.resting_hr_bpm`. Resting HR now comes from HealthKit's
  `.restingHeartRate`; the asleep mean is pushed as overnight HR, and stands
  in for resting HR only on a day without a resting sample.

### Changed
- Requires `synheart-wear-swift` 0.4.4 or newer, which reads the resting-HR
  sample. Request read access to `.restingHeartRate` before the backfill.

## [0.7.2] - 2026-11-13

Requires runtime 0.45.0 or newer (C ABI 4.2), as 0.7.1 does.

### Changed
- Requires `synheart-wear-swift` 0.4.3 or newer.

### Fixed
- **HealthKit backfill no longer stores SDNN as an RMSSD baseline.** The
  overnight HRV it read from HealthKit is SDNN but was pushed as
  `cardiac.overnight_rmssd_ms`. It now goes to `cardiac.overnight_sdnn_ms`.

## [0.7.1] - 2026-11-02

Requires runtime 0.45.0 or newer (C ABI 4.2), as 0.7.0 does.

### Changed

- **Install hints now recommend runtime 0.46.0.** It reports each output no
  finer than the granularity your app's HSM Schema declares: a `band` output
  carries the middle of its band (`0.17`, `0.5` or `0.83`) with the band named
  in `meta.synheart.bands`, and a `directive` output is left out of the frame
  and listed in `state_withheld`. It keeps stored windows, session summaries
  and history only as long as the schema's `retention` allows. No binding
  changes; runtimes from 0.45.0 up still initialise.

## [0.7.0] - 2026-10-30

Requires runtime 0.45.0 or newer (C ABI 4.2), as 0.6.0 does.

### Added

- **`Synheart.syncPairingStatus(token:)`: know when a pairing code was
  used.** The device that minted a code with `syncGeneratePairing()` polls
  it every 2–3 seconds while the code is on screen and gets a
  `SyncPairingStatus`: `state` (`waiting`, `joined`, `expired`, or `unknown`
  for a state this SDK does not know — keep waiting), `syncSpaceId`,
  `joinedDevice`, `joinedAt` and `expiresAt`. Stop on a terminal state or
  past `expiresAt`. `expired` is a state, not an error; a failure such as
  `PAIRING_INVALID` throws `NativeOperationFailure`. Returns `nil` when the
  runtime predates the call. Inferring a successful pairing from the device
  list is no longer needed.
- **`SyncStatus` reports what the runtime sends:** `pendingCount`,
  `lastSuccessMs`, `srkReady`, `accountOwned`, and `hasActiveSpace`. Each is
  `nil` when the runtime did not send it, never zero. An empty space id reads
  as `nil`.

### Fixed

- **Starting a session no longer calls UIKit off the main thread.** The
  behavior collector attaches to the app's windows, and the screen tracker
  reads `UIApplication.shared.applicationState`; both ran on whatever thread
  started the session, and UIKit asserted. Both now run on the main actor.
- **`syncNow()`, `getSyncStatus()`, `setSyncEnabled(_:)` and
  `syncStatusSnapshot` read the runtime's sync envelope.** These calls answer
  `{"ok": true, "data": {...}}` or `{"ok": false, "error": {...}}`, and the
  four read the envelope as the payload: `syncNow()` reported zero records
  pushed and pulled after every cycle, `getSyncStatus().enabled` was always
  `false`, `setSyncEnabled(true)` always threw, and `syncStatusSnapshot`
  returned the envelope. They now read `data`, and `syncNow()` and
  `getSyncStatus()` throw `NativeOperationFailure` with the runtime's code and
  reason when it reports a failure, instead of reporting zeros.

### Deprecated

- **`SyncStatus.deviceCount`** is always `0`. The runtime no longer reports a
  device count (it was always `0`); count the devices with
  `syncListDevices()`.

## [0.6.0] - 2026-10-30

Requires runtime 0.45.0 or newer (C ABI 4.2); older runtimes are refused at
initialization. Install it with `synheart install runtime --version 0.45.0`.
The daily score inputs changed shape with ABI 4.2 and neither shape parses on
the other runtime, so there is no fallback.

### Migrating

- **`ReadinessScoreInput` is rebuilt for the engine's readiness model
  (`readiness_score/3.0.0`).** It takes today's `recoveryScore` and
  `sleepScore`, an optional `OvernightAlignment` (overnight HR and RMSSD
  against their baselines), `recoveryColdStart` / `sleepColdStart`, and
  `baselineMaturity` (`0...1`): the lower of the two confidences in
  `Synheart.dailyBaselineRefs()` (`BaselineRefs.maturity`), or `0` when it
  returns `nil`. `AcuteWorkloadContext`, `FatigueContext`, `HistoryContext`,
  `recoveryConfidence` and `fromRecovery(_:)` are removed: the runtime no
  longer reads them.
- **`ReadinessScoreResult`** gains `sleepAnchor` and `toJson()`; its
  `ReadinessComponents` are `recovery`, `sleep`, `baselineAlignment`,
  `hrAlignment` and `hrvAlignment`, and `ReadinessFactor` follows the engine's
  reasons. `ReadinessBand` keeps its case names but reads the engine's wire
  names (`low`, `reduced`, `normal`, `high`), so the band the runtime returns
  is no longer read as `.rest`; `fromWire(_:score:)` falls back to the band
  the score falls in.
- **`SleepScoreInput` gains `tonightMidpointH` and `baselines`.** Pass the
  night's local sleep midpoint (`nil` when the source gives no start and end
  time) and `Synheart.dailySleepBaselines()`; without the baselines the score
  stays in its cold-start mode. Only the two newest `priorsNewestFirst` nights
  are read now, for sleep debt.
- **`RecoveryScoreInput.baselines`**: take them from
  `Synheart.dailyBaselineRefs()`.

### Added

- `Synheart.dailyBaselineRefs()` and `Synheart.dailySleepBaselines()`: the
  daily scores' personal baselines, read after `srmRefreshWearableReference`.
  Both are optional lookups. `SleepBaselines`, `DailyRef`,
  `BaselineRefs.fromJson(_:)` and `BaselineRefs.maturity`.
- `DailyMetric.overnightHrBpm` (`cardiac.overnight_hr_bpm`, the Sleep Score's
  heart-rate baseline), `DailyMetric.activeMin` (`motion.active_min`, pushed
  once the day is over) and `DailyMetric.restRmssdMs`
  (`cardiac.rest_rmssd_ms`, written by the engine; do not push it).

### Changed

- `HealthKitRuntimeSink` pushes each night's asleep mean heart rate as both
  `cardiac.overnight_hr_bpm` and `cardiac.resting_hr_bpm`: it is the night's
  only heart-rate figure, and Recovery and Readiness need a resting-HR
  baseline. It pushes no `sleep.midpoint_h`, since the reader's summaries
  carry no sleep start or end.

## [0.5.0] - 2026-10-27

Requires runtime 0.42.0 or newer (C ABI 4.0); older runtimes are refused at
initialization, and runtime 0.42 is refused by every earlier SDK. Install it
with `synheart install runtime --version 0.42.1`. Expect one cold start on
the first launch after upgrading: 0.42 cannot read a baseline snapshot from
an earlier runtime, and refuses an earlier session-state snapshot too (the
engine logs code `7003` and starts the stateful heads cold). Neither is an
error to handle.

### Migrating

- **`Synheart.rollDay(_:)` is removed.** The engine closes each local day
  itself at the first input of the next. Attach Strain before local midnight
  with `attachStrainScoreJson()`, or after it with the new
  `attachClosedDayStrain()`.
- **Baseline snapshots.** `exportRuntimeSRMSnapshot()` /
  `loadRuntimeSRMSnapshot(_:)` and the longitudinal snapshot pair are
  replaced by one opaque pair, `exportBaselineSnapshot()` /
  `loadBaselineSnapshot(_:)`. The runtime now seals the baselines to its own
  data directory and restores them at startup, so a host that keeps that
  directory can drop its snapshot code.
- **Daily values.** `CoreRuntimeBridge.pushWearableDailyValue` and
  `triggerWearableRecompute` are replaced by `srmPushWearableDaily` (a
  provider, a `DailyMetric` name and the person's local date; returns the
  runtime's code `0`, `1004`, `5002` or `-1`) and
  `srmRefreshWearableReference`, which rebuilds the reference from the dates
  before the one given. The old dimension names (`hrv_rmssd`, `resting_hr`,
  `sleep_need`, …) are refused; each `DailyMetric` keeps the old unit.
- **`HealthKitRuntimeSink`.** `PushDailyCallback` takes `provider`, `metric`,
  the local `year`, `month` and `day`, `value` and `vendorSummary`, and
  returns the runtime's code. `HealthKitRuntimeSink(reader:bridge:)` wires the
  defaults. `dimensionsPushed` counts values the runtime stored.

### Added

- `DailyMetric`: the twelve daily metric names the runtime accepts.
- `Synheart.srmPushWearableDaily`, `srmRefreshWearableReference`,
  `srmSetDayType`, `forgetBaselines`, `drainBaselineEventsJson`,
  `baselineProfileJson`, `baselineRhythmJson`, `baselineWindowDigestJson`,
  `baselineRequirementsJson`, `registerBaselineDirection` and
  `beginBaselineRestBlock`; `setInputCapture` and `setCallActive`, level
  reports that hold across sessions; `pushInputsJson` for the runtime's input
  envelope; `attachClosedDayStrain`. All are optional lookups.
- `HostDeclarations.inputObservable`, and `Synheart.reportsInputCapture`
  (default on): the SDK reports its in-app capture running while the
  behaviour module collects and the app is active.

### Changed

- Every sample push carries the device's UTC offset at the sample's own time,
  so samples on either side of a daylight-saving change land on the right
  local day. `pushHr`, `pushAccel`, `pushWristAccel` and `pushWornAccel`
  accept a `provider`.
- `device_class` defaults to `"auto"` when the host declares none: an
  undeclared class now files behaviour baselines under `unknown`. Declaring it
  no longer resets other baselines; one snapshot holds every class.
- `input_observable` defaults to `false`, so a still window can be certified
  rest on a host that reports no input capture. Behaviour is activated after
  the runtime is created, so the SDK cannot tell at configuration whether a
  host captures input; declare `inputObservable: true` for stricter rest.

### Fixed

- **HealthKit backfill and wearable vendor events reach the baselines again.**
  Their daily values used names the runtime no longer accepts. They now push
  `DailyMetric` names under their provider and the person's local date, then
  refresh the reference. Vendor recovery scores are sent as a `0...1`
  fraction, deep and REM sleep reported in seconds are sent in minutes, and
  a provider calendar date (`2026-03-28`) is read as that date instead of now.
- The HealthKit backfill filed each night under the UTC day of its local
  start-of-day; east of UTC that is the day before. It now uses the local
  date.
- Registration that fails with `STORAGE_UNAVAILABLE` (a Keychain locked at
  boot) reinstalls the crypto callbacks and re-reads the identity before
  trying again, and registers only if the device is still unregistered, so a
  second `device_id` is never minted over the first.

## [0.4.1] - 2026-10-15

### Fixed

- **The runtime's data directory is excluded from iCloud / iTunes backup
  and device migration.** Everything in it is sealed with keys held in
  Keychain items that never leave the device, so a restored copy could never
  be decrypted. It also brought back the runtime's
  `.smk-provisioned-<subject>` markers without their key, and the runtime
  then refused to mint a new storage master key on the new device
  (`ERR_SECURE_STORAGE_UNAVAILABLE`). `RuntimeDataDirectory.prepare()` and
  `SynheartInstance` (for the directory a host passes in) now set
  `isExcludedFromBackup`, which covers everything inside the directory.

## [0.4.0] - 2026-10-14

### Changed
- **Research capture samples the phone accelerometer at 50 Hz.**
  `SynheartMode.research` and `researchBaseline` now run `CoreMotionCollector`
  at 50 Hz (`rawSampleInterval`, 0.02 s) instead of 10 Hz. At 10 Hz the
  runtime's motion bands sit above the Nyquist limit, so they read low and its
  kinematic heads cannot be validated. The new
  `SynheartConfig.emitRawMotionSamples` opts in from any mode
  (`resolvedEmitRawMotionSamples`); outside research capture the default stays
  10 Hz for its battery cost. `CoreMotionCollector(updateInterval:)` takes the
  rate.
- **Install hints now recommend runtime 0.38.0** (`synheart install runtime
  --version 0.38.0`). It is the release these bindings were verified against
  (`RuntimeCompat.writtenAgainst`, was 0.31.1) and the first with
  `synheart_core_last_error_json`. Runtimes from 0.20.0 up to 0.38.0 still
  initialise; they log as older than the bindings expect.
- **BREAKING (behavior): `Synheart.initialize` now throws
  `SynheartRuntimeError` (`kind: .incompatible`) for an incompatible
  runtime**, before `synheart_core_new` runs. That covers an ABI outside
  1.0–2.x, a runtime below 0.20.0 that reports no ABI, and a library without
  `synheart_core_build_info`. It used to throw
  `SynheartError.runtimeVersionTooOld` after the handle was created; that case
  is kept so exhaustive switches compile, but is no longer thrown. Migration:
  run the command in `error.installCommand`, or catch `SynheartRuntimeError`
  where you call `initialize`. A runtime that is not linked at all still
  throws `SynheartError.runtimeIncompatible`.
- `SynheartError.runtimeCreationFailed` carries the runtime's structured
  create error when the runtime reports one.

### Added
- **Every runtime failure explains itself.** `Synheart.lastNativeError`
  returns a `SynheartNativeError` for the most recent runtime call that
  reported an outcome: `code`, `message`, `retryable`, plus `ownerKind`
  (`NativeErrorOwner`), `recoveryKind` (`NativeErrorRecovery`),
  `recoveryCall`, `reason`, `argument`, `hint`, `op`, `errorId` and `report`.
  A call that succeeds clears it. Requires a runtime with ABI 2.0
  (`synheart_core_last_error_json`, looked up as optional); on older runtimes
  it stays `nil`. Also on `CoreRuntimeBridge.lastError`.
- **`CoreRuntimeBridge.lastCreateError`** says why the runtime handle could
  not be created (`CONFIGURATION_INVALID`, `INVALID_ARGUMENT`, …).
- **ABI check.** `RuntimeCompat` reads the runtime's `abi` from `build_info`
  (0.33.0+) and accepts ABI 1.x and 2.x (`requiredAbi`, `maxAbiMajor`).
  ABI 2.0 removed only symbols this SDK never calls.
- `CoreRuntimeBridge.exportsBuildInfo` and `handleFreeBuildInfo()`, so the
  runtime can be checked before a handle exists.

## [0.3.1] - 2026-10-07

### Added
- **`SynheartInstance.create(config:dataDirectory:) async throws`** — creates
  an instance without blocking the calling thread. The synchronous initializer
  runs the native runtime create (store open and migrations, cloud connector,
  identity restore), which takes 0.5-1.5 s on a mid-range device and froze the
  UI when called on the main thread. Additive: `init(config:dataDirectory:)`
  is unchanged.

## [0.3.0] - 2026-10-02

### Added — per-instance HSI delivery
- **`SynheartInstance` can now receive every HSI window it completes.**
  `setHsiListener`, `clearHsiListener`, `drainHsi` and `isHsiBuffered` are the
  per-instance equivalent of `Synheart.onHSIUpdate`, which reaches the
  personal runtime only. A host reading a second instance's output had
  `tick()`'s return value alone — but `startSession` also starts the runtime's
  own 1 s background tick loop on the same pipeline, and a window that loop
  closes first never comes back from `tick()`. Buffered delivery on runtime
  ≥ 0.31.1, push callback on older runtimes. No new native calls.

### Added — host notification support
- **`Synheart.onRuntimeBehaviorEvent`.** Every behavior event in the rich form
  the personal runtime receives it, so a host feeding a second
  `SynheartInstance`, which has no collectors, can forward what it needs with
  `pushBehaviorEvent`. A facade-level publisher: one subscription outlives
  the behavior module being rebuilt.
- **`HostDeclarations.notificationsObservable`** sends
  `notifications_observable` (runtime ≥ 0.32.0). Absent, the runtime resolves
  it from the platform; a host without a running notification producer should
  declare `false`. Older runtimes ignore it.

### Added — worn accelerometer streams
- **`pushWornAccel`** on `Synheart` and `SynheartInstance` binds
  `synheart_core_push_worn_accel`: a body-worn stream tagged with its
  `AccelPlacement` per sample. `pushWristAccel` is now also available on
  `SynheartInstance`. Samples are in g with gravity included. Both degrade to
  no-ops on a runtime without the symbol; `mobileHostAbiSupport` reports them.

### Changed — behavior module feeds the rich and context channels
- **The behavior module now tries `push_behavior_event` first** and falls back
  to the legacy int-coded `push_behavior` only on a runtime without the
  symbol, so scroll and swipe payloads reach the engine instead of a single
  flattened double. Taps, scrolls and swipes are also forwarded on the
  **context channel** (`push_context_event`), the only source of
  `context.deviation.*` and so of the friction index; keystrokes are not — they
  must enter from the host's text layer via `ContextEventInput.textChange`.

### Fixed — notification follow-ups counted as arrivals
- **A notification's later outcome no longer reaches the runtime as a new
  arrival.** The host reports a notification on arrival and again when it is
  opened; the engine counts every notification event as an arrival, so an
  opened notification counted twice, inflating the notification rate,
  Interruption Pressure and the lab `notification_count`. Follow-ups are no
  longer pushed to the runtime; `onBehaviorEvent` still carries them.

### Added — runtime version gate

- **The SDK now states which runtime its bindings assume and checks it at
  init.** `RuntimeCompat.writtenAgainst` (`0.31.1`) and `RuntimeCompat.minimum`
  (`0.20.0`) are compared against `build_info.core_runtime` once the bridge is
  created; the result is logged and exposed as `Synheart.runtimeCompatibility`.
  Below the minimum, `initialize` throws `SynheartError.runtimeVersionTooOld`
  naming the fix (`synheart install runtime`); between minimum and
  written-against it warns once. Until now nothing in this package recorded
  the runtime version the hand-written `dlsym` surface was written for, so
  every behavioural change in the runtime's `SDK-CONTRACT-CHANGES.md` was
  invisible to a consumer — the C ABI is additive, so an old linked library
  resolves fine and diverges silently.

### Added — research instance fan-in

- **`SynheartInstance` can now be given rich behavior events, an app identity
  and keystroke context.** `pushBehaviorEvent`, `pushAppForeground`,
  `pushContextEvent`, `pushContextEventJson` and `supportsRichBehaviorEvents`
  are the per-instance equivalents of the `Synheart.*` calls, which reach the
  personal runtime only. A host running a second (research) instance had no
  way to feed any of them, so every research window resolved to the `Unknown`
  app category — an all-zero interpretation-mask row — and carried
  `context_label: UK` with no evidence behind it, starving CFI / Cognitive
  Load's digital term, Valence's friction index and the behaviour-only Stress
  path on every research row. No new native calls: all route through the
  existing bridge symbols.

### Fixed — HSI callback lifetime (runtime ≥ 0.31.1)

- **HSI delivery is now buffered (pull-based) when the runtime supports it.**
  The push path hands the runtime a C function pointer plus a retained
  `user_data` box whose lifetime its tokio workers know nothing about; if the
  Swift side that owns the box is torn down while the native runtime, its
  workers and the HSI listener survive in the process, the next completed
  window is dispatched through a dangling pointer and the process aborts on a
  `tokio-rt-worker` thread. On a runtime ≥ 0.31.1 the bridge now calls
  `synheart_core_init_hsi_buffered` instead of registering a callback and
  drains `synheart_core_drain_hsi` from a dispatch timer on an SDK-owned queue
  every `CoreRuntimeBridge.hsiDrainIntervalMs` (1 s; ring
  `CoreRuntimeBridge.hsiBufferCapacity`, default 64 — the oldest frame is
  evicted when full). `Synheart.tick` / `tickAll` / `flushPending` drain in
  the same call, so a host that ticks itself sees no added latency; delivery
  stays deduplicated by `hsi_id`. Older runtimes fall back to the push
  callback unchanged. `Synheart.isHsiDeliveryBuffered` and
  `Synheart.droppedHsiFrames` expose the mode and the runtime's eviction
  counter. Same pattern as the buffered logging path. The four symbols join
  the optional set in `RuntimeSymbolManifest`.
- **Stream callback teardown uses `synheart_core_clear_stream_callback`**
  when exported (≥ 0.31.1) and releases the box immediately; older runtimes
  keep the swap-in-a-no-op path. The stream callback itself is still a pushed
  function pointer — 0.31.1 adds clear-only, no buffered mode.

### Fixed — `secure_load` no longer reports a failed read as "no such key"

- The Keychain-backed `load` callback returned NULL for every status other
  than success — including `errSecInteractionNotAllowed` (device locked /
  before first unlock) and `errSecNotAvailable`. The runtime reads NULL as
  "absent", so one locked-Keychain launch minted a new storage master key
  over the existing one and orphaned every sealed blob. Absence
  (`errSecItemNotFound`) is now the only immediate NULL; transient statuses
  are retried with a bounded ~1.5 s backoff; other failures are logged with
  their `OSStatus`. A non-UTF-8 item is reported as unavailable, not absent.
  The callback still has to return NULL when storage is genuinely unavailable
  — the C signature has no error channel. On runtime ≥ 0.31.1 the
  provisioning marker turns that into `ERR_SECURE_STORAGE_UNAVAILABLE`
  (retryable) rather than a re-mint; older runtimes keep the re-mint exposure.

### Added — mobile-host runtime surface
- **Mobile-host runtime surface.** Optional bindings for
  `synheart_core_tick`, `tick_all`, `flush_pending`, `push_behavior_event`,
  `push_context_event`, `push_speed`, `set_accel_placement`,
  `declare_rest_window`, `push_wrist_accel`, `roll_day`,
  `export_session_state`, `load_session_state`, `config_id`, `last_hsv` and
  `attach_strain_score_json`, exposed on `Synheart` with typed inputs
  (`BehaviorEventInput`, `ContextEventInput`, `AccelPlacement`). Every call
  degrades to a no-op / `nil` on a runtime that predates the symbol;
  `Synheart.mobileHostAbiSupport` reports which ones resolved. Windows drained
  by `tick` / `tickAll` / `flushPending` are delivered through `onHSIUpdate`
  on the same de-duplicated path as the native callback.
- **Engine configuration.** `SynheartConfig` gains `windowMs`, `extraHeads`,
  `emitDiagnostics`, `researchBaseline` and `hostDeclarations` (`sensing`,
  `device_class`, `mask_profile`, `cfi_structural_components`). Keys are
  emitted only when set, so an unchanged config produces an unchanged runtime
  config object.

## [0.2.0] - 2026-09-04

### Added
- Core v0.24 device identity APIs: `reattestDeviceAuth()` preserves installed
  identity during repair; `logoutDeviceAuth()` clears identity and sync membership.
  Independent instances expose `reattestDevice()` and `logoutDevice()`.
- `ensureDeviceAuthRegisteredOrThrow()` preserves typed native failures,
  including `DEVICE_ACCOUNT_MISMATCH`. Restored canonical subjects are compared
  before reusing registration.
- Full sync-space lifecycle and typed readiness checks, including create,
  pairing, join, recovery, device management, leave, deletion, and local clear.
- Typed baseline envelopes and snapshot hydration for reference, HSI-axis,
  session-SRM, and longitudinal-wear baselines.
- Runtime-backed sleep, recovery, and readiness scoring, score attachment, and
  longitudinal snapshot import/export.
- Typed customer-data deletion request/status/list APIs plus research status and
  explicit study-consent recording.
- RR batch, vendor HRV/vitals/event ingestion, HSI history, cloud-history,
  personalization, workout, vendor-stream, and buffered-logging APIs.
- Optional typed Syni cloud service and `SynheartInstance` for advanced
  independent native handles with unique data-directory enforcement.
- Public SDK version metadata and additive runtime-symbol diagnostics for the
  expanded capability surface.
- **Cloud consent token binding** — `Synheart.ensureCloudConsentReady()`,
  `Synheart.subjectId`, and `consentTokenSubjectStale()`. Mints/refreshes a
  consent token scoped to the current subject (configure-cloud on init,
  mint-on-grant, init self-heal) so uploads are attributed to that subject.
- Runtime symbol diagnostics that distinguish required ABI symbols from
  optional capabilities and fail initialization with an actionable
  compatibility error when the linked runtime is incomplete.
- Runtime-backed session catalog, HSI-window, storage-usage, retention,
  orphan-repair, sync-status, and sync-conflict handling.
- A runnable SwiftUI iOS example app covering configuration, consent/session
  lifecycle, real collection evidence, live HSI 1.3 state, native upload queue,
  device registration, storage, and runtime ABI diagnostics. CI builds the
  example against the local package on an iOS simulator target.
- Typed editable/effective consent models, collector startup reports, real
  behavior/motion publishers, and upload/device-auth diagnostic results.

### Changed
- `reregisterDeviceAuth()` is deprecated and delegates to identity-preserving
  re-attestation, never first-time registration. Repair requires Core v0.24.
- `logout()` awaits native identity logout before local data and consent cleanup.
  Hosts must await logout before removing their own account credentials. Older
  runtimes retain local cleanup without claiming native identity removal.
- Blocking sync and identity operations share a serial queue per native handle.
  Pending work retains the handle and isolated data-directory reservation through
  disposal; independent runtimes no longer block each other's queued operations.
- Platform and authentication origins are now explicit configuration. Empty
  origins are omitted from native configuration instead of silently selecting a
  production endpoint.
- Concurrent device-registration requests are coalesced into one native call.
- Account deletion (`requestAccountDeletion` / `cancelAccountDeletion`) now goes
  through the native runtime's device-signed request instead of an in-process
  bearer token. Request signing is backed by `synheart-auth-swift`.
- **BREAKING:** research-study enrolment, validation, withdrawal, and data
  deletion methods are now `async`; their native network calls execute away
  from the caller executor, matching the Flutter API contract.
- Sync, upload flush, local wipe, and account-deletion runtime work now executes
  on a serial utility queue instead of blocking the caller executor.
- Native runtime configuration is built in one place and uses durable
  application-support storage. Bundle secrets are no longer forwarded to the
  native runtime.
- Starting a session now requires collection consent and a real native session
  handle. A runtime failure is no longer hidden by a synthetic handle.
- **BREAKING:** session start now requires at least one collection feature with
  matching developer activation, user consent, device-role support, and SDK
  capability. Registered collectors are no longer started unconditionally.
- Device-auth configuration now uses provisional SDK capability defaults while
  the native runtime performs registration and consent-token enforcement. The
  static bundle capability-token/secret path is deprecated for new apps.
- **BREAKING:** `Synheart.logout()` is now `async throws`; it revokes native
  grants and clears persisted consent tokens before changing Swift-visible state.
- Phone collectors are injectable. Production defaults use CoreMotion and app
  lifecycle notifications, while unavailable system-wide app/notification data
  remains idle instead of being fabricated.

### Fixed
- Native FFI declarations and symbol names now match the current runtime ABI,
  including RR providers, lab-window functions, wearable SRM functions, and
  runtime-owned callback strings.
- Initialization is concurrency-safe, retryable after failure, and reports
  native creation errors truthfully.
- Failed session/module starts roll back partially allocated resources and can
  be retried. Wear, Phone, and Behavior now participate in the shared lifecycle
  state machine instead of bypassing it.
- Wear collection no longer injects a mock source in production by default.
- HSI 1.3 payloads parse canonical domain arrays, IDs, timestamps, modalities,
  and tiers; duplicate native deliveries are suppressed by HSI ID. Typed state
  is parsed once per delivery and malformed JSON is reported explicitly.
- Independent collectors now start resiliently: one failed collector is
  reported without stopping healthy siblings.
- Local-only initialization no longer configures cloud auth/consent clients.
- Sync and privacy APIs no longer report placeholder or successful outcomes
  when the native operation failed.
- Legacy capability tokens are rejected when expired, not yet valid,
  unverifiable, or rejected by the native signature verifier.
- Phone and Wear callbacks recheck consent before caching or publishing data.
- Consent updates are native-first, compensate partial failures, restore native
  state during initialization, and never enable Swift collection after native
  rejection.
- Custom platform origins now configure native ingest/sync plus Swift auth and
  consent consistently; storage retention is forwarded to the native runtime.
- Failed native session stops preserve the active Swift/native session handle.
- HSI 1.3 digital axes (`focus_quality`, `interruption_pressure`, and
  `interaction_mode`) are available as typed values.
- The external-PR membership check leaves PRs open when private membership
  cannot be verified. CI now runs a real SwiftLint config and rejects binary or
  oversized artifacts from the source package.

### Removed
- The production mock wearable source and its random physiological samples.
- **BREAKING:** deprecated `PhoneContextConsent.motion` / `.screenState` aliases —
  use `deviceMotion` / `systemState`.
- Internal migration stubs (stub `SynheartAuth` / `SignedHeadersStub` /
  `AuthTokenStub`, `ConsentModule.getCurrentToken`). These are replaced by
  `synheart-auth-swift` and runtime-backed equivalents; `SyncResult`,
  `SyncStatus`, `SessionRecord`, and `CapabilityException` are now real public
  types (no longer deprecated stubs).

## [0.0.8] - 2026-06-17

### Added
- **`HSIAxes.stress`** — typed accessor for the engine's multimodal stress
  reading (engine v0.10.0; HSI 1.3 `axes.affective[].stress`). Hosts get a named
  field instead of digging through `rawJson`. Resolves to `null` on the legacy
  1.2 path that never carried it. Parity with the Dart/Kotlin bindings.
- **`EdgeIngest`** — canonical phone-side consumer of the Synheart edge wire
  contract (watch → phone).
  Holds no `WatchConnectivity` import, so it compiles and unit-tests on macOS.
  Parses `hr_sample` / `bio_sample` / `hsi_artifact` / session events and, for
  artifacts, dedupes by `artifact_id`, verifies `payload_hash_sha256` ==
  sha256(`payload_json`), validates the inner `hsi_version` against the supported
  set, and produces the `artifact_ack` body. Public surface:
  - Sealed `EdgeEvent` family (`.hr | .bio | .artifact | .sessionEvent`) plus
    the typed payloads (`HrSample`, `BioSample`, `Artifact`, `Accel`).
  - Reactive `events: AnyPublisher<EdgeEvent, Never>` broadcast publisher,
    emitting in lock-step with the `Delegate` callbacks (parity with the Kotlin
    `SharedFlow` and Dart `Stream<EdgeEvent>`).
  - `Delegate` protocol callbacks and the `@discardableResult Outcome` return
    from `ingest(_:)` (which folds the Kotlin-only `onUnsupportedHsiVersion` /
    `onHashMismatch` signals into `.artifactHashMismatch` + logging), plus the
    optional poison-pill / dead-letter delegate hook
    `edgeIngestDidDeadLetterArtifact(artifactId:expected:actual:attempts:)`.
  - ACK helpers `drainAck()` / `makeAckBody(artifactIds:)`.
  - Delivery hardening (the watch outbox is delete-on-ACK):
    - **Duplicate re-ack** — a duplicate `artifact_id` is not re-surfaced
      (`Outcome.artifactDuplicate`) but is re-queued for ACK, so a lost ACK no
      longer makes the watch resend forever.
    - **Bounded dedupe set** — the seen-artifact set is a bounded LRU
      (`seenLruCapacity`), keeping memory flat over a long-lived process.
    - **Poison-pill dead-letter** — an artifact that fails hash verification
      `poisonPillThreshold` (3) times for the same id is dead-lettered
      (`Outcome.artifactDeadLettered`, the new delegate hook, and
      ack-to-discard) so a deterministically-corrupt artifact stops blocking the
      outbox.
- **`EdgeIngestSessionAdapter`** — opt-in `WCSession` adapter that routes bodies
  into `EdgeIngest` by the body `type` and sends the `artifact_ack` back. Not
  wired in by default.

## [0.0.7] - 2026-06-07

### Added
- `Synheart.requestStudyDataDeletion(dryRun:)`: request erasure of the data the
  participant contributed to their study for this app — the deletion the consent
  copy promises alongside withdrawal. No identifiers are passed; the participant
  and app come from the device's signed credential. `dryRun` returns an inventory
  preview without deleting; a real request is accepted asynchronously and carries
  a `request_id`. Idempotent.

## [0.0.6] - 2026-06-07

### Added
- Research-study enrolment API: `Synheart.enrolResearchStudy(accessCode:studyCode:)`,
  `Synheart.validateResearchStudyCodes(accessCode:studyCode:)`, and
  `Synheart.withdrawResearchStudy()`. Enrolment rides the device's signed cloud
  credential — no tokens are handled by the caller. Withdrawal is idempotent.

## [0.0.5] - 2026-05-25

### Added — cross-SDK API parity
- **`Synheart.processVendorEvent(...)`** — facade over `WearModule.processVendorEvent`. Returns `CanonicalWearableEvent?` (the canonical mapping the vendor event was normalized to, or `nil` if dropped). Mirrors the Dart and Kotlin counterparts.
- **`Synheart.recordMetrics(_:)`** — batch wrapper over `recordMetric` for hosts that capture bursts of metrics.
- **`Synheart.setAmbientCapture(_:)` / `Synheart.getAmbientCapture()`** — surface for the runtime's ambient-capture mode (forwards every closed HSI window to the host's HSI callback regardless of session state). New FFI bindings to `synheart_core_set_ambient_capture` / `synheart_core_get_ambient_capture`.

### Fixed
- `Baselines.isReady` (renamed from `isStable`) now also checks runtime READY status.
- `CoreRuntimeBridge.setHsiCallback` no longer leaks the previously
  registered closure. The retained `Unmanaged` box is stored on the
  bridge and released when the callback is replaced, cleared, or the
  bridge deinits.
- Score-model `toJsonString()` (RecoveryScore, SleepScore,
  ReadinessScore) no longer crashes with `try!` / force-unwrap if the
  underlying `JSONSerialization` fails — returns `"{}"` and logs a
  warning instead.
- `DeviceAuthProvider` async-to-sync bridges (`signRequest`, clock-skew
  correction, key rotation) now use `Task.detached` so they cannot
  deadlock when called from an actor-isolated context.
- README platform minimums corrected to match `Package.swift`
  (iOS 16+, macOS 13+).

### Docs
- `Synheart.hasConsent`, `grantConsent`, `revokeConsent` — expanded
  DocC comments with accepted `consentType` values and throw conditions.

## [0.0.4] - 2026-05-07

Initial open-source release of the Synheart Core SDK for iOS.

The SDK is a thin native-bridge shell over the runtime — storage,
crypto, sync, consent, the artifact pipeline, the cloud connector,
and SRM live in the runtime, and this package exposes them through
a Swift surface.

### Public surface
- `Synheart` facade with async initialize / activate / deactivate
  lifecycle.
- `SynheartConfig` (single source of truth for app metadata, modules,
  cloud, consent, capabilities, device auth).
- `CoreRuntime` bridge to `libsynheart_core_runtime`.
- New public APIs: `SynheartPriority` (multi-source priority
  resolution) and `SynheartResilience` (HRV-CV resilience). Both
  fall back to a pure-Swift in-memory path when the native library
  is not loaded.
- `AppleXmlBackfillSink` — runtime sink for the Apple Health XML
  import path (paired with `AppleXmlImport` in synheart-wear-swift).
- HSI state updates delivered via the runtime callback mechanism.
- Lab protocol API routed through the runtime bridge.

### Breaking
- `CloudConfig.tenantId` removed — dead field. The cloud resolves
  `(org_id, tenant_id, project_id)` from `app_id` server-side.
- `CloudConfig.hmacSecret` removed — dead field. Request signing is
  performed by the runtime's hardware-backed ECDSA key, not HMAC.
- `precondition(hmacSecret != nil || authProvider != nil, ...)` block
  removed alongside `hmacSecret`. `authProvider` is now optional.
- `CloudConnectorError.invalidTenant` removed — never raised on the
  SDK→ingest path.
- `Synheart.cancelAccountDeletion()` now returns
  `DeletionRequestResult` instead of `Bool`, mirroring
  `requestAccountDeletion()` and the Dart/Kotlin counterparts.

### Changed
- `CloudConnectorError.invalidSignature` description string
  `"HMAC signature validation failed"` → `"request signature
  validation failed"`. The signing path is ECDSA, not HMAC.

### Distribution
- Swift Package Manager — products: `SynheartCore`.

[Unreleased]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.7.3...HEAD
[0.7.3]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.7.2...v0.7.3
[0.7.2]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.7.1...v0.7.2
[0.7.1]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.4.1...v0.5.0
[0.4.1]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/synheart-ai/synheart-core-swift/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/synheart-ai/synheart-core-swift/releases/tag/v0.1.0
[0.0.5]: https://github.com/synheart-ai/synheart-core-swift/releases/tag/v0.0.5
