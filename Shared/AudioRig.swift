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
    /// The route's reported figure plus your adjustment for these particular headphones.
    var outputLatency: Double { AVAudioSession.sharedInstance().outputLatency + correction }

    /// What to add to the latency the current output reports, in seconds. Kept per device, so
    /// AirPods, a wired pair and a Bluetooth set that under-reports each have their own.
    var correction: Double {
        get { AudioRig.routeKey.map { UserDefaults.standard.double(forKey: $0) } ?? 0 }
        set { if let k = AudioRig.routeKey { UserDefaults.standard.set(newValue, forKey: k) } }
    }

    private static var routeKey: String? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first.map { "sync." + $0.uid }
    }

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

    /// Starts playback `lead` seconds from now and returns the host time at which timeline second
    /// `t` leaves the engine (it is heard `outputLatency` after that).
    ///
    /// The start time is only chosen once the hardware is really pulling audio. A player whose
    /// start time has already passed doesn't skip ahead, it starts from the top, late, and still
    /// reports that it started on time (measured: scripts/repro/latestart.swift). So an engine
    /// that is still spinning up, as on a Bluetooth route, must never be handed a start time.
    @discardableResult
    func play(from t: Double, lead: Double) -> UInt64? {
        stopPlayers()
        guard start() else { return nil }
        waitUntilRendering()
        let host = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: lead)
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
        return host
    }

    /// Gets the engine going ahead of time, so pressing play or record never waits on it.
    func warm() { start() }

    /// Lets go of the mic and the speaker. The next play, record or warm starts it again.
    func shutdown() {
        stopPlayers()
        if engine.isRunning { engine.stop() }
    }

    /// Returns once the output has rendered within the last moment (or after 2 s, come what may).
    fileprivate func waitUntilRendering() {
        let fresh = AVAudioTime.hostTime(forSeconds: 0.2)
        let limit = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 2)
        while mach_absolute_time() < limit {
            if let last = engine.outputNode.lastRenderTime, last.isHostTimeValid,
               last.hostTime + fresh > mach_absolute_time() { return }
            usleep(4_000)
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

// MARK: - Sync check

extension AudioRig {
    /// Plays six clicks and listens for them through the mic, with exactly the clock arithmetic a
    /// take uses: scheduled at a host time, heard `outputLatency` later, found in a mic file whose
    /// first sample is stamped. The answer is how far off a take lands on this route, measured
    /// rather than believed. Hold an earbud against the phone's mic while it runs.
    struct SyncCheck { let text: String; let off: Double? }

    @MainActor
    func syncCheck() async -> SyncCheck {
        let (text, off) = await runSyncCheck()
        return SyncCheck(text: text, off: off)
    }

    @MainActor
    private func runSyncCheck() async -> (String, Double?) {
        let s = AVAudioSession.sharedInstance()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sync-check.caf")
        try? FileManager.default.removeItem(at: url)
        stopPlayers()
        guard beginCapture(to: url) else { return ("no mic", nil) }

        let rate = 48_000.0
        let clicks = [0.30, 0.55, 0.93, 1.21, 1.72, 2.05] // uneven, so only one alignment fits
        let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let frames = AVAudioFrameCount((clicks.last! + 0.2) * rate)
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: frames), let p = buf.floatChannelData?[0] else {
            _ = endCapture()
            return ("no buffer", nil)
        }
        buf.frameLength = frames
        for i in 0..<Int(frames) { p[i] = 0 }
        for c in clicks {
            let at = Int(c * rate)
            for i in 0..<Int(0.004 * rate) { p[at + i] = 0.9 * Float(sin(2 * Double.pi * 3_000 * Double(i) / rate)) }
        }
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: fmt)
        let t0 = CACurrentMediaTime()
        waitUntilRendering()
        let waited = CACurrentMediaTime() - t0
        let host = mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 0.3)
        let said = s.outputLatency, out = outputLatency, inp = s.inputLatency
        node.scheduleBuffer(buf, at: nil, options: [], completionHandler: nil)
        node.play(at: AVAudioTime(hostTime: host))
        try? await Task.sleep(nanoseconds: UInt64((clicks.last! + 2.0) * 1_000_000_000))
        node.stop()
        engine.detach(node)

        guard let take = endCapture(), let file = try? AVAudioFile(forReading: take.url), file.length > 0,
              let mic = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: mic)) != nil, let x = mic.floatChannelData?[0] else {
            return ("nothing recorded", nil)
        }
        let micRate = file.processingFormat.sampleRate
        let n = Int(mic.frameLength)
        var energy = [Double](repeating: 0, count: n + 1) // running sum of x squared
        for i in 0..<n { energy[i + 1] = energy[i] + Double(x[i]) * Double(x[i]) }
        func heard(_ from: Double, _ len: Double) -> Double {
            let a = min(n, max(0, Int(from * micRate))), b = min(n, max(0, Int((from + len) * micRate)))
            return energy[b] - energy[a]
        }
        // Where buffer second zero should sit in the mic file, if every reported number is true.
        let zero = CMClockMakeHostTimeFromSystemUnits(host).seconds + out - take.start.seconds
        var best = (off: 0.0, score: -1.0)
        var scores: [Double] = []
        var off = -0.25
        while off <= 1.6 {
            let sc = clicks.reduce(0.0) { $0 + heard(zero + $1 + off, 0.006) }
            scores.append(sc)
            if sc > best.score { best = (off, sc) }
            off += 0.001
        }
        let typical = scores.sorted()[scores.count / 2]
        let port = s.currentRoute.outputs.first
        let route = "\(port?.portName ?? "?") (\(port?.portType.rawValue ?? "?"))"
        _ = (waited, inp, route)
        let numbers = String(format: "(headphones say %.0f ms, adjusted %+.0f)", said * 1000, (out - said) * 1000)
        guard best.score > 8 * max(typical, 1e-9) else { return ("couldn't hear the clicks " + numbers, nil) }
        return (String(format: "takes land %+.0f ms off ", best.off * 1000) + numbers, best.off)
    }
}
