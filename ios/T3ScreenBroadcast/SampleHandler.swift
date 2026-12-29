import Foundation
import ReplayKit

final class SampleHandler: RPBroadcastSampleHandler {
    private let ingestFrameURL = URL(string: "http://127.0.0.1:18101/frame")!
    private let ingestStopURL = URL(string: "http://127.0.0.1:18101/broadcast/stopped")!

    private let encoder = FrameEncoder()
    private let queue = DispatchQueue(label: "dev.t3bridge.broadcast.encoder", qos: .userInteractive)
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 2.0
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config)
    }()

    /// Frames were dropped since the last upload. Touched only on ReplayKit's callback thread.
    private var wasHeld = false
    private var uploadInFlight = false
    private let stateLock = NSLock()

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        encoder.reset()
        setUploadInFlight(false)
    }

    override func broadcastPaused() {
        encoder.reset()
    }

    override func broadcastResumed() {
        encoder.reset()
    }

    override func broadcastFinished() {
        var req = URLRequest(url: ingestStopURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 0.8
        let semaphore = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { _, _, _ in
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 0.9)
        encoder.reset()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        guard !ScreenHold.isHeld else {
            wasHeld = true
            return
        }
        guard tryAcquireBusySlot() else { return }
        let resuming = wasHeld
        wasHeld = false

        queue.async { [weak self] in
            guard let self else { return }
            // Send the first frame after a hold even if the screen has not changed since.
            if resuming { self.encoder.reset() }

            if self.encoder.isDisconnectedProbeDue() {
                self.sendProbePing()
                return
            }

            guard let frame = autoreleasepool(invoking: { self.encoder.process(sampleBuffer: sampleBuffer) }) else {
                self.setUploadInFlight(false)
                return
            }
            // Paused while this frame was being encoded.
            guard !ScreenHold.isHeld else {
                self.encoder.reset()
                self.setUploadInFlight(false)
                return
            }

            var request = URLRequest(url: self.ingestFrameURL)
            request.httpMethod = "POST"
            request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
            request.setValue("\(frame.width)", forHTTPHeaderField: "X-Frame-Width")
            request.setValue("\(frame.height)", forHTTPHeaderField: "X-Frame-Height")
            request.setValue("\(frame.tsMs)", forHTTPHeaderField: "X-Frame-Ts-Ms")
            request.setValue("\(frame.seq)", forHTTPHeaderField: "X-Frame-Seq")
            request.httpBody = frame.data

            let task = self.session.dataTask(with: request) { [weak self] _, response, _ in
                self?.applyAdaptationHeaders(from: response)
                self?.setUploadInFlight(false)
            }
            task.resume()
        }
    }

    /// Zero-byte probe when WSS is disconnected so ReplayKit learns as soon as connectivity returns
    /// without burning CPU on JPEG encoding during blackouts.
    private func sendProbePing() {
        var request = URLRequest(url: ingestFrameURL)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data()

        let task = session.dataTask(with: request) { [weak self] _, response, _ in
            self?.applyAdaptationHeaders(from: response)
            self?.setUploadInFlight(false)
        }
        task.resume()
    }

    private func applyAdaptationHeaders(from response: URLResponse?) {
        guard let http = response as? HTTPURLResponse else { return }
        let connected = http.value(forHTTPHeaderField: "X-Bridge-Connected").map { $0 != "0" }
        let targetFPS = http.value(forHTTPHeaderField: "X-Bridge-Target-FPS").flatMap(Double.init)
        let maxDim = http.value(forHTTPHeaderField: "X-Bridge-Max-Dim").flatMap { Double($0).map { CGFloat($0) } }
        let quality = http.value(forHTTPHeaderField: "X-Bridge-Quality").flatMap { Double($0).map { CGFloat($0) } }
        encoder.updateAdaptation(
            connected: connected,
            targetFPS: targetFPS,
            maxDimension: maxDim,
            jpegQuality: quality
        )
    }

    private func tryAcquireBusySlot() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if uploadInFlight {
            return false
        }
        uploadInFlight = true
        return true
    }

    private func setUploadInFlight(_ value: Bool) {
        stateLock.lock()
        uploadInFlight = value
        stateLock.unlock()
    }
}
