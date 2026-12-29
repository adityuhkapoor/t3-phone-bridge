import ActivityKit
import SwiftUI
import WidgetKit

@main
struct T3BridgeLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        T3BridgeLiveActivityWidget()
    }
}

struct T3BridgeLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: T3BridgeActivityAttributes.self) { context in
            LockScreenView(state: context.state.trusted(isStale: context.isStale))
                .activityBackgroundTint(.black.opacity(0.82))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let state = context.state.trusted(isStale: context.isStale)
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading, priority: 1) {
                    PhaseBadge(state: state, diameter: 48)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    PhaseText(state: state)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    SessionMeter(state: state)
                        .padding(.trailing, 4)
                }
            } compactLeading: {
                PhaseGlyph(phase: state.phase, action: state.action, size: 15)
                    .padding(.leading, 2)
                    .accessibilityHidden(true)
            } compactTrailing: {
                CompactLabel(phase: state.phase)
            } minimal: {
                PhaseGlyph(phase: state.phase, action: state.action, size: 14)
            }
            .keylineTint(state.phase.tint)
        }
    }
}

private extension T3BridgeActivityAttributes.ContentState {
    /// A stale activity means the app stopped reporting; claiming "Cooking" would be a lie.
    func trusted(isStale: Bool) -> Self {
        guard isStale else { return self }
        return Self(phase: .paused, summary: "", action: "", wdaReady: false, rttMs: nil, sessionEndsAt: nil)
    }
}
