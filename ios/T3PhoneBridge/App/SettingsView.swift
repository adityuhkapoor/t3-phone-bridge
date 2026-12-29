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

    var body: some View {
        NavigationStack {
            Form {
                feedbackSection
                controlSection
                gatewaySection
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

    private var controlSection: some View {
        Section("Control") {
            Toggle("Auto-Start on Launch", isOn: $controller.autoStartOnLaunch)
                .tint(T3Palette.emerald)
            Toggle("Auto-Resume on Unlock", isOn: $controller.autoResumeOnUnlock)
                .tint(T3Palette.emerald)
            Picker("Auto-Off When Locked", selection: $controller.lockAutoOff) {
                ForEach(LockAutoOff.allCases) { Text($0.label).tag($0) }
            }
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
