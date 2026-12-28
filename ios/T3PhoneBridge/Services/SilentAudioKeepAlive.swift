import AVFoundation
import Foundation

/// Plays a looping silent PCM buffer ONLY while an active debug session is running.
/// Uses .playback + .mixWithOthers so other apps keep playing audio unaffected.
/// Stopped and deactivated on session teardown for 0% idle battery drain.
final class SilentAudioKeepAlive {
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var isActive = false
    private var interruptionObserver: NSObjectProtocol?

    init() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            self?.handleInterruption(notification)
        }
    }

    deinit {
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        stop()
    }

    func start() {
        guard !isActive else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000) else {
                return
            }
            buffer.frameLength = 8000
            if let channelData = buffer.floatChannelData {
                memset(channelData[0], 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
            }

            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: [.loops], completionHandler: nil)
            player.play()

            self.engine = engine
            self.playerNode = player
            self.isActive = true
        } catch {
            self.isActive = false
        }
    }

    func stop() {
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil

        if isActive {
            isActive = false
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard isActive,
              let info = notification.userInfo,
              let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }
        if type == .ended {
            try? AVAudioSession.sharedInstance().setActive(true)
            if let engine, !engine.isRunning {
                try? engine.start()
            }
            playerNode?.play()
        }
    }
}
