import Foundation

/// Storage sub-configuration.
public struct StorageConfig {
    public let enabled: Bool
    public let retentionDays: Int?

    public init(enabled: Bool = true, retentionDays: Int? = nil) {
        self.enabled = enabled
        self.retentionDays = retentionDays
    }
}

/// Sync sub-configuration.
public struct SyncConfig {
    public let enabled: Bool
    /// Base URL used by the native Synsync client.
    public let baseUrl: String

    public init(
        enabled: Bool = false,
        baseUrl: String = ApiEndpoints.defaultAuthBaseUrl
    ) {
        self.enabled = enabled
        self.baseUrl = baseUrl
    }
}

/// Hardware-backed device authentication configuration.
public struct DeviceAuthConfig {
    /// Device-auth service origin.
    public let authBaseUrl: String

    /// Bundle identifier bound to the device registration.
    public let packageName: String

    /// Allow registration without an App Attest claim in development builds.
    /// The runtime still creates a real device key and the server must also
    /// explicitly permit development registration for this app id.
    public let allowUnattestedDevRegistration: Bool

    public init(
        authBaseUrl: String,
        packageName: String = "",
        allowUnattestedDevRegistration: Bool = false
    ) {
        self.authBaseUrl = authBaseUrl
        self.packageName = packageName
        self.allowUnattestedDevRegistration = allowUnattestedDevRegistration
    }
}

/// Privacy sub-configuration.
public struct PrivacyConfig {
    public let allowResearch: Bool

    public init(allowResearch: Bool = false) {
        self.allowResearch = allowResearch
    }
}

/// Main configuration for Synheart SDK
public struct SynheartConfig {
    public let appId: String
    public let subjectId: String
    public let mode: SynheartMode
    public let appVersion: String
    public let appName: String
    public let category: String
    public let developer: String
    public let additionalAppMetadata: [String: Any]
    public let deviceId: String
    public let platform: String
    /// Device role — controls which modules are enabled. Defaults to .phone.
    public let deviceRole: DeviceRole
    public let storage: StorageConfig
    public let sync: SyncConfig
    public let privacy: PrivacyConfig

    /// Engine window length in milliseconds. `nil` takes the runtime default.
    public let windowMs: Int?

    /// Opt-in kinematic heads. Empty by default; they also need a body-worn
    /// ``AccelPlacement`` before they produce anything.
    public let extraHeads: [ExtraHead]

    /// Publish per-head evidence terms in `meta.synheart.diagnostics`.
    ///
    /// The block carries each head's component breakdown, the notes a head
    /// wrote when it withheld, and the input signals to the digital axes.
    /// Off by default and it should stay off for a product surface: the axes
    /// are the contract and this is debug telemetry that roughly doubles the
    /// size of every stored window. Turn it on for a validation build — it is
    /// the difference between an export a reviewer can audit and a list of
    /// scores they have to take on trust.
    public let emitDiagnostics: Bool

    /// Use the single-visit baseline profile (`d_min = 1`) without switching
    /// the whole instance into ``SynheartMode/research``.
    ///
    /// `d_min` is the number of distinct calendar days a metric needs before
    /// its personal baseline is promoted from Warming to Ready; the default of
    /// 3 makes Ready unreachable in a supervised single-visit protocol. Data
    /// matured under this flag is a within-session reference, not a personal
    /// baseline, and analysis must report it as such. Off by default.
    public let researchBaseline: Bool

    /// Sample the phone accelerometer at 50 Hz instead of 10 Hz for the raw
    /// samples forwarded to the runtime, so it can derive motion-band features
    /// and exercise its kinematic heads. Research capture turns it on even
    /// when this is false; see ``resolvedEmitRawMotionSamples``.
    public let emitRawMotionSamples: Bool

    /// Whether the phone accelerometer runs at the 50 Hz raw-sample rate.
    ///
    /// The explicit ``emitRawMotionSamples`` wins when it is on. Research
    /// capture (``SynheartMode/research`` or ``researchBaseline``) turns it on
    /// as well: at 10 Hz the runtime's motion bands sit above the Nyquist
    /// limit, so they read low and the kinematic heads cannot be validated.
    /// Outside research capture the default stays at 10 Hz for its battery
    /// cost.
    public var resolvedEmitRawMotionSamples: Bool {
        emitRawMotionSamples || mode == .research || researchBaseline
    }

    /// Host declarations that change engine output — `sensing`,
    /// `device_class`, `mask_profile`, `cfi_structural_components`,
    /// `input_observable`. Defaults to declaring nothing but `device_class`
    /// `"auto"` and `input_observable` `false`. See ``HostDeclarations``.
    public let hostDeclarations: HostDeclarations

    public let cloudConfig: CloudConfig?
    public let labIngestConfig: LabIngestConfig?
    public let consentConfig: ConsentConfig?
    public let deviceAuthConfig: DeviceAuthConfig?

    /// Legacy server-signed capability token for feature gating.
    ///
    /// Prefer `deviceAuthConfig`. The static bundle-token path is retained for
    /// migration compatibility and is always verified by the native runtime.
    @available(*, deprecated, message: "Use deviceAuthConfig; static capability tokens are migration-only")
    public var capabilityToken: CapabilityToken? { legacyCapabilityToken }
    let legacyCapabilityToken: CapabilityToken?

    /// Legacy HMAC secret paired with `capabilityToken`.
    /// Prefer `deviceAuthConfig`; bundle secrets should not be used by new apps.
    @available(*, deprecated, message: "Use deviceAuthConfig; never embed a capability secret in a new app")
    public var capabilitySecret: String? { legacyCapabilitySecret }
    let legacyCapabilitySecret: String?

    /// When true, allows SDK to run with default capabilities and no signed token (debug only)
    public let allowUnsignedCapabilities: Bool

    public init(
        appId: String = "",
        subjectId: String = "",
        mode: SynheartMode = .personal,
        appVersion: String = "0.0.0",
        appName: String = "",
        category: String = "",
        developer: String = "",
        additionalAppMetadata: [String: Any] = [:],
        deviceId: String = "",
        platform: String = "ios",
        deviceRole: DeviceRole = .phone,
        storage: StorageConfig = StorageConfig(),
        sync: SyncConfig = SyncConfig(),
        privacy: PrivacyConfig = PrivacyConfig(),
        cloudConfig: CloudConfig? = nil,
        labIngestConfig: LabIngestConfig? = nil,
        consentConfig: ConsentConfig? = nil,
        deviceAuthConfig: DeviceAuthConfig? = nil,
        capabilityToken: CapabilityToken? = nil,
        capabilitySecret: String? = nil,
        allowUnsignedCapabilities: Bool = false,
        windowMs: Int? = nil,
        extraHeads: [ExtraHead] = [],
        emitDiagnostics: Bool = false,
        researchBaseline: Bool = false,
        hostDeclarations: HostDeclarations = HostDeclarations(),
        emitRawMotionSamples: Bool = false
    ) {
        self.appId = appId
        self.subjectId = subjectId
        self.mode = mode
        self.appVersion = appVersion
        self.appName = appName
        self.category = category
        self.developer = developer
        self.additionalAppMetadata = additionalAppMetadata
        self.deviceId = deviceId
        self.platform = platform
        self.deviceRole = deviceRole
        self.storage = storage
        self.sync = sync
        self.privacy = privacy
        self.cloudConfig = cloudConfig
        self.labIngestConfig = labIngestConfig
        self.consentConfig = consentConfig
        self.deviceAuthConfig = deviceAuthConfig
        self.legacyCapabilityToken = capabilityToken
        self.legacyCapabilitySecret = capabilitySecret
        self.allowUnsignedCapabilities = allowUnsignedCapabilities
        self.windowMs = windowMs
        self.extraHeads = extraHeads
        self.emitDiagnostics = emitDiagnostics
        self.researchBaseline = researchBaseline
        self.hostDeclarations = hostDeclarations
        self.emitRawMotionSamples = emitRawMotionSamples
    }

    /// Validate config and throw on violations.
    public func validate() throws {
        if mode == .research && !privacy.allowResearch {
            throw SynheartCoreError.researchNotAllowed
        }
        guard !appId.isEmpty else {
            throw SynheartCoreError.notConfigured("appId must not be empty")
        }
        guard !subjectId.isEmpty else {
            throw SynheartCoreError.notConfigured("subjectId must not be empty")
        }
        guard !subjectId.contains("|") else {
            throw SynheartCoreError.invalidMode("subjectId must not contain pipe character")
        }
        if let retentionDays = storage.retentionDays {
            guard (0...Int(Int32.max)).contains(retentionDays) else {
                throw SynheartCoreError.notConfigured(
                    "storage.retentionDays must be between 0 and \(Int32.max)"
                )
            }
        }
        if let windowMs {
            guard windowMs > 0 else {
                throw SynheartCoreError.notConfigured("windowMs must be greater than 0")
            }
        }
        if let n = hostDeclarations.cfiStructuralComponents {
            guard n >= 0 else {
                throw SynheartCoreError.notConfigured("cfiStructuralComponents must not be negative")
            }
        }
        if let deviceAuthConfig {
            guard !deviceAuthConfig.authBaseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw SynheartCoreError.notConfigured(
                    "deviceAuthConfig.authBaseUrl must name the device-auth service origin"
                )
            }
        }
    }
}

/// Cloud Connector configuration
///
/// Required for cloud upload functionality.
///
/// Example:
/// ```swift
/// let cloudConfig = CloudConfig(
///     subjectId: "pseudonymous_user_123",
///     instanceId: UUID().uuidString
/// )
/// ```
public struct CloudConfig {
    /// Platform origin. Empty means the linked runtime applies its own policy.
    public let baseUrl: String

    /// Auth provider for request signing. The runtime signs every ingest
    /// request with the device's hardware-backed ECDSA P-256 key; this is
    /// an override hook for hosts that need to stub it (e.g. in tests).
    public let authProvider: AuthProvider?

    /// Subject ID (pseudonymous user identifier)
    public let subjectId: String

    /// Subject type (default: "pseudonymous_user")
    public let subjectType: String

    /// Instance ID (UUID for this SDK instance)
    public let instanceId: String

    /// Organization identifier required by native cloud ingest.
    public let orgId: String?

    /// Origin for data calls when the project's data lives in another region,
    /// e.g. `https://data.example.com`.
    ///
    /// Uploads (HSI, lab sessions, lab metadata) and HSI window reads go here.
    /// Device registration, consent and platform calls stay on the main API
    /// origin (`SyncConfig.baseUrl` or ``baseUrl``): regional hosts do not
    /// serve them.
    ///
    /// Leave `nil` for a project whose data lives on the main origin; every
    /// call then goes there, as before. Sent to the runtime as
    /// `enterprise.cloud_url`.
    public let dataHostUrl: String?

    /// Max upload queue size (default: 100)
    public let maxQueueSize: Int

    /// Batch size for uploads (default: 10)
    public let batchSize: Int

    /// Upload interval (default: 5 minutes)
    public let uploadInterval: TimeInterval

    /// Max retry attempts (default: 3)
    public let maxRetries: Int

    /// Enable backlog persistence (default: true)
    public let enableBacklog: Bool

    public init(
        authProvider: AuthProvider? = nil,
        subjectId: String,
        instanceId: String = UUID().uuidString,
        orgId: String? = nil,
        dataHostUrl: String? = nil,
        baseUrl: String = ApiEndpoints.defaultCloudBaseUrl,
        subjectType: String = "pseudonymous_user",
        maxQueueSize: Int = 100,
        batchSize: Int = 10,
        uploadInterval: TimeInterval = 300, // 5 minutes
        maxRetries: Int = 3,
        enableBacklog: Bool = true
    ) {
        self.authProvider = authProvider
        self.subjectId = subjectId
        self.instanceId = instanceId
        self.orgId = orgId
        self.dataHostUrl = dataHostUrl
        self.baseUrl = baseUrl
        self.subjectType = subjectType
        self.maxQueueSize = maxQueueSize
        self.batchSize = batchSize
        self.uploadInterval = uploadInterval
        self.maxRetries = maxRetries
        self.enableBacklog = enableBacklog
    }
}

/// Configuration for Consent Service integration
///
/// When configured with appId and appApiKey, the SDK can fetch consent profiles
/// from the cloud consent service and issue JWT tokens for cloud uploads.
public struct ConsentConfig {
    /// Base URL for consent service
    public let consentServiceUrl: String

    /// App ID for consent service
    public let appId: String?

    /// Legacy app API key for consent service authentication.
    /// New apps authenticate through `DeviceAuthConfig` and must not embed it.
    @available(*, deprecated, message: "Use DeviceAuthConfig and verified device consent")
    public var appApiKey: String? { legacyAppApiKey }
    let legacyAppApiKey: String?

    /// Device ID (UUID for this device, auto-generated if not provided)
    public let deviceId: String?

    /// Platform identifier ("ios", "android")
    public let platform: String

    /// User ID (optional, for pseudonymous identification)
    public let userId: String?

    /// Region code (e.g., "US", "EU")
    public let region: String?

    public init(
        consentServiceUrl: String = ApiEndpoints.defaultConsentBaseUrl,
        appId: String? = nil,
        appApiKey: String? = nil,
        deviceId: String? = nil,
        platform: String = "ios",
        userId: String? = nil,
        region: String? = nil
    ) {
        self.consentServiceUrl = consentServiceUrl
        self.appId = appId
        self.legacyAppApiKey = appApiKey
        self.deviceId = deviceId
        self.platform = platform
        self.userId = userId
        self.region = region
    }

    /// Check if consent service is configured
    public var isConfigured: Bool {
        appId != nil && legacyAppApiKey != nil
    }
}
