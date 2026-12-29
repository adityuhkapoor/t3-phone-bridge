import SwiftUI

typealias LiveState = T3BridgeActivityAttributes.ContentState

struct LockScreenView: View {
    let state: LiveState

    var body: some View {
        HStack(spacing: 14) {
            PhaseBadge(state: state, diameter: 54)
            PhaseText(state: state)
                .frame(maxWidth: .infinity, alignment: .leading)
            SessionMeter(state: state)
        }
        .padding(16)
        .foregroundStyle(.white)
        .accessibilityElement(children: .combine)
    }
}

struct PhaseBadge: View {
    let state: LiveState
    let diameter: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(state.phase.tint.opacity(0.20))
            PhaseGlyph(phase: state.phase, action: state.action, size: diameter * 0.44)
                .accessibilityHidden(true)
        }
        .frame(width: diameter, height: diameter)
    }
}

struct PhaseText: View {
    let state: LiveState

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(state.phase.headline(summary: state.summary))
                .font(.system(.title3, design: .rounded).bold())
                .foregroundStyle(.white)
                .lineLimit(state.phase == .needsUser ? 2 : 1)
                .minimumScaleFactor(0.8)
            if let detail = state.phase.detail(summary: state.summary) {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CompactLabel: View {
    let phase: BridgePhase

    var body: some View {
        Text(phase.label)
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .foregroundStyle(phase.tint)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.trailing, 2)
    }
}

/// Time left, link quality, and a mark when the agent can only watch.
struct SessionMeter: View {
    let state: LiveState

    var body: some View {
        if let end = state.sessionEndsAt, end > .now {
            VStack(alignment: .trailing, spacing: 5) {
                Text(timerInterval: Date.now...end, countsDown: true)
                    .font(.system(.subheadline, design: .rounded).weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.trailing)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                HStack(spacing: 7) {
                    // Control ready is the norm; only its absence earns a mark.
                    if !state.wdaReady && quality != nil {
                        Image(systemName: "hand.raised.slash.fill")
                            .foregroundStyle(T3Palette.amber)
                            .accessibilityLabel("View only")
                    }
                    if let quality {
                        Image(systemName: "cellularbars", variableValue: quality)
                            .foregroundStyle(.white.opacity(0.85))
                            .accessibilityLabel("Link quality")
                    }
                }
                .font(.caption2)
            }
            .frame(width: 58, alignment: .trailing)
        }
    }

    private var quality: Double? {
        guard let rtt = state.rttMs else { return nil }
        switch rtt {
        case ..<80: return 1
        case ..<200: return 0.75
        case ..<500: return 0.5
        default: return 0.25
        }
    }
}
