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
    @Published var pictureMine = false
    @Published var blend: Double = 0.5
    @Published private(set) var duration: Double = 0
    @Published private(set) var baseDuration: Double = 0
    @Published var playhead: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var thumbnails: [UIImage] = []
    @Published private(set) var takeSpan: ClosedRange<Double>?
    @Published private(set) var recordingFrom: Double?
    @Published private(set) var recordingElapsed: Double = 0
    @Published private(set) var still: UIImage?
    @Published private(set) var hasPending = false
    @Published private(set) var hasBase = false
    @Published private(set) var canUndo = false
    @Published private(set) var speakerWarning = false
    @Published var status = ""

    let player = AVPlayer()
    private(set) lazy var capture = TakeCapture()
    @Published private(set) var captureReady = false
    private var history: [Base] = []
    private var pending: Pass?
    private var timeObserver: Any?
    private var scrubbing = false
    private var recordTimer: Timer?
    private var recordPunch = CMTime.zero
    private var playerStart: CMTime?

    private var base: Base { history.last ?? .none }

    /// Timeline length the filmstrip draws, growing live while you record past the end.
    var displayDuration: Double {
        max(duration, (recordingFrom ?? 0) + recordingElapsed, 0.001)
    }

    /// How much of the strip the base thumbnails cover.
    var baseFraction: Double {
        switch base {
        case .none: return 0
        case .still: return 1
        case .video: return min(1, baseDuration / displayDuration)
        }
    }

    var hasResult: Bool { hasPending || history.count > 1 }

    init() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, !self.scrubbing else { return }
                self.playhead = t.seconds
                self.isPlaying = self.player.rate != 0
            }
        }
    }

    // MARK: Opening

    func open(_ load: @escaping () async -> Base) async {
        player.pause()
        player.replaceCurrentItem(with: nil)
        Scratch.clear()
        pending = nil
        history = []
        still = nil
        thumbnails = []
        pictureMine = false
        blend = 0.5
        status = "loading…"
        phase = .working
        let b = await load()
        history = [b]
        if case .none = b { hasBase = false } else { hasBase = true }
        status = ""
        phase = .idle
        await showCurrent(at: 0)
        await refreshThumbnails()
    }

    private func showCurrent(at t: Double) async {
        if pending != nil { await rebuild(at: t); return }
        takeSpan = nil
        hasPending = false
        switch base {
        case .video(let u):
            still = nil
            let item = AVPlayerItem(url: u)
            player.replaceCurrentItem(with: item)
            duration = (try? await item.asset.load(.duration))?.seconds ?? 0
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
        updateUndo()
    }

    private func refreshThumbnails() async {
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
        player.pause()
        isPlaying = false
        playhead = max(0, min(s, duration))
        player.seek(to: CMTime(seconds: playhead, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func endScrub() { scrubbing = false }

    func togglePlay() {
        if player.rate != 0 {
            player.pause()
            isPlaying = false
            return
        }
        if duration > 0, playhead >= duration - 0.05 {
            player.seek(to: .zero)
            playhead = 0
        }
        player.play()
        isPlaying = true
    }

    // MARK: Camera + audio

    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .videoRecording, options: [.allowBluetoothA2DP, .defaultToSpeaker])
            try s.setActive(true)
        } catch {
            status = "audio: \(error.localizedDescription)"
        }
        speakerWarning = s.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }

    func startCamera() async {
        configureAudioSession()
        if !captureReady {
            let cam = await AVCaptureDevice.requestAccess(for: .video)
            let mic = await AVAudioApplication.requestRecordPermission()
            guard cam, mic else { status = "Phobros needs camera and mic access (Settings > Phobros)"; return }
            do {
                try capture.configure()
                captureReady = true
            } catch {
                status = "camera: \(error.localizedDescription)"
                return
            }
        }
        capture.startRunning()
    }

    func stopCamera() {
        if captureReady { capture.stopRunning() }
    }

    var cameraReady: Bool { captureReady }

    // MARK: Recording

    func record() async {
        guard phase == .idle else { return }
        if !captureReady {
            await startCamera()
            guard captureReady else { return }
        }
        if pending != nil { await commit() }
        configureAudioSession()

        var punchAt = playhead
        if case .video = base {} else { punchAt = 0 }
        recordPunch = CMTime(seconds: punchAt, preferredTimescale: 48_000)
        let url = Scratch.file("take-\(UUID().uuidString).mov")
        capture.beginRecording(to: url)
        phase = .recording
        recordingFrom = punchAt
        recordingElapsed = 0
        playerStart = nil

        var waited = 0
        while !capture.hasStarted && waited < 300 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        if case .video = base, punchAt < duration - 0.05 {
            player.automaticallyWaitsToMinimizeStalling = false
            _ = await player.seek(to: recordPunch, toleranceBefore: .zero, toleranceAfter: .zero)
            _ = await player.preroll(atRate: 1)
            let host = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(seconds: 0.2, preferredTimescale: 1_000_000_000)
            player.setRate(1, time: recordPunch, atHostTime: host)
            playerStart = capture.toSessionClock(host)
        }
        let began = Date()
        recordTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recordingElapsed = Date().timeIntervalSince(began)
            }
        }
    }

    func stop() async {
        guard phase == .recording else { return }
        recordTimer?.invalidate()
        recordTimer = nil
        player.pause()
        phase = .working
        guard let r = await capture.finishRecording() else {
            status = "recording failed"
            recordingFrom = nil
            phase = .idle
            return
        }
        var punch = recordPunch
        if let ps = playerStart {
            // You play to what you hear, which arrives outputLatency after playback starts.
            let outLat = CMTime(seconds: AVAudioSession.sharedInstance().outputLatency, preferredTimescale: 1_000_000)
            punch = recordPunch + (r.start - ps - outLat)
        }
        pending = Pass(base: base, takeURL: r.url, punch: punch, pictureMine: pictureMine, blend: blend)
        recordingFrom = nil
        recordingElapsed = 0
        phase = .idle
        await rebuild(at: max(0, recordPunch.seconds - 1))
        player.play()
        isPlaying = true
    }

    /// Re-renders the live preview of the pending take (after picture or blend changes).
    func rebuild(at t: Double? = nil) async {
        guard var p = pending else { return }
        p.pictureMine = pictureMine
        p.blend = blend
        pending = p
        let when = t ?? playhead
        let wasPlaying = player.rate != 0
        do {
            let b = try await Bounce.build(p)
            let item = AVPlayerItem(asset: b.composition)
            item.videoComposition = b.videoComposition
            item.audioMix = b.audioMix
            player.replaceCurrentItem(with: item)
            still = nil
            duration = b.duration.seconds
            takeSpan = b.takeRange.start.seconds...b.takeRange.end.seconds
            hasPending = true
            await seek(when)
            if wasPlaying { player.play() }
        } catch {
            status = "mix error: \(error.localizedDescription)"
        }
        updateUndo()
    }

    /// Flattens the pending take into a new base video (scratch only).
    func commit() async {
        guard let p = pending else { return }
        let t = playhead
        phase = .working
        status = "bouncing…"
        do {
            let b = try await Bounce.build(p)
            let out = Scratch.file("bounce-\(history.count)-\(UUID().uuidString.prefix(6)).mp4")
            try await Bounce.export(b, to: out)
            history.append(.video(out))
            pending = nil
            hasBase = true
            status = ""
            await showCurrent(at: t)
            await refreshThumbnails()
        } catch {
            status = "bounce failed: \(error.localizedDescription)"
        }
        phase = .idle
    }

    func undo() async {
        guard phase == .idle else { return }
        player.pause()
        isPlaying = false
        if pending != nil {
            pending = nil
        } else if history.count > 1 {
            history.removeLast()
        } else {
            return
        }
        await showCurrent(at: 0)
        await refreshThumbnails()
    }

    private func updateUndo() {
        canUndo = pending != nil || history.count > 1
    }

    // MARK: Output

    func finishedVideo() async -> URL? {
        await commit()
        guard history.count > 1, case .video(let u) = base else { return nil }
        return u
    }

    func saveToPhotos() async {
        guard let url = await finishedVideo() else { return }
        phase = .working
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            status = "Saved to Photos"
        } catch {
            status = "couldn't save: \(error.localizedDescription)"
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
    func makeUIView(context: Context) -> V {
        let v = V()
        v.pl.session = session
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

struct Filmstrip: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let total = model.displayDuration
            let laneW = w * model.baseFraction
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.06)).frame(height: 44)
                HStack(spacing: 0) {
                    ForEach(model.thumbnails.indices, id: \.self) { i in
                        Image(uiImage: model.thumbnails[i])
                            .resizable().scaledToFill()
                            .frame(width: laneW / CGFloat(max(model.thumbnails.count, 1)), height: 44)
                            .clipped()
                    }
                }
                .frame(width: laneW, height: 44, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: 6))

                if let span = model.takeSpan {
                    lane(x: w * span.lowerBound / total, width: w * (span.upperBound - span.lowerBound) / total)
                }
                if let from = model.recordingFrom {
                    lane(x: w * from / total, width: w * model.recordingElapsed / total)
                }
                let head = model.recordingFrom.map { $0 + model.recordingElapsed } ?? model.playhead
                Capsule().fill(.white).frame(width: 3, height: 66)
                    .offset(x: min(max(0, w * head / total - 1.5), w - 3), y: -3)
                    .shadow(radius: 2)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in model.scrub(to: Double(max(0, min(g.location.x, w)) / w) * model.duration) }
                .onEnded { _ in model.endScrub() })
            .allowsHitTesting(model.phase == .idle && model.duration > 0)
        }
        .frame(height: 64)
    }

    private func lane(x: CGFloat, width: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 3)
            .fill(Color.red.opacity(0.85))
            .frame(width: max(3, width), height: 12)
            .offset(x: x, y: 50)
    }
}

struct RecordButton: View {
    let recording: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Color.primary, lineWidth: 3).frame(width: 64, height: 64)
                if recording {
                    RoundedRectangle(cornerRadius: 5).fill(.red).frame(width: 26, height: 26)
                } else {
                    Circle().fill(.red).frame(width: 52, height: 52)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

struct EditorView: View {
    @ObservedObject var model: EditorModel
    /// Messages extension drops the file in the thread; nil means the share sheet.
    var onSend: ((URL) -> Void)?
    var onClose: (() -> Void)?
    @State private var share: ShareItem?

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
                Picker("Picture", selection: $model.pictureMine) {
                    Text("Theirs").tag(false)
                    Text("Mine").tag(true)
                }
                .pickerStyle(.segmented)
                .onChange(of: model.pictureMine) { _, _ in Task { await model.rebuild() } }
                HStack {
                    Text("Theirs").font(.caption)
                    Slider(value: $model.blend, in: 0...1, onEditingChanged: { editing in
                        if !editing { Task { await model.rebuild() } }
                    })
                    Text("Mine").font(.caption)
                }
            }
            transport
            if model.speakerWarning && model.hasBase {
                Label("Headphones in, or the mic hears the original too.", systemImage: "headphones")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if !model.status.isEmpty {
                Text(model.status).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        .task { await model.startCamera() }
        .onDisappear { model.stopCamera() }
        .sheet(item: $share) { item in ShareSheet(items: [item.url]) }
    }

    private var preview: some View {
        ZStack(alignment: .topTrailing) {
            Color.black
            if !model.hasBase && !model.hasPending {
                if model.cameraReady { CameraPreview(session: model.capture.session) }
            } else if let still = model.still {
                Image(uiImage: still).resizable().scaledToFit()
            } else {
                PlayerLayerView(player: model.player)
            }
            if model.phase == .recording && model.hasBase && model.cameraReady {
                CameraPreview(session: model.capture.session)
                    .frame(width: 96, height: 160)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(8)
            }
            if model.phase == .working {
                ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .frame(maxHeight: .infinity)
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
struct ExtensionHome: View {
    @ObservedObject var model: EditorModel
    let onSend: (URL) -> Void
    @State private var editing = false
    @State private var hasClip = false
    @State private var pickerItem: PhotosPickerItem?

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
            editing = true
            Task { await model.open { await Loader.picked(item) } }
            pickerItem = nil
        }
    }

    private var home: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("Phobros").font(.largeTitle.bold())
            Text("Play along with it. Send it back.").foregroundStyle(.secondary)
            if hasClip {
                Button {
                    editing = true
                    Task { await model.open { await Loader.clipboard() } }
                } label: {
                    Label("Use copied video", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            }
            PhotosPicker(selection: $pickerItem, matching: .any(of: [.videos, .images])) {
                Label("Pick from Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
            Button {
                editing = true
                Task { await model.open { .none } }
            } label: {
                Label("Start fresh", systemImage: "camera").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
            Text("Long-press a video in Messages > Copy, then open Phobros.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
        }
        .padding()
        .onAppear { hasClip = Loader.clipboardHasVideo() }
    }
}
