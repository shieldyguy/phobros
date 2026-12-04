import AVFoundation
import AVKit
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Capture (camera + mic -> .mov, timestamps on the session clock)

enum PhobrosError: Error { case noCamera, noExporter, exportFailed }

final class TakeCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "phobros.capture")
    private let videoOut = AVCaptureVideoDataOutput()
    private let audioOut = AVCaptureAudioDataOutput()
    private var writer: AVAssetWriter?
    private var vIn: AVAssetWriterInput?
    private var aIn: AVAssetWriterInput?
    private var recording = false
    private var started = false
    private var firstSample = CMTime.invalid
    private var url: URL?
    private let lock = NSLock()

    var hasStarted: Bool { lock.lock(); defer { lock.unlock() }; return started }

    func configure() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.automaticallyConfiguresApplicationAudioSession = false
        if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
        guard let cam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) else {
            throw PhobrosError.noCamera
        }
        let camIn = try AVCaptureDeviceInput(device: cam)
        if session.canAddInput(camIn) { session.addInput(camIn) }
        if let mic = AVCaptureDevice.default(for: .audio),
           let micIn = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(micIn) {
            session.addInput(micIn)
        }
        videoOut.setSampleBufferDelegate(self, queue: queue)
        audioOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        if session.canAddOutput(audioOut) { session.addOutput(audioOut) }
        if let c = videoOut.connection(with: .video) {
            if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                c.isVideoMirrored = true
            }
        }
    }

    func startRunning() { queue.async { if !self.session.isRunning { self.session.startRunning() } } }
    func stopRunning() { queue.async { if self.session.isRunning { self.session.stopRunning() } } }

    /// Host time converted to the clock the sample buffers are stamped with.
    func toSessionClock(_ host: CMTime) -> CMTime {
        guard let clock = session.synchronizationClock else { return host }
        return CMSyncConvertTime(host, from: CMClockGetHostTimeClock(), to: clock)
    }

    func beginRecording(to url: URL) {
        queue.async {
            try? FileManager.default.removeItem(at: url)
            guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
            let vSettings = self.videoOut.recommendedVideoSettingsForAssetWriter(writingTo: .mov)
                ?? [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1080, AVVideoHeightKey: 1920]
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
            v.expectsMediaDataInRealTime = true
            let aSettings = self.audioOut.recommendedAudioSettingsForAssetWriter(writingTo: .mov) as? [String: Any]
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
            a.expectsMediaDataInRealTime = true
            if w.canAdd(v) { w.add(v) }
            if w.canAdd(a) { w.add(a) }
            self.lock.lock()
            self.writer = w; self.vIn = v; self.aIn = a; self.url = url
            self.started = false; self.firstSample = .invalid; self.recording = true
            self.lock.unlock()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock(); defer { lock.unlock() }
        guard recording, let w = writer else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if !started {
            guard output === videoOut else { return } // file starts on a picture
            w.startWriting()
            w.startSession(atSourceTime: pts)
            firstSample = pts
            started = true
        }
        if output === videoOut {
            if let v = vIn, v.isReadyForMoreMediaData { v.append(sb) }
        } else if let a = aIn, a.isReadyForMoreMediaData {
            a.append(sb)
        }
    }

    struct Result { let url: URL; let start: CMTime }

    func finishRecording() async -> Result? {
        await withCheckedContinuation { (cont: CheckedContinuation<Result?, Never>) in
            queue.async {
                self.lock.lock()
                self.recording = false
                let w = self.writer, url = self.url, start = self.firstSample, ok = self.started
                self.vIn?.markAsFinished(); self.aIn?.markAsFinished()
                self.lock.unlock()
                guard let w, let url, ok else { cont.resume(returning: nil); return }
                w.finishWriting {
                    cont.resume(returning: w.status == .completed ? Result(url: url, start: start) : nil)
                }
            }
        }
    }
}

// MARK: - Composer (side by side, take shifted by offset)

enum Composer {
    struct Built {
        let composition: AVComposition
        let videoComposition: AVVideoComposition
    }

    static func build(source: URL?, take: URL, offset: CMTime) async throws -> Built {
        let comp = AVMutableComposition()
        let takeAsset = AVURLAsset(url: take)
        let takeDur = try await takeAsset.load(.duration)
        var layers: [AVMutableVideoCompositionLayerInstruction] = []
        let total: CMTime
        let render: CGSize

        if let source {
            let src = AVURLAsset(url: source)
            let srcDur = try await src.load(.duration)
            total = srcDur
            render = CGSize(width: 1080, height: 960)
            let full = CMTimeRange(start: .zero, duration: srcDur)
            if let sv = try await src.loadTracks(withMediaType: .video).first,
               let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try cv.insertTimeRange(full, of: sv, at: .zero)
                layers.append(try await layer(for: cv, from: sv, into: CGRect(x: 0, y: 0, width: 540, height: 960)))
            }
            if let sa = try await src.loadTracks(withMediaType: .audio).first,
               let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try ca.insertTimeRange(full, of: sa, at: .zero)
            }
            // Where take-time zero lands on the source timeline.
            var takeFrom = CMTime.zero
            var at = offset
            if offset < .zero { takeFrom = CMTime.zero - offset; at = .zero }
            let dur = CMTimeMinimum(takeDur - takeFrom, srcDur - at)
            if dur > .zero {
                let range = CMTimeRange(start: takeFrom, duration: dur)
                try await insertTake(takeAsset, range: range, at: at, into: comp, layers: &layers,
                                     rect: CGRect(x: 540, y: 0, width: 540, height: 960))
            }
        } else {
            total = takeDur
            render = CGSize(width: 1080, height: 1920)
            try await insertTake(takeAsset, range: CMTimeRange(start: .zero, duration: takeDur), at: .zero,
                                 into: comp, layers: &layers, rect: CGRect(origin: .zero, size: render))
        }

        let ins = AVMutableVideoCompositionInstruction()
        ins.timeRange = CMTimeRange(start: .zero, duration: total)
        ins.layerInstructions = layers
        ins.backgroundColor = UIColor.black.cgColor
        let vc = AVMutableVideoComposition()
        vc.renderSize = render
        vc.frameDuration = CMTime(value: 1, timescale: 30)
        vc.instructions = [ins]
        return Built(composition: comp, videoComposition: vc)
    }

    private static func insertTake(_ asset: AVURLAsset, range: CMTimeRange, at: CMTime,
                                   into comp: AVMutableComposition,
                                   layers: inout [AVMutableVideoCompositionLayerInstruction],
                                   rect: CGRect) async throws {
        if let tv = try await asset.loadTracks(withMediaType: .video).first,
           let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try cv.insertTimeRange(range, of: tv, at: at)
            layers.append(try await layer(for: cv, from: tv, into: rect))
        }
        if let ta = try await asset.loadTracks(withMediaType: .audio).first,
           let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try ca.insertTimeRange(range, of: ta, at: at)
        }
    }

    /// Aspect-fit the track into its cell, honoring the source's rotation.
    private static func layer(for compTrack: AVMutableCompositionTrack, from track: AVAssetTrack,
                              into rect: CGRect) async throws -> AVMutableVideoCompositionLayerInstruction {
        let natural = try await track.load(.naturalSize)
        let pref = try await track.load(.preferredTransform)
        let r = CGRect(origin: .zero, size: natural).applying(pref)
        let size = CGSize(width: abs(r.width), height: abs(r.height))
        let scale = min(rect.width / size.width, rect.height / size.height)
        var t = pref.concatenating(CGAffineTransform(translationX: -r.minX, y: -r.minY))
        t = t.concatenating(CGAffineTransform(scaleX: scale, y: scale))
        t = t.concatenating(CGAffineTransform(
            translationX: rect.minX + (rect.width - size.width * scale) / 2,
            y: rect.minY + (rect.height - size.height * scale) / 2))
        let li = AVMutableVideoCompositionLayerInstruction(assetTrack: compTrack)
        li.setTransform(t, at: .zero)
        return li
    }

    static func export(_ built: Built, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let ex = AVAssetExportSession(asset: built.composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw PhobrosError.noExporter
        }
        ex.videoComposition = built.videoComposition
        ex.outputURL = url
        ex.outputFileType = .mp4
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ex.exportAsynchronously { cont.resume() }
        }
        if ex.status != .completed { throw ex.error ?? PhobrosError.exportFailed }
    }
}

// MARK: - Model

struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { SentTransferredFile($0.url) } importing: { received in
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("src-\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

@MainActor
final class OverdubModel: ObservableObject {
    enum Stage { case pick, ready, recording, review, exporting }

    @Published var stage: Stage = .pick
    @Published var status = ""
    @Published var hasSource = false
    @Published var clipboardHasVideo = false
    @Published var speakerWarning = false
    @Published var nudgeMs: Double = 0
    @Published var exportedURL: URL?

    /// Created on first use, so nothing touches the camera while the drawer is compact.
    private(set) lazy var capture = TakeCapture()
    let player = AVPlayer()
    let reviewPlayer = AVPlayer()

    private var sourceURL: URL?
    private var takeURL: URL?
    private var playerStart: CMTime?
    private var baseOffset = CMTime.zero
    private var built: Composer.Built?
    private var captureReady = false
    private var endObserver: NSObjectProtocol?
    private var loopObserver: NSObjectProtocol?

    private static let movieTypes = [UTType.movie, .mpeg4Movie, .quickTimeMovie, .video].map(\.identifier)

    func stopCapture() {
        if captureReady { capture.stopRunning() }
    }

    func refreshClipboard() {
        clipboardHasVideo = UIPasteboard.general.contains(pasteboardTypes: Self.movieTypes)
    }

    func useClipboard() async {
        status = "loading copied video…"
        guard let provider = UIPasteboard.general.itemProviders.first(where: {
            $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier)
        }) else { status = "no video on the clipboard"; return }
        let url: URL? = await withCheckedContinuation { cont in
            provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, _ in
                guard let url else { cont.resume(returning: nil); return }
                let dest = FileManager.default.temporaryDirectory
                    .appendingPathComponent("src-\(UUID().uuidString).\(url.pathExtension)")
                cont.resume(returning: (try? FileManager.default.copyItem(at: url, to: dest)) != nil ? dest : nil)
            }
        }
        guard let url else { status = "couldn't read the copied video"; return }
        await setSource(url)
    }

    func usePicked(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        status = "loading video…"
        do {
            guard let movie = try await item.loadTransferable(type: PickedMovie.self) else {
                status = "couldn't load that video"; return
            }
            await setSource(movie.url)
        } catch {
            status = "couldn't load that video: \(error.localizedDescription)"
        }
    }

    func setSource(_ url: URL?) async {
        sourceURL = url
        hasSource = url != nil
        player.replaceCurrentItem(with: url.map { AVPlayerItem(url: $0) })
        status = ""
        stage = .ready
        await prepareCapture()
    }

    private func configureAudioSession() {
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .videoRecording,
                              options: [.allowBluetoothA2DP, .defaultToSpeaker])
            try s.setActive(true)
        } catch {
            status = "audio session: \(error.localizedDescription)"
        }
        speakerWarning = s.currentRoute.outputs.contains { $0.portType == .builtInSpeaker }
    }

    func prepareCapture() async {
        configureAudioSession()
        if !captureReady {
            let cam = await AVCaptureDevice.requestAccess(for: .video)
            let mic = await AVAudioApplication.requestRecordPermission()
            guard cam, mic else { status = "Phobros needs camera and mic access (Settings > Phobros)"; return }
            do {
                try capture.configure()
                captureReady = true
            } catch {
                status = "camera error: \(error.localizedDescription)"
                return
            }
        }
        capture.startRunning()
    }

    func record() async {
        guard stage == .ready, captureReady else { return }
        configureAudioSession()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("take-\(UUID().uuidString).mov")
        capture.beginRecording(to: url)
        stage = .recording
        status = ""
        playerStart = nil
        guard sourceURL != nil else { return }

        var waited = 0
        while !capture.hasStarted && waited < 200 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        player.automaticallyWaitsToMinimizeStalling = false
        await player.seek(to: .zero)
        _ = await player.preroll(atRate: 1)
        let startHost = CMClockGetTime(CMClockGetHostTimeClock()) + CMTime(seconds: 0.25, preferredTimescale: 1_000_000_000)
        player.setRate(1, time: .zero, atHostTime: startHost)
        playerStart = capture.toSessionClock(startHost)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: player.currentItem, queue: .main) { [weak self] _ in
                Task { @MainActor in await self?.stop() }
            }
    }

    func stop() async {
        guard stage == .recording else { return }
        player.pause()
        if let o = endObserver { NotificationCenter.default.removeObserver(o); endObserver = nil }
        guard let result = await capture.finishRecording() else {
            status = "recording failed"
            stage = .ready
            return
        }
        takeURL = result.url
        if sourceURL != nil, let ps = playerStart {
            // You play to what you hear, and you hear the source outputLatency after it starts.
            let outLat = CMTime(seconds: AVAudioSession.sharedInstance().outputLatency, preferredTimescale: 1_000_000)
            baseOffset = result.start - ps - outLat
        } else {
            baseOffset = .zero
        }
        nudgeMs = 0
        await rebuildPreview()
        stage = .review
    }

    func rebuildPreview() async {
        guard let take = takeURL else { return }
        let offset = baseOffset + CMTime(seconds: nudgeMs / 1000, preferredTimescale: 1_000_000)
        do {
            let b = try await Composer.build(source: sourceURL, take: take, offset: offset)
            built = b
            let item = AVPlayerItem(asset: b.composition)
            item.videoComposition = b.videoComposition
            reviewPlayer.replaceCurrentItem(with: item)
            if let o = loopObserver { NotificationCenter.default.removeObserver(o) }
            loopObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        await self?.reviewPlayer.seek(to: .zero)
                        self?.reviewPlayer.play()
                    }
                }
            reviewPlayer.play()
        } catch {
            status = "mix error: \(error.localizedDescription)"
        }
    }

    func exportMix(then send: ((URL) -> Void)?) async {
        guard let built else { return }
        stage = .exporting
        reviewPlayer.pause()
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("phobros-\(Int(Date().timeIntervalSince1970)).mp4")
        do {
            try await Composer.export(built, to: out)
            exportedURL = out
            send?(out)
            status = send == nil ? "ready to share" : "in the thread — hit send"
        } catch {
            status = "export error: \(error.localizedDescription)"
        }
        stage = .review
    }

    func retake() {
        reviewPlayer.pause()
        takeURL = nil
        built = nil
        exportedURL = nil
        stage = .ready
    }

    func startOver() {
        reviewPlayer.pause()
        player.replaceCurrentItem(with: nil)
        sourceURL = nil
        hasSource = false
        takeURL = nil
        built = nil
        exportedURL = nil
        status = ""
        stage = .pick
        refreshClipboard()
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

struct OverdubView: View {
    @ObservedObject var model: OverdubModel
    /// Messages extension drops the file in the thread; nil means show a share button.
    var onSend: ((URL) -> Void)?
    @State private var pickerItem: PhotosPickerItem?
    @State private var showDiagnostics = false
    @StateObject private var probe = AudioProbe(context: "diagnostics")

    var body: some View {
        VStack(spacing: 14) {
            switch model.stage {
            case .pick: pick
            case .ready, .recording: stageView
            case .review, .exporting: review
            }
            if !model.status.isEmpty {
                Text(model.status).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding()
        .onAppear { model.refreshClipboard() }
        .onChange(of: pickerItem) { _, item in Task { await model.usePicked(item) } }
        .sheet(isPresented: $showDiagnostics) { ProbeView(probe: probe) }
    }

    private var pick: some View {
        VStack(spacing: 16) {
            Spacer()
            Text("Phobros").font(.largeTitle.bold())
            Text("Play along with a video, send it back.").foregroundStyle(.secondary)
            if model.clipboardHasVideo {
                Button { Task { await model.useClipboard() } } label: {
                    Label("Use copied video", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            }
            PhotosPicker(selection: $pickerItem, matching: .videos) {
                Label("Pick from Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
            Button { Task { await model.setSource(nil) } } label: {
                Label("Just me (start a new one)", systemImage: "person.crop.square").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered).controlSize(.large)
            Text("Tip: long-press a video in Messages > Copy, then open Phobros.")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer()
            Button("Diagnostics") { showDiagnostics = true }.font(.footnote)
        }
    }

    private var stageView: some View {
        VStack(spacing: 14) {
            HStack(spacing: 4) {
                if model.hasSource { PlayerLayerView(player: model.player) }
                CameraPreview(session: model.capture.session)
            }
            .aspectRatio(model.hasSource ? 1080.0 / 960.0 : 9.0 / 16.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            if model.speakerWarning && model.hasSource {
                Label("Headphones in, or the mic hears the original too.", systemImage: "headphones")
                    .font(.footnote).foregroundStyle(.orange)
            }

            Button {
                Task {
                    if model.stage == .recording { await model.stop() } else { await model.record() }
                }
            } label: {
                ZStack {
                    Circle().stroke(.white, lineWidth: 4).frame(width: 72, height: 72)
                    if model.stage == .recording {
                        RoundedRectangle(cornerRadius: 6).fill(.red).frame(width: 30, height: 30)
                    } else {
                        Circle().fill(.red).frame(width: 58, height: 58)
                    }
                }
            }
            if model.stage == .ready {
                Button("Back") { model.startOver() }.font(.footnote)
            }
        }
    }

    private var review: some View {
        VStack(spacing: 14) {
            PlayerLayerView(player: model.reviewPlayer)
                .aspectRatio(model.hasSource ? 1080.0 / 960.0 : 9.0 / 16.0, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            if model.hasSource {
                VStack(spacing: 4) {
                    Slider(value: $model.nudgeMs, in: -200...200, step: 5, onEditingChanged: { editing in
                        if !editing { Task { await model.rebuildPreview() } }
                    })
                    Text("sync nudge \(Int(model.nudgeMs)) ms (− earlier · + later)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if model.stage == .exporting {
                ProgressView("Mixing…")
            } else {
                HStack {
                    Button("Retake") { model.retake() }.buttonStyle(.bordered)
                    if let onSend {
                        Button("Send") { Task { await model.exportMix(then: onSend) } }
                            .buttonStyle(.borderedProminent)
                    } else if let url = model.exportedURL {
                        ShareLink(item: url).buttonStyle(.borderedProminent)
                    } else {
                        Button("Mix") { Task { await model.exportMix(then: nil) } }
                            .buttonStyle(.borderedProminent)
                    }
                }
                Button("Start over") { model.startOver() }.font(.footnote)
            }
        }
    }
}
