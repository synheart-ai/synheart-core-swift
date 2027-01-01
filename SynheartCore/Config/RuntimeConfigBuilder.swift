import Foundation

/// Builds the JSON object passed to `synheart_core_new`.
///
/// Keep all native-handle creation paths on this builder. In particular,
/// cloud ingest must remain disabled until an organization is configured, and
/// device authentication must remain disabled until its service configuration
/// is present.
enum RuntimeConfigBuilder {
    static func build(
        _ config: SynheartConfig,
        dataDir: String? = nil
    ) -> [String: Any] {
        let orgId = config.cloudConfig?.orgId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let cloudReady = !orgId.isEmpty
        let deviceAuth = config.deviceAuthConfig
        let endpoints = ServiceEndpointResolver.resolve(config)
        #if DEBUG
        let allowUnattestedDevRegistration = deviceAuth?.allowUnattestedDevRegistration ?? false
        #else
        let allowUnattestedDevRegistration = false
        #endif

        var storage: [String: Any] = ["enabled": config.storage.enabled]
        if let retentionDays = config.storage.retentionDays {
            storage["retention_days"] = retentionDays
        }

        var sync: [String: Any] = ["enabled": config.sync.enabled]
        if !endpoints.syncBaseURL.isEmpty {
            sync["base_url"] = endpoints.syncBaseURL
        }

        var result: [String: Any] = [
            "app_id": config.appId,
            "org_id": orgId,
            "subject_id": config.subjectId,
            "client_id": config.subjectId,
            "mode": config.mode.rawValue,
            "device_id": config.deviceId,
            "app_version": config.appVersion,
            "platform": config.platform,
            "storage": storage,
            "ingest": [
                "enabled": cloudReady,
                "hsi": cloudReady,
                "lab": cloudReady,
            ],
            "device_auth": [
                "enabled": deviceAuth != nil,
                "auth_base_url": deviceAuth == nil ? "" : endpoints.authBaseURL,
                "package_name": deviceAuth?.packageName ?? "",
                "allow_unattested_dev_registration": allowUnattestedDevRegistration,
            ],
            "sync": sync,
            "privacy": [
                "allow_research": config.privacy.allowResearch,
            ],
        ]

        if let platformBaseURL = endpoints.platformBaseURL {
            result["api_base_url"] = platformBaseURL
        }

        // Data calls for a project whose data lives in another region. The
        // runtime sends ingest and HSI reads to `enterprise.cloud_url` and keeps
        // device auth, consent and platform calls on `api_base_url`. Omitted
        // when unset, so a single-region app sends exactly what it sent before.
        if let dataHostURL = endpoints.dataHostURL {
            result["enterprise"] = ["cloud_url": dataHostURL]
        }

        if let dataDir {
            result["data_dir"] = dataDir
        }
        if let windowMs = config.windowMs, windowMs > 0 {
            result["window_ms"] = windowMs
        }
        if !config.extraHeads.isEmpty {
            result["extra_heads"] = config.extraHeads.map { $0.rawValue }
        }
        // Both default to the runtime's own default (false), so the key is
        // emitted only when the host asked for it. Sending `false` explicitly
        // would be harmless but makes a config diff read as if the host made a
        // choice it did not make.
        if config.emitDiagnostics { result["emit_diagnostics"] = true }
        if config.researchBaseline { result["research_baseline"] = true }
        // Host declarations are spread, not nested: the runtime reads
        // `sensing` / `device_class` / `mask_profile` / `cfi_structural_components`
        // as top-level keys, and an absent key means *undeclared*.
        for (key, value) in config.hostDeclarations.toJSON() {
            result[key] = value
        }
        // `device_class` defaults to "auto" (resolved from `platform`): since
        // runtime 0.42 an undeclared class files behaviour baselines under
        // `unknown`, apart from the device's real class. Declaring it no longer
        // resets anything else — one baseline snapshot holds every class.
        if config.hostDeclarations.deviceClass == nil { result["device_class"] = "auto" }
        // Behaviour is activated after the runtime is created, so whether this
        // host captures input is not known here. Undeclared, a phone's quiet
        // window would count as input-free only while capture is reported
        // running, and a host that never reports would never learn its resting
        // heart rate and HRV. See ``HostDeclarations/inputObservable``.
        if config.hostDeclarations.inputObservable == nil { result["input_observable"] = false }
        return result
    }
}
