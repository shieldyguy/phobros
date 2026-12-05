import AVFoundation
import UIKit

// MARK: - Capture (camera -> picture-only .mov; the mic is recorded by AudioRig on the host clock)

enum PhobrosError: Error { case noCamera, noExporter, exportFailed, emptyTake }

final class TakeCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "phobros.capture")
    private let videoOut = AVCaptureVideoDataOutput()
    private var writer: AVAssetWriter?
    private var vIn: AVAssetWriterInput?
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
        try attachCamera(.back)
        videoOut.setSampleBufferDelegate(self, queue: queue)
        if session.canAddOutput(videoOut) { session.addOutput(videoOut) }
        orientConnection()
    }

    private var camInput: AVCaptureDeviceInput?
    /// Rear by default; the front camera is a tap away.
    private(set) var position: AVCaptureDevice.Position = .back

    private func attachCamera(_ pos: AVCaptureDevice.Position) throws {
        guard let cam = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: pos) else {
            throw PhobrosError.noCamera
        }
        let input = try AVCaptureDeviceInput(device: cam)
        let old = camInput
        if let old { session.removeInput(old) }
        if session.canAddInput(input) {
            session.addInput(input)
            camInput = input
            position = pos
        } else if let old, session.canAddInput(old) {
            session.addInput(old)
        }
    }

    /// Portrait frames; mirrored only for the front camera, like the Camera app.
    private func orientConnection() {
        guard let c = videoOut.connection(with: .video) else { return }
        if c.isVideoRotationAngleSupported(90) { c.videoRotationAngle = 90 }
        if c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            c.isVideoMirrored = position == .front
        }
    }

    /// Works mid-recording too: both cameras deliver the same frame size, so the file just
    /// carries on with the other camera after a brief hold on the last frame.
    func switchCamera(to pos: AVCaptureDevice.Position) {
        queue.async {
            guard pos != self.position else { return }
            self.session.beginConfiguration()
            try? self.attachCamera(pos)
            self.orientConnection()
            self.session.commitConfiguration()
        }
    }

    /// `then` runs on the main queue once the camera is really up.
    func startRunning(then: (@Sendable () -> Void)? = nil) {
        queue.async {
            if !self.session.isRunning { self.session.startRunning() }
            if let then { DispatchQueue.main.async(execute: then) }
        }
    }
    func stopRunning() { queue.async { if self.session.isRunning { self.session.stopRunning() } } }

    /// A sample buffer timestamp converted to the host clock, which is what AudioRig runs on.
    private func toHostClock(_ t: CMTime) -> CMTime {
        guard let clock = session.synchronizationClock else { return t }
        return CMSyncConvertTime(t, from: clock, to: CMClockGetHostTimeClock())
    }

    func beginRecording(to url: URL) {
        queue.async {
            try? FileManager.default.removeItem(at: url)
            guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }
            let vSettings = self.videoOut.recommendedVideoSettingsForAssetWriter(writingTo: .mov)
                ?? [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1080, AVVideoHeightKey: 1920]
            let v = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
            v.expectsMediaDataInRealTime = true
            if w.canAdd(v) { w.add(v) }
            self.lock.lock()
            self.writer = w; self.vIn = v; self.url = url
            self.started = false; self.firstSample = .invalid; self.recording = true
            self.lock.unlock()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        lock.lock(); defer { lock.unlock() }
        guard recording, let w = writer else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        if !started {
            w.startWriting()
            w.startSession(atSourceTime: pts)
            firstSample = pts
            started = true
        }
        if let v = vIn, v.isReadyForMoreMediaData { v.append(sb) }
    }

    /// `start` is the host-clock time of the file's first frame.
    struct Result { let url: URL; let start: CMTime }

    func finishRecording() async -> Result? {
        await withCheckedContinuation { (cont: CheckedContinuation<Result?, Never>) in
            queue.async {
                self.lock.lock()
                self.recording = false
                let w = self.writer, url = self.url, start = self.toHostClock(self.firstSample), ok = self.started
                self.vIn?.markAsFinished()
                self.lock.unlock()
                guard let w, let url, ok else { cont.resume(returning: nil); return }
                w.finishWriting {
                    cont.resume(returning: w.status == .completed ? Result(url: url, start: start) : nil)
                }
            }
        }
    }
}

