import AVFoundation
import Combine
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Spike diagnostics shared by the app and the iMessage extension.
/// Answers: what does iOS see on the USB board, can we record every channel
/// while playing a backing track, and what is the iOS round trip.
@MainActor
final class AudioProbe: ObservableObject {
    @Published private(set) var lines: [String] = []
    @Published private(set) var isBusy = false
    @Published private(set) var lastTakeURL: URL?
    @Published private(set) var clipVideoURL: URL?

    let context: String
    private let engine = AVAudioEngine()
    private var player: AVAudioPlayer?
    private var lastRoute = ""

    init(context: String) {
        self.context = context
    }

    var text: String { lines.joined(separator: "\n") }

    func log(_ s: String) { lines.append(s) }
    func clear() { lines.removeAll() }

    func requestPermissions() async {
        let mic = await AVAudioApplication.requestRecordPermission()
        log("mic permission: \(mic)")
    }

    func configureSession() {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try s.setPreferredSampleRate(48_000)
            try s.setPreferredIOBufferDuration(0.005)
            try s.setActive(true)
            if let usb = s.availableInputs?.first(where: { $0.portType == .usbAudio }) {
                try s.setPreferredInput(usb)
            }
            let maxIn = s.maximumInputNumberOfChannels
            if maxIn > 1 { try s.setPreferredInputNumberOfChannels(maxIn) }
        } catch {
            log("session error: \(error.localizedDescription)")
        }
    }

    /// Logs the route only when it actually changed.
    func reportIfChanged(reason: String) {
        let route = AVAudioSession.sharedInstance().currentRoute.description
        guard route != lastRoute else { return }
        log("route changed (\(reason))")
        report()
    }

    func report() {
        let s = AVAudioSession.sharedInstance()
        lastRoute = s.currentRoute.description
        log("— \(context) · route —")
        log(String(format: "rate %.0f Hz · io buffer %.1f ms", s.sampleRate, s.ioBufferDuration * 1000))
        log(String(format: "reported latency in %.1f ms · out %.1f ms", s.inputLatency * 1000, s.outputLatency * 1000))
        log("in ch \(s.inputNumberOfChannels) (max \(s.maximumInputNumberOfChannels)) · out ch \(s.outputNumberOfChannels) (max \(s.maximumOutputNumberOfChannels))")
        for p in s.currentRoute.inputs {
            log("IN  \(p.portType.rawValue) · \(p.portName) · \(p.channels?.count ?? 0) ch")
        }
        for p in s.currentRoute.outputs {
            log("OUT \(p.portType.rawValue) · \(p.portName) · \(p.channels?.count ?? 0) ch")
        }
        for p in s.availableInputs ?? [] {
            log("available in: \(p.portType.rawValue) · \(p.portName)")
        }
    }

    /// Plays a click track out while recording every input channel to a CAF.
    /// If the clicks loop back into the input (speaker into mic, or a cable on the
    /// board), the first onset gives the real iOS round trip.
    func overdubTest(seconds: Double = 4) async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }

        configureSession()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        log("— overdub test —")
        log("engine input: \(Int(inFormat.sampleRate)) Hz · \(inFormat.channelCount) ch")
        guard inFormat.channelCount > 0, inFormat.sampleRate > 0 else {
            log("no input available")
            return
        }

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("take-\(Int(Date().timeIntervalSince1970)).caf")
        let recorder: TakeRecorder
        do {
            recorder = try TakeRecorder(url: url, format: inFormat)
        } catch {
            log("file error: \(error.localizedDescription)")
            return
        }

        guard let clickFormat = AVAudioFormat(standardFormatWithSampleRate: inFormat.sampleRate, channels: 1),
              let clicks = Self.makeClicks(format: clickFormat, seconds: seconds) else {
            log("could not build click track")
            return
        }
        let clickPlayer = AVAudioPlayerNode()
        engine.attach(clickPlayer)
        engine.connect(clickPlayer, to: engine.mainMixerNode, format: clickFormat)

        recorder.attach(to: input, format: inFormat)
        do {
            try engine.start()
        } catch {
            log("engine start error: \(error.localizedDescription)")
            input.removeTap(onBus: 0)
            engine.detach(clickPlayer)
            return
        }

        let startHost = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.3)
        recorder.arm(atHost: startHost)
        clickPlayer.scheduleBuffer(clicks, at: nil, options: [], completionHandler: nil)
        clickPlayer.play(at: AVAudioTime(hostTime: startHost))

        try? await Task.sleep(nanoseconds: UInt64((seconds + 0.6) * 1_000_000_000))

        clickPlayer.stop()
        input.removeTap(onBus: 0)
        engine.stop()
        engine.detach(clickPlayer)

        let result = recorder.finish()
        for (i, p) in result.peaks.enumerated() {
            log(String(format: "ch %d peak %.1f dBFS", i + 1, 20 * log10(max(Double(p), 1e-6))))
        }
        if let onset = result.onsetHost, onset >= startHost {
            let ms = AVAudioTime.seconds(forHostTime: onset - startHost) * 1000
            log(String(format: "first click heard after %.1f ms (iOS round trip)", ms))
        } else {
            log("no click heard on input (normal if output is headphones only)")
        }
        log("saved \(url.lastPathComponent)")
        lastTakeURL = url
    }

    /// What does Messages put on the clipboard when you long-press a video > Copy?
    func checkClipboard() {
        let pb = UIPasteboard.general
        log("— clipboard —")
        log("types: \(pb.types.isEmpty ? "(none)" : pb.types.joined(separator: ", "))")
        let movie = UTType.movie.identifier
        guard let provider = pb.itemProviders.first(where: { $0.hasItemConformingToTypeIdentifier(movie) }) else {
            log("no video on clipboard")
            return
        }
        log("provider types: \(provider.registeredTypeIdentifiers.joined(separator: ", "))")
        provider.loadFileRepresentation(forTypeIdentifier: movie) { [weak self] url, error in
            guard let url else {
                let msg = "load error: \(error?.localizedDescription ?? "unknown")"
                Task { @MainActor in self?.log(msg) }
                return
            }
            // The provided file is deleted when this block returns, so copy it out.
            let dest = FileManager.default.temporaryDirectory.appendingPathComponent("clip-" + url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            let copied = (try? FileManager.default.copyItem(at: url, to: dest)) != nil
            let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path)
            let bytes = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            let msg = copied ? "video: \(url.lastPathComponent) · \(bytes / 1024) KB" : "copy failed"
            Task { @MainActor in
                self?.log(msg)
                if copied { self?.clipVideoURL = dest }
            }
        }
    }

    func playLastTake() {
        guard let url = lastTakeURL else { return }
        do {
            player = try AVAudioPlayer(contentsOf: url)
            player?.play()
            log("playing \(url.lastPathComponent)")
        } catch {
            log("play error: \(error.localizedDescription)")
        }
    }

    private static func makeClicks(format: AVAudioFormat, seconds: Double) -> AVAudioPCMBuffer? {
        let sr = format.sampleRate
        let frames = AVAudioFrameCount(sr * seconds)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames),
              let ch = buf.floatChannelData?[0] else { return nil }
        buf.frameLength = frames
        for i in 0..<Int(frames) { ch[i] = 0 }
        let beat = Int(sr * 0.5)          // 120 bpm
        let clickLen = Int(sr * 0.006)
        var start = 0
        while start + clickLen < Int(frames) {
            for i in 0..<clickLen {
                let t = Double(i) / sr
                let env = exp(-t * 900)
                ch[start + i] = Float(0.8 * env * sin(2 * .pi * 2000 * t))
            }
            start += beat
        }
        return buf
    }
}

/// Lives off the main actor so the tap block runs freely on the audio thread.
final class TakeRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var peaks: [Float]
    private var armHost: UInt64 = .max
    private var onsetHost: UInt64?
    private let threshold: Float = 0.05

    init(url: URL, format: AVAudioFormat) throws {
        file = try AVAudioFile(forWriting: url,
                               settings: format.settings,
                               commonFormat: format.commonFormat,
                               interleaved: format.isInterleaved)
        peaks = Array(repeating: 0, count: Int(format.channelCount))
    }

    func attach(to node: AVAudioInputNode, format: AVAudioFormat) {
        node.installTap(onBus: 0, bufferSize: 512, format: format) { [self] buf, when in
            append(buf, when)
        }
    }

    func arm(atHost host: UInt64) {
        lock.lock(); defer { lock.unlock() }
        armHost = host
    }

    private func append(_ buf: AVAudioPCMBuffer, _ when: AVAudioTime) {
        lock.lock(); defer { lock.unlock() }
        try? file?.write(from: buf)
        guard let data = buf.floatChannelData else { return }
        let n = Int(buf.frameLength)
        let sr = buf.format.sampleRate
        let chans = min(Int(buf.format.channelCount), peaks.count)
        for c in 0..<chans {
            let p = data[c]
            for i in 0..<n {
                let v = abs(p[i])
                if v > peaks[c] { peaks[c] = v }
                if onsetHost == nil, v > threshold, when.isHostTimeValid {
                    let t = when.hostTime + AVAudioTime.hostTime(forSeconds: Double(i) / sr)
                    if t >= armHost { onsetHost = t }
                }
            }
        }
    }

    func finish() -> (peaks: [Float], onsetHost: UInt64?) {
        lock.lock(); defer { lock.unlock() }
        file = nil
        return (peaks, onsetHost)
    }
}

struct ProbeView: View {
    @ObservedObject var probe: AudioProbe
    var sendLog: ((String) -> Void)?
    var sendTake: ((URL) -> Void)?

    var body: some View {
        VStack(spacing: 10) {
            Text("Phobros probe · \(probe.context)").font(.headline)
            HStack {
                Button("Route") { probe.configureSession(); probe.report() }
                Button("Overdub test") { Task { await probe.overdubTest() } }
                    .disabled(probe.isBusy)
                Button("Play take") { probe.playLastTake() }
                    .disabled(probe.lastTakeURL == nil)
            }
            HStack {
                if let sendLog {
                    Button("Send log") { sendLog(probe.text) }
                }
                if let sendTake, let url = probe.lastTakeURL {
                    Button("Send take") { sendTake(url) }
                }
                Button("Clipboard") { probe.checkClipboard() }
                Button("Clear") { probe.clear() }
            }
            ScrollView {
                Text(probe.text)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
        }
        .buttonStyle(.bordered)
        .padding()
        .task {
            await probe.requestPermissions()
        }
        .onReceive(NotificationCenter.default
            .publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)) { note in
                let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
                probe.reportIfChanged(reason: "reason \(raw)")
            }
    }
}
