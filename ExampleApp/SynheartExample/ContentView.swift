import SwiftUI

/// One tab per step of the SDK lifecycle, in the order a host app performs
/// them. The Flutter and Kotlin examples use the same names and order.
struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedTab: AppTab = .setup
    @StateObject private var parityRunner = ParityTestRunner()

    var body: some View {
        TabView(selection: Binding(
            get: { selectedTab },
            set: { requestedTab in
                if requestedTab == .setup || model.isInitialized {
                    selectedTab = requestedTab
                } else {
                    selectedTab = .setup
                    model.reportInitializationRequired()
                }
            }
        )) {
            SetupView {
                selectedTab = .consent
            }
                .tabItem { Label("Setup", systemImage: "slider.horizontal.3") }
                .tag(AppTab.setup)

            ConsentView()
                .tabItem { Label("Consent", systemImage: "hand.raised") }
                .tag(AppTab.consent)

            SessionView()
                .tabItem { Label("Session", systemImage: "play.circle") }
                .tag(AppTab.session)

            SyncView(space: model.space)
                .tabItem { Label("Sync", systemImage: "arrow.triangle.2.circlepath") }
                .tag(AppTab.sync)

            RuntimeView()
                .environmentObject(parityRunner)
                .tabItem { Label("Runtime", systemImage: "waveform.path.ecg") }
                .tag(AppTab.runtime)
        }
        .overlay(alignment: .top) {
            if let error = model.lastError {
                ErrorBanner(message: error, dismiss: model.clearError)
                    .padding()
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            } else if let success = model.lastSuccess {
                SuccessBanner(message: success, dismiss: model.clearSuccess)
                    .padding()
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : ExampleMotion.gentle, value: model.lastError)
        .animation(reduceMotion ? nil : ExampleMotion.gentle, value: model.lastSuccess)
        .onChange(of: model.lastError) { error in
            if error != nil { ExampleHaptics.warning() }
        }
        .onChange(of: model.lastSuccess) { success in
            guard let success else { return }
            ExampleHaptics.success()
            Task {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if model.lastSuccess == success {
                    model.clearSuccess()
                }
            }
        }
        .task {
            await model.runAutomatedSessionStopProbeIfRequested()
            if CommandLine.arguments.contains("--run-parity-probe") {
                await parityRunner.run(model: model)
            }
        }
    }
}

private enum AppTab: Hashable {
    case setup
    case consent
    case session
    case sync
    case runtime
}
