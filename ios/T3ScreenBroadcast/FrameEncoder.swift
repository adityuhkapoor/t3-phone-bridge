import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Memory-safe frame-diff + adaptive JPEG encoder for ReplayKit Broadcast Upload Extension.
/// Stays far below iOS's 50 MB extension RAM cap and adapts dynamically to host backpressure:
/// - `X-Bridge-Connected == 0`: skips JPEG encoding completely (0% CPU during blackouts), probes every 2s.
/// - Dynamic FPS (1–15), max dimension (480–960px), and JPEG quality (0.35–0.65).
/// - Static screens send 0 bytes via 16x16 luma grid comparison.
final class FrameEncoder {
    struct EncodedFrame {
        let data: Data
        let width: UInt32
        let height: UInt32
        let tsMs: UInt64
        let seq: UInt64
    }

    struct AdaptationSettings {
        var connected: Bool = true
        var targetFPS: Double = 15.0
        var maxDimension: CGFloat = 960.0
        var jpegQuality: CGFloat = 0.65
    }

    private let diffGridSide = 16
    private let meanDiffThreshold: Float = 2.4
    private let maxBlockDiffThreshold: Int = 18
    private let idleProbeInterval: CFTimeInterval = 1.0
    private let disconnectedProbeInterval: CFTimeInterval = 2.0

    private let ciContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .cacheIntermediates: false
    ])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    private let settingsLock = NSLock()
    private var settings = AdaptationSettings()

    private var previousSignature: [UInt8]?
    private var lastAttemptTime: CFTimeInterval = 0
    private var lastChangeTime: CFTimeInterval = 0
    private var sequence: UInt64 = 0

    func updateAdaptation(connected: Bool?, targetFPS: Double?, maxDimension: CGFloat?, jpegQuality: CGFloat?) {
        settingsLock.lock()
        defer { settingsLock.unlock() }
        if let connected {
            settings.connected = connected
        }
        if let targetFPS {
            settings.targetFPS = max(1.0, min(15.0, targetFPS))
        }
        if let maxDimension {
            settings.maxDimension = max(320.0, min(1280.0, maxDimension))
        }
        if let jpegQuality {
            settings.jpegQuality = max(0.25, min(0.85, jpegQuality))
        }
    }

    private func snapshotSettings() -> AdaptationSettings {
        settingsLock.lock()
        defer { settingsLock.unlock() }
        return settings
    }

    func process(sampleBuffer: CMSampleBuffer) -> EncodedFrame? {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return nil
        }

        let currentSettings = snapshotSettings()
        let now = CFAbsoluteTimeGetCurrent()

        if !currentSettings.connected {
            // While WSS is disconnected (e.g. subway blackout), skip JPEG encoding completely
            // and only send a tiny 1-pixel heartbeat POST every 2s to read updated response headers.
            if now - lastAttemptTime < disconnectedProbeInterval {
                return nil
            }
            lastAttemptTime = now
            previousSignature = nil
            return nil
        }

        let minActiveInterval = 1.0 / max(1.0, currentSettings.targetFPS)
        let timeSinceChange = now - lastChangeTime
        let targetInterval = timeSinceChange < 1.5 ? minActiveInterval : max(minActiveInterval, idleProbeInterval)
        if now - lastAttemptTime < targetInterval {
            return nil
        }
        lastAttemptTime = now

        let currentSignature = computeLumaSignature(from: pixelBuffer)
        if let previousSignature, let currentSignature, !hasMeaningfulDiff(previousSignature, currentSignature) {
            return nil
        }

        previousSignature = currentSignature
        lastChangeTime = now

        guard let encoded = encodeJPEG(
            pixelBuffer: pixelBuffer,
            maxDimension: currentSettings.maxDimension,
            jpegQuality: currentSettings.jpegQuality
        ) else {
            return nil
        }
        sequence &+= 1
        let tsMs = UInt64(Date().timeIntervalSince1970 * 1000)
        return EncodedFrame(
            data: encoded.data,
            width: encoded.width,
            height: encoded.height,
            tsMs: tsMs,
            seq: sequence
        )
    }

    func isDisconnectedProbeDue() -> Bool {
        let currentSettings = snapshotSettings()
        guard !currentSettings.connected else { return false }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastAttemptTime < disconnectedProbeInterval {
            return false
        }
        lastAttemptTime = now
        return true
    }

    func reset() {
        previousSignature = nil
        lastAttemptTime = 0
        lastChangeTime = 0
        settingsLock.lock()
        settings = AdaptationSettings()
        settingsLock.unlock()
    }

    private func computeLumaSignature(from pixelBuffer: CVPixelBuffer) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        var signature = [UInt8](repeating: 0, count: diffGridSide * diffGridSide)

        if format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ||
            format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
            let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            guard width > 0 && height > 0 else { return nil }
            let ptr = base.assumingMemoryBound(to: UInt8.self)

            for gy in 0..<diffGridSide {
                let y = min(height - 1, (gy * height + height / 2) / diffGridSide)
                let rowOffset = y * bytesPerRow
                for gx in 0..<diffGridSide {
                    let x = min(width - 1, (gx * width + width / 2) / diffGridSide)
                    signature[gy * diffGridSide + gx] = ptr[rowOffset + x]
                }
            }
            return signature
        }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0 && height > 0 else { return nil }
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        for gy in 0..<diffGridSide {
            let y = min(height - 1, (gy * height + height / 2) / diffGridSide)
            let rowOffset = y * bytesPerRow
            for gx in 0..<diffGridSide {
                let x = min(width - 1, (gx * width + width / 2) / diffGridSide)
                let px = rowOffset + x * 4
                let b = Int(ptr[px])
                let g = Int(ptr[px + 1])
                let r = Int(ptr[px + 2])
                signature[gy * diffGridSide + gx] = UInt8((r * 77 + g * 150 + b * 29) >> 8)
            }
        }
        return signature
    }

    private func hasMeaningfulDiff(_ lhs: [UInt8], _ rhs: [UInt8]) -> Bool {
        guard lhs.count == rhs.count && !lhs.isEmpty else { return true }
        var totalDiff = 0
        var maxDiff = 0
        for i in 0..<lhs.count {
            let diff = abs(Int(lhs[i]) - Int(rhs[i]))
            totalDiff += diff
            if diff > maxDiff {
                maxDiff = diff
            }
        }
        let meanDiff = Float(totalDiff) / Float(lhs.count)
        return maxDiff >= maxBlockDiffThreshold || meanDiff >= meanDiffThreshold
    }

    private func encodeJPEG(
        pixelBuffer: CVPixelBuffer,
        maxDimension: CGFloat,
        jpegQuality: CGFloat
    ) -> (data: Data, width: UInt32, height: UInt32)? {
        let srcWidth = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let srcHeight = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        guard srcWidth > 0 && srcHeight > 0 else { return nil }

        let scale = min(1.0, maxDimension / max(srcWidth, srcHeight))
        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        if scale < 1.0 {
            ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        }

        let extent = ciImage.extent.integral
        let options: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): jpegQuality
        ]
        guard let data = ciContext.jpegRepresentation(of: ciImage, colorSpace: colorSpace, options: options) else {
            return nil
        }
        return (data, UInt32(max(1, Int(extent.width))), UInt32(max(1, Int(extent.height))))
    }
}
