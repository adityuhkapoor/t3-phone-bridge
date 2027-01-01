import AVFoundation
import Foundation
import UIKit

/// Loops a silent file ONLY while a debug session is running, so iOS keeps the process awake.
/// Uses .playback + .mixWithOthers so other apps keep playing audio unaffected.
/// Stopped and deactivated on session teardown for 0% idle battery drain.
///
/// `AVAudioPlayer` hands the whole minute-long file to the system audio server. Unlike
/// `AVAudioEngine` there is no render callback, so this process never wakes to produce silence.
///
/// Calls, route switches, and media daemon resets stop the player. Any of those would let the app be
/// suspended, so each one rebuilds the loop, and a failed rebuild retries with backoff.
@MainActor
final class SilentAudioKeepAlive: NSObject, AVAudioPlayerDelegate {
    private static let minRetry: TimeInterval = 2
    private static let maxRetry: TimeInterval = 30

    private var player: AVAudioPlayer?
    /// Intent, not player state: a failed start must stay eligible for retry.
    private var wantsRunning = false
    private var lastAttempt = Date.distantPast
    private var retryDelay = SilentAudioKeepAlive.minRetry
    private var retryWork: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var graceTask: UIBackgroundTaskIdentifier = .invalid

    override init() {
        super.init()
        observe(AVAudioSession.interruptionNotification) { [weak self] note in
            self?.handleInterruption(note)
        }
        observe(AVAudioSession.routeChangeNotification) { [weak self] _ in
            self?.recover()
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
            // Every audio object created before the reset is dead, even if it claims to be playing.
            self?.discardPlayer()
            self?.recover()
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    var isRunning: Bool {
        wantsRunning
    }

    func start() {
        wantsRunning = true
        recover()
    }

    func stop() {
        let wasActive = wantsRunning || player != nil || retryWork != nil || graceTask != .invalid
        wantsRunning = false
        cancelRetry()
        discardPlayer()
        endGrace()
        guard wasActive else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// Cheap when healthy. Call whenever the session has a reason to be awake anyway.
    func ensureRunning() {
        guard wantsRunning, !isHealthy,
              Date().timeIntervalSince(lastAttempt) >= Self.minRetry else { return }
        rebuild()
    }

    private var isHealthy: Bool {
        player?.isPlaying == true
    }

    private func recover() {
        guard wantsRunning, !isHealthy else { return }
        rebuild()
    }

    private func rebuild() {
        lastAttempt = Date()
        discardPlayer()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            // Latency is irrelevant for silence, so ask for the largest hardware buffer.
            try? session.setPreferredIOBufferDuration(0.1)
            try session.setActive(true)

            let player = try AVAudioPlayer(contentsOf: SilentClip.url(), fileTypeHint: AVFileType.wav.rawValue)
            player.delegate = self
            player.numberOfLoops = -1
            player.volume = 0
            guard player.play() else { throw CocoaError(.featureUnsupported) }

            self.player = player
            cancelRetry()
            endGrace()
        } catch {
            // Expected while a call holds the audio session.
            discardPlayer()
            scheduleRetry()
        }
    }

    private func discardPlayer() {
        player?.delegate = nil
        player?.stop()
        player = nil
    }

    private func scheduleRetry() {
        guard wantsRunning else { return }
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.recover() }
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay, execute: work)
        retryDelay = min(Self.maxRetry, retryDelay * 2)
    }

    private func cancelRetry() {
        retryWork?.cancel()
        retryWork = nil
        retryDelay = Self.minRetry
    }

    private func handleInterruption(_ notification: Notification) {
        guard wantsRunning,
              let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else {
            return
        }
        switch type {
        case .began:
            beginGrace()
            // `.ended` is not guaranteed to arrive, so keep a retry pending until playback is back.
            scheduleRetry()
        case .ended:
            recover()
        @unknown default:
            recover()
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
        // Hop asynchronously: tearing down a player while its own notification is still being
        // delivered can deadlock on the audio session's internal queue.
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { handler(note) }
            }
        })
    }

    // MARK: AVAudioPlayerDelegate (an endless loop only ends when something broke)

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        restartAfterFailure()
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        SilentClip.discard()
        restartAfterFailure()
    }

    nonisolated private func restartAfterFailure() {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.discardPlayer()
                self.recover()
            }
        }
    }
}

/// One minute of 8 kHz 16-bit mono silence, written to Caches once and reused.
private enum SilentClip {
    private static let sampleRate = 8000
    private static let seconds = 60
    private static let headerSize = 44
    private static var dataSize: Int { sampleRate * seconds * 2 }

    private static var fileURL: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("t3bridge-silence-8k-60s.wav")
    }

    /// iOS may purge Caches at any time, so check on every use.
    static func url() throws -> URL {
        let url = fileURL
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
        if size != headerSize + dataSize {
            // Must stay readable while locked: that is when recovery matters most.
            try makeWAV().write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        return url
    }

    static func discard() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    private static func makeWAV() -> Data {
        var wav = Data(capacity: headerSize + dataSize)
        func tag(_ text: String) { wav.append(contentsOf: text.utf8) }
        func u32(_ value: Int) { withUnsafeBytes(of: UInt32(value).littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ value: Int) { withUnsafeBytes(of: UInt16(value).littleEndian) { wav.append(contentsOf: $0) } }
        tag("RIFF"); u32(headerSize - 8 + dataSize); tag("WAVE")
        tag("fmt "); u32(16)
        u16(1) // PCM
        u16(1) // mono
        u32(sampleRate)
        u32(sampleRate * 2) // bytes per second
        u16(2) // bytes per frame
        u16(16) // bits per sample
        tag("data"); u32(dataSize)
        wav.append(Data(count: dataSize))
        return wav
    }
}
