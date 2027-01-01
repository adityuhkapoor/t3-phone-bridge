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
    @Environment(\.scenePhase) private var scenePhase
    @State private var showSettings = false
    @State private var showDarkPhone = false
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
            .sheet(isPresented: $showDarkPhone) {
                DarkPhoneSetupSheet(controller: controller)
            }
            .task {
                if controller.probeReport == nil {
                    await controller.runGate0Probe()
                }
            }
        }
        .accessibilityHidden(controller.stealthMode)
        .overlay {
            if controller.stealthMode {
                StealthCurtainView { controller.setStealthMode(false) }
                    .transition(.opacity)
            }
        }
        .animation(.spring(duration: 0.35, bounce: 0), value: controller.stealthMode)
        .statusBarHidden(controller.stealthMode)
        .persistentSystemOverlays(controller.stealthMode ? .hidden : .automatic)
        .onChange(of: controller.stealthMode) { _, active in
            // A sheet floats above the curtain and would keep the screen lit.
            guard active else { return }
            showSettings = false
            showDarkPhone = false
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
            // Nobody sees the ring behind the curtain, so its animations rest as in the background.
            .environment(\.scenePhase, controller.stealthMode ? .background : scenePhase)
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

    /// Status only. Authorizing happens in the primary button.
    private var controlTile: some View {
        CapabilityTile(
            symbol: controller.control == .needsAuthorization ? "lock.fill" : "hand.tap.fill",
            title: "WDA",
            level: controlLevel,
            busy: controller.isAuthorizing
        )
        .accessibilityElement(children: .combine)
        .accessibilityValue(controlValue)
    }

    private var controlLevel: CapabilityTile.Level {
        switch controller.control {
        case .ready: return .good
        case .needsAuthorization: return .pending
        case .off, .waiting: return .off
        }
    }

    private var controlValue: String {
        switch controller.control {
        case .ready: return "Ready"
        case .needsAuthorization: return "Needs authorization"
        case .waiting: return "Starting"
        case .off: return "Off"
        }
    }

    private var linkLevel: CapabilityTile.Level {
        guard controller.isSessionActive else { return .off }
        if controller.phase == .authExpired { return .bad }
        guard controller.status.wsConnected else { return .pending }
        return (controller.status.rttMs ?? 0) >= 400 ? .pending : .good
    }

    // MARK: Actions

    private var primaryAction: some View {
        HStack(spacing: 10) {
            if controller.phase == .authExpired {
                Button {
                    Task { await controller.signInWithPasskey() }
                } label: {
                    PrimaryPill(title: "Use Passkey", symbol: "person.badge.key.fill", busy: controller.isBusy)
                }
                .disabled(controller.isBusy)
            } else if controller.automationSessionWedged && controller.isSessionActive && !controller.isPaused {
                Label("Swipe-quit and reopen T3 Bridge to reset control", systemImage: "arrow.counterclockwise.circle.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(T3Palette.amber)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .background(T3Palette.amber.opacity(0.14), in: Capsule())
            } else if needsControlAuthorization {
                Button {
                    Task { await controller.authorizeControl() }
                } label: {
                    PrimaryPill(title: "Authorize Control", symbol: "lock.open.fill", busy: controller.isAuthorizing)
                        // The pill is white with black text, so multiplying colors only the fill.
                        .colorMultiply(T3Palette.emerald)
                }
                .disabled(controller.isAuthorizing)
                .accessibilityHint("Asks for Face ID or your passcode")
            } else if controller.isSessionActive {
                Button { controller.togglePause() } label: {
                    PrimaryPill(
                        title: controller.isPaused ? "Resume" : "Pause",
                        symbol: controller.isPaused ? "play.fill" : "pause.fill",
                        tint: controller.isPaused ? nil : T3Palette.amber
                    )
                }
                stealthButton
            } else {
                Button {
                    Task { await controller.startSession() }
                } label: {
                    PrimaryPill(title: "Start", symbol: "play.fill", busy: controller.isBusy)
                }
                .disabled(controller.isBusy)
                .accessibilityLabel("Start session")
            }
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
    }

    /// A paused session offers Resume first, or pausing from the Live Activity would have no way back.
    private var needsControlAuthorization: Bool {
        controller.isSessionActive && controller.control == .needsAuthorization && !controller.isPaused
    }

    private var stealthButton: some View {
        let active = controller.stealthMode
        return Button { controller.toggleStealthMode() } label: {
            Image(systemName: active ? "moon.stars.fill" : "moon.fill")
                .font(.headline)
                .foregroundStyle(active ? T3Palette.emerald : T3Palette.slate)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 58, height: 58)
                .background((active ? T3Palette.emerald : T3Palette.slate).opacity(0.16), in: Circle())
                .overlay {
                    Circle()
                        .strokeBorder(T3Palette.emerald, lineWidth: 2)
                        .shadow(color: T3Palette.emerald.opacity(0.7), radius: 8)
                        .opacity(active ? 1 : 0)
                }
                .contentShape(Circle())
        }
        .accessibilityLabel("OLED Stealth")
        .accessibilityValue(active ? "On" : "Off")
        .accessibilityHint("Turns the screen black while agents keep working")
    }

    private var shadowedAuthHint: String? {
        if controller.automationSessionWedged {
            return "Swipe-quit and reopen T3 Bridge to reset control"
        }
        if controller.isSessionActive && controller.control == .needsAuthorization && controller.isPaused {
            return "Resume, then tap Authorize Control"
        }
        return nil
    }

    @ViewBuilder
    private var message: some View {
        if controller.automationSessionWedged && controller.isSessionActive && !controller.isPaused && controller.phase != .authExpired {
            EmptyView()
        } else if let hint = shadowedAuthHint {
            Text(hint)
                .font(.footnote.weight(.medium))
                .foregroundStyle(controller.automationSessionWedged ? T3Palette.amber : .secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        } else if let text = controller.bannerMessage {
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
                darkPhoneRow
                Divider().overlay(Color.white.opacity(0.06))
                passkeyRow
                Divider().overlay(Color.white.opacity(0.06))
            }
            NetworkProbeCard(controller: controller)
        }
        .padding(18)
        .background(T3Surface.card, in: T3Surface.tile)
        .padding(.top, 6)
    }

    private var darkPhoneRow: some View {
        Button { showDarkPhone = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "moon.fill")
                    .foregroundStyle(controller.isSessionActive ? T3Palette.emerald : Color.secondary)
                    .frame(width: 26)
                Text("Dark Phone & Mac")
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 8)
                if controller.isSessionActive {
                    Text("Stealth Ready")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(T3Palette.emerald)
                        .lineLimit(1)
                        .fixedSize()
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows how to use the phone with its screen off")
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

// MARK: - Stealth

/// Black pixels are off on OLED, so this is a dark phone with a live session behind it.
struct StealthCurtainView: View {
    let wake: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Color.black
            .overlay(alignment: .bottom) {
                HStack(spacing: 7) {
                    dot
                    Text("Stealth Active · Double-tap to wake")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white)
                }
                .opacity(0.22)
                .padding(.bottom, 44)
            }
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: wake)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Stealth screen active. Double tap to wake.")
            .accessibilityAddTraits([.isButton, .isModal])
            .accessibilityAction { wake() }
    }

    @ViewBuilder
    private var dot: some View {
        let circle = Circle().fill(T3Palette.emerald).frame(width: 6, height: 6)
        if reduceMotion {
            circle
        } else {
            circle.phaseAnimator([1.0, 0.3]) { view, level in
                view.opacity(level)
            } animation: { _ in
                .easeInOut(duration: 1.8)
            }
        }
    }
}

// MARK: - Dark phone sheet

/// Two ways to keep the phone dark, each with the button that does it.
struct DarkPhoneSetupSheet: View {
    @ObservedObject var controller: BridgeController
    @Environment(\.dismiss) private var dismiss
    @State private var isLocking = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    stealthCard
                    mirroringCard
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollBounceBehavior(.basedOnSize)
            .background(T3Surface.background.ignoresSafeArea())
            .navigationTitle("Dark Phone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
    }

    private var stealthCard: some View {
        card(symbol: "moon.fill", title: "OLED Stealth", subtitle: "Works anywhere, Wi-Fi or 5G") {
            Text("Tap the Moon and the screen goes black while agents keep working. Double-tap to wake.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            action(
                title: "Go Dark Now",
                symbol: "moon.fill",
                enabled: controller.isSessionActive,
                note: controller.isSessionActive
                    ? "Apps an agent opens stay at the lowest brightness."
                    : "Start a session first."
            ) {
                controller.setStealthMode(true)
            }
        }
    }

    private var mirroringCard: some View {
        card(symbol: "macbook.and.iphone", title: "iPhone Mirroring", subtitle: "Phone locked, used from your Mac") {
            Text("Stuck on “Connecting…”? Check these once on your Mac.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 16) {
                SetupStep(
                    number: 1,
                    title: "Turn off the firewall’s Stealth Mode",
                    detail: "System Settings → Network → Firewall → Options. Or run this on your Mac:",
                    command: "t3-phone-doctor.sh --fix"
                )
                SetupStep(
                    number: 2,
                    title: "Clear the path between them",
                    detail: "Same Wi-Fi, VPNs off, and MLO off if your router has Wi-Fi 7."
                )
                SetupStep(
                    number: 3,
                    title: "Pair once",
                    detail: "Open iPhone Mirroring and choose to authenticate Automatically."
                )
            }
            action(
                title: "Lock iPhone Now",
                symbol: "lock.fill",
                busy: isLocking,
                enabled: canLock && !isLocking,
                note: lockNote
            ) {
                Task {
                    isLocking = true
                    await controller.lockDevice()
                    isLocking = false
                }
            }
        }
    }

    private var canLock: Bool {
        controller.isSessionActive && controller.control == .ready
    }

    private var lockNote: String {
        if !controller.isSessionActive { return "Start a session first." }
        if !canLock { return "Authorize control first." }
        return "Then open iPhone Mirroring on your Mac. T3 agents wait until you unlock."
    }

    private func card<Content: View>(
        symbol: String,
        title: String,
        subtitle: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .background(T3Surface.control, in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.headline)
                    Text(subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            content()
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T3Surface.card, in: T3Surface.tile)
    }

    private func action(
        title: String,
        symbol: String,
        busy: Bool = false,
        enabled: Bool,
        note: String,
        perform: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 10) {
            Button(action: perform) {
                PrimaryPill(title: title, symbol: symbol, tint: .white, busy: busy)
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
            Text(note)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
    }
}

private struct SetupStep: View {
    let number: Int
    let title: String
    let detail: String
    var command: String?

    /// Remembered, because the steps are done on another device.
    @AppStorage private var done: Bool

    init(number: Int, title: String, detail: String, command: String? = nil) {
        self.number = number
        self.title = title
        self.detail = detail
        self.command = command
        _done = AppStorage(wrappedValue: false, "t3bridge.mirroringStep\(number)")
    }

    var body: some View {
        Button { done.toggle() } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                    .font(.title3)
                    .foregroundStyle(done ? T3Palette.emerald : .secondary)
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let command {
                        Text(command)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityValue(done ? "Done" : "Not done")
    }
}
