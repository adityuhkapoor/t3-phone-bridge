import SwiftUI

/// Diagnostics stay folded to one row until someone needs them.
struct NetworkProbeCard: View {
    @ObservedObject var controller: BridgeController
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                withAnimation(.smooth(duration: 0.3)) { expanded.toggle() }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "network")
                        .foregroundStyle(summaryTint)
                        .frame(width: 26)
                    Text("Network")
                    Spacer()
                    if controller.isProbing {
                        ProgressView().controlSize(.small)
                    }
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.body.weight(.medium))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")

            if expanded { details }
        }
    }

    private var summaryTint: Color {
        guard let report = controller.probeReport else { return .secondary }
        return Self.passes(report) ? T3Palette.emerald : T3Palette.amber
    }

    private static func passes(_ report: Gate0ProbeReport) -> Bool {
        report.winningPairingEndpoint != nil || report.wdaReachable || report.ddiAutomation.isUsable
    }

    @ViewBuilder
    private var details: some View {
        if let report = controller.probeReport {
            Text(report.verdict)
                .font(.footnote)
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                interface("bridge", report.bridge100Present)
                interface("en0", report.wifiActive)
                interface("pdp", report.cellularActive)
                interface("utun", !report.utunInterfaces.isEmpty)
            }

            VStack(spacing: 10) {
                row(
                    title: "testmanagerd",
                    subtitle: report.ddiAutomation.detail,
                    value: report.ddiAutomation.badgeText,
                    tint: report.ddiAutomation.isUsable
                        ? T3Palette.emerald
                        : (report.ddiAutomation.dlopenOK ? T3Palette.amber : T3Palette.coral)
                )
                ForEach(report.endpoints.prefix(8)) { item in
                    row(
                        title: item.label,
                        subtitle: item.endpoint,
                        value: Self.value(for: item),
                        tint: item.isLocalRejected
                            ? T3Palette.amber
                            : (item.open ? T3Palette.emerald : T3Palette.coral)
                    )
                }
            }
        }

        HStack(spacing: 10) {
            Button("Probe") { Task { await controller.runGate0Probe() } }
                .disabled(controller.isProbing)
            if controller.probeReport != nil {
                Button("Copy") { controller.copyProbeJSON() }
            }
        }
        .buttonStyle(SmallPillStyle())
    }

    private static func value(for item: EndpointProbeResult) -> String {
        if item.isVerifiedPairingOpen { return "paired" }
        if item.isLocalRejected { return "rejected" }
        if item.open { return "\(item.latencyMs ?? 0) ms" }
        return item.detail
    }

    private func row(title: String, subtitle: String, value: String, tint: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Circle().fill(tint).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.caption.weight(.semibold))
                Text(subtitle)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Text(value)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func interface(_ name: String, _ up: Bool) -> some View {
        Text(name)
            .font(.caption2.monospaced().weight(.semibold))
            .foregroundStyle(up ? T3Palette.emerald : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(up ? T3Palette.emerald.opacity(0.15) : T3Surface.card, in: Capsule())
            .accessibilityValue(up ? "Up" : "Down")
    }
}

struct SmallPillStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(T3Surface.control, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
    }
}
