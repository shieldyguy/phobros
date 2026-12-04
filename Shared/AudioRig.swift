import AVFoundation

// MARK: - AudioRig (everything you hear and everything the mic records, on one clock)

/// One AVAudioEngine plays the base and the take and records the mic. Every start is scheduled
/// at a host time and every mic buffer arrives stamped with one, so where a take belongs is
/// arithmetic on a single clock plus the route's reported latencies. AVPlayer only shows picture.
final class AudioRig {
    private let engine = AVAudioEngine()
    private let baseNode = AVAudioPlayerNode()
    private var baseFile: AVAudioFile?
    private var baseURL: URL?
    /// One player per clip of the pending pass.
    private var takes: [(node: AVAudioPlayerNode, file: AVAudioFile, sound: Bounce.Sound)] = []
    private var layerLevels: [Float] = []
    private var recorder: MicRecorder?
    private let sink = MicSink()
    private var micLive = false
    private var captureInLatency: Double = 0
    private var observer: NSObjectProtocol?

    /// Called on the main queue when the route changed under us and the engine stopped.
    var onReset: (() -> Void)?

    init() {
        engine.attach(baseNode)
        _ = engine.mainMixerNode // creates the mixer and wires it to the output
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.onReset?()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Seconds between a sample leaving the engine and being heard on the current route.
    var outputLatency: Double { AVAudioSession.sharedInstance().outputLatency }

    // MARK: Sources

    func setBase(_ url: URL?) {
        guard url != baseURL else { return }
        baseNode.stop()
        baseURL = url
        baseFile = open(url, on: baseNode)
    }

    /// One player per clip, in every layer.
    func setTakes(_ list: [Bounce.Sound]) {
        for t in takes {
            t.node.stop()
            engine.detach(t.node)
        }
        takes = []
        for sound in list {
            let node = AVAudioPlayerNode()
            engine.attach(node)
            guard let f = open(sound.url, on: node) else {
                engine.detach(node)
                continue
            }
            node.volume = level(sound.layer)
            takes.append((node, f, sound))
        }
    }

    private func level(_ layer: Int) -> Float {
        layerLevels.indices.contains(layer) ? layerLevels[layer] : 1
    }

    private func open(_ url: URL?, on node: AVAudioPlayerNode) -> AVAudioFile? {
        guard let url, let f = try? AVAudioFile(forReading: url) else { return nil }
        let fmt = f.processingFormat
        guard f.length > 0, fmt.channelCount > 0, fmt.sampleRate > 0 else { return nil }
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        return f
    }

    func setLevels(base: Float, layers: [Float]) {
        baseNode.volume = base
        layerLevels = layers
        for t in takes { t.node.volume = level(t.sound.layer) }
    }

    // MARK: Playback

    /// Starts playback so timeline second `t` leaves the engine at `host`
    /// (and is heard `outputLatency` after that).
    func play(from t: Double, atHost host: UInt64) {
        stopPlayers()
        guard start() else { return }
        let when = AVAudioTime(hostTime: host)
        if let f = baseFile { schedule(baseNode, f, fileTime: t, host: host, start: when) }
        for k in takes {
            // Only the stretches where this clip is the one heard; each goes out at its own host time.
            let rate = k.file.processingFormat.sampleRate
            var any = false
            for span in k.sound.audible where span.upperBound > t {
                let from = max(span.lowerBound, t)
                let first = max(0, AVAudioFramePosition(((from - k.sound.offset) * rate).rounded()))
                let want = AVAudioFramePosition(((span.upperBound - from) * rate).rounded())
                let count = min(want, k.file.length - first)
                guard count > 0 else { continue }
                let at = AVAudioTime(hostTime: host + AVAudioTime.hostTime(forSeconds: from - t))
                k.node.scheduleSegment(k.file, startingFrame: first, frameCount: AVAudioFrameCount(count),
                                       at: at, completionHandler: nil)
                any = true
            }
            if any { k.node.play(at: when) }
        }
    }

    private func schedule(_ node: AVAudioPlayerNode, _ f: AVAudioFile, fileTime: Double, host: UInt64, start: AVAudioTime) {
        let rate = f.processingFormat.sampleRate
        var first = AVAudioFramePosition((fileTime * rate).rounded())
        var later: AVAudioTime?
        if first < 0 {
            // The file begins later on the timeline: its first sample goes out that much after `host`.
            later = AVAudioTime(hostTime: host + AVAudioTime.hostTime(forSeconds: -fileTime))
            first = 0
        }
        let left = f.length - first
        guard left > 0 else { return }
        let count = AVAudioFrameCount(min(left, AVAudioFramePosition(UInt32.max)))
        node.scheduleSegment(f, startingFrame: first, frameCount: count, at: later, completionHandler: nil)
        node.play(at: start)
    }

    func stopPlayers() {
        baseNode.stop()
        for t in takes { t.node.stop() }
    }

    /// Apple's voice processing on the mic: echo cancellation against what this engine plays.
    /// It is all-or-nothing (no strength control); its automatic gain is switched off so levels
    /// stay put. Takes effect on the next start.
    private(set) var echoCancel = false

    @discardableResult
    func setEchoCancel(_ on: Bool) -> Bool {
        stopPlayers()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        micLive = false
        do {
            try engine.inputNode.setVoiceProcessingEnabled(on)
            if on { engine.inputNode.isVoiceProcessingAGCEnabled = false }
            echoCancel = on
            return true
        } catch {
            return false
        }
    }

    @discardableResult
    private func start() -> Bool {
        if engine.isRunning { return true }
        // The mic is part of the graph from the first start: one tap that stays for good and
        // feeds whichever take is recording. Punching in and out never touches the engine.
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        micLive = false
        let inFmt = input.outputFormat(forBus: 0)
        if AVAudioSession.sharedInstance().category == .playAndRecord, inFmt.sampleRate > 0, inFmt.channelCount > 0 {
            sink.install(on: input)
            micLive = true
        }
        // After a route change the mixer may still be wired for the old hardware format.
        let hw = engine.outputNode.outputFormat(forBus: 0)
        if hw.sampleRate > 0, hw.channelCount > 0 {
            engine.connect(engine.mainMixerNode, to: engine.outputNode, format: hw)
        }
        engine.prepare()
        do {
            try engine.start()
            return true
        } catch {
            return false
        }
    }

    // MARK: Mic

    /// True when a take can start without touching what is playing.
    var micReady: Bool { engine.isRunning && micLive }

    /// Starts writing the mic to `url`. Nothing that is playing is disturbed.
    @discardableResult
    func beginCapture(to url: URL) -> Bool {
        if !engine.isRunning || !micLive {
            // Only when the mic wasn't available at the last start (first launch, before permission).
            stopPlayers()
            engine.stop()
            start()
        }
        guard engine.isRunning, micLive else { return false }
        let rec = MicRecorder(url: url)
        captureInLatency = AVAudioSession.sharedInstance().inputLatency
        recorder = rec
        sink.set(rec)
        return true
    }

    /// `start` is the host-clock time the first sample in the file hit the microphone.
    struct MicTake { let url: URL; let start: CMTime }

    func endCapture() -> MicTake? {
        guard let rec = recorder else { return nil }
        sink.set(nil)
        recorder = nil
        guard let host = rec.finish() else { return nil }
        let start = CMClockMakeHostTimeFromSystemUnits(host)
            - CMTime(seconds: captureInLatency, preferredTimescale: 1_000_000_000)
        return MicTake(url: rec.url, start: start)
    }
}

// MARK: - MicSink

/// The permanent input tap. Hands every mic buffer to the take being recorded, if there is one.
final class MicSink: @unchecked Sendable {
    private let lock = NSLock()
    private var recorder: MicRecorder?

    func set(_ r: MicRecorder?) {
        lock.lock(); defer { lock.unlock() }
        recorder = r
    }

    func install(on node: AVAudioInputNode) {
        node.installTap(onBus: 0, bufferSize: 1024, format: nil) { [self] buf, when in
            feed(buf, when)
        }
    }

    private func feed(_ buf: AVAudioPCMBuffer, _ when: AVAudioTime) {
        lock.lock()
        let r = recorder
        lock.unlock()
        r?.append(buf, when)
    }
}

// MARK: - MicRecorder

/// Lives off the main actor so the tap block runs freely on the audio thread.
/// Writes what the mic hears, with a 2 ms fade in and out baked into the file.
final class MicRecorder: @unchecked Sendable {
    let url: URL
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var held: AVAudioPCMBuffer?
    private var firstHost: UInt64?
    private var closed = false

    init(url: URL) {
        self.url = url
        try? FileManager.default.removeItem(at: url)
    }

    func append(_ buf: AVAudioPCMBuffer, _ when: AVAudioTime) {
        lock.lock(); defer { lock.unlock() }
        guard !closed, buf.frameLength > 0, let copy = Self.copy(buf) else { return }
        if file == nil {
            let fmt = buf.format
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: fmt.sampleRate,
                AVNumberOfChannelsKey: Int(fmt.channelCount),
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false,
            ]
            guard let f = try? AVAudioFile(forWriting: url, settings: settings,
                                           commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved) else {
                closed = true
                return
            }
            file = f
            if when.isHostTimeValid {
                firstHost = when.hostTime
            } else {
                let span = AVAudioTime.hostTime(forSeconds: Double(buf.frameLength) / fmt.sampleRate)
                let now = mach_absolute_time()
                firstHost = now > span ? now - span : now
            }
            Self.fade(copy, fadeIn: true)
        }
        // One buffer is held back so the last one can be faded out when recording stops.
        if let h = held { try? file?.write(from: h) }
        held = copy
    }

    /// Closes the file. Returns the host time of its first sample, or nil if nothing was recorded.
    func finish() -> UInt64? {
        lock.lock(); defer { lock.unlock() }
        closed = true
        if let h = held {
            Self.fade(h, fadeIn: false)
            try? file?.write(from: h)
        }
        held = nil
        let frames = file?.length ?? 0
        file = nil
        guard frames > 0 else { return nil }
        return firstHost
    }

    private static func copy(_ b: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let c = AVAudioPCMBuffer(pcmFormat: b.format, frameCapacity: b.frameLength) else { return nil }
        c.frameLength = b.frameLength
        let src = UnsafeMutableAudioBufferListPointer(b.mutableAudioBufferList)
        let dst = UnsafeMutableAudioBufferListPointer(c.mutableAudioBufferList)
        for i in 0..<min(src.count, dst.count) {
            guard let s = src[i].mData, let d = dst[i].mData else { continue }
            memcpy(d, s, Int(min(src[i].mDataByteSize, dst[i].mDataByteSize)))
        }
        return c
    }

    private static func fade(_ b: AVAudioPCMBuffer, fadeIn: Bool) {
        guard !b.format.isInterleaved, let data = b.floatChannelData else { return }
        let total = Int(b.frameLength)
        let n = min(total, max(1, Int(b.format.sampleRate * Bounce.fade.seconds)))
        for c in 0..<Int(b.format.channelCount) {
            let p = data[c]
            for i in 0..<n {
                let g = Float(i) / Float(n)
                if fadeIn { p[i] *= g } else { p[total - 1 - i] *= g }
            }
        }
    }
}

// MARK: - BaseAudio

/// The base video's sound as a plain PCM file the engine can start at an exact sample.
enum BaseAudio {
    static let rate = 48_000.0

    static func extract(_ src: URL) async -> URL? {
        let asset = AVURLAsset(url: src)
        guard let tracks = try? await asset.loadTracks(withMediaType: .audio), !tracks.isEmpty,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: true),
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let pcm: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let out = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: pcm)
        guard reader.canAdd(out) else { return nil }
        reader.add(out)

        let url = Scratch.file("aud-\(UUID().uuidString).caf")
        let fileSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
        ]
        guard let file = try? AVAudioFile(forWriting: url, settings: fileSettings,
                                          commonFormat: .pcmFormatFloat32, interleaved: true),
              reader.startReading() else { return nil }

        // File frame n is asset time n / rate, whatever the track's own start time is.
        var written: Int64 = 0
        while let sb = out.copyNextSampleBuffer() {
            let n = CMSampleBufferGetNumSamples(sb)
            guard n > 0 else { continue }
            var skip = 0
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            if pts.isNumeric {
                let want = Int64((pts.seconds * rate).rounded())
                if want - written > 1 {
                    guard silence(want - written, into: file, fmt) else { return nil }
                    written = want
                } else if written == 0, want < 0 {
                    skip = Int(min(Int64(n), -want))
                }
            }
            let keep = n - skip
            guard keep > 0 else { continue }
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(keep)) else { return nil }
            buf.frameLength = AVAudioFrameCount(keep)
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sb, at: Int32(skip), frameCount: Int32(keep),
                                                               into: buf.mutableAudioBufferList) == noErr,
                  (try? file.write(from: buf)) != nil else { return nil }
            written += Int64(keep)
        }
        return reader.status == .completed && written > 0 ? url : nil
    }

    private static func silence(_ frames: Int64, into file: AVAudioFile, _ fmt: AVAudioFormat) -> Bool {
        var left = frames
        while left > 0 {
            let n = AVAudioFrameCount(min(left, 48_000))
            guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n) else { return false }
            buf.frameLength = n
            let list = UnsafeMutableAudioBufferListPointer(buf.mutableAudioBufferList)
            for b in list {
                if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) }
            }
            guard (try? file.write(from: buf)) != nil else { return false }
            left -= Int64(n)
        }
        return true
    }
}
