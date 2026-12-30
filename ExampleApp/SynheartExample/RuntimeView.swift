import SwiftUI
import UIKit
import SynheartCore

/// Step 5: native runtime health, daily scores and what is stored locally.
struct RuntimeView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var showRuntimeDetails = false
    @State private var showDependencies = false
    @State private var showRequiredSymbols = false
    @State private var showOptionalSymbols = false
    @State private var showRuntimeCounters = false
    @State private var copiedDiagnostics = false
    @State private var showDiagnosticsCode = false
    @State private var showStorageDetails = false
    @State private var showSessionCatalog = false
    @State private var showAdvanced = false
    @State private var showParityLab = false
    @State private var showWipeConfirmation = false

    private var runtimeIsHealthy: Bool {
        model.symbolDiagnostics.isCompatible
            && model.dependencyDiagnostics.isCompatible
    }

    private var hasRequiredIssues: Bool {
        !model.dependencyDiagnostics.missingRequiredDependencies.isEmpty
            || !model.symbolDiagnostics.missingRequiredSymbols.isEmpty
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Native runtime") {
                    healthSummary
                    LabeledContent("Runtime version", value: Synheart.runtimeVersion ?? "Unavailable")
                    LabeledContent(
                        "Core build",
                        value: Synheart.runtimeBuildInfo?["core_runtime"] as? String ?? "Unavailable"
                    )
                }

                Section("Native symbols") {
                    ReliableDisclosureGroup("Runtime compatibility details", isExpanded: $showRuntimeDetails) {
                        VStack(spacing: 12) {
                            diagnosticRow(
                                "Entrypoint",
                                value: model.symbolDiagnostics.runtimeEntrypointFound ? "Found" : "Missing",
                                healthy: model.symbolDiagnostics.runtimeEntrypointFound
                            )
                            diagnosticRow(
                                "Required ABI",
                                value: model.symbolDiagnostics.isCompatible ? "Complete" : "Incomplete",
                                healthy: model.symbolDiagnostics.isCompatible
                            )
                            diagnosticRow(
                                "Host dependencies",
                                value: model.dependencyDiagnostics.isCompatible ? "Complete" : "Incomplete",
                                healthy: model.dependencyDiagnostics.isCompatible
                            )

                            if model.dependencyDiagnostics.requiresExternalONNXRuntime {
                                diagnosticRow(
                                    "ONNX Runtime",
                                    value: model.dependencyDiagnostics.onnxRuntimeEntrypointFound ? "Found" : "Missing",
                                    healthy: model.dependencyDiagnostics.onnxRuntimeEntrypointFound
                                )
                            }

                            Divider()

                            detailRow(
                                "Source commit",
                                String(
                                    (Synheart.runtimeBuildInfo?["commit_sha"] as? String ?? "Unavailable")
                                        .prefix(12)
                                ),
                                monospaced: true
                            )
                            detailRow(
                                "Dirty build",
                                (Synheart.runtimeBuildInfo?["dirty"] as? Bool) == true ? "Yes" : "No"
                            )
                        }
                        .padding(.top, 10)
                    }
                }

                if hasRequiredIssues {
                    Section("Needs attention") {
                        if !model.dependencyDiagnostics.missingRequiredDependencies.isEmpty {
                            symbolDisclosure(
                                "Missing host dependencies",
                                symbols: model.dependencyDiagnostics.missingRequiredDependencies,
                                isExpanded: $showDependencies
                            )
                        }
                        if !model.symbolDiagnostics.missingRequiredSymbols.isEmpty {
                            symbolDisclosure(
                                "Missing required symbols",
                                symbols: model.symbolDiagnostics.missingRequiredSymbols,
                                isExpanded: $showRequiredSymbols
                            )
                        }
                    }
                } else {
                    Section {
                        Label(
                            "All required runtime components are available",
                            systemImage: "checkmark.circle.fill"
                        )
                        .foregroundStyle(.green)
                    }
                }

                if !model.symbolDiagnostics.missingOptionalSymbols.isEmpty {
                    Section {
                        symbolDisclosure(
                            "Unavailable optional features",
                            symbols: model.symbolDiagnostics.missingOptionalSymbols,
                            isExpanded: $showOptionalSymbols
                        )
                    }
                }

                Section {
                    DailyScoresCard()
                } header: {
                    Text("Daily scores")
                } footer: {
                    Text("Report last night to score it. Baselines show value @ confidence; — is withheld. Start a session first so the night's values are stored.")
                }

                Section {
                    LabeledContent("Total", value: ByteCountFormatter.string(fromByteCount: model.storageUsage?.totalBytes ?? 0, countStyle: .file))
                    LabeledContent("Pending sync", value: "\(model.storageUsage?.pendingSync ?? 0)")

                    ReliableDisclosureGroup("Storage details and tools", isExpanded: $showStorageDetails) {
                        VStack(spacing: 12) {
                            LabeledContent("Sessions", value: "\(model.storageUsage?.sessionCount ?? 0)")
                            LabeledContent("Artifacts", value: "\(model.storageUsage?.artifactCount ?? 0)")

                            Button {
                                model.refreshRuntimeData()
                            } label: {
                                Label("Refresh Storage", systemImage: "arrow.clockwise")
                            }
                            .disabled(!model.isInitialized)

                            Button {
                                Task { await model.repairOrphanSessions() }
                            } label: {
                                Label("Repair Orphan Sessions", systemImage: "wrench.and.screwdriver")
                            }
                            .disabled(!model.isInitialized || model.isBusy)
                        }
                        .padding(.top, 10)
                    }

                    ReliableDisclosureGroup(
                        "Session catalog (\(model.sessions.count))",
                        isExpanded: $showSessionCatalog
                    ) {
                        Group {
                            if model.sessions.isEmpty {
                                Text("No stored sessions")
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(model.sessions, id: \.sessionId) { session in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(session.sessionId)
                                            .font(.caption.monospaced())
                                        Text("\(session.mode) · \(session.state)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .padding(.top, 10)
                    }

                    Button(role: .destructive) {
                        showWipeConfirmation = true
                    } label: {
                        Label("Wipe local data", systemImage: "trash")
                    }
                    .disabled(!model.isInitialized || model.isBusy)
                } header: {
                    Text("Local data")
                } footer: {
                    Text("Wiping deletes local sessions, consent records and learned baselines for this subject.")
                }

                Section {
                    ReliableDisclosureGroup("Advanced SDK surfaces", isExpanded: $showAdvanced) {
                        VStack(spacing: 10) {
                            advancedRow(
                                "Sync spaces",
                                available: model.isInitialized && Synheart.syncReadinessSnapshot != nil
                            )
                            advancedRow(
                                "Typed baselines",
                                available: model.isInitialized,
                                detail: "\(Synheart.baselineSnapshots.all.count) cached"
                            )
                            advancedRow(
                                "HSI history",
                                available: model.isInitialized,
                                detail: "\(Synheart.hsiHistoryCount) windows"
                            )
                            advancedRow(
                                "Syni service",
                                available: model.isInitialized && Synheart.syniService != nil
                            )
                            advancedRow("Privacy & deletion", available: model.isInitialized)
                            advancedRow("Personalization", available: model.isInitialized)

                            Text("These APIs are intentionally summarized here. Destructive and credentialed flows belong in dedicated integration tests.")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.top, 8)
                    }
                } footer: {
                    Text("Optional capabilities")
                        .foregroundStyle(.tertiary)
                }

                Section {
                    ReliableDisclosureGroup("Parity Lab", isExpanded: $showParityLab) {
                        ParityLabView()
                    }
                } footer: {
                    Text("Internal validation")
                        .foregroundStyle(.tertiary)
                }

                Section {
                    ReliableDisclosureGroup("Runtime counters", isExpanded: $showRuntimeCounters) {
                        VStack(spacing: 10) {
                            detailRow("SDK version", Synheart.sdkVersion)
                            detailRow("HSI frames", "\(model.rawFrameCount)")
                            detailRow("Stored sessions", "\(model.sessions.count)")
                            detailRow("Lab ABI", Synheart.isLabAvailable ? "Available" : "Unavailable")
                        }
                        .padding(.top, 8)
                    }
                } footer: {
                    Text("Additional integration detail")
                        .foregroundStyle(.tertiary)
                }

                Section {
                    Button {
                        ExampleHaptics.selection()
                        UIPasteboard.general.string = model.diagnosticsText()
                        copiedDiagnostics = true
                    } label: {
                        Label(
                            copiedDiagnostics ? "Diagnostics Copied" : "Copy Diagnostics",
                            systemImage: copiedDiagnostics ? "checkmark" : "doc.on.doc"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .navigationTitle("Runtime")
            .onAppear { model.refreshRuntimeData() }
            .alert("Wipe local data?", isPresented: $showWipeConfirmation) {
                Button("Cancel", role: .cancel) {}
                Button("Wipe", role: .destructive) {
                    Task { await model.wipeLocalData() }
                }
            } message: {
                Text("This cannot be undone. Baselines will restart from cold.")
            }
            .onChange(of: runtimeIsHealthy) { healthy in
                if healthy { ExampleHaptics.success() }
            }
            .sheet(isPresented: $showDiagnosticsCode) {
                SwiftCodeSheet(
                    snippet: ExampleCodeSnippets.diagnostics(
                        isCompatible: model.symbolDiagnostics.isCompatible,
                        runtimeVersion: Synheart.runtimeVersion
                    )
                )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private var healthSummary: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: runtimeIsHealthy ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(runtimeIsHealthy ? .green : .orange)
                .frame(width: 32)
                .scaleEffect(runtimeIsHealthy && !reduceMotion ? 1.04 : 1)
                .animation(reduceMotion ? nil : ExampleMotion.success, value: runtimeIsHealthy)

            VStack(alignment: .leading, spacing: 4) {
                Text(runtimeIsHealthy ? "Runtime is healthy" : "Runtime needs attention")
                    .font(.title3.bold())
                Text(runtimeIsHealthy
                    ? "The required ABI and host dependencies are available."
                    : "Expand the compatibility details to see what is missing.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            CodeSnippetButton(accessibilityLabel: "View runtime diagnostics code") {
                ExampleHaptics.selection()
                showDiagnosticsCode = true
            }
        }
        .padding(.vertical, 6)
    }

    private func advancedRow(
        _ title: String,
        available: Bool,
        detail: String? = nil
    ) -> some View {
        HStack(spacing: 9) {
            Circle()
                .fill(available ? Color.green.opacity(0.8) : Color.secondary.opacity(0.3))
                .frame(width: 6, height: 6)
            Text(title)
            Spacer()
            Text(detail ?? (available ? "Available" : "Unavailable"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func diagnosticRow(
        _ title: String,
        value: String,
        healthy: Bool
    ) -> some View {
        HStack {
            Label(
                title,
                systemImage: healthy ? "checkmark.circle.fill" : "xmark.circle.fill"
            )
            .foregroundStyle(healthy ? .green : .red)
            Spacer()
            Text(value)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func detailRow(
        _ title: String,
        _ value: String,
        monospaced: Bool = false
    ) -> some View {
        LabeledContent(title) {
            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private func symbolDisclosure(
        _ title: String,
        symbols: [String],
        isExpanded: Binding<Bool>
    ) -> some View {
        ReliableDisclosureGroup("\(title) (\(symbols.count))", isExpanded: isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(symbols, id: \.self) { symbol in
                    Text(symbol)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 8)
        }
    }
}
