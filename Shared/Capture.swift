import AVFoundation
import UIKit

// MARK: - Capture (camera + mic -> .mov, timestamps on the session clock)

enum PhobrosError: Error { case noCamera, noExporter, exportFailed, emptyTake }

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

