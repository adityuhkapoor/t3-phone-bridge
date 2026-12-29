import AVFoundation
import Foundation
import UIKit

/// Plays a looping silent PCM buffer ONLY while an active debug session is running.
/// Uses .playback + .mixWithOthers so other apps keep playing audio unaffected.
/// Stopped and deactivated on session teardown for 0% idle battery drain.
///
/// iOS stops an AVAudioEngine on route switches, calls, and media daemon resets. Any of those would
/// let the app be suspended, so each one (plus the periodic `ensureRunning()`) rebuilds the loop.
@MainActor
final class SilentAudioKeepAlive {
    private static let retryInterval: TimeInterval = 2

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    /// Intent, not engine state: a failed start must stay eligible for retry.
    private var wantsRunning = false
    private var lastAttempt = Date.distantPast
    private var observers: [NSObjectProtocol] = []
    private var graceTask: UIBackgroundTaskIdentifier = .invalid

    init() {
        observe(AVAudioSession.interruptionNotification) { [weak self] note in
            self?.handleInterruption(note)
        }
        observe(AVAudioSession.routeChangeNotification) { [weak self] _ in
            self?.recover()
        }
        observe(.AVAudioEngineConfigurationChange) { [weak self] _ in
            self?.recover()
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
            // Every audio object created before the reset is dead, even if it claims to be running.
            self?.discardEngine()
            self?.recover()
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func start() {
        wantsRunning = true
        recover()
    }

    func stop() {
        guard wantsRunning else { return }
        wantsRunning = false
        discardEngine()
        endGrace()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// Cheap when healthy. Call periodically while a session is active.
    func ensureRunning() {
        guard wantsRunning, !isHealthy,
              Date().timeIntervalSince(lastAttempt) >= Self.retryInterval else { return }
        rebuild()
    }

    private var isHealthy: Bool {
        engine?.isRunning == true && playerNode?.isPlaying == true
    }

    private func recover() {
        guard wantsRunning, !isHealthy else { return }
        rebuild()
    }

    private func rebuild() {
        lastAttempt = Date()
        discardEngine()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000) else {
                return
            }
            buffer.frameLength = 8000
            if let channelData = buffer.floatChannelData {
                memset(channelData[0], 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
            }

            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
            player.play()

            self.engine = engine
            self.playerNode = player
            endGrace()
        } catch {
            // Expected while a call holds the audio session; ensureRunning() retries.
            discardEngine()
        }
    }

    private func discardEngine() {
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil
    }

    private func handleInterruption(_ notification: Notification) {
        guard wantsRunning,
              let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }
        switch type {
        case .began: beginGrace()
        case .ended: recover()
        @unknown default: recover()
        }
    }

    /// With audio interrupted nothing else keeps the process awake, so borrow the system's
    /// background grace period to ride out short calls and Siri.
    private func beginGrace() {
        guard graceTask == .invalid else { return }
        graceTask = UIApplication.shared.beginBackgroundTask(withName: "t3bridge.audio") { [weak self] in
            MainActor.assumeIsolated { self?.endGrace() }
        }
    }

    private func endGrace() {
        guard graceTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(graceTask)
        graceTask = .invalid
    }

    private func observe(_ name: Notification.Name, _ handler: @escaping @MainActor (Notification) -> Void) {
        // Hop asynchronously: tearing down an engine while its own notification is still being
        // delivered can deadlock on the engine's internal queue.
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { handler(note) }
            }
        })
    }
}
