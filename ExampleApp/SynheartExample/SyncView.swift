import SwiftUI
import SynheartCore
import UIKit

/// Sync space and HSI sharing between a person's devices.
///
/// The order a host follows: sync enabled in the config, cloud-upload consent
/// and a registered device, then create or join a space, then turn sharing on.
/// `checkSyncReadiness` names the first of those that is missing.
@MainActor
final class SpaceModel: ObservableObject {
    struct Device: Identifiable {
        let id: String
        let name: String
        let revoked: Bool
    }

    @Published private(set) var busy: String?
    @Published private(set) var error: String?
    @Published private(set) var readiness = "unknown"
    @Published private(set) var spaceId: String?
    /// Shown once, right after the space is created; the SDK does not keep it.
    @Published private(set) var recoveryKey: String?
    @Published private(set) var pairingToken: String?
    @Published private(set) var pairingExpiresAt: Date?
    @Published private(set) var devices: [Device] = []
    @Published private(set) var sharing = false
    @Published private(set) var timeline: SpaceTimeline?
    @Published private(set) var insights: SpaceInsights?

    private static let sharingKey = "example.space.sharing"

    var supported: Bool { Synheart.spaceSharingSupported }

    /// Call after every `initialize`. The runtime does not remember that
    /// sharing is on, so the host keeps the person's choice and applies it.
    func restore() async {
        Synheart.activate(.synsync)
        await refreshLocal()
        guard spaceId != nil, UserDefaults.standard.bool(forKey: Self.sharingKey) else { return }
        await run("Turning sharing on") {
            self.sharing = try await Synheart.setSpaceSharing(true) == true
        }
    }

    func create() async {
        await run("Creating the space") {
            let space = try self.unwrap(await Synheart.syncCreateSpace(deviceName: UIDevice.current.name))
            self.recoveryKey = space["recovery_key"] as? String
            try await self.loadDevices()
        }
    }

    func pair() async {
        await run("Making a code") {
            let pairing = try self.unwrap(await Synheart.syncGeneratePairing())
            self.pairingToken = pairing["token"] as? String
            self.pairingExpiresAt = (pairing["expires_in"] as? NSNumber)
                .map { Date().addingTimeInterval($0.doubleValue) }
        }
    }

    func join(_ token: String) async {
        await run("Joining the space") {
            _ = try self.unwrap(await Synheart.syncJoinSpace(
                pairingToken: token.trimmingCharacters(in: .whitespacesAndNewlines),
                deviceName: UIDevice.current.name
            ))
            try await self.loadDevices()
        }
    }

    func setSharing(_ enabled: Bool) async {
        await run(enabled ? "Turning sharing on" : "Turning sharing off") {
            self.sharing = try await Synheart.setSpaceSharing(enabled) == true
            UserDefaults.standard.set(self.sharing, forKey: Self.sharingKey)
        }
    }

    /// Runs the exchange now, then reads what the local timeline holds.
    func refresh() async {
        await run("Refreshing") {
            if self.sharing { try Synheart.spaceSyncNow() }
            if self.spaceId != nil { try await self.loadDevices() }
            self.insights = try await Synheart.spaceInsights(span: .day, maxFacts: 5)
        }
    }

    func leave() async {
        await run("Leaving the space") {
            _ = try self.unwrap(await Synheart.syncLeaveSpace())
            UserDefaults.standard.removeObject(forKey: Self.sharingKey)
            self.sharing = false
            self.recoveryKey = nil
            self.pairingToken = nil
            self.devices = []
        }
    }

    func reset() {
        error = nil
        spaceId = nil
        recoveryKey = nil
        pairingToken = nil
        devices = []
        sharing = false
        timeline = nil
        insights = nil
    }

    /// Local reads, plus the roster when a device has no name yet.
    func refreshLocal() async {
        readiness = await Synheart.checkSyncReadiness(operation: .syncNow).code.rawValue
        spaceId = (try? Synheart.getSyncStatus())?.syncSpaceId
        timeline = try? Synheart.spaceTimeline(from: Date().addingTimeInterval(-86_400), to: Date())
        await nameNewDevices()
    }

    /// A device that joined after the last roster read has windows but no name.
    private func nameNewDevices() async {
        let known = devices.map(\.id)
        guard spaceId != nil, let series = timeline?.series,
              series.contains(where: { !known.contains($0.origin) }) else { return }
        // Offline, the rows keep showing ids until the next refresh.
        try? await loadDevices()
    }

    private func loadDevices() async throws {
        let roster = try unwrap(await Synheart.syncListDevices())
        devices = (roster["devices"] as? [[String: Any]] ?? []).map {
            Device(
                id: $0["device_id"] as? String ?? "",
                name: $0["device_name"] as? String ?? "Unnamed device",
                revoked: $0["revoked"] as? Bool ?? false
            )
        }
    }

    /// The raw sync calls return a failure as `{"error": …}` instead of
    /// throwing it.
    private func unwrap(_ map: [String: Any]?) throws -> [String: Any] {
        guard let map else { throw SpaceExampleError(message: "The runtime returned nothing") }
        guard let error = map["error"] else { return map }
        let detail = error as? [String: Any]
        let code = detail?["code"] ?? map["code"]
        let message = detail?["message"] ?? map["message"] ?? error
        throw SpaceExampleError(message: [code, message].compactMap { $0 }.map { "\($0)" }.joined(separator: "\n"))
    }

    private func run(_ label: String, _ body: () async throws -> Void) async {
        guard busy == nil else { return }
        busy = label
        error = nil
        do {
            try await body()
        } catch let failure as NativeOperationFailure {
            error = "\(label) failed: \(failure.code)\n\(failure.message)"
        } catch let failure {
            error = "\(label) failed: \(failure.localizedDescription)"
        }
        busy = nil
        await refreshLocal()
    }
}

private struct SpaceExampleError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Step 4: create or join a sync space, then share HSI between its devices.
struct SyncView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var space: SpaceModel
    @State private var code = ""
    @FocusState private var codeFocused: Bool

    private var idle: Bool { space.busy == nil && model.isInitialized }

    var body: some View {
        NavigationStack {
            List {
                spaceSection
                sharingSection
                timelineSection
                Section("Today's insights") {
                    let facts = space.insights?.facts ?? []
                    if facts.isEmpty { Text("None yet. Most kinds need several days of history.").foregroundStyle(.secondary) }
                    ForEach(facts, id: \.id) { fact in
                        LabeledContent(
                            fact.member,
                            value: [fact.kind, fact.direction, fact.scope].compactMap { $0 }.joined(separator: " · ")
                        )
                    }
                }
            }
            .navigationTitle("Sync")
            .task { if model.isInitialized { await space.refreshLocal() } }
        }
    }

    private var spaceSection: some View {
        Section {
            LabeledContent("Readiness", value: space.readiness)
            LabeledContent("Space", value: space.spaceId ?? "None")
            if space.spaceId == nil {
                Button("Create a space") { Task { await space.create() } }
                    .disabled(!idle)
                TextField("Pairing code", text: $code)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($codeFocused)
                Button(space.busy ?? "Join with this code") {
                    codeFocused = false
                    Task {
                        await space.join(code)
                        if space.spaceId != nil { code = "" }
                    }
                }
                .disabled(!idle || code.trimmingCharacters(in: .whitespaces).isEmpty)
            } else {
                if let key = space.recoveryKey {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Recovery key, shown once").font(.caption)
                        Text(key).font(.callout.monospaced()).textSelection(.enabled)
                    }
                }
                ForEach(space.devices.filter { !$0.revoked }) { Text($0.name) }
                Button("Make a pairing code") { Task { await space.pair() } }
                    .disabled(!idle)
                if let token = space.pairingToken {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(token).font(.body.monospaced().bold()).textSelection(.enabled)
                        if let expiry = space.pairingExpiresAt {
                            Text("Valid until \(expiry.formatted(date: .omitted, time: .shortened)), for one device.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Button("Leave this space", role: .destructive) { Task { await space.leave() } }
                    .disabled(!idle)
            }
            // Next to the buttons that cause it, so it is never scrolled away.
            if let error = space.error {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        } header: {
            Text("Sync space")
        } footer: {
            Text(space.busy ?? "The devices of one person. Needs cloud-upload consent and a registered device.")
        }
    }

    private var sharingSection: some View {
        Section {
            Toggle("Share with my other devices", isOn: Binding(
                get: { space.sharing },
                set: { enabled in Task { await space.setSharing(enabled) } }
            ))
            .disabled(!idle || space.spaceId == nil || !space.supported)
            Button("Share now and refresh") { Task { await space.refresh() } }
                .disabled(!idle)
        } header: {
            Text("HSI sharing")
        } footer: {
            Text(space.supported
                ? "Windows travel end-to-end encrypted, sealed per quarter hour, so new ones can take 15 minutes to arrive. The runtime forgets this at exit, so the app turns it on again at every launch."
                : "Not supported here: needs runtime 0.47.0 and the Secure Enclave.")
        }
    }

    private var timelineSection: some View {
        Section {
            let series = space.timeline?.series ?? []
            if series.isEmpty { Text("No windows yet.").foregroundStyle(.secondary) }
            ForEach(series, id: \.origin) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(name(of: item)).font(.headline)
                    ForEach(item.members.keys.sorted(), id: \.self) { member in
                        if let points = item.members[member], let last = points.last {
                            LabeledContent(member, value: String(
                                format: "%.2f at %@ · %d windows",
                                last.mean,
                                last.start.formatted(date: .omitted, time: .shortened),
                                points.reduce(0) { $0 + $1.count }
                            ))
                            .font(.caption)
                        }
                    }
                }
            }
        } header: {
            Text("Last 24 hours, by device")
        } footer: {
            Text("Read from the local timeline. A device appears once one of its windows has arrived.")
        }
    }

    private func name(of series: SpaceTimelineSeries) -> String {
        let name = space.devices.first { $0.id == series.origin }?.name ?? series.origin
        return series.thisDevice ? "\(name) (this device)" : name
    }
}
