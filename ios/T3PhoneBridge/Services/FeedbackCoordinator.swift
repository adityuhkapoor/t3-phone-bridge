import ActivityKit
import Foundation
import UIKit
import UserNotifications

/// Tells the person what the agent is doing while another app is on screen: Live Activity for
/// ongoing state, a banner when it is their turn, haptics for each action.
///
/// The controller calls `sync` on every status tick. This type decides what is worth surfacing, so
/// an unchanged state costs nothing. Everything is session-scoped: `end()` leaves nothing running.
@MainActor
final class FeedbackCoordinator: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    typealias ContentState = T3BridgeActivityAttributes.ContentState

    private enum Keys {
        static let liveActivity = "t3bridge.feedback.liveActivity"
        static let banners = "t3bridge.feedback.banners"
        static let haptics = "t3bridge.feedback.haptics"
    }

    private enum Timing {
        /// Attention states must hold this long, so a brief flicker never buzzes anyone.
        static let attentionHold: TimeInterval = 0.8
        /// The same request repeated within this window is one request.
        static let repeatWindow: TimeInterval = 30
        static let activityMinInterval: TimeInterval = 1
        /// Keeps `staleDate` ahead while the app lives. If the app dies, the activity goes stale.
        static let activityHeartbeat: TimeInterval = 60
        static let activityStaleAfter: TimeInterval = 180
        static let activityRequestRetry: TimeInterval = 5
    }

    private static let handbackID = "t3bridge.handback"
    private static let authID = "t3bridge.auth"

    @Published var liveActivityEnabled: Bool {
        didSet {
            UserDefaults.standard.set(liveActivityEnabled, forKey: Keys.liveActivity)
            if !liveActivityEnabled { endActivity() }
        }
    }
    @Published var bannersEnabled: Bool {
        didSet {
            UserDefaults.standard.set(bannersEnabled, forKey: Keys.banners)
            if bannersEnabled { requestBannerPermission() } else { clearBanners() }
        }
    }
    @Published var hapticsEnabled: Bool {
        didSet { UserDefaults.standard.set(hapticsEnabled, forKey: Keys.haptics) }
    }
    /// The app toggle is on but iOS itself is blocking it.
    @Published private(set) var bannersBlocked = false
    @Published private(set) var liveActivityBlocked = false

    private let impact = UIImpactFeedbackGenerator(style: .light)
    private let notice = UINotificationFeedbackGenerator()

    private var activity: Activity<T3BridgeActivityAttributes>?
    private var activityWork: Task<Void, Never>?
    private var lastPushed: ContentState?
    private var lastPushAt = Date.distantPast
    private var lastRequestAt = Date.distantPast
    private var activityDismissed = false

    private var lastActionEvent: UInt64 = 0
    private var candidate: (key: String, since: Date)?
    private var handledKey = ""
    private var lastHandback: (phase: BridgePhase, summary: String, at: Date)?
    private var authAlerted = false

    override init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [Keys.liveActivity: true, Keys.banners: true, Keys.haptics: true])
        liveActivityEnabled = defaults.bool(forKey: Keys.liveActivity)
        bannersEnabled = defaults.bool(forKey: Keys.banners)
        hapticsEnabled = defaults.bool(forKey: Keys.haptics)
        super.init()
        UNUserNotificationCenter.current().delegate = self
        endOrphanedActivities()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillTerminate),
            name: UIApplication.willTerminateNotification,
            object: nil
        )
    }

    // MARK: Session lifecycle

    func begin(event: UInt64) {
        lastActionEvent = event
        candidate = nil
        handledKey = ""
        lastHandback = nil
        authAlerted = false
        activityDismissed = false
        lastRequestAt = .distantPast
        clearBanners()
        if bannersEnabled { requestBannerPermission() }
    }

    func sync(_ state: ContentState, event: UInt64) {
        syncActivity(state)
        syncActionHaptic(state, event: event)
        syncAttention(state, event: event)
    }

    func end() {
        candidate = nil
        endActivity()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.handbackID])
    }

    /// Sign-in has lapsed. Safe to call repeatedly; it announces once per lapse.
    func announceAuthExpired() {
        guard !authAlerted else { return }
        authAlerted = true
        buzz(.warning)
        postBanner(id: Self.authID, title: "Session paused", body: "Open T3 Bridge to sign in")
    }

    func clearAuthExpired() {
        guard authAlerted else { return }
        authAlerted = false
        removeBanner(Self.authID)
    }

    func refreshSystemPermissions() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        bannersBlocked = settings.authorizationStatus == .denied
        liveActivityBlocked = !ActivityAuthorizationInfo().areActivitiesEnabled
    }

    // MARK: Live Activity

    private func syncActivity(_ state: ContentState) {
        guard liveActivityEnabled, !activityDismissed else { return }

        switch activity?.activityState {
        case .dismissed:
            // Swiped away: respect that until the next session.
            activityDismissed = true
            activity = nil
            return
        case .ended:
            activity = nil
        default:
            break
        }

        guard let activity else {
            requestActivity(state)
            return
        }

        let now = Date()
        let sinceLast = now.timeIntervalSince(lastPushAt)
        let changed = lastPushed.map { !Self.looksSame($0, state) } ?? true
        let urgent = lastPushed?.phase != state.phase && state.phase.wantsPerson
        guard sinceLast >= Timing.activityHeartbeat
                || (changed && (urgent || sinceLast >= Timing.activityMinInterval)) else {
            return
        }
        lastPushed = state
        lastPushAt = now
        let content = Self.content(state, now: now)
        enqueue { await activity.update(content) }
    }

    private func requestActivity(_ state: ContentState) {
        let now = Date()
        // iOS only allows starting one from the foreground.
        guard UIApplication.shared.applicationState == .active,
              now.timeIntervalSince(lastRequestAt) >= Timing.activityRequestRetry else { return }
        lastRequestAt = now
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            liveActivityBlocked = true
            return
        }
        do {
            activity = try Activity.request(
                attributes: T3BridgeActivityAttributes(),
                content: Self.content(state, now: now)
            )
            liveActivityBlocked = false
            lastPushed = state
            lastPushAt = now
        } catch {
            NSLog("T3BRIDGE live activity request failed: %@", String(describing: error))
        }
    }

    private func endActivity() {
        lastPushed = nil
        guard let activity else { return }
        self.activity = nil
        enqueue { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    /// Serialized so a late update can never land after `end`.
    private func enqueue(_ work: @escaping @Sendable () async -> Void) {
        let previous = activityWork
        activityWork = Task {
            await previous?.value
            await work()
        }
    }

    private static func content(_ state: ContentState, now: Date) -> ActivityContent<ContentState> {
        ActivityContent(
            state: state,
            staleDate: now.addingTimeInterval(Timing.activityStaleAfter),
            relevanceScore: state.phase.wantsPerson ? 100 : 50
        )
    }

    /// RTT jitters constantly and the end date slides by fractions; neither deserves an update alone.
    private static func looksSame(_ a: ContentState, _ b: ContentState) -> Bool {
        let endsMatch: Bool
        switch (a.sessionEndsAt, b.sessionEndsAt) {
        case (nil, nil): endsMatch = true
        case let (x?, y?): endsMatch = abs(x.timeIntervalSince(y)) < 2
        default: endsMatch = false
        }
        return a.phase == b.phase && a.summary == b.summary && a.action == b.action
            && a.wdaReady == b.wdaReady && endsMatch
    }

    /// A crash or force-quit can leave an activity behind claiming the agent is still working.
    private func endOrphanedActivities() {
        for orphan in Activity<T3BridgeActivityAttributes>.activities {
            enqueue { await orphan.end(nil, dismissalPolicy: .immediate) }
        }
    }

    @objc private func appWillTerminate() {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            for live in Activity<T3BridgeActivityAttributes>.activities {
                await live.end(nil, dismissalPolicy: .immediate)
            }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 1)
    }

    // MARK: Attention

    private func syncAttention(_ state: ContentState, event: UInt64) {
        switch state.phase {
        case .authExpired:
            announceAuthExpired()
            candidate = nil
            return
        case .needsUser, .done:
            break
        default:
            candidate = nil
            // Agent moved on, so an unread "your turn" is now false.
            if state.phase == .cooking || state.phase == .acting, !handledKey.isEmpty {
                handledKey = ""
                lastHandback = nil
                removeBanner(Self.handbackID)
            }
            return
        }

        let key = "\(state.phase.rawValue)#\(event)"
        guard key != handledKey else { return }
        let now = Date()
        guard let candidate, candidate.key == key else {
            candidate = (key, now)
            return
        }
        guard now.timeIntervalSince(candidate.since) >= Timing.attentionHold else { return }

        self.candidate = nil
        handledKey = key
        if let last = lastHandback, last.phase == state.phase, last.summary == state.summary,
           now.timeIntervalSince(last.at) < Timing.repeatWindow {
            return
        }
        lastHandback = (state.phase, state.summary, now)

        if state.phase == .needsUser {
            buzz(.warning)
            postBanner(
                id: Self.handbackID,
                title: "T3 needs you",
                body: state.summary.isEmpty ? "Check T3 Code" : state.summary
            )
        } else {
            buzz(.success)
            postBanner(
                id: Self.handbackID,
                title: "Your turn",
                body: state.summary.isEmpty ? "Ready in T3 Code" : state.summary
            )
        }
    }

    private func requestBannerPermission() {
        Task {
            let center = UNUserNotificationCenter.current()
            if await center.notificationSettings().authorizationStatus == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
            }
            await refreshSystemPermissions()
        }
    }

    private func postBanner(id: String, title: String, body: String) {
        guard bannersEnabled else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.threadIdentifier = "t3bridge"
        // Feedback generators are silent in the background; the alert sound carries the system haptic.
        content.sound = .default
        content.relevanceScore = 1
        // Reusing the identifier replaces the previous banner instead of stacking.
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    private func removeBanner(_ id: String) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    private func clearBanners() {
        removeBanner(Self.handbackID)
        removeBanner(Self.authID)
    }

    /// T3 Bridge itself on screen already shows this state full size.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        []
    }

    // MARK: Haptics (iOS plays these only while T3 Bridge is on screen)

    private func syncActionHaptic(_ state: ContentState, event: UInt64) {
        guard event != lastActionEvent else { return }
        lastActionEvent = event
        guard state.phase == .acting, canBuzz else { return }
        impact.impactOccurred()
        impact.prepare()
    }

    private func buzz(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard canBuzz else { return }
        notice.notificationOccurred(type)
    }

    private var canBuzz: Bool {
        hapticsEnabled && UIApplication.shared.applicationState == .active
    }
}

private extension BridgePhase {
    var wantsPerson: Bool {
        switch self {
        case .needsUser, .done, .authExpired: return true
        default: return false
        }
    }
}
