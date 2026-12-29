import SwiftUI

/// The whole app in one glance: color and glyph say what is happening, the arc says how much of the
/// sign-in lease is left, and motion means the agent has the phone.
struct HeroRing: View {
    let phase: BridgePhase
    var action: String = ""
    /// Increments on every agent action; each change sends one ripple.
    var pulse: UInt64 = 0
    var endsAt: Date?
    var duration: TimeInterval = 1

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    private let diameter: CGFloat = 216
    private let lineWidth: CGFloat = 16

    var body: some View {
        ZStack {
            halo
            Circle()
                .stroke(phase.tint.opacity(0.16), lineWidth: lineWidth)
            arc
            if phase == .acting && !reduceMotion {
                Ripple(tint: phase.tint, lineWidth: 3).id(pulse)
            }
            center
        }
        .frame(width: diameter, height: diameter)
        .padding(lineWidth / 2)
        .animation(.smooth(duration: 0.45), value: phase)
        .accessibilityHidden(true)
    }

    private var center: some View {
        VStack(spacing: 10) {
            Image(systemName: phase.symbol(action: action))
                .font(.system(size: 58, weight: .semibold))
                .foregroundStyle(phase.tint.gradient)
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.variableColor.iterative, isActive: phase == .cooking && !reduceMotion)
                .symbolEffect(.bounce, value: pulse)
                .frame(height: 66)
            if let endsAt, endsAt > .now {
                Text(timerInterval: Date.now...endsAt, countsDown: true)
                    .font(.system(.title3, design: .rounded).weight(.medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var arc: some View {
        switch phase {
        case .connecting, .reconnecting:
            Orbit(period: 1.4, paused: reduceMotion || scenePhase == .background) {
                sweep(0.24)
            }
        case .cooking:
            ZStack {
                lease
                Orbit(period: 2.6, paused: reduceMotion || scenePhase == .background) { comet }
            }
        default:
            lease
        }
    }

    @ViewBuilder
    private var lease: some View {
        if let endsAt {
            // One step per degree is as fine as the eye can follow; the digits count by themselves.
            TimelineView(.periodic(from: .now, by: max(1, duration / 360))) { context in
                let left = endsAt.timeIntervalSince(context.date) / max(duration, 1)
                sweep(min(1, max(0.004, left)))
            }
        }
    }

    /// Fitness-style arc: darker at the tail, full color at a lifted round cap.
    private func sweep(_ fraction: Double) -> some View {
        ZStack {
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(
                    AngularGradient(
                        colors: [phase.tint.opacity(0.62), phase.tint],
                        center: .center,
                        startAngle: .zero,
                        endAngle: .degrees(360 * fraction)
                    ),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
            Circle()
                .fill(phase.tint)
                .frame(width: lineWidth, height: lineWidth)
                .shadow(color: .black.opacity(0.45), radius: 3, x: 3)
                .offset(x: diameter / 2)
                .rotationEffect(.degrees(360 * fraction))
                .mask {
                    // Only the leading half may cast onto the track, never back onto the arc.
                    Circle().stroke(lineWidth: lineWidth)
                }
        }
        .rotationEffect(.degrees(-90))
    }

    private var comet: some View {
        Circle()
            .trim(from: 0, to: 0.30)
            .stroke(
                AngularGradient(
                    colors: [.white.opacity(0), .white.opacity(0.9)],
                    center: .center,
                    startAngle: .zero,
                    endAngle: .degrees(108)
                ),
                style: StrokeStyle(lineWidth: lineWidth * 0.42, lineCap: .round)
            )
            .blur(radius: 1.2)
            .shadow(color: phase.tint, radius: 8)
    }

    @ViewBuilder
    private var halo: some View {
        let glow = Circle()
            .fill(phase.tint)
            .blur(radius: 56)
            .padding(18)
        switch phase {
        case .cooking, .acting, .needsUser:
            Breath(period: phase == .needsUser ? 1.6 : 2.6, paused: reduceMotion || scenePhase == .background) { level in
                glow.opacity(0.14 + 0.16 * level)
            }
        case .done:
            glow.opacity(0.20)
        case .authExpired, .reconnecting:
            glow.opacity(0.14)
        default:
            glow.opacity(0.05)
        }
    }
}

private struct Orbit<Content: View>: View {
    let period: Double
    let paused: Bool
    @ViewBuilder let content: Content

    var body: some View {
        TimelineView(.animation(paused: paused)) { context in
            let turn = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
            content.rotationEffect(.degrees(360 * turn))
        }
    }
}

private struct Breath<Content: View>: View {
    let period: Double
    let paused: Bool
    @ViewBuilder let content: (Double) -> Content

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: paused)) { context in
            let t = context.date.timeIntervalSinceReferenceDate / period
            content(0.5 + 0.5 * sin(2 * .pi * t))
        }
    }
}

private struct Ripple: View {
    let tint: Color
    let lineWidth: CGFloat
    @State private var expanded = false

    var body: some View {
        Circle()
            .stroke(tint, lineWidth: lineWidth)
            .scaleEffect(expanded ? 0.94 : 0.34)
            .opacity(expanded ? 0 : 0.8)
            .onAppear {
                withAnimation(.easeOut(duration: 0.7)) { expanded = true }
            }
    }
}

struct HeroText: View {
    let phase: BridgePhase
    let summary: String

    var body: some View {
        VStack(spacing: 4) {
            Text(phase.headline(summary: summary))
                .font(.system(.largeTitle, design: .rounded).bold())
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .contentTransition(.opacity)
            // Reserves its line so the controls below never jump as the agent talks.
            Text(phase.detail(summary: summary) ?? " ")
                .font(.body)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .animation(.smooth(duration: 0.3), value: phase)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}
