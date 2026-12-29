import AppIntents
import SwiftUI

typealias LiveState = T3BridgeActivityAttributes.ContentState

struct LockScreenView: View {
    let state: LiveState

    var body: some View {
        HStack(spacing: 14) {
            PhaseBadge(state: state, diameter: 54)
            PhaseText(state: state)
            SessionControls(phase: state.phase)
        }
        .padding(16)
        .foregroundStyle(.white)
    }
}

/// What is happening, ringed by how long the session has left.
struct PhaseBadge: View {
    let state: LiveState
    let diameter: CGFloat

    var body: some View {
        ZStack {
            Circle().fill(state.phase.tint.opacity(0.16))
            CountdownRing(state: state)
            PhaseGlyph(phase: state.phase, action: state.action, size: diameter * 0.38)
                .accessibilityHidden(true)
        }
        .frame(width: diameter, height: diameter)
    }
}

/// Drained by iOS itself from two dates, with no updates from the app.
struct CountdownRing: View {
    let state: LiveState

    var body: some View {
        if let span = state.countdown {
            ProgressView(timerInterval: span, countsDown: true) {
                EmptyView()
            } currentValueLabel: {
                EmptyView()
            }
            .progressViewStyle(.circular)
            .tint(state.phase.tint)
            .accessibilityHidden(true)
        }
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
            HStack(spacing: 5) {
                // Control is the norm; only its absence earns a mark.
                if !state.wdaReady && state.phase.canTogglePause {
                    Image(systemName: "hand.raised.slash.fill")
                        .foregroundStyle(T3Palette.coral)
                        .accessibilityLabel("View only")
                }
                if let detail = state.phase.detail(summary: state.summary) {
                    Text(detail)
                } else if state.phase != .needsUser, let span = state.countdown {
                    Text(timerInterval: span, countsDown: true)
                        .monospacedDigit()
                }
            }
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.62))
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Works without opening the app. Glyphs only: everyone knows what pause and stop look like.
struct SessionControls: View {
    let phase: BridgePhase

    var body: some View {
        if phase != .offline {
            HStack(spacing: 8) {
                if phase.canTogglePause {
                    let paused = phase == .paused
                    Button(intent: TogglePauseBridgeIntent()) {
                        ControlDisc(
                            symbol: paused ? "play.fill" : "pause.fill",
                            tint: paused ? T3Palette.emerald : T3Palette.amber
                        )
                    }
                    .accessibilityLabel(paused ? "Resume" : "Pause")
                }
                Button(intent: StopBridgeIntent()) {
                    ControlDisc(symbol: "stop.fill", tint: T3Palette.coral)
                }
                .accessibilityLabel("Stop")
            }
            .buttonStyle(.plain)
        }
    }
}

private struct ControlDisc: View {
    let symbol: String
    let tint: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .bold))
            .foregroundStyle(tint)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 44, height: 44)
            .background(tint.opacity(0.20), in: Circle())
    }
}
