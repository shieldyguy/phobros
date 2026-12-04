// When does a segment scheduled on an AVAudioPlayerNode really leave the engine?
// Each case schedules on a stopped, freshly attached node (as AudioRig.setTakes does), starts it
// with play(at: H), and a tap on the mixer reports the host time and the file frame of the first
// sample that comes out. "late" is measured minus expected.
import AVFoundation

let fileRate = 48_000.0
func makeFile(_ url: URL, rate: Double) throws -> AVAudioFile {
    let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate,
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false]
    try? FileManager.default.removeItem(at: url)
    do {
        let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved)
        let n = AVAudioFrameCount(rate * 4)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
        buf.frameLength = n
        // The value says which second of the file it is: 0.2 + seconds / 10.
        for i in 0..<Int(n) { buf.floatChannelData![0][i] = 0.2 + Float(Double(i) / rate) / 10 }
        try f.write(from: buf)
    }
    return try AVAudioFile(forReading: url)
}

final class Probe: @unchecked Sendable {
    let lock = NSLock()
    var onsetHost: UInt64?
    var value: Float = 0
    var armed = false
    func feed(_ b: AVAudioPCMBuffer, _ when: AVAudioTime) {
        lock.lock(); defer { lock.unlock() }
        guard armed, onsetHost == nil, let d = b.floatChannelData else { return }
        for i in 0..<Int(b.frameLength) where abs(d[0][i]) > 0.1 {
            // Skip a few samples so resampler ringing doesn't blur the value.
            let j = min(Int(b.frameLength) - 1, i + 8)
            value = d[0][j]
            onsetHost = when.hostTime + AVAudioTime.hostTime(forSeconds: Double(i) / b.format.sampleRate)
            return
        }
    }
    func arm() { lock.lock(); onsetHost = nil; value = 0; armed = true; lock.unlock() }
    func read() -> (UInt64?, Float) { lock.lock(); defer { lock.unlock() }; return (onsetHost, value) }
}

let engine = AVAudioEngine()
let probe = Probe()
let mixer = engine.mainMixerNode
print("hardware:", engine.outputNode.outputFormat(forBus: 0))
mixer.installTap(onBus: 0, bufferSize: 1024, format: nil) { b, w in probe.feed(b, w) }
do { try engine.start() } catch { print("engine did not start:", error); exit(0) }
Thread.sleep(forTimeInterval: 0.5)

struct Seg { let frame: Double; let at: (UInt64) -> AVAudioTime? }  // frame in seconds of file
func run(_ name: String, rate: Double, expectAfter: Double, expectFileSecond: Double, _ segs: [Seg]) throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("t-\(Int(rate)).caf")
    let file = try makeFile(url, rate: rate)
    let node = AVAudioPlayerNode()
    engine.attach(node)
    engine.connect(node, to: mixer, format: file.processingFormat)
    let H = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.15)
    for s in segs {
        let first = AVAudioFramePosition(s.frame * rate)
        node.scheduleSegment(file, startingFrame: first, frameCount: AVAudioFrameCount(rate), at: s.at(H), completionHandler: nil)
    }
    probe.arm()
    node.play(at: AVAudioTime(hostTime: H))
    Thread.sleep(forTimeInterval: 2.5)
    let (host, v) = probe.read()
    node.stop()
    engine.detach(node)
    guard let host else { print(String(format: "%-46@ SILENT", name as NSString)); return }
    let dt = host >= H ? AVAudioTime.seconds(forHostTime: host - H) : -AVAudioTime.seconds(forHostTime: H - host)
    let fileSecond = Double(v - 0.2) * 10
    print(String(format: "%-46@ out at H%+.3fs (late %+.0f ms)  file second %.3f (expected %.3f)",
                 name as NSString, dt, (dt - expectAfter) * 1000, fileSecond, expectFileSecond))
}

func host(_ plus: Double) -> (UInt64) -> AVAudioTime? { { H in AVAudioTime(hostTime: H + AVAudioTime.hostTime(forSeconds: plus)) } }
func sample(_ plus: Double, _ rate: Double) -> (UInt64) -> AVAudioTime? { { _ in AVAudioTime(sampleTime: AVAudioFramePosition(plus * rate), atRate: rate) } }
let none: (UInt64) -> AVAudioTime? = { _ in nil }

for rate in [48_000.0, 44_100.0] {
    print("--- file at \(Int(rate)) Hz")
    for _ in 0..<2 {
        try run("at nil, file from 0.35s", rate: rate, expectAfter: 0, expectFileSecond: 0.35, [Seg(frame: 0.35, at: none)])
        try run("at host H, file from 0.35s  (build 40+)", rate: rate, expectAfter: 0, expectFileSecond: 0.35, [Seg(frame: 0.35, at: host(0))])
        try run("at sample 0, file from 0.35s", rate: rate, expectAfter: 0, expectFileSecond: 0.35, [Seg(frame: 0.35, at: sample(0, rate))])
        try run("at host H+0.5, file from 0", rate: rate, expectAfter: 0.5, expectFileSecond: 0, [Seg(frame: 0, at: host(0.5))])
        try run("at sample 0.5s, file from 0", rate: rate, expectAfter: 0.5, expectFileSecond: 0, [Seg(frame: 0, at: sample(0.5, rate))])
    }
}
