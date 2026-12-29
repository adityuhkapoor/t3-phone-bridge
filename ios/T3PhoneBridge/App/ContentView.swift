import ReplayKit
import SwiftUI

/// Invisible system broadcast button stretched over the Screen tile.
struct BroadcastPickerOverlay: UIViewRepresentable {
    let preferredExtension: String

    func makeUIView(context: Context) -> PickerHost { PickerHost() }

    func updateUIView(_ host: PickerHost, context: Context) {
        host.picker.preferredExtension = preferredExtension
    }

    final class PickerHost: UIView {
        let picker = RPSystemBroadcastPickerView()

        init() {
            super.init(frame: .zero)
            picker.showsMicrophoneButton = false
            addSubview(picker)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func layoutSubviews() {
            super.layoutSubviews()
            picker.frame = bounds
            for case let button as UIButton in picker.subviews {
                button.frame = picker.bounds
                button.setImage(nil, for: .normal)
                button.accessibilityLabel = "Broadcast screen"
            }
        }
    }
}

struct ContentView: View {
    @ObservedObject var controller: BridgeController
    @State private var showSettings = false
    @State private var setupURLDraft = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if controller.needsGatewaySetup {
                        gatewaySetup
                    } else {
                        hero
                        tiles
                        primaryAction
                    }
                    message
                    moreCard
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(T3Surface.background.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: {
                        Image(systemName: "gearshape.fill")
                    }
                    .tint(.secondary)
                    .accessibilityLabel("Settings")
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
            .sheet(isPresented: $showSettings) {
                SettingsView(controller: controller, feedback: controller.feedback)
            }
            .task {
                if controller.probeReport == nil {
                    await controller.runGate0Probe()
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: Hero

    private var hero: some View {
        VStack(spacing: 22) {
            HeroRing(
                phase: controller.phase,
                action: controller.status.agentAction,
                pulse: controller.status.agentSeq,
                endsAt: controller.leaseEndsAt,
                duration: controller.leaseDuration
            )
            HeroText(phase: controller.phase, summary: controller.summary)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
        .padding(.bottom, 14)
    }

    // MARK: Capabilities

    private var tiles: some View {
        HStack(spacing: 10) {
            controlTile
            CapabilityTile(
                symbol: "bolt.horizontal.fill",
                title: "WSS",
                level: linkLevel,
                value: controller.status.wsConnected ? controller.status.rttMs.map { "\($0) ms" } : nil
            )
            .accessibilityElement(children: .combine)
            .accessibilityValue(controller.status.wsConnected ? "Connected" : "Disconnected")
            CapabilityTile(
                symbol: controller.broadcastLive ? "record.circle.fill" : "record.circle",
                title: "Screen",
                level: controller.broadcastLive ? .good : .off
            )
            .accessibilityHidden(true)
            .overlay {
                BroadcastPickerOverlay(preferredExtension: BridgeDefaults.broadcastExtensionBundleID)
            }
        }
    }

    @ViewBuilder
    private var controlTile: some View {
        if controller.control == .needsAuthorization {
            Button {
                Task { await controller.authorizeControl() }
            } label: {
                CapabilityTile(
                    symbol: "lock.fill",
                    title: "Authorize",
                    level: .pending,
                    busy: controller.isAuthorizing
                )
            }
            .buttonStyle(.plain)
            .disabled(controller.isAuthorizing)
        } else {
            CapabilityTile(
                symbol: "hand.tap.fill",
                title: "WDA",
                level: controller.control == .ready ? .good : .off
            )
            .accessibilityElement(children: .combine)
            .accessibilityValue(controller.control == .ready ? "Ready" : "Off")
        }
    }

    private var linkLevel: CapabilityTile.Level {
        guard controller.isSessionActive else { return .off }
        if controller.phase == .authExpired { return .bad }
        guard controller.status.wsConnected else { return .pending }
        return (controller.status.rttMs ?? 0) >= 400 ? .pending : .good
    }

    // MARK: Actions

    @ViewBuilder
    private var primaryAction: some View {
        if controller.phase == .authExpired {
            HStack(spacing: 10) {
                Button {
                    Task { await controller.signInWithPasskey() }
                } label: {
                    PrimaryPill(title: "Use Passkey", symbol: "person.badge.key.fill", busy: controller.isBusy)
                }
                .disabled(controller.isBusy)
                if controller.isSessionActive {
                    Button { controller.stopSession() } label: {
                        Image(systemName: "stop.fill")
                            .font(.headline)
                            .foregroundStyle(T3Palette.coral)
                            .frame(width: 58, height: 58)
                            .background(T3Palette.coral.opacity(0.16), in: Circle())
                    }
                    .accessibilityLabel("Stop session")
                }
            }
            .buttonStyle(.plain)
        } else {
            Button {
                if controller.isSessionActive {
                    controller.stopSession()
                } else {
                    Task { await controller.startSession() }
                }
            } label: {
                PrimaryPill(
                    title: controller.isSessionActive ? "Stop" : "Start",
                    symbol: controller.isSessionActive ? "stop.fill" : "play.fill",
                    quiet: controller.isSessionActive,
                    busy: controller.isBusy
                )
            }
            .buttonStyle(.plain)
            .disabled(controller.isBusy)
            .accessibilityLabel(controller.isSessionActive ? "Stop session" : "Start session")
        }
    }

    @ViewBuilder
    private var message: some View {
        if let text = controller.bannerMessage {
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        }
    }

    // MARK: Secondary

    private var moreCard: some View {
        VStack(spacing: 14) {
            if !controller.needsGatewaySetup {
                passkeyRow
                Divider().overlay(Color.white.opacity(0.06))
            }
            NetworkProbeCard(controller: controller)
        }
        .padding(18)
        .background(T3Surface.card, in: T3Surface.tile)
        .padding(.top, 6)
    }

    private var passkeyRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "person.badge.key.fill")
                .foregroundStyle(controller.authSession == nil ? Color.secondary : T3Palette.emerald)
                .frame(width: 26)
            Text("Passkey")
                .font(.body.weight(.medium))
            Spacer()
            if controller.authSession != nil {
                Menu {
                    Button("Renew", systemImage: "arrow.clockwise") {
                        Task { await controller.signInWithPasskey() }
                    }
                    Button("Sign Out", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                        controller.signOut()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 32, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Passkey options")
            } else if controller.phase != .authExpired {
                Button("Sign In") {
                    Task { await controller.signInWithPasskey() }
                }
                .buttonStyle(SmallPillStyle())
                .disabled(controller.isBusy)
            }
        }
        .frame(minHeight: 32)
        .accessibilityElement(children: .contain)
    }

    private var gatewaySetup: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Gateway")
                .font(.largeTitle.bold())
            TextField("https://gateway.example", text: $setupURLDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .submitLabel(.done)
                .onSubmit(saveGateway)
                .padding(.horizontal, 18)
                .frame(height: 54)
                .background(T3Surface.card, in: Capsule())
            Button(action: saveGateway) {
                PrimaryPill(title: "Save", symbol: "checkmark")
            }
            .buttonStyle(.plain)
            .disabled(setupURLDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.vertical, 24)
    }

    private func saveGateway() {
        controller.saveGatewayProfile(name: "", httpsURL: setupURLDraft)
        setupURLDraft = ""
    }
}
