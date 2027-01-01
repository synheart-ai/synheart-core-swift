import SwiftUI
import SynheartCore

/// Step 2: consent, via the runtime's editable form. Every change is submitted
/// at once; gate features on the effective state, not on the switches.
struct ConsentView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showCode = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    toggles(AppModel.ConsentKind.collection)
                } header: {
                    HStack {
                        Text("Collection")
                        Spacer()
                        if model.isSavingConsent {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Saving data permissions")
                        }
                        CodeSnippetButton(accessibilityLabel: "View current data permission code") {
                            ExampleHaptics.selection()
                            showCode = true
                        }
                    }
                } footer: {
                    Text("What a session may read on this device. Behavior is the easiest to test without a wearable.")
                }

                Section {
                    toggles(AppModel.ConsentKind.optionalSharing)
                } header: {
                    Text("Sharing")
                } footer: {
                    Text(model.isCloudConfigured
                        ? "What may happen to data once collected. Cloud upload also starts device registration."
                        : "No cloud credentials in this build, so these are saved but nothing is uploaded.")
                }

                Section {
                    ForEach(AppModel.ConsentKind.allCases) { kind in
                        let allowed = model.effectiveConsentValue(for: kind)
                        HStack(spacing: 6) {
                            Text(kind.title)
                            Spacer()
                            Image(systemName: allowed ? "checkmark.circle.fill" : "minus.circle")
                            Text(allowed ? "Allowed" : "Blocked")
                        }
                        .foregroundStyle(allowed ? Color.green : Color.secondary)
                        .accessibilityElement(children: .combine)
                    }
                    LabeledContent("Profile", value: model.requestedConsent.profileId)
                    LabeledContent("Tier", value: String(describing: model.requestedConsent.consentTier))
                    LabeledContent("Version", value: model.effectiveConsent?.version ?? "Unavailable")
                } header: {
                    Text("Effective state")
                } footer: {
                    Text("What the runtime enforces right now. Gate your features on this, not on the switches above.")
                }

                Section {
                    Label(
                        model.hasCollectionConsent ? "Yes" : "Not yet",
                        systemImage: model.hasCollectionConsent
                            ? "checkmark.circle.fill"
                            : "exclamationmark.circle.fill"
                    )
                    .foregroundStyle(model.hasCollectionConsent ? .green : .orange)
                } header: {
                    Text("Ready to collect?")
                } footer: {
                    Text(model.hasCollectionConsent
                        ? "At least one collection permission is granted, so a session will collect something."
                        : "Turn on a collection permission above. Sharing permissions alone collect nothing.")
                }
            }
            .navigationTitle("Consent")
            .sheet(isPresented: $showCode) {
                SwiftCodeSheet(snippet: ExampleCodeSnippets.permissions(model.requestedConsent))
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private func toggles(_ kinds: [AppModel.ConsentKind]) -> some View {
        ForEach(kinds) { kind in
            Toggle(
                kind.title,
                isOn: Binding(
                    get: { model.requestedConsentValue(for: kind) },
                    set: { enabled in Task { await model.setConsent(kind, enabled: enabled) } }
                )
            )
            .disabled(!model.isInitialized || model.isBusy)
        }
    }
}
