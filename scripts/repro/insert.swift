// Reproduces the bounce's take-audio insert on a Mac, outside the app.
// Question: does inserting an AVAssetTrack fail once its AVURLAsset has been released?
import AVFoundation

func makeCAF(_ url: URL) throws {
    // Same shape MicRecorder writes: 48 kHz mono float32.
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000.0,
        AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false]
    let f = try AVAudioFile(forWriting: url, settings: settings, commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved)
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 48_000)!
    buf.frameLength = 48_000
    for _ in 0..<3 { try f.write(from: buf) }
}

func describe(_ e: Error) -> String {
    var parts: [String] = []; var n: NSError? = e as NSError
    while let x = n { parts.append("\(x.domain) \(x.code)"); n = x.userInfo[NSUnderlyingErrorKey] as? NSError }
    return parts.joined(separator: " > ")
}

func trackOnly(_ url: URL) async throws -> AVAssetTrack {
    let asset = AVURLAsset(url: url)                 // local: released when this function returns
    return try await asset.loadTracks(withMediaType: .audio).first!
}

let url = FileManager.default.temporaryDirectory.appendingPathComponent("take.caf")
try? FileManager.default.removeItem(at: url)
try makeCAF(url)
let range = CMTimeRange(start: .zero, duration: CMTime(value: 96_000, timescale: 48_000))
let at = CMTime(value: 24_000, timescale: 48_000)

// A: asset kept alive (how the base PCM and the take VIDEO are inserted)
do {
    let asset = AVURLAsset(url: url)
    let t = try await asset.loadTracks(withMediaType: .audio).first!
    let comp = AVMutableComposition()
    let dst = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
    try dst.insertTimeRange(range, of: t, at: at)
    print("A asset alive:    OK, track.asset is nil? \(t.asset == nil)")
    _ = asset
} catch { print("A asset alive:    FAILED \(describe(error))") }

// B: asset released before the insert (how the take AUDIO is inserted in Bounce.build)
do {
    let t = try await trackOnly(url)
    let comp = AVMutableComposition()
    let dst = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
    print("B track.asset is nil? \(t.asset == nil)")
    _ = try? await t.load(.timeRange)
    try dst.insertTimeRange(range, of: t, at: at)
    print("B asset released: OK")
} catch { print("B asset released: FAILED \(describe(error))") }
