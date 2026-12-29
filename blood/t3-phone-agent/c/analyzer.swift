// SpeechAnalyzer has a Swift-only API. Use the identical in-memory fixture
// and onset threshold as the SFSpeechRecognizer benchmark. No asset downloads.
import AVFoundation
import Speech

private final class Timing: @unchecked Sendable {
    private let lock = NSLock()
    private var first: UInt64?
    func observe() {
        lock.withLock { if first == nil { first = DispatchTime.now().uptimeNanoseconds } }
    }
    var result: UInt64? { lock.withLock { first } }
    var latency: Int64 = -1
}

@available(macOS 26, *)
private func measure(_ pcm: [Float], _ rate: Double, _ warm: Bool, _ timing: Timing) async throws {
    guard SpeechTranscriber.isAvailable,
          let locale = await SpeechTranscriber.installedLocales.first(where: { $0.identifier == "en_US" })
    else { return }
    let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
        reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
    let analyzer = SpeechAnalyzer(modules: [transcriber],
        options: .init(priority: .userInitiated, modelRetention: .processLifetime))
    guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]),
          format.channelCount == 1 else { return }
    let context = AnalysisContext()
    context.contextualStrings[.general] = ["press", "English", "confirmation", "security freeze", "zip code"]
    try await analyzer.setContext(context)
    if warm { try await analyzer.prepareToAnalyze(in: format) }
    let (stream, source) = AsyncStream<AnalyzerInput>.makeStream()
    let listener = Task {
        for try await result in transcriber.results {
            if !result.isFinal && !result.text.characters.isEmpty { timing.observe(); break }
        }
    }
    defer { source.finish(); listener.cancel() }
    try await analyzer.start(inputSequence: stream)
    let base = DispatchTime.now().uptimeNanoseconds
    let frames = Int(Double(pcm.count) * format.sampleRate / rate)
    let chunk = Int(format.sampleRate / 100)
    var onset: UInt64?
    for i in stride(from: 0, to: frames, by: chunk) {
        if timing.result != nil { break }
        let n = min(frames - i, chunk)
        guard let b = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
        b.frameLength = AVAudioFrameCount(n)
        for j in 0..<n {
            let x = pcm[Int(Double(i+j) * rate / format.sampleRate)]
            if let p = b.int16ChannelData { p[0][j] = Int16(clamping: Int(x * 32767)) }
            else if let p = b.floatChannelData { p[0][j] = x }
            else { return }
            if onset == nil && abs(x) > 0.005 { onset = DispatchTime.now().uptimeNanoseconds }
        }
        source.yield(AnalyzerInput(buffer: b))
        // Pace to the sample clock, never feed future speech early.
        let deadline = base + UInt64(Double(i+n) * 1e9 / format.sampleRate)
        let now = DispatchTime.now().uptimeNanoseconds
        if deadline > now { try await Task.sleep(nanoseconds: deadline - now) }
    }
    source.finish()
    if timing.result == nil { try await analyzer.finalizeAndFinishThroughEndOfInput() }
    else { await analyzer.cancelAndFinishNow() }
    if let first = timing.result, let start = onset, first >= start {
        timing.latency = Int64((first - start) / 1_000_000)
    }
}

@_cdecl("t3pa_analyze")
public func analyze(_ ptr: UnsafePointer<Float>, _ count: Int, _ rate: Double, _ warm: Bool) -> Int64 {
    guard #available(macOS 26, *) else { return -1 }
    let data = Array(UnsafeBufferPointer(start: ptr, count: count))
    let done = DispatchSemaphore(value: 0)
    let timing = Timing()
    let task = Task.detached(priority: .userInitiated) {
        defer { done.signal() }
        try await measure(data, rate, warm, timing)
    }
    guard done.wait(timeout: .now() + 10) == .success else { task.cancel(); return -1 }
    return timing.latency
}
