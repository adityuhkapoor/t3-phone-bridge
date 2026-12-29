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
                        .frame(maxHeight: .infinity)
                        .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.center) {
                    PhaseText(state: state)
                        .frame(maxHeight: .infinity)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    SessionControls(phase: state.phase)
                        .frame(maxHeight: .infinity)
                        .padding(.trailing, 4)
                }
            } compactLeading: {
                PhaseGlyph(phase: state.phase, action: state.action, size: 15)
                    .padding(.leading, 2)
            } compactTrailing: {
                CountdownRing(state: state)
                    .frame(width: 17, height: 17)
                    .padding(.trailing, 2)
            } minimal: {
                PhaseGlyph(phase: state.phase, action: state.action, size: 14)
            }
            .keylineTint(state.phase.tint)
        }
    }
}

private extension T3BridgeActivityAttributes.ContentState {
    /// A stale activity means the app is gone, and its session with it. Claiming "Live" would be a lie.
    func trusted(isStale: Bool) -> Self {
        guard isStale else { return self }
        return Self(phase: .offline, summary: "", action: "", wdaReady: false, countdown: nil)
    }
}
