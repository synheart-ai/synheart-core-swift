import Foundation

struct ServiceEndpoints: Equatable {
    let platformBaseURL: String?
    let authBaseURL: String
    let consentBaseURL: String
    let syncBaseURL: String
    /// Regional origin for data calls; `nil` when data lives on the main origin.
    let dataHostURL: String?
}

/// Resolves service origins once so native ingest, authentication, consent, and
/// sync cannot silently target different environments.
enum ServiceEndpointResolver {
    static func resolve(_ config: SynheartConfig) -> ServiceEndpoints {
        let cloud = normalized(config.cloudConfig?.baseUrl)
        let configuredSync = normalized(config.sync.baseUrl)
        let platform = configuredSync ?? cloud

        return ServiceEndpoints(
            platformBaseURL: platform,
            authBaseURL: normalized(config.deviceAuthConfig?.authBaseUrl) ?? platform ?? "",
            consentBaseURL: normalized(config.consentConfig?.consentServiceUrl) ?? platform ?? "",
            syncBaseURL: configuredSync ?? platform ?? "",
            dataHostURL: normalized(config.cloudConfig?.dataHostUrl)
        )
    }

    private static func normalized(_ value: String?) -> String? {
        guard var trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed.isEmpty ? nil : trimmed
    }
}
