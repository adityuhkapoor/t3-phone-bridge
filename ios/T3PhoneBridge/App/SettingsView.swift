import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var controller: BridgeController
    @ObservedObject var feedback: FeedbackCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var showPairingImporter = false
    @State private var newProfileName = ""
    @State private var newProfileURL = ""
    @State private var newMeshPeerURL = ""

    var body: some View {
        NavigationStack {
            Form {
                alwaysOnSection
                feedbackSection
                gatewaySection
                meshPeersSection
                pairingSection
                diagnosticsSection
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showPairingImporter,
                allowedContentTypes: [.propertyList, .xml, .data],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let first = urls.first {
                    controller.importPairing(url: first)
                }
            }
        }
        .preferredColorScheme(.dark)
        .task(id: scenePhase) { await feedback.refreshSystemPermissions() }
    }

    private var feedbackSection: some View {
        Section("Feedback") {
            Toggle("Live Activity", isOn: $feedback.liveActivityEnabled)
            if feedback.liveActivityEnabled && feedback.liveActivityBlocked {
                allowButton(UIApplication.openSettingsURLString)
            }
            Toggle("Handback Banners", isOn: $feedback.bannersEnabled)
            if feedback.bannersEnabled && feedback.bannersBlocked {
                allowButton(UIApplication.openNotificationSettingsURLString)
            }
            Toggle("Haptic Heads-Up", isOn: $feedback.hapticsEnabled)
        }
        .tint(T3Palette.emerald)
    }

    private func allowButton(_ target: String) -> some View {
        Button {
            if let url = URL(string: target) { openURL(url) }
        } label: {
            Label("Allow in iOS Settings", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(T3Palette.amber)
        }
    }

    private var gatewaySection: some View {
        Section("Gateway") {
            ForEach(controller.gatewayProfiles) { profile in
                Button {
                    controller.selectGatewayProfile(profile)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name).foregroundStyle(.primary)
                            if profile.name != URL(string: profile.httpsURL)?.host {
                                Text(profile.httpsURL)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        if controller.gatewayBaseURL == profile.httpsURL {
                            Image(systemName: "checkmark").foregroundStyle(T3Palette.emerald)
                        }
                    }
                }
                .swipeActions {
                    Button("Delete", role: .destructive) { controller.removeGatewayProfile(profile) }
                }
            }
            TextField("Name", text: $newProfileName)
            TextField("https://gateway.example", text: $newProfileURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("Add") {
                controller.saveGatewayProfile(name: newProfileName, httpsURL: newProfileURL)
                newProfileName = ""
                newProfileURL = ""
            }
            .disabled(newProfileURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var normalizedDraftPeer: String? {
        BridgeController.normalizePeerBaseURL(newMeshPeerURL)
    }

    private var meshPeersSection: some View {
        Section("Mesh Peers") {
            if controller.status.totalPeers > 1 {
                LabeledContent(
                    "Connected",
                    value: "\(controller.status.connectedPeers) of \(controller.status.totalPeers) peers"
                )
                .monospacedDigit()
            }
            ForEach(controller.meshPeerURLs, id: \.self) { peer in
                Text(peer)
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .swipeActions {
                        Button("Delete", role: .destructive) {
                            controller.removeMeshPeer(peer)
                        }
                    }
            }
            TextField("https://peer.example or ws://100.x.y.z:8443", text: $newMeshPeerURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.done)
                .onSubmit(addMeshPeer)
            Button("Add", action: addMeshPeer)
                .disabled(normalizedDraftPeer.map { draft in
                    controller.meshPeerURLs.contains { $0.lowercased() == draft.lowercased() }
                } ?? true)
        }
    }

    private func addMeshPeer() {
        if controller.addMeshPeer(newMeshPeerURL) {
            newMeshPeerURL = ""
        }
    }

    /// Every row says what it does, so nothing here needs a manual.
    private var alwaysOnSection: some View {
        Section("Always-On & Dark Phone") {
            Toggle(isOn: $controller.autoStartOnLaunch) {
                Text("Auto-Start on Launch")
                Text("Connects when you open the app")
            }
            Toggle(isOn: $controller.autoResumeOnUnlock) {
                Text("Auto-Resume on Unlock")
                Text("Goes live again, no extra tap")
            }
            Toggle(isOn: stealth) {
                Text("OLED Stealth Screen")
                Text(controller.isSessionActive
                    ? "Black screen, double-tap to wake"
                    : "Start a session to use this")
            }
            .disabled(!controller.isSessionActive)
            Picker(selection: $controller.lockAutoOff) {
                ForEach(LockAutoOff.allCases) { Text($0.label).tag($0) }
            } label: {
                Text("Auto-Off When Locked")
                Text("Ends a session left locked")
            }
        }
        .tint(T3Palette.emerald)
    }

    private var stealth: Binding<Bool> {
        Binding(
            get: { controller.stealthMode },
            set: { controller.setStealthMode($0) }
        )
    }

    private var pairingSection: some View {
        Section("Pairing & Runner") {
            LabeledContent("Pairing File") {
                Button(controller.hasPairingFile ? "Replace" : "Import") { showPairingImporter = true }
            }
            if controller.hasPairingFile {
                Button("Delete Pairing File", role: .destructive) { controller.removePairing() }
            }
            LabeledContent("Runner") {
                TextField("Bundle ID", text: $controller.runnerBundleID)
                    .multilineTextAlignment(.trailing)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        }
    }

    private var diagnosticsSection: some View {
        Section("Diagnostics") {
            LabeledContent("Frames", value: "\(controller.status.framesSent)")
            LabeledContent("Sent", value: controller.formattedBytes(controller.status.bytesSent))
            LabeledContent("Syslog", value: "\(controller.status.syslogLines)")
            LabeledContent("Transport", value: controller.status.transport)
            LabeledContent("Developer Image", value: controller.ddiPresent ? "Cached" : "Missing")
            LabeledContent("Core", value: controller.usesRealRustCore ? "Linked" : "Stub")
        }
        .monospacedDigit()
    }
}
