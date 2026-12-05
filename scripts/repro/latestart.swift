// What happens when a player node's start time has already passed by the time the engine can
// honor it (engine just started, or a slow route)? Does the sound stay on schedule or slip?
// And does the node's own clock (playerTime) tell the truth about when it really started?
import AVFoundation

let rate = 48_000.0
func makeFile() throws -> AVAudioFile {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("ls.caf")
    let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
        AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false]
    try? FileManager.default.removeItem(at: url)
    do {
        let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved)
        let n = AVAudioFrameCount(rate * 6)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
        buf.frameLength = n
        for c in 0..<2 { for i in 0..<Int(n) { buf.floatChannelData![c][i] = 0.2 + Float(Double(i) / rate) / 10 } }
        try f.write(from: buf)
    }
    return try AVAudioFile(forReading: url)
}

final class Probe: @unchecked Sendable {
    let lock = NSLock()
    var onsetHost: UInt64?; var value: Float = 0
    func feed(_ b: AVAudioPCMBuffer, _ when: AVAudioTime) {
        lock.lock(); defer { lock.unlock() }
        guard onsetHost == nil, let d = b.floatChannelData else { return }
        for i in 0..<Int(b.frameLength) where abs(d[0][i]) > 0.1 {
            value = d[0][min(Int(b.frameLength) - 1, i + 8)]
            onsetHost = when.hostTime + AVAudioTime.hostTime(forSeconds: Double(i) / b.format.sampleRate)
            return
        }
    }
    func read() -> (UInt64?, Float) { lock.lock(); defer { lock.unlock() }; return (onsetHost, value) }
}

func signed(_ a: UInt64, minus b: UInt64) -> Double {
    a >= b ? AVAudioTime.seconds(forHostTime: a - b) : -AVAudioTime.seconds(forHostTime: b - a)
}

/// lead: how far ahead of "now" the start is asked for (negative = already past).
/// cold: the engine is started right before, as after a route change.
func run(_ name: String, lead: Double, cold: Bool) throws {
    let file = try makeFile()
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    let probe = Probe()
    engine.attach(node)
    engine.connect(node, to: engine.mainMixerNode, format: file.processingFormat)
    engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { b, w in probe.feed(b, w) }
    engine.prepare()
    if !cold { try engine.start(); Thread.sleep(forTimeInterval: 0.6) }
    let now = mach_absolute_time()
    let d = AVAudioTime.hostTime(forSeconds: abs(lead))
    let H = lead >= 0 ? now + d : now - d
    if cold { try engine.start() }
    node.scheduleSegment(file, startingFrame: 0, frameCount: AVAudioFrameCount(rate * 5), at: nil, completionHandler: nil)
    node.play(at: AVAudioTime(hostTime: H))
    Thread.sleep(forTimeInterval: 1.5)
    // The node's own account of when its sample zero went out.
    var clock = "no clock"
    if let nt = node.lastRenderTime, nt.isHostTimeValid, let pt = node.playerTime(forNodeTime: nt), pt.isSampleTimeValid {
        let ago = AVAudioTime.hostTime(forSeconds: abs(Double(pt.sampleTime) / pt.sampleRate))
        let zero = pt.sampleTime >= 0 ? nt.hostTime - ago : nt.hostTime + ago
        clock = String(format: "node says it started at H%+.3fs", signed(zero, minus: H))
    }
    let (host, v) = probe.read()
    node.stop(); engine.stop()
    guard let host else { print(name, "SILENT;", clock); return }
    let dt = signed(host, minus: H)
    let fileSecond = Double(v - 0.2) * 10
    // On schedule means: the file second that came out equals how long after H it came out.
    print(String(format: "%-34@ first sound at H%+.3fs, it was file second %.3f -> timeline is %+.0f ms late; %@",
                 name as NSString, dt, fileSecond, (dt - fileSecond) * 1000, clock as NSString))
}

for _ in 0..<2 {
    try run("warm engine, 150 ms lead", lead: 0.15, cold: false)
    try run("warm engine, start 300 ms ago", lead: -0.3, cold: false)
    try run("cold engine, 150 ms lead", lead: 0.15, cold: true)
    try run("cold engine, 10 ms lead", lead: 0.01, cold: true)
}
