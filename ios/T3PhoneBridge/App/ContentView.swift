import ReplayKit
import SwiftUI
import UniformTypeIdentifiers

struct BroadcastPickerView: UIViewRepresentable {
    let preferredExtension: String

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 52, height: 52))
        picker.preferredExtension = preferredExtension
        picker.showsMicrophoneButton = false
        for subview in picker.subviews {
            if let button = subview as? UIButton {
                button.imageView?.tintColor = UIColor.white
                button.tintColor = UIColor.white
            }
        }
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        uiView.preferredExtension = preferredExtension
    }
}

struct ContentView: View {
    @ObservedObject var controller: BridgeController
    @State private var showPairingImporter = false
    @State private var showSettingsSheet = false
    @State private var setupURLDraft = ""
    @State private var newProfileName = ""
    @State private var newProfileURL = ""

    private var accentColor: Color {
        switch controller.status.parsedState {
        case .connected, .active:
            return Color(red: 0.22, green: 0.85, blue: 0.56)
        case .screenOnly, .connecting, .reconnecting, .mountingDDI, .launchingWDA:
            return Color(red: 0.98, green: 0.72, blue: 0.22)
        case .error:
            return Color(red: 0.96, green: 0.34, blue: 0.36)
        case .idle, .stopping:
            return Color(red: 0.35, green: 0.58, blue: 0.98)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if controller.needsGatewaySetup {
                        firstRunSetupCard
                    }
                    statusHeroCard
                    controlsCard

                    if let message = controller.bannerMessage {
                        Text(message)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    }

                    gate0Card
                    authAndPairingCard
                }
                .padding(16)
            }
            .background(Color(red: 0.05, green: 0.06, blue: 0.08).ignoresSafeArea())
            .navigationTitle("T3 Bridge")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                    }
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
            .sheet(isPresented: $showSettingsSheet) {
                settingsSheet
            }
            .task {
                if controller.probeReport == nil {
                    await controller.runGate0Probe()
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var firstRunSetupCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Gateway Setup")
                .font(.headline)
            TextField("https://your-gateway.example", text: $setupURLDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .padding(10)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            Button {
                controller.saveGatewayProfile(name: "", httpsURL: setupURLDraft)
                setupURLDraft = ""
            } label: {
                Text("Save Gateway")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color(red: 0.22, green: 0.85, blue: 0.56), in: RoundedRectangle(cornerRadius: 10))
            }
            .disabled(setupURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(16)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 20))
    }

    private var statusHeroCard: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .stroke(accentColor.opacity(0.22), lineWidth: 6)
                    .frame(width: 96, height: 96)
                Circle()
                    .trim(from: 0, to: controller.isSessionActive ? CGFloat(controller.remainingSeconds / BridgeDefaults.sessionDurationSeconds) : 1.0)
                    .stroke(accentColor, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .frame(width: 96, height: 96)
                    .animation(.easeInOut(duration: 0.35), value: controller.remainingSeconds)
                VStack(spacing: 2) {
                    Image(systemName: controller.isSessionActive ? "antenna.radiowaves.left.and.right" : "power")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(accentColor)
                    if controller.isSessionActive {
                        Text(controller.formattedCountdown())
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Text(controller.status.parsedState.label)
                .font(.title3.weight(.semibold))

            if controller.isScreenOnlyActive {
                Text("Screen Live — enable Wi-Fi/Hotspot for tap")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(red: 0.98, green: 0.72, blue: 0.22))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Color(red: 0.98, green: 0.72, blue: 0.22).opacity(0.14), in: Capsule())
            }

            HStack(spacing: 20) {
                metricCell(label: "WDA", active: controller.status.wdaReady)
                metricCell(label: "WSS", active: controller.status.wsConnected)
                metricCell(label: "Screen", active: controller.broadcastLive || controller.status.framesSent > 0)
            }

            if controller.isSessionActive || controller.status.framesSent > 0 {
                HStack(spacing: 12) {
                    statBadge(title: "Frames", value: "\(controller.status.framesSent)")
                    statBadge(title: "Sent", value: controller.formattedBytes(controller.status.bytesSent))
                    statBadge(title: "Syslog", value: "\(controller.status.syslogLines)")
                    statBadge(title: "RTT", value: controller.status.rttMs.map { "\($0) ms" } ?? "-")
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22)
        .padding(.horizontal, 16)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 20))
    }

    private var controlsCard: some View {
        HStack(spacing: 12) {
            Button {
                if controller.isSessionActive {
                    controller.stopSession()
                } else {
                    Task { await controller.startSession() }
                }
            } label: {
                HStack(spacing: 8) {
                    if controller.isBusy {
                        ProgressView()
                            .tint(.black)
                    } else {
                        Image(systemName: controller.isSessionActive ? "stop.fill" : "play.fill")
                    }
                    Text(controller.isSessionActive ? "Stop Session" : "Start Session")
                        .font(.headline)
                }
                .foregroundStyle(controller.isSessionActive ? Color.white : Color.black)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(
                    controller.isSessionActive
                        ? Color(red: 0.90, green: 0.25, blue: 0.28)
                        : Color(red: 0.22, green: 0.85, blue: 0.56),
                    in: RoundedRectangle(cornerRadius: 14)
                )
            }
            .disabled(controller.isBusy || controller.needsGatewaySetup)

            ZStack {
                RoundedRectangle(cornerRadius: 14)
                    .fill(controller.broadcastLive ? Color(red: 0.95, green: 0.30, blue: 0.32) : Color.white.opacity(0.12))
                    .frame(width: 56, height: 52)
                BroadcastPickerView(preferredExtension: BridgeDefaults.broadcastExtensionBundleID)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Broadcast Screen")
        }
    }

    private var gate0Card: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Network Probe")
                    .font(.headline)
                Spacer()
                if controller.probeReport != nil {
                    Button {
                        controller.copyProbeJSON()
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.subheadline)
                            .padding(8)
                            .background(Color.white.opacity(0.10), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy Probe JSON")
                }
                Button {
                    Task { await controller.runGate0Probe() }
                } label: {
                    HStack(spacing: 6) {
                        if controller.isProbing {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "waveform.path.ecg")
                        }
                        Text("Probe All")
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.white.opacity(0.10), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(controller.isProbing)
            }

            if let report = controller.probeReport {
                Text(report.verdict)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                        (report.winningPairingEndpoint != nil || report.wdaReachable)
                            ? Color(red: 0.22, green: 0.85, blue: 0.56)
                            : Color(red: 0.98, green: 0.72, blue: 0.22)
                    )

                HStack(spacing: 8) {
                    interfacePill(label: "bridge", up: report.bridge100Present)
                    interfacePill(label: "en0", up: report.wifiActive)
                    interfacePill(label: "pdp", up: report.cellularActive)
                    interfacePill(label: "utun", up: !report.utunInterfaces.isEmpty)
                }

                VStack(spacing: 8) {
                    // Clean-room DDI XCTAutomationSupport row
                    HStack {
                        Circle()
                            .fill(
                                report.ddiAutomation.isUsable
                                    ? Color(red: 0.22, green: 0.85, blue: 0.56)
                                    : (report.ddiAutomation.dlopenOK
                                        ? Color(red: 0.98, green: 0.72, blue: 0.22)
                                        : Color.red.opacity(0.70))
                            )
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("DDI XCTestCore / testmanagerd")
                                .font(.caption.weight(.semibold))
                            Text(report.ddiAutomation.detail)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                        }
                        Spacer()
                        Text(report.ddiAutomation.badgeText)
                            .font(.caption2.monospaced().weight(.semibold))
                            .foregroundStyle(
                                report.ddiAutomation.isUsable
                                    ? Color(red: 0.22, green: 0.85, blue: 0.56)
                                    : .secondary
                            )
                    }

                    Divider().overlay(Color.white.opacity(0.08))

                    ForEach(report.endpoints.prefix(8)) { item in
                        HStack {
                            Circle()
                                .fill(
                                    item.open
                                        ? Color(red: 0.22, green: 0.85, blue: 0.56)
                                        : (item.isLocalRejected
                                            ? Color(red: 0.98, green: 0.72, blue: 0.22)
                                            : Color.red.opacity(0.70))
                                )
                                .frame(width: 8, height: 8)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.label)
                                    .font(.caption.weight(.semibold))
                                Text(item.endpoint)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(
                                item.isVerifiedPairingOpen
                                    ? "RPPairing OK"
                                    : (item.open
                                        ? "\(item.latencyMs ?? 0) ms"
                                        : (item.isLocalRejected ? "local-rejected" : item.detail))
                            )
                                .font(.caption2.monospaced())
                                .foregroundStyle(
                                    item.open
                                        ? Color(red: 0.22, green: 0.85, blue: 0.56)
                                        : (item.isLocalRejected ? Color(red: 0.98, green: 0.72, blue: 0.22) : .secondary)
                                )
                                .lineLimit(1)
                        }
                    }
                }
            } else {
                Text("Probes bridge, Wi-Fi en0, cellular, utun, awdl0/llw0, and 10.7.0.1.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 20))
    }

    private var authAndPairingCard: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "person.badge.key.fill")
                    .foregroundStyle(
                        controller.authSession == nil
                            ? Color.secondary
                            : (controller.isAuthExpired
                                ? Color(red: 0.98, green: 0.72, blue: 0.22)
                                : Color(red: 0.22, green: 0.85, blue: 0.56))
                    )
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Passkey")
                        .font(.subheadline.weight(.semibold))
                    Text(
                        controller.authSession == nil
                            ? "Required"
                            : (controller.isAuthExpired ? "Expired — sign in" : "Authenticated")
                    )
                        .font(.caption)
                        .foregroundStyle(controller.isAuthExpired ? Color(red: 0.98, green: 0.72, blue: 0.22) : .secondary)
                }
                Spacer()
                Button(controller.authSession != nil ? "Re-auth" : "Sign In") {
                    Task { await controller.signInWithPasskey() }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.10), in: Capsule())
                .disabled(controller.needsGatewaySetup)
            }

            Divider().overlay(Color.white.opacity(0.08))

            HStack {
                Image(systemName: "faceid")
                    .foregroundStyle(controller.hasPairingFile ? Color(red: 0.22, green: 0.85, blue: 0.56) : .secondary)
                    .frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pairing File")
                        .font(.subheadline.weight(.semibold))
                    Text(controller.hasPairingFile ? "Keychain locked" : "Optional (Screen-Only without)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(controller.hasPairingFile ? "Replace" : "Import") {
                    showPairingImporter = true
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.10), in: Capsule())
            }

            if !controller.usesRealRustCore {
                Divider().overlay(Color.white.opacity(0.08))
                HStack {
                    Image(systemName: "shippingbox")
                        .foregroundStyle(Color(red: 0.98, green: 0.72, blue: 0.22))
                        .frame(width: 24)
                    Text("Core stub active")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
            }
        }
        .padding(16)
        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 20))
    }

    private var settingsSheet: some View {
        NavigationStack {
            Form {
                Section("Gateways") {
                    ForEach(controller.gatewayProfiles) { profile in
                        Button {
                            controller.selectGatewayProfile(profile)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(profile.name)
                                        .foregroundStyle(.primary)
                                    Text(profile.httpsURL)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if controller.gatewayBaseURL == profile.httpsURL {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color(red: 0.22, green: 0.85, blue: 0.56))
                                }
                            }
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) {
                                controller.removeGatewayProfile(profile)
                            }
                        }
                    }
                    TextField("Name (e.g. Mac)", text: $newProfileName)
                    TextField("https://gateway.example", text: $newProfileURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button("Add Gateway") {
                        controller.saveGatewayProfile(name: newProfileName, httpsURL: newProfileURL)
                        newProfileName = ""
                        newProfileURL = ""
                    }
                    .disabled(newProfileURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                Section("WebDriverAgent Runner") {
                    TextField("Bundle ID", text: $controller.runnerBundleID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("Keychain") {
                    if controller.authSession != nil {
                        Button("Clear Passkey Session", role: .destructive) {
                            controller.signOut()
                        }
                    }
                    if controller.hasPairingFile {
                        Button("Delete Pairing File", role: .destructive) {
                            controller.removePairing()
                        }
                    }
                }
                Section("Device Assets") {
                    LabeledContent("Network", value: controller.networkSummary)
                    LabeledContent("Cached DDI", value: controller.ddiPresent ? "Present" : "Missing")
                    LabeledContent("Broadcast ID", value: BridgeDefaults.broadcastExtensionBundleID)
                    LabeledContent("Ingest", value: "127.0.0.1:\(BridgeDefaults.ingestPort)")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showSettingsSheet = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func metricCell(label: String, active: Bool) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(active ? Color(red: 0.22, green: 0.85, blue: 0.56) : Color.white.opacity(0.22))
                .frame(width: 8, height: 8)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? .primary : .secondary)
        }
    }

    private func statBadge(title: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.caption.monospacedDigit().weight(.semibold))
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func interfacePill(label: String, up: Bool) -> some View {
        Text(label)
            .font(.caption2.monospaced().weight(.semibold))
            .foregroundStyle(up ? Color(red: 0.22, green: 0.85, blue: 0.56) : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(up ? Color(red: 0.22, green: 0.85, blue: 0.56).opacity(0.14) : Color.white.opacity(0.06), in: Capsule())
    }
}
