import AVFoundation
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Model

@MainActor
final class EditorModel: ObservableObject {
    enum Phase { case idle, recording, working }

    @Published private(set) var phase: Phase = .idle
    /// Swap markers on the pending take, in timeline seconds. Each toggles the picture.
    @Published private(set) var swaps: [Double] = []
    @Published var selectedSwap: Int?
    @Published var blend: Double = 0.5
    @Published private(set) var duration: Double = 0
    @Published private(set) var baseDuration: Double = 0
    @Published var playhead: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var thumbnails: [UIImage] = []
    /// Where the pending pass's clips sit on the timeline.
    @Published private(set) var takeSpans: [ClosedRange<Double>] = []
    @Published private(set) var recordingFrom: Double?
    @Published private(set) var recordingElapsed: Double = 0
    @Published private(set) var still: UIImage?
    @Published private(set) var hasPending = false
    @Published private(set) var hasBase = false
    @Published private(set) var canUndo = false
    @Published private(set) var speakerWarning = false
    @Published var status = ""
    @Published private(set) var frontCamera = false
    /// Headphones are connected (even while the sound is sent to the phone speaker instead).
    @Published private(set) var headphones = false
    /// You sent the sound to the phone speaker with headphones connected.
    @Published private(set) var onSpeaker = false
    /// Sync settings: the connected output, your adjustment for it, and the last check.
    @Published private(set) var outputName = ""
    @Published private(set) var adjustmentMs = 0
    @Published private(set) var syncLine = ""
    @Published private(set) var measuredMs: Int?
    /// Trim, as in Photos: where the finished video starts and ends. Nothing is cut; playback
    /// and Save/Send honor it. `trimOut` nil means the end, wherever that is.
    @Published private(set) var trimIn: Double = 0
    @Published private(set) var trimOut: Double?
    struct Mic: Identifiable { let id: String; let name: String }
    @Published private(set) var mics: [Mic] = []
    @Published private(set) var activeMic: String?
    private var micChoice: String?

    let player = AVPlayer()
    private(set) lazy var capture = TakeCapture()
    @Published private(set) var captureReady = false
    /// What was opened. Never changes for the life of the session.
    private var origin: Base = .none
    /// Bounced layers, bottom to top. A bounce renders nothing: it closes the layer you were on.
    private var sunk: [Layer] = []
    /// The layer being recorded into.
    private var live: Layer?
    private var sunkSpans: [[ClosedRange<Double>]] = []
    /// How much of the timeline the filmstrip thumbnails cover.
    private var thumbCover: Double = 0
    private var timeObserver: Any?
    private var scrubbing = false
    private var recordTimer: Timer?
    private var recordPunch = CMTime.zero
    /// Host-clock time at which `recordPunch` on the base reaches your ears.
    private var heardStart: CMTime?
    /// The running transport: timeline second `t` is heard at host time `heard`. Record and stop
    /// never touch it; a take is placed by reading it.
    private var anchor: (t: Double, heard: CMTime)?
    /// The player and rig still hold what was rolling when the last take ended. That is exactly
    /// right until you go back, so the swap to the new pass waits for the transport to stop.
    private var stale = false
    private var settleTask: Task<Void, Never>?
    private var recordToken = 0
    private var arming = false
    private var slowNote = ""
    private let rig = AudioRig()
    private var built: Bounce.Built?
    private var swapsBefore: [Double] = []
    private var baseAudio: [URL: Task<URL?, Never>] = [:]
    /// Why the last bounce needed a fallback encoder, if it did. Empty when the first try worked.
    private var bounceNote = ""

    private var base: Base { origin }

    /// Timeline length the filmstrip draws, growing live while you record past the end.
    var displayDuration: Double {
        max(duration, (recordingFrom ?? 0) + recordingElapsed, 0.001)
    }

    /// How much of the strip the base thumbnails cover.
    var baseFraction: Double {
        if built != nil { return thumbCover > 0 ? min(1, thumbCover / displayDuration) : 0 }
        switch base {
        case .none: return 0
        case .still: return 1
        case .video: return min(1, baseDuration / displayDuration)
        }
    }

    var hasResult: Bool { live != nil || !sunk.isEmpty || (isTrimmed && duration > 0) }

    var trimEnd: Double { min(trimOut ?? duration, duration) }
    var isTrimmed: Bool { trimIn > 0.01 || trimEnd < duration - 0.01 }

    func setTrimIn(_ t: Double) {
        trimIn = max(0, min(t, trimEnd - 0.1))
    }

    func setTrimOut(_ t: Double) {
        let v = max(trimIn + 0.1, min(t, duration))
        trimOut = v >= duration - 0.01 ? nil : v
    }

    /// After dragging a handle, park on it so you see the frame you chose.
    func showTrimEdge(start: Bool) {
        guard phase == .idle else { return }
        Task { await seek(start ? trimIn : trimEnd) }
    }

    /// Every clip of the pass, plus the one being recorded right now.
    var liveSpans: [ClosedRange<Double>] {
        var spans = takeSpans
        if let from = recordingFrom { spans.append(from...(from + recordingElapsed)) }
        return spans
    }

    /// A photo (or nothing) has no length of its own: the take sets it.
    var takeSetsLength: Bool {
        if case .video = base { return false }
        return true
    }

    func refreshRoute() {
        if phase != .recording { applyMic() }
        let speaker = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
        speakerWarning = speaker
        refreshSync()
        if !speaker {
            headphones = true
            onSpeaker = false
        } else if !onSpeaker {
            // On the speaker without having asked for it: there are no headphones.
            headphones = false
        }
    }

    /// Measures, with clicks through the headphones and the mic, how far off a take lands.
    func syncCheck() async {
        guard phase == .idle else { return }
        pauseTransport()
        phase = .working
        syncLine = "listening…"
        measuredMs = nil
        let r = await rig.syncCheck()
        phase = .idle
        syncLine = r.text
        measuredMs = r.off.map { Int(($0 * 1000).rounded()) }
    }

    /// Your adjustment for the headphones that are connected right now, in milliseconds.
    func setAdjustment(ms: Int) {
        pauseTransport()
        rig.correction = Double(ms) / 1000
        measuredMs = nil
        syncLine = ""
        refreshSync()
    }

    /// Folds what the sync check just measured into the adjustment.
    func applyMeasured() {
        guard let m = measuredMs else { return }
        setAdjustment(ms: adjustmentMs + m)
    }

    /// Gets the sound route and the mic ready for a sync check from outside the editor.
    func prepareSync() async {
        configureAudioSession()
        _ = await AVAudioApplication.requestRecordPermission()
        refreshSync()
    }

    func refreshSync() {
        adjustmentMs = Int((rig.correction * 1000).rounded())
        outputName = AVAudioSession.sharedInstance().currentRoute.outputs.first?.portName ?? ""
    }

    /// Phone speaker or back to the headphones, which stay connected either way.
    func toggleSpeaker() {
        guard phase != .recording, headphones else { return }
        onSpeaker.toggle()
        try? AVAudioSession.sharedInstance().overrideOutputAudioPort(onSpeaker ? .speaker : .none)
        refreshRoute()
    }

    /// The picture lane under the filmstrip: same rule the bounce uses.
    var pictureSegments: [PictureLogic.Seg] {
        let spans = liveSpans
        guard !spans.isEmpty else { return [] }
        let baseEnd: Double?
        switch base {
        case .none: baseEnd = nil
        case .still: baseEnd = displayDuration
        case .video: baseEnd = baseDuration
        }
        var layers: [(takes: [(start: Double, end: Double)], swaps: [Double])] = []
        for (i, below) in sunkSpans.enumerated() {
            layers.append((takes: below.map { (start: $0.lowerBound, end: $0.upperBound) },
                           swaps: sunk.indices.contains(i) ? sunk[i].swaps : []))
        }
        layers.append((takes: spans.map { (start: $0.lowerBound, end: $0.upperBound) }, swaps: swaps))
        return PictureLogic.segments(baseEnd: baseEnd, layers: layers, total: displayDuration)
    }

    /// Where a swap marker can live right now (only once there's a take to swap to).
    var canSwap: Bool { hasBase && ((hasPending && phase == .idle) || phase == .recording) }

    // MARK: Swap markers

    /// Tap the picture: drop a swap right here.
    func addSwap() {
        guard canSwap else { return }
        let t = phase == .recording ? (recordingFrom ?? 0) + recordingElapsed : playhead
        swaps.append(t)
        swaps.sort()
        selectedSwap = nil
        applyPicture()
    }

    /// Live while dragging; markers may pass each other freely.
    func moveSwap(_ i: Int, to t: Double) {
        guard swaps.indices.contains(i) else { return }
        swaps[i] = max(0, min(t, displayDuration))
    }

    func finishMoveSwap() {
        let moved = selectedSwap.flatMap { swaps.indices.contains($0) ? swaps[$0] : nil }
        swaps.sort()
        selectedSwap = moved.flatMap { swaps.firstIndex(of: $0) }
        applyPicture()
    }

    func deleteSwap(_ i: Int) {
        guard swaps.indices.contains(i) else { return }
        swaps.remove(at: i)
        selectedSwap = nil
        applyPicture()
    }

    /// New cuts onto the playing item, no pause, no rebuild.
    private func applyPicture() {
        // While recording, the markers belong to the take being made, not the pass you're hearing.
        guard phase != .recording else { return }
        live?.swaps = swaps
        guard !stale, let built, let item = player.currentItem else { return }
        item.videoComposition = built.picture(swaps)
    }

    init() {
        // The player only ever shows picture. AudioRig makes all the sound, and the player is
        // started against the same host clock, so nothing here waits on an audio route.
        player.isMuted = true
        player.automaticallyWaitsToMinimizeStalling = false
        player.sourceClock = CMClockGetHostTimeClock()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, !self.scrubbing else { return }
                self.playhead = max(0, t.seconds)
                self.isPlaying = self.player.rate != 0
                // Playback stops at the trim's end (recording runs on past it).
                if self.player.rate != 0, self.phase == .idle, self.trimOut != nil, self.playhead >= self.trimEnd {
                    self.pauseTransport()
                    Task { await self.settle() }
                }
            }
        }
        rig.onReset = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pauseTransport()
                if self.phase == .recording {
                    Task { await self.stop() }
                } else {
                    Task { await self.settle() }
                }
            }
        }
    }

    // MARK: Opening

    func open(_ load: @escaping () async -> Base) async {
        pauseTransport()
        player.replaceCurrentItem(with: nil)
        rig.setBase(nil)
        rig.setTakes([])
        baseAudio = [:]
        bounceNote = ""
        Scratch.clear()
        live = nil
        sunk = []
        sunkSpans = []
        trimIn = 0
        trimOut = nil
        origin = .none
        built = nil
        thumbCover = 0
        still = nil
        thumbnails = []
        swaps = []
        selectedSwap = nil
        blend = 0.5
        status = "loading…"
        phase = .working
        slowNote = ""
        var t = CACurrentMediaTime()
        let b = await load()
        slow("fetch", since: t)
        origin = b
        if case .none = b { hasBase = false } else { hasBase = true }
        t = CACurrentMediaTime()
        await showCurrent(at: 0)
        slow("show", since: t)
        phase = .idle
        status = slowNote
        await refreshThumbnails()
    }

    /// The current base video's sound as a PCM scratch file (made once per base), nil if it has none.
    private func baseAudioURL() async -> URL? {
        guard case .video(let u) = base else { return nil }
        if let t = baseAudio[u] { return await t.value }
        let t = Task.detached { await BaseAudio.extract(u) }
        baseAudio[u] = t
        return await t.value
    }

    private func showCurrent(at t: Double) async {
        if live != nil || !sunk.isEmpty { await rebuild(at: t); return }
        pauseTransport()
        stale = false
        sunkSpans = []
        takeSpans = []
        hasPending = false
        built = nil
        swaps = []
        selectedSwap = nil
        rig.setTakes([])
        rig.setLevels(base: 1, layers: [])
        // The sound is decoded in the background while the picture goes up.
        async let sound = baseAudioURL()
        switch base {
        case .video(let u):
            still = nil
            let (picture, seconds) = await Bounce.picture(u)
            player.replaceCurrentItem(with: AVPlayerItem(asset: picture))
            duration = seconds
            baseDuration = duration
        case .still(let img):
            still = img
            player.replaceCurrentItem(with: nil)
            duration = 0
            baseDuration = 0
        case .none:
            still = nil
            player.replaceCurrentItem(with: nil)
            duration = 0
            baseDuration = 0
        }
        await seek(t)
        let ta = CACurrentMediaTime()
        rig.setBase(await sound)
        slow("sound", since: ta)
        updateUndo()
    }

    private func refreshThumbnails() async {
        if let b = built {
            // The strip shows what you would see: the whole stack, with its cuts.
            let gen = AVAssetImageGenerator(asset: b.composition)
            gen.videoComposition = b.picture(swaps)
            gen.maximumSize = CGSize(width: 200, height: 200)
            let d = b.duration.seconds
            var imgs: [UIImage] = []
            for i in 0..<8 {
                let t = CMTime(seconds: d * (Double(i) + 0.5) / 8, preferredTimescale: 600)
                if let cg = try? await gen.image(at: t).image { imgs.append(UIImage(cgImage: cg)) }
            }
            guard built != nil, !imgs.isEmpty else { return }
            thumbnails = imgs
            thumbCover = d
            return
        }
        switch base {
        case .none:
            thumbnails = []
        case .still(let img):
            thumbnails = Array(repeating: img, count: 8)
        case .video(let u):
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: u))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 200, height: 200)
            let d = baseDuration
            var imgs: [UIImage] = []
            for i in 0..<8 {
                let t = CMTime(seconds: d * (Double(i) + 0.5) / 8, preferredTimescale: 600)
                if let cg = try? await gen.image(at: t).image { imgs.append(UIImage(cgImage: cg)) }
            }
            thumbnails = imgs
        }
    }

    // MARK: Transport

    func seek(_ s: Double) async {
        let t = CMTime(seconds: max(0, min(s, duration)), preferredTimescale: 600)
        playhead = t.seconds
        _ = await player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func scrub(to s: Double) {
        scrubbing = true
        pauseTransport()
        if stale { Task { await settle() } }
        playhead = max(0, min(s, duration))
        player.seek(to: CMTime(seconds: playhead, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func endScrub() { scrubbing = false }

    func togglePlay() {
        if player.rate != 0 {
            pauseTransport()
            Task { await settle() }
            return
        }
        if stale || settleTask != nil {
            Task {
                await settle()
                if phase == .idle, player.rate == 0 { playFromHead() }
            }
            return
        }
        playFromHead()
    }

    private func playFromHead() {
        var end = duration
        if let d = player.currentItem?.duration, d.isNumeric { end = min(end, d.seconds) }
        end = min(end, trimEnd)
        if end > 0, playhead >= end - 0.05 || playhead < trimIn { playhead = trimIn }
        startPlayback(from: playhead)
    }

    private func pauseTransport() {
        player.pause()
        rig.stopPlayers()
        isPlaying = false
        anchor = nil
    }

    /// Once the transport is stopped, swap in the pass that was recorded while it rolled.
    private func settle() async {
        if let t = settleTask { await t.value }
        guard stale, player.rate == 0, phase == .idle else { return }
        stale = false
        let t = Task { await self.rebuild() }
        settleTask = t
        await t.value
        settleTask = nil
    }

    /// Sound and picture both start from one host time: the engine sends timeline second `t`
    /// out at `host`, it is heard one output latency later, and the picture is pinned to that.
    @discardableResult
    private func startPlayback(from t: Double, lead: Double = 0.15) -> CMTime? {
        guard player.currentItem != nil else { return nil }
        let host = rig.play(from: t, lead: lead) ?? mach_absolute_time() + AVAudioTime.hostTime(forSeconds: lead)
        let heard = CMClockMakeHostTimeFromSystemUnits(host)
            + CMTime(seconds: rig.outputLatency, preferredTimescale: 1_000_000_000)
        player.setRate(1, time: CMTime(seconds: t, preferredTimescale: 48_000), atHostTime: heard)
        isPlaying = true
        anchor = (t, heard)
        return heard
    }

    /// The blend slider, live: just two gains on the running mix. The bounce reads the same number.
    func applyBlend() {
        live?.blend = blend
        // Stale: the rig is still playing what was rolling when the last take ended.
        guard !stale else { return }
        let lv = Pass.levels(sunk.map(\.blend) + [live != nil ? blend : 0.5])
        rig.setLevels(base: lv.base, layers: lv.layers)
    }

    // MARK: Camera + audio

    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        do {
            // A2DP only (no HFP), so Bluetooth headphones are never the microphone and stay in
            // their full-quality playback mode. The phone's own mic records unless a USB input is there.
            try s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothA2DP, .defaultToSpeaker])
            try s.setActive(true)
        } catch {
            status = "audio: \(error.localizedDescription)"
        }
        onSpeaker = false
        refreshRoute()
    }

    /// The phone's own mic records unless you picked another input and it is still plugged in.
    /// Headphones of any kind (Bluetooth, wired, USB-C) are for listening by default.
    private func applyMic() {
        let s = AVAudioSession.sharedInstance()
        let inputs = s.availableInputs ?? []
        mics = inputs.map { Mic(id: $0.uid, name: $0.portType == .builtInMic ? "Phone mic" : $0.portName) }
        let chosen = inputs.first { $0.uid == micChoice }
        if chosen == nil { micChoice = nil }
        guard let want = chosen ?? inputs.first(where: { $0.portType == .builtInMic }) else { return }
        activeMic = want.uid
        if s.currentRoute.inputs.first?.uid != want.uid || s.preferredInput?.uid != want.uid {
            try? s.setPreferredInput(want)
        }
    }

    func chooseMic(_ id: String) {
        guard phase != .recording else { return }
        let isPhone = AVAudioSession.sharedInstance().availableInputs?
            .first { $0.uid == id }?.portType == .builtInMic
        micChoice = isPhone ? nil : id
        applyMic()
    }

    func startCamera() async {
        configureAudioSession()
        if !captureReady {
            let cam = await AVCaptureDevice.requestAccess(for: .video)
            let mic = await AVAudioApplication.requestRecordPermission()
            guard cam, mic else { status = "Phobros needs camera and mic access (Settings > Phobros)"; return }
            do {
                let t = CACurrentMediaTime()
                try capture.configure()
                slow("camera", since: t)
                captureReady = true
            } catch {
                status = "camera: \(error.localizedDescription)"
                return
            }
        }
        // The engine is warmed only once the camera is up: the two starting at the same moment
        // fight over the audio hardware and can hold the main thread for seconds.
        capture.startRunning { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let t = CACurrentMediaTime()
                self.rig.warm()
                self.slow("engine", since: t)
            }
        }
    }

    func noteSlow(_ what: String, _ seconds: Double) { slow(what, since: CACurrentMediaTime() - seconds) }

    /// Anything in the opening path that takes over a second says so, by name, under the buttons.
    private func slow(_ what: String, since t: Double) {
        let d = CACurrentMediaTime() - t
        guard d > 1 else { return }
        slowNote += (slowNote.isEmpty ? "slow: " : ", ") + String(format: "%@ %.1fs", what, d)
        if phase == .idle { status = slowNote }
    }

    /// The camera, the mic and the sound are on exactly while the editor is on screen with the app
    /// in front. Leaving either way lets go of all three, and of the audio session, so nothing
    /// runs behind your back and whatever else was playing can carry on.
    func stopCamera() {
        if captureReady { capture.stopRunning() }
        quiet()
    }

    func quiet() {
        pauseTransport()
        rig.shutdown()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// The app is leaving the screen: a take in progress is finished and kept first.
    func leave() async {
        if phase == .recording { await stop() }
        stopCamera()
    }

    var cameraReady: Bool { captureReady }

    /// Any time, including while recording.
    func setCamera(front: Bool) {
        guard captureReady, front != frontCamera else { return }
        frontCamera = front
        capture.switchCamera(to: front ? .front : .back)
    }

    // MARK: Recording

    /// Punch in. A rolling transport is left alone: the take is placed on whatever timeline is
    /// already playing. From a standstill, playback starts right away and the take joins it.
    func record() async {
        guard phase == .idle, !arming else { return }
        arming = true
        defer { arming = false }
        if !captureReady {
            await startCamera()
            guard captureReady else { return }
        }
        if player.rate == 0 { await settle() }
        guard phase == .idle else { return }

        let id = UUID().uuidString
        // Only on a first launch can the mic be missing from the running engine; then it restarts.
        if !rig.micReady { pauseTransport() }
        rig.beginCapture(to: Scratch.file("take-\(id).caf"))
        if player.rate == 0 || anchor == nil {
            pauseTransport()
            // The session is set up when the camera starts and on route changes. Touching it here,
            // a moment before playback starts, can stall the route just as the start time passes.
            if AVAudioSession.sharedInstance().category != .playAndRecord { configureAudioSession() }
            let hasTimeline = player.currentItem != nil
            if hasTimeline, playhead < duration - 0.05 { startPlayback(from: playhead) }
            recordPunch = CMTime(seconds: hasTimeline ? playhead : 0, preferredTimescale: 48_000)
        }
        if let a = anchor {
            recordPunch = CMTime(seconds: a.t, preferredTimescale: 48_000)
            heardStart = a.heard
        } else {
            heardStart = nil
        }
        capture.beginRecording(to: Scratch.file("take-\(id).mov"))
        // What you hear and see stays the pending pass, clips and markers included. Whether this
        // recording joins that pass or starts a new one is decided at punch-out, by overlap.
        swapsBefore = swaps
        selectedSwap = nil
        phase = .recording
        recordingFrom = anchor == nil ? recordPunch.seconds : playhead
        recordingElapsed = 0
        recordToken += 1
        let began = Date()
        recordTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recordingElapsed = Date().timeIntervalSince(began)
            }
        }
    }

    /// Punch out. The transport keeps rolling; the pass you were hearing is flattened behind it
    /// and the new take is laid on the result.
    func stop() async {
        guard phase == .recording else { return }
        recordToken += 1
        recordTimer?.invalidate()
        recordTimer = nil
        phase = .working
        let allSwaps = swaps
        let spansBefore = takeSpans
        let mic = rig.endCapture()
        func giveUp(_ why: String) {
            status = why
            recordingFrom = nil
            recordingElapsed = 0
            phase = .idle
        }
        guard let r = await capture.finishRecording() else {
            giveUp("recording failed")
            return
        }
        // Everything below is on the host clock. `mark` is the instant timeline second
        // `recordPunch` was heard; the picture and the sound each land wherever their own first
        // sample fell relative to it. With nothing playing, the take's first frame is the mark.
        let mark = heardStart ?? r.start
        let punch = recordPunch + (r.start - mark)
        var audioPunch = punch
        if let mic { audioPunch = recordPunch + (mic.start - mark) }

        // Show the clip on the strip right away; nothing audible changes yet.
        let takeLen = ((try? await AVURLAsset(url: r.url).load(.duration)) ?? .zero).seconds
        let from = max(0, punch.seconds)
        let to = max(from, punch.seconds + takeLen)
        duration = max(duration, to)
        takeSpans = spansBefore + [from...to]
        recordingFrom = nil
        recordingElapsed = 0

        // It joins the layer you're on. Where it covers an earlier clip of that layer it wins,
        // like punching in on tape; the earlier clip stays underneath, so undo brings it back.
        // Nothing is flattened, ever, until you save or send.
        var layer = live ?? Layer(clips: [], swaps: [], blend: blend)
        layer.clips.append(Clip(takeURL: r.url, takeAudioURL: mic?.url, punch: punch, audioPunch: audioPunch))
        layer.swaps = allSwaps
        layer.blend = blend
        live = layer
        hasPending = true
        updateUndo()
        stale = true
        phase = .idle
        await settle() // no-op while still rolling; then it happens on the next pause, scrub or play
    }

    private func session() -> Pass {
        live?.swaps = swaps
        live?.blend = blend
        return Pass(base: origin, layers: sunk + [live ?? Layer(clips: [], swaps: [], blend: 0.5)])
    }

    /// Rebuilds what the player and the rig hold from the session. Blend and cuts never need this.
    func rebuild(at t: Double? = nil) async {
        guard live != nil || !sunk.isEmpty else { return }
        let p = session()
        let wasPlaying = player.rate != 0
        pauseTransport()
        stale = false
        do {
            let b = try await Bounce.build(p, audio: false)
            let sound = await baseAudioURL()
            built = b
            let item = AVPlayerItem(asset: b.composition)
            item.videoComposition = b.videoComposition
            player.replaceCurrentItem(with: item)
            rig.setBase(sound)
            rig.setTakes(b.sounds)
            applyBlend()
            still = nil
            duration = b.duration.seconds
            if case .video = origin { baseDuration = b.baseDuration.seconds }
            let spans = b.layerRanges.map { $0.map { $0.start.seconds...max($0.start.seconds, $0.end.seconds) } }
            takeSpans = live == nil ? [] : (spans.last ?? [])
            sunkSpans = Array(spans.dropLast())
            hasPending = live != nil
            await seek(t ?? playhead)
            if wasPlaying { startPlayback(from: playhead) }
            Task { await self.refreshThumbnails() }
        } catch {
            status = "mix error: \(Diag.chain(error))"
        }
        updateUndo()
    }

    /// Bounce: the layer you've been recording becomes part of "then", so the next thing you
    /// record plays along with it instead of over it. Nothing is rendered, so it is instant,
    /// and undo opens the layer back up with every clip in it.
    func bounce() async {
        guard phase == .idle, live != nil else { return }
        phase = .working
        pauseTransport()
        await settleTask?.value
        guard var layer = live else { phase = .idle; return }
        layer.swaps = swaps
        layer.blend = blend
        sunk.append(layer)
        live = nil
        swaps = []
        selectedSwap = nil
        blend = 0.5
        hasBase = true
        hasPending = false
        await showCurrent(at: playhead)
        phase = .idle
    }

    func undo() async {
        guard phase == .idle else { return }
        pauseTransport()
        await settleTask?.value
        guard phase == .idle else { return }
        if var layer = live {
            // One clip at a time, newest first.
            layer.clips.removeLast()
            if layer.clips.isEmpty {
                live = nil
                swaps = []
            } else {
                live = layer
            }
        } else if let layer = sunk.popLast() {
            // Un-bounce: the last layer opens back up.
            live = layer
            swaps = layer.swaps
            blend = layer.blend
        } else {
            return
        }
        selectedSwap = nil
        hasPending = live != nil
        if case .none = origin { hasBase = !sunk.isEmpty } else { hasBase = true }
        phase = .working
        await showCurrent(at: playhead)
        if built == nil { await refreshThumbnails() }
        phase = .idle
    }

    private func updateUndo() {
        canUndo = live != nil || !sunk.isEmpty
    }

    // MARK: Output

    /// The one place anything is rendered: the whole session, to one file. The session itself
    /// is left exactly as it was.
    func finishedVideo() async -> URL? {
        guard phase == .idle, hasResult else { return nil }
        phase = .working
        defer { phase = .idle }
        pauseTransport()
        await settleTask?.value
        let p = session()
        status = "rendering…"
        do {
            let sound = await baseAudioURL()
            let out = Scratch.file("out-\(UUID().uuidString.prefix(8)).mp4")
            var range: CMTimeRange?
            if isTrimmed {
                range = CMTimeRange(start: CMTime(seconds: trimIn, preferredTimescale: 600),
                                    end: CMTime(seconds: trimEnd, preferredTimescale: 600))
            }
            let done = try await Bounce.flatten(p, baseSound: sound, to: out, range: range)
            bounceNote = done.note
            status = done.note
            return out
        } catch {
            status = "render failed: \(Diag.chain(error))"
            return nil
        }
    }

    func saveToPhotos() async {
        guard let url = await finishedVideo() else { return }
        phase = .working
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            status = bounceNote.isEmpty ? "Saved to Photos" : "Saved to Photos · \(bounceNote)"
        } catch {
            status = "couldn't save: \(Diag.chain(error))"
        }
        phase = .idle
    }
}

// MARK: - Loading bases

struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let dest = Scratch.file("src-\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

enum Loader {
    static let movieTypes = [UTType.movie, .mpeg4Movie, .quickTimeMovie, .video].map(\.identifier)

    static func clipboardHasVideo() -> Bool {
        UIPasteboard.general.contains(pasteboardTypes: movieTypes)
    }

    static func clipboard() async -> Base {
        guard let p = UIPasteboard.general.itemProviders.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
        }) else { return .none }
        let url: URL? = await withCheckedContinuation { c in
            p.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { u, _ in
                guard let u else { c.resume(returning: nil); return }
                let dest = Scratch.file("clip-\(UUID().uuidString).\(u.pathExtension)")
                c.resume(returning: (try? FileManager.default.copyItem(at: u, to: dest)) != nil ? dest : nil)
            }
        }
        return url.map { .video($0) } ?? .none
    }

    static func picked(_ item: PhotosPickerItem) async -> Base {
        if let m = try? await item.loadTransferable(type: PickedMovie.self) { return .video(m.url) }
        if let d = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: d) { return .still(img) }
        return .none
    }

    static func asset(_ a: PHAsset) async -> Base {
        if a.mediaType == .video {
            let opts = PHVideoRequestOptions()
            opts.isNetworkAccessAllowed = true
            opts.deliveryMode = .highQualityFormat
            let av: AVAsset? = await withCheckedContinuation { c in
                PHImageManager.default().requestAVAsset(forVideo: a, options: opts) { av, _, _ in c.resume(returning: av) }
            }
            if let u = (av as? AVURLAsset)?.url { return .video(u) }
            if let av, let ex = AVAssetExportSession(asset: av, presetName: AVAssetExportPresetHighestQuality) {
                // Slo-mo and edited videos come back as compositions; render them to a plain file.
                let out = Scratch.file("asset-\(UUID().uuidString).mp4")
                ex.outputURL = out
                ex.outputFileType = .mp4
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in ex.exportAsynchronously { c.resume() } }
                if ex.status == .completed { return .video(out) }
            }
            return .none
        }
        let opts = PHImageRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        let img: UIImage? = await withCheckedContinuation { c in
            PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: 1920, height: 1920),
                                                  contentMode: .aspectFit, options: opts) { im, _ in c.resume(returning: im) }
        }
        return img.map { .still($0) } ?? .none
    }
}

// MARK: - Views

struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    final class V: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var pl: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    func makeUIView(context: Context) -> V {
        let v = V()
        v.pl.player = player
        v.pl.videoGravity = .resizeAspect
        v.backgroundColor = .black
        return v
    }
    func updateUIView(_ v: V, context: Context) { v.pl.player = player }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    final class V: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var pl: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
    /// Told how long hooking the view up to the camera took.
    var took: ((Double) -> Void)?
    func makeUIView(context: Context) -> V {
        let v = V()
        let t = CACurrentMediaTime()
        v.pl.session = session
        let d = CACurrentMediaTime() - t
        if let took { DispatchQueue.main.async { took(d) } }
        v.pl.videoGravity = .resizeAspectFill
        v.backgroundColor = .black
        return v
    }
    func updateUIView(_ v: V, context: Context) {}
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

struct ShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

/// Photos-style strip: the playhead sits in the middle and the strip slides under it.
/// Drag to scrub, pinch to zoom. Swap markers ride on top; tap one for its ✕, drag it anywhere.
struct Filmstrip: View {
    @ObservedObject var model: EditorModel
    @State private var zoom: CGFloat = 1          // 1 = whole timeline fits the width
    @State private var pinchStart: CGFloat?
    @State private var scrubFrom: Double?
    @State private var markerFrom: Double?
    @State private var trimFrom: Double?

    private let thumbTop: CGFloat = 28
    private let thumbH: CGFloat = 40

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let total = model.displayDuration
            // Recording onto a photo: the timeline has no end yet, so it rolls at a steady
            // 10 seconds per screen instead of rescaling to fit.
            let rolling = model.phase == .recording && model.takeSetsLength
            let pps = rolling ? w / 10 : w * zoom / CGFloat(total)
            let head = model.recordingFrom.map { $0 + model.recordingElapsed } ?? model.playhead
            let x0 = w / 2 - CGFloat(head) * pps
            let baseW = CGFloat(total) * pps * CGFloat(model.baseFraction)

            ZStack(alignment: .topLeading) {
                HStack(spacing: 0) {
                    ForEach(model.thumbnails.indices, id: \.self) { i in
                        Image(uiImage: model.thumbnails[i])
                            .resizable().scaledToFill()
                            .frame(width: baseW / CGFloat(max(model.thumbnails.count, 1)), height: thumbH)
                            .clipped()
                    }
                }
                .frame(width: max(baseW, 0), height: thumbH, alignment: .leading)
                .background(Theme.dune)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .offset(x: x0, y: thumbTop)

                // Picture lane: which one is on screen, then or now.
                ForEach(model.pictureSegments) { seg in
                    Rectangle()
                        .fill(seg.mine ? Theme.now : Theme.then)
                        .frame(width: max(1, CGFloat(seg.end - seg.start) * pps), height: 6)
                        .offset(x: x0 + CGFloat(seg.start) * pps, y: thumbTop + thumbH + 4)
                }

                // Take lane: where "now" exists at all, on screen or not.
                ForEach(Array(model.liveSpans.enumerated()), id: \.offset) { _, span in
                    Capsule()
                        .fill(Theme.now)
                        .frame(width: max(3, CGFloat(span.upperBound - span.lowerBound) * pps), height: 3)
                        .offset(x: x0 + CGFloat(span.lowerBound) * pps, y: thumbTop + thumbH + 13)
                }

                ForEach(model.swaps.indices, id: \.self) { i in
                    marker(i, x: x0 + CGFloat(model.swaps[i]) * pps, pps: pps)
                }

                if model.duration > 0 && model.phase != .recording {
                    let inX = x0 + CGFloat(model.trimIn) * pps
                    let outX = x0 + CGFloat(model.trimEnd) * pps
                    // What's trimmed away is dimmed, not gone.
                    Rectangle().fill(Theme.sand.opacity(0.7))
                        .frame(width: max(0, inX - x0), height: thumbH)
                        .offset(x: x0, y: thumbTop)
                        .allowsHitTesting(false)
                    Rectangle().fill(Theme.sand.opacity(0.7))
                        .frame(width: max(0, x0 + CGFloat(total) * pps - outX), height: thumbH)
                        .offset(x: outX, y: thumbTop)
                        .allowsHitTesting(false)
                    trimHandle(start: true, x: inX, pps: pps)
                    trimHandle(start: false, x: outX, pps: pps)
                }

                Capsule().fill(Theme.ink)
                    .frame(width: 3, height: thumbH + 18)
                    .offset(x: w / 2 - 1.5, y: thumbTop - 4)
                    .shadow(radius: 2)
                    .allowsHitTesting(false)
            }
            .frame(width: w, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 3)
                .onChanged { g in
                    guard model.phase == .idle, model.duration > 0 else { return }
                    if scrubFrom == nil { scrubFrom = model.playhead }
                    model.scrub(to: (scrubFrom ?? 0) - Double(g.translation.width / pps))
                }
                .onEnded { _ in
                    scrubFrom = nil
                    model.endScrub()
                })
            .simultaneousGesture(MagnificationGesture()
                .onChanged { m in
                    if pinchStart == nil { pinchStart = zoom }
                    zoom = max(0.45, min(120, (pinchStart ?? 1) * m))
                }
                .onEnded { _ in pinchStart = nil })
            .simultaneousGesture(TapGesture().onEnded { model.selectedSwap = nil })
            .overlay(alignment: .topTrailing) {
                Text(Self.clock(head) + (model.phase == .recording ? "" : " / " + Self.clock(model.isTrimmed ? model.trimEnd - model.trimIn : model.duration)))
                    .font(Theme.font(12))
                    .monospacedDigit()
                    .foregroundStyle(model.phase == .recording ? Theme.rec : Theme.muted)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: 90)
    }

    /// Photos-style trim handle: a bracket on the end of the strip, dragged inward.
    private func trimHandle(start: Bool, x: CGFloat, pps: CGFloat) -> some View {
        let active = start ? model.trimIn > 0.01 : model.trimOut != nil
        return RoundedRectangle(cornerRadius: 3)
            .fill(active ? Theme.mark : Theme.muted)
            .frame(width: 7, height: thumbH + 6)
            .frame(width: 30, height: thumbH + 6, alignment: start ? .trailing : .leading)
            .contentShape(Rectangle())
            .offset(x: start ? x - 30 : x, y: thumbTop - 3)
            .highPriorityGesture(DragGesture(minimumDistance: 1)
                .onChanged { g in
                    guard model.phase == .idle else { return }
                    if trimFrom == nil { trimFrom = start ? model.trimIn : model.trimEnd }
                    let t = (trimFrom ?? 0) + Double(g.translation.width / pps)
                    if start { model.setTrimIn(t) } else { model.setTrimOut(t) }
                }
                .onEnded { _ in
                    trimFrom = nil
                    model.showTrimEdge(start: start)
                })
    }

    private static func clock(_ t: Double) -> String {
        let s = max(0, t)
        return String(format: "%d:%02d.%d", Int(s) / 60, Int(s) % 60, Int(s * 10) % 10)
    }

    private func marker(_ i: Int, x: CGFloat, pps: CGFloat) -> some View {
        let selected = model.selectedSwap == i
        return VStack(spacing: 0) {
            Button { model.deleteSwap(i) } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 20))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Theme.now)
            }
            .buttonStyle(.plain)
            .opacity(selected ? 1 : 0)
            .disabled(!selected)
            .frame(height: 22)
            Rectangle()
                .fill(selected ? Theme.mark : Theme.ink)
                .frame(width: 2, height: thumbH + 12)
                .overlay(alignment: .top) {
                    Circle().fill(selected ? Theme.mark : Theme.ink).frame(width: 9, height: 9).offset(y: -3)
                }
        }
        .frame(width: 32)
        .contentShape(Rectangle())
        .offset(x: x - 16, y: 0)
        .onTapGesture { model.selectedSwap = selected ? nil : i }
        .highPriorityGesture(DragGesture(minimumDistance: 2)
            .onChanged { g in
                guard model.phase == .idle, model.swaps.indices.contains(i) else { return }
                if markerFrom == nil {
                    markerFrom = model.swaps[i]
                    model.selectedSwap = i
                }
                model.moveSwap(i, to: (markerFrom ?? 0) + Double(g.translation.width / pps))
            }
            .onEnded { _ in
                markerFrom = nil
                model.finishMoveSwap()
            })
    }
}

struct RecordButton: View {
    let recording: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Theme.ink, lineWidth: 3).frame(width: 64, height: 64)
                if recording {
                    RoundedRectangle(cornerRadius: 5).fill(Theme.rec).frame(width: 26, height: 26)
                } else {
                    Circle().fill(Theme.rec).frame(width: 52, height: 52)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

/// Sync for the headphones that are connected: check it, and adjust it until the check reads zero.
struct SyncSheet: View {
    @ObservedObject var model: EditorModel
    @State private var typed = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(model.outputName.isEmpty ? "Sync" : model.outputName)
                .font(Theme.font(18, bold: true)).foregroundStyle(Theme.ink)
            HStack(spacing: 10) {
                Text("adjust").font(Theme.font(15)).foregroundStyle(Theme.muted)
                TextField("0", text: $typed)
                    .keyboardType(.numbersAndPunctuation)
                    .focused($typing)
                    .multilineTextAlignment(.trailing)
                    .font(Theme.font(17, bold: true)).foregroundStyle(Theme.ink)
                    .frame(width: 84)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Theme.dune, in: RoundedRectangle(cornerRadius: 8))
                    .onSubmit { set() }
                Text("ms").font(Theme.font(15)).foregroundStyle(Theme.muted)
                Spacer()
                Button("Set") { set() }.font(Theme.font(15, bold: true)).foregroundStyle(Theme.now)
            }
            HStack(spacing: 12) {
                Button { typing = false; Task { await model.syncCheck() } } label: {
                    Text("Sync check")
                        .font(Theme.font(15, bold: true)).foregroundStyle(Theme.now)
                        .padding(.horizontal, 20).padding(.vertical, 8)
                        .background(Theme.dune, in: Capsule())
                }
                .disabled(model.phase != .idle)
                if let m = model.measuredMs, m != 0 {
                    Button {
                        model.applyMeasured()
                        typed = String(model.adjustmentMs)
                    } label: {
                        Text("Use it")
                            .font(Theme.font(15, bold: true)).foregroundStyle(Theme.sand)
                            .padding(.horizontal, 20).padding(.vertical, 8)
                            .background(Theme.now, in: Capsule())
                    }
                }
            }
            .buttonStyle(.plain)
            if !model.syncLine.isEmpty {
                Text(model.syncLine).font(Theme.font(14)).foregroundStyle(Theme.ink)
            }
            Text("Volume up, one ear of the headphones held on the bottom of the phone. Six clicks. Zero is perfect; a bigger adjust number moves your takes earlier.")
                .font(Theme.font(13)).foregroundStyle(Theme.muted)
            Spacer()
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.sand.ignoresSafeArea())
        .task {
            await model.prepareSync()
            typed = String(model.adjustmentMs)
        }
        .onChange(of: model.outputName) { _, _ in typed = String(model.adjustmentMs) }
    }

    private func set() {
        typing = false
        model.setAdjustment(ms: Int(typed.trimmingCharacters(in: .whitespaces)) ?? 0)
        typed = String(model.adjustmentMs)
    }
}

/// Holding the screen on is only something the app itself can do (not the Messages extension),
/// so the app plugs it in here at launch.
@MainActor enum Screen {
    static var keepAwake: (Bool) -> Void = { _ in }
}

struct EditorView: View {
    @ObservedObject var model: EditorModel
    /// Messages extension drops the file in the thread; nil means the share sheet.
    var onSend: ((URL) -> Void)?
    var onClose: (() -> Void)?
    @State private var share: ShareItem?
    @State private var flash = false
    /// The camera is the big picture and the video is in the corner.
    @State private var cameraBig = false
    @State private var showSync = false

    var body: some View {
        VStack(spacing: 12) {
            if let onClose {
                HStack {
                    Button { onClose() } label: { Label("Back", systemImage: "chevron.left") }
                    Spacer()
                }
            }
            preview
            Filmstrip(model: model)
            if model.hasPending && model.hasBase {
                HStack {
                    Text("then").font(Theme.font(13)).foregroundStyle(Theme.muted)
                    Slider(value: $model.blend, in: 0...1)
                        .onChange(of: model.blend) { _, _ in model.applyBlend() }
                    Text("now").font(Theme.font(13)).foregroundStyle(Theme.now)
                }
            }
            if model.hasPending {
                Button { Task { await model.bounce() } } label: {
                    Text("Bounce")
                        .font(Theme.font(15, bold: true))
                        .foregroundStyle(Theme.now)
                        .padding(.horizontal, 24).padding(.vertical, 8)
                        .background(Theme.dune, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(model.phase != .idle)
            }
            transport
            if model.speakerWarning && model.hasBase {
                Label("Headphones plz", systemImage: "headphones")
                    .font(Theme.font(13)).foregroundStyle(Theme.now)
            }
            if !model.status.isEmpty {
                Text(model.status).font(Theme.font(13)).foregroundStyle(Theme.muted)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        .background(Theme.sand.ignoresSafeArea())
        .task { await model.startCamera() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in model.refreshRoute() }
        .onDisappear { model.stopCamera(); Screen.keepAwake(false) }
        // The screen doesn't dim or lock on its own while a take is rolling or a save is rendering.
        .onChange(of: model.phase) { _, phase in Screen.keepAwake(phase != .idle) }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .merge(with: NotificationCenter.default.publisher(for: .NSExtensionHostDidEnterBackground))) { _ in
            Task { await model.leave() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .merge(with: NotificationCenter.default.publisher(for: .NSExtensionHostWillEnterForeground))) { _ in
            Task { await model.startCamera() }
        }
        .sheet(item: $share) { item in ShareSheet(items: [item.url]) }
        .sheet(isPresented: $showSync) { SyncSheet(model: model).presentationDetents([.medium]) }
    }

    /// The video you're dubbing onto (or the photo).
    @ViewBuilder private var videoView: some View {
        if let still = model.still {
            Image(uiImage: still).resizable().scaledToFit()
        } else {
            PlayerLayerView(player: model.player)
        }
    }

    /// Through the camera, with its front/rear switch riding along, low and centered.
    private var cameraView: some View {
        CameraPreview(session: model.capture.session, took: { [weak model] d in model?.noteSlow("camera view", d) })
            .overlay(alignment: .bottom) {
                HStack(spacing: 8) {
                    Button { model.setCamera(front: true) } label: {
                        Text("front").opacity(model.frontCamera ? 1 : 0.4)
                    }
                    Button { model.setCamera(front: false) } label: {
                        Text("rear").opacity(model.frontCamera ? 0.4 : 1)
                    }
                }
                .font(Theme.font(12, bold: true))
                .foregroundStyle(.white)
                .buttonStyle(.plain)
                .padding(.horizontal, 9).padding(.vertical, 7)
                .background(.black.opacity(0.4), in: Capsule())
                .fixedSize()
                .padding(.bottom, 8)
            }
    }

    /// Both the video and the camera are on screen: one big, one in the corner.
    private var both: Bool { (model.hasBase || model.hasPending) && model.cameraReady }

    private func roundButton(_ icon: String) -> some View {
        Image(systemName: icon)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(.black.opacity(0.35), in: Circle())
    }

    /// Big, or the small window in the top corner. Only the frame changes: the view underneath
    /// is never torn down and rebuilt, because a camera preview that is re-created re-plumbs the
    /// running camera, and that can hold the whole app for seconds.
    private func slot<V: View>(_ v: V, big: Bool) -> some View {
        v.frame(width: big ? nil : 140, height: big ? nil : 233)
            .clipShape(RoundedRectangle(cornerRadius: big ? 0 : 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(model.phase == .recording ? Theme.rec : .white.opacity(0.5),
                            lineWidth: model.phase == .recording ? 3 : 1)
                    .opacity(big ? 0 : 1)
            }
            .padding(big ? 0 : 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .zIndex(big ? 0 : 1)
    }

    private var preview: some View {
        let hasVideo = model.hasBase || model.hasPending
        return ZStack(alignment: .topTrailing) {
            Color.black
            if hasVideo {
                slot(videoView.frame(maxWidth: .infinity, maxHeight: .infinity).background(.black),
                     big: !(both && cameraBig))
            }
            if model.cameraReady {
                slot(cameraView, big: !hasVideo || cameraBig)
            }
            if both {
                // Which one is big.
                Button { cameraBig.toggle() } label: { roundButton("arrow.up.arrow.down") }
                    .buttonStyle(.plain)
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .zIndex(2)
            }
            if model.phase != .recording {
                HStack(spacing: 8) {
                    if model.mics.count > 1 {
                        Menu {
                            ForEach(model.mics) { mic in
                                Button { model.chooseMic(mic.id) } label: {
                                    if mic.id == model.activeMic { Label(mic.name, systemImage: "checkmark") } else { Text(mic.name) }
                                }
                            }
                        } label: { roundButton("mic") }
                    }
                    if model.headphones {
                        // Shows where the sound is going; tap for the other.
                        // Where the sound goes, and the sync check.
                        Menu {
                            Button { if model.onSpeaker { model.toggleSpeaker() } } label: {
                                if model.onSpeaker { Text("Headphones") } else { Label("Headphones", systemImage: "checkmark") }
                            }
                            Button { if !model.onSpeaker { model.toggleSpeaker() } } label: {
                                if model.onSpeaker { Label("Phone speaker", systemImage: "checkmark") } else { Text("Phone speaker") }
                            }
                        } label: { roundButton(model.onSpeaker ? "speaker.wave.2.fill" : "headphones") }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .zIndex(2)
            }
            if model.phase != .recording, onClose != nil {
                // In Messages there is no library screen to hold it.
                Button { showSync = true } label: { roundButton("gearshape") }
                    .buttonStyle(.plain)
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .zIndex(2)
            }
            if model.phase == .working {
                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity).zIndex(2)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .frame(maxHeight: .infinity)
        .overlay {
            RoundedRectangle(cornerRadius: 14).fill(.white).opacity(flash ? 0.35 : 0).allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard model.canSwap else { return }
            model.addSwap()
            flash = true
            Task {
                try? await Task.sleep(nanoseconds: 60_000_000)
                withAnimation(.easeOut(duration: 0.25)) { flash = false }
            }
        }
    }

    private var transport: some View {
        HStack {
            Button { Task { await model.undo() } } label: {
                Image(systemName: "arrow.uturn.backward").font(.title3)
            }
            .disabled(!model.canUndo || model.phase != .idle)
            Spacer()
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").font(.title2)
            }
            .disabled(model.phase != .idle || model.duration == 0)
            Spacer()
            RecordButton(recording: model.phase == .recording) {
                Task {
                    if model.phase == .recording { await model.stop() } else { await model.record() }
                }
            }
            .disabled(model.phase == .working)
            Spacer()
            Button { Task { await model.saveToPhotos() } } label: {
                Image(systemName: "square.and.arrow.down").font(.title3)
            }
            .disabled(!model.hasResult || model.phase != .idle)
            Spacer()
            Button {
                Task {
                    guard let url = await model.finishedVideo() else { return }
                    if let onSend { onSend(url) } else { share = ShareItem(url: url) }
                }
            } label: {
                Image(systemName: onSend == nil ? "square.and.arrow.up" : "paperplane.fill").font(.title3)
            }
            .disabled(!model.hasResult || model.phase != .idle)
        }
        .padding(.horizontal, 8)
    }
}

/// What the Messages drawer shows before you pick something to play on.
/// Back never clears a take; starting something new asks first.
struct ExtensionHome: View {
    @ObservedObject var model: EditorModel
    let onSend: (URL) -> Void
    @State private var editing = false
    @State private var hasClip = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var askDiscard = false
    @State private var queued: (() async -> Base)?

    var body: some View {
        Group {
            if editing {
                EditorView(model: model, onSend: onSend, onClose: {
                    model.stopCamera()
                    editing = false
                    hasClip = Loader.clipboardHasVideo()
                })
            } else {
                home
            }
        }
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            pickerItem = nil
            request { await Loader.picked(item) }
        }
        .confirmationDialog("Discard your take?", isPresented: $askDiscard, titleVisibility: .visible) {
            Button("Discard", role: .destructive) {
                if let q = queued { go(q) }
                queued = nil
            }
            Button("Keep") {
                queued = nil
                editing = true
            }
        }
    }

    private func request(_ load: @escaping () async -> Base) {
        if model.canUndo {
            queued = load
            askDiscard = true
        } else {
            go(load)
        }
    }

    private func go(_ load: @escaping () async -> Base) {
        editing = true
        Task { await model.open(load) }
    }

    private var home: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("Phobros").font(Theme.font(34, bold: true))
            Text("Play along with it. Send it back.").foregroundStyle(Theme.muted)
            if model.canUndo {
                Button { editing = true } label: {
                    Text("Resume")
                        .font(Theme.font(17, bold: true))
                        .foregroundStyle(Theme.now)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Theme.dune, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            if hasClip {
                Button { request { await Loader.clipboard() } } label: {
                    Label("Use copied video", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            }
            PhotosPicker(selection: $pickerItem, matching: .any(of: [.videos, .images])) {
                Label("Pick from Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
            Button { request { .none } } label: {
                Label("Start fresh", systemImage: "camera").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
            Text("Long-press a video in Messages > Copy, then open Phobros.")
                .font(Theme.font(13)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
            Spacer()
        }
        .padding()
        .onAppear { hasClip = Loader.clipboardHasVideo() }
    }
}
