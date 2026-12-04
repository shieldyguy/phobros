import AVFoundation
import UIKit

/// Throwaway working files. Cleared whenever a new base is opened, and only then: it lives in
/// Application Support (not Caches) so iOS can't purge a take out from under you mid-session.
enum Scratch {
    static let dir: URL = {
        var d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("phobros-work")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? d.setResourceValues(v)
        // Old location from earlier builds.
        let old = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("phobros-scratch")
        try? FileManager.default.removeItem(at: old)
        return d
    }()

    static func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    static func clear() {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
}

/// What you're recording onto.
enum Base {
    case none
    case video(URL)
    case still(UIImage)
}

/// One overdub: a take laid onto a base, not yet flattened.
struct Pass {
    let base: Base
    /// Picture only. The sound is its own file because it's recorded on its own clock path.
    let takeURL: URL
    let takeAudioURL: URL?
    /// Where take-time zero lands on the base timeline (may be negative; the head gets trimmed).
    let punch: CMTime
    /// The same for the take's audio file.
    let audioPunch: CMTime
    /// Swap markers (timeline seconds). Each one toggles whose picture is on screen.
    var swaps: [Double]
    /// 0 = all theirs, 1 = all mine, 0.5 = both at full level.
    var blend: Double

    /// The one blend law, shared by the live mix and the bounce.
    static func gains(_ blend: Double) -> (theirs: Float, mine: Float) {
        (Float(min(1, 2 * (1 - blend))), Float(min(1, 2 * blend)))
    }
}

enum Bounce {
    struct Built {
        let composition: AVComposition
        let videoComposition: AVVideoComposition
        let audioMix: AVAudioMix
        let takeRange: CMTimeRange
        let duration: CMTime
        let baseDuration: CMTime
        /// Same composition, new picture cuts. Cheap enough to swap onto a playing item.
        let picture: ([Double]) -> AVVideoComposition
        /// A track only points weakly at its asset, and inserting a track whose asset is gone
        /// fails (AVFoundation -11800 > -12780; reproduced in scripts/repro/insert.swift).
        /// Every source asset is held here for as long as the composition is.
        let sources: [AVAsset]
    }

    static let fade = CMTime(value: 2, timescale: 1000) // 2 ms in and out on every take

    /// Every placement on one sample-exact timescale. Punches arrive as host-clock sums whose
    /// timescales have overflowed and been rounded; the composition gets clean numbers instead.
    private static func q(_ t: CMTime) -> CMTime {
        t.isNumeric ? CMTimeConvertScale(t, timescale: 48_000, method: .roundHalfAwayFromZero) : .zero
    }

    /// Adds a track holding the part of `want` (source time) that `src` really has, at the place
    /// it belongs on the timeline. A file's duration is its longest track, so asking any one
    /// track for the whole file runs off its end, and that is what breaks an export.
    /// Nothing to insert means no track at all (an empty track is its own way to fail).
    private static func lay(_ src: AVAssetTrack, _ want: CMTimeRange, at: CMTime, in comp: AVMutableComposition,
                            _ type: AVMediaType, label: String = "track") async throws -> (track: AVMutableCompositionTrack, range: CMTimeRange)? {
        let have: CMTimeRange
        do { have = try await src.load(.timeRange) } catch { throw labeled(label, error) }
        let r = have.intersection(want)
        guard r.isValid, r.start.isNumeric, r.duration.isNumeric, r.duration > .zero else { return nil }
        guard let dst = comp.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            return nil
        }
        let start = q(at + (r.start - want.start))
        do {
            try dst.insertTimeRange(r, of: src, at: start)
        } catch {
            comp.removeTrack(dst)
            throw labeled(label, error)
        }
        return (dst, CMTimeRange(start: start, duration: r.duration))
    }

    /// Names which input broke, so a failure message points somewhere: "take audio 0 > AVFoundation -11800 > …".
    static func labeled(_ label: String, _ error: Error) -> NSError {
        NSError(domain: label, code: 0, userInfo: [NSUnderlyingErrorKey: error as NSError])
    }

    private static func requireFile(_ url: URL, _ label: String) throws {
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else {
            throw NSError(domain: "missing " + label, code: 0)
        }
    }

    /// `audio: false` gives a picture-only composition for the preview player (AudioRig plays the sound).
    /// `baseSound` is the base's sound already decoded to PCM (what the preview plays); the bounce
    /// uses it in place of the source's own audio track, so no codec or channel layout can trip it.
    static func build(_ p: Pass, audio: Bool = true, baseSound: URL? = nil) async throws -> Built {
        let comp = AVMutableComposition()
        var sources: [AVAsset] = []
        try requireFile(p.takeURL, "take video")
        if let u = p.takeAudioURL { try requireFile(u, "take audio") }
        if case .video(let u) = p.base { try requireFile(u, "base video") }
        let take = AVURLAsset(url: p.takeURL)
        sources.append(take)
        let takeDur = try await take.load(.duration)
        var from = CMTime.zero
        var at = q(p.punch)
        if at < .zero { from = .zero - at; at = .zero }
        guard takeDur.isNumeric else { throw PhobrosError.emptyTake }
        let takeLen = takeDur - from
        guard takeLen > .zero else { throw PhobrosError.emptyTake }

        var aFrom = CMTime.zero
        var aAt = q(p.audioPunch)
        var aLen = CMTime.zero
        var aSrc: AVAssetTrack?
        if let u = p.takeAudioURL {
            let sound = AVURLAsset(url: u)
            sources.append(sound)
            if let d = try? await sound.load(.duration), d.isNumeric {
                if aAt < .zero { aFrom = .zero - aAt; aAt = .zero }
                aLen = d - aFrom
                if aLen > .zero { aSrc = try? await sound.loadTracks(withMediaType: .audio).first }
            }
        }
        if aSrc == nil { aLen = .zero }

        let baseURL: URL?
        switch p.base {
        case .none: baseURL = nil
        case .video(let u): baseURL = u
        case .still(let img): baseURL = try await StillVideo.make(img, duration: CMTimeMaximum(at + takeLen, aAt + aLen))
        }

        var baseDur = CMTime.zero
        var bv: AVMutableCompositionTrack?
        var ba: AVMutableCompositionTrack?
        var bSrc: AVAssetTrack?
        var bvRange: CMTimeRange?
        if let baseURL {
            let base = AVURLAsset(url: baseURL)
            sources.append(base)
            baseDur = try await base.load(.duration)
            guard baseDur.isNumeric else { throw PhobrosError.exportFailed }
            let whole = CMTimeRange(start: .zero, duration: baseDur)
            if let t = try await base.loadTracks(withMediaType: .video).first,
               let got = try await lay(t, whole, at: .zero, in: comp, .video, label: "base video") {
                bv = got.track
                bvRange = got.range
                bSrc = t
            }
            if audio {
                if let u = baseSound {
                    // File frame n is base time n / rate, so it sits at zero.
                    let pcm = AVURLAsset(url: u)
                    sources.append(pcm)
                    if let t = try? await pcm.loadTracks(withMediaType: .audio).first,
                       let d = try? await pcm.load(.duration), d.isNumeric,
                       let got = try? await lay(t, CMTimeRange(start: .zero, duration: d), at: .zero, in: comp, .audio) {
                        ba = got.track
                    } else if let wav = try? AudioConvert.wav(u) {
                        let w = AVURLAsset(url: wav)
                        sources.append(w)
                        if let t = try? await w.loadTracks(withMediaType: .audio).first,
                           let d = try? await w.load(.duration), d.isNumeric,
                           let got = try? await lay(t, CMTimeRange(start: .zero, duration: d), at: .zero, in: comp, .audio) {
                            ba = got.track
                        }
                    }
                }
                if ba == nil, let t = try? await base.loadTracks(withMediaType: .audio).first,
                   let got = try? await lay(t, whole, at: .zero, in: comp, .audio) {
                    ba = got.track
                }
            }
        }

        var takeRange = CMTimeRange(start: at, duration: takeLen)
        var tv: AVMutableCompositionTrack?
        var ta: AVMutableCompositionTrack?
        var tSrc: AVAssetTrack?
        var tvRange: CMTimeRange?
        if let t = try await take.loadTracks(withMediaType: .video).first,
           let got = try await lay(t, CMTimeRange(start: from, duration: takeLen), at: at, in: comp, .video,
                                  label: "take video") {
            tv = got.track
            tvRange = got.range
            takeRange = got.range
            tSrc = t
        }
        var aRange = CMTimeRange(start: aAt, duration: aLen)
        if audio, let t = aSrc {
            let want = CMTimeRange(start: aFrom, duration: aLen)
            do {
                if let got = try await lay(t, want, at: aAt, in: comp, .audio, label: "take audio") {
                    ta = got.track
                    aRange = got.range
                }
            } catch {
                // Some float PCM files won't go into a composition; plain 16-bit WAV of the same
                // samples always does, with identical timing.
                guard let u = p.takeAudioURL, let wav = try? AudioConvert.wav(u) else { throw error }
                let wa = AVURLAsset(url: wav)
                sources.append(wa)
                guard let wt = try await wa.loadTracks(withMediaType: .audio).first else { throw error }
                if let got = try await lay(wt, want, at: aAt, in: comp, .audio, label: "take audio wav") {
                    ta = got.track
                    aRange = got.range
                }
            }
        }
        // The bounce is exactly as long as what is in it; the preview has no sound tracks, so its
        // timeline is worked out from where the sound would be.
        let timeline = CMTimeMaximum(baseDur, CMTimeMaximum(takeRange.end, aRange.end))
        let total = audio ? comp.duration : CMTimeMaximum(timeline, comp.duration)
        guard total.isNumeric, total > .zero else { throw PhobrosError.emptyTake }

        // Picture: one at a time, decided by PictureLogic from the swap markers.
        let pictureSrc = bSrc ?? tSrc
        var render = CGSize(width: 1080, height: 1920)
        if let pictureSrc {
            let s = try await orientedSize(pictureSrc)
            if s.width >= 2, s.height >= 2 { render = s }
        }
        render = CGSize(width: (render.width / 2).rounded() * 2, height: (render.height / 2).rounded() * 2)
        let bT = bSrc == nil ? CGAffineTransform.identity : try await fit(bSrc!, into: render)
        let tT = tSrc == nil ? CGAffineTransform.identity : try await fit(tSrc!, into: render)
        let baseEnd: Double? = bvRange?.end.seconds
        let tStart = takeRange.start.seconds, tEnd = takeRange.end.seconds

        let picture: ([Double]) -> AVVideoComposition = { swaps in
            let segs = PictureLogic.segments(baseEnd: baseEnd, takeStart: tStart, takeEnd: tEnd,
                                             total: total.seconds, swaps: swaps)
            // The instructions tile [0, total] by construction: each starts where the last ended,
            // none is empty, none passes `total`, and whatever is left over is closed with black.
            var instructions: [AVMutableVideoCompositionInstruction] = []
            var cursor = CMTime.zero
            func add(to end: CMTime, _ track: AVMutableCompositionTrack?, _ t: CGAffineTransform, _ has: CMTimeRange?) {
                guard end > cursor else { return }
                let ins = AVMutableVideoCompositionInstruction()
                ins.timeRange = CMTimeRange(start: cursor, end: end)
                ins.backgroundColor = UIColor.black.cgColor
                // Only the picture that is on screen, and only where its track has frames.
                if let track, let has, has.intersection(ins.timeRange).duration > .zero {
                    let l = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
                    l.setTransform(t, at: cursor)
                    ins.layerInstructions = [l]
                } else {
                    ins.layerInstructions = []
                }
                instructions.append(ins)
                cursor = end
            }
            for (i, seg) in segs.enumerated() {
                let end = i == segs.count - 1 ? total
                    : CMTimeMinimum(total, CMTime(seconds: seg.end, preferredTimescale: 600))
                if seg.mine { add(to: end, tv, tT, tvRange) } else { add(to: end, bv, bT, bvRange) }
            }
            add(to: total, nil, .identity, nil)
            let vc = AVMutableVideoComposition()
            vc.renderSize = render
            vc.frameDuration = CMTime(value: 1, timescale: 30)
            vc.instructions = instructions
            return vc
        }
        let vc = picture(p.swaps)

        // Audio: one blend control, both at unity in the middle; 2 ms fades on the take.
        let (theirs, mine) = Pass.gains(p.blend)
        var params: [AVMutableAudioMixInputParameters] = []
        if let ba {
            let pm = AVMutableAudioMixInputParameters(track: ba)
            pm.setVolume(theirs, at: .zero)
            params.append(pm)
        }
        if let ta {
            let pm = AVMutableAudioMixInputParameters(track: ta)
            if aRange.duration <= fade + fade {
                pm.setVolume(mine, at: .zero)
            } else {
                pm.setVolumeRamp(fromStartVolume: 0, toEndVolume: mine,
                                 timeRange: CMTimeRange(start: aRange.start, duration: fade))
                pm.setVolumeRamp(fromStartVolume: mine, toEndVolume: 0,
                                 timeRange: CMTimeRange(start: aRange.end - fade, duration: fade))
            }
            params.append(pm)
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = params

        return Built(composition: comp, videoComposition: vc, audioMix: mix, takeRange: takeRange,
                     duration: total, baseDuration: baseDur, picture: picture, sources: sources)
    }

    // MARK: Flattening

    /// Every attempt that failed, in order, short enough for the status line.
    struct Failure: LocalizedError {
        let trail: [String]
        var errorDescription: String? { trail.joined(separator: " | ") }
    }

    /// Build + export. `note` is empty unless a fallback had to do the work (then it says why).
    static func flatten(_ p: Pass, baseSound: URL?, to url: URL) async throws -> (built: Built, note: String) {
        let b: Built
        do {
            b = try await build(p, baseSound: baseSound)
        } catch {
            throw Failure(trail: ["build " + Diag.chain(error)])
        }
        let trail = try await export(b, to: url)
        return (b, trail.isEmpty ? "" : "bounced by fallback (" + trail.joined(separator: " | ") + ")")
    }

    /// Tries the exporter, then the other encoder, then a plain reader/writer render.
    /// Returns the attempts that failed before one worked; throws them all if none did.
    @discardableResult
    static func export(_ b: Built, to url: URL) async throws -> [String] {
        var trail: [String] = []
        // The file comes out SDR either way; saying so up front keeps HDR bases (the iPhone
        // camera's default) on the ordinary 8-bit path from the first frame.
        let vc = sdr(b.videoComposition)
        for (name, preset) in [("h264", AVAssetExportPresetHighestQuality), ("hevc", AVAssetExportPresetHEVCHighestQuality)] {
            do {
                try await session(b, vc, preset: preset, to: url)
                return trail
            } catch {
                trail.append(name + " " + Diag.chain(error))
            }
        }
        do {
            try await render(b, vc, to: url)
            return trail
        } catch {
            trail.append("render " + Diag.chain(error))
        }
        try? FileManager.default.removeItem(at: url)
        throw Failure(trail: trail)
    }

    private static func sdr(_ vc: AVVideoComposition) -> AVVideoComposition {
        guard let m = vc.mutableCopy() as? AVMutableVideoComposition else { return vc }
        m.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        m.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        m.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        return m
    }

    private static func session(_ b: Built, _ vc: AVVideoComposition, preset: String, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let ex = AVAssetExportSession(asset: b.composition, presetName: preset) else {
            throw PhobrosError.noExporter
        }
        guard ex.supportedFileTypes.contains(.mp4) else { throw PhobrosError.noExporter }
        ex.videoComposition = vc
        ex.audioMix = b.audioMix
        ex.outputURL = url
        ex.outputFileType = .mp4
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            ex.exportAsynchronously { c.resume() }
        }
        if ex.status != .completed { throw ex.error ?? PhobrosError.exportFailed }
    }

    private final class Flag: @unchecked Sendable { var done = false }

    /// The same picture and mix, pulled frame by frame and encoded with settings spelled out
    /// (H.264 no larger than 1920 on the long side, AAC stereo). Slower, but nothing is left to a preset.
    private static func render(_ b: Built, _ vc: AVVideoComposition, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        let reader = try AVAssetReader(asset: b.composition)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = []

        let vTracks = try await b.composition.loadTracks(withMediaType: .video)
        if !vTracks.isEmpty {
            let out = AVAssetReaderVideoCompositionOutput(videoTracks: vTracks, videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            ])
            out.videoComposition = vc
            out.alwaysCopiesSampleData = false
            let size = vc.renderSize
            let scale = min(1, 1920 / max(size.width, size.height))
            let w = max(2, Int((size.width * scale / 2).rounded()) * 2)
            let h = max(2, Int((size.height * scale / 2).rounded()) * 2)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: w,
                AVVideoHeightKey: h,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: w * h * 6,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ] as [String: Any],
            ])
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(out), writer.canAdd(input) else { throw PhobrosError.noExporter }
            reader.add(out)
            writer.add(input)
            pairs.append((out, input))
        }

        let aTracks = try await b.composition.loadTracks(withMediaType: .audio)
        if !aTracks.isEmpty {
            let out = AVAssetReaderAudioMixOutput(audioTracks: aTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            out.audioMix = b.audioMix
            out.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 256_000,
            ])
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(out), writer.canAdd(input) else { throw PhobrosError.noExporter }
            reader.add(out)
            writer.add(input)
            pairs.append((out, input))
        }
        guard !pairs.isEmpty else { throw PhobrosError.emptyTake }

        guard reader.startReading() else { throw reader.error ?? PhobrosError.exportFailed }
        guard writer.startWriting() else {
            reader.cancelReading()
            throw writer.error ?? PhobrosError.exportFailed
        }
        writer.startSession(atSourceTime: .zero)

        // Both inputs are fed at once; the writer interleaves and holds one back for the other.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let group = DispatchGroup()
            for (i, pair) in pairs.enumerated() {
                let (out, input) = pair
                let flag = Flag()
                group.enter()
                input.requestMediaDataWhenReady(on: DispatchQueue(label: "phobros.bounce.\(i)")) {
                    guard !flag.done else { return }
                    while input.isReadyForMoreMediaData {
                        if let sb = out.copyNextSampleBuffer(), input.append(sb) { continue }
                        flag.done = true
                        input.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
            group.notify(queue: .global()) { c.resume() }
        }

        if reader.status != .completed {
            let why = reader.error ?? writer.error
            reader.cancelReading()
            writer.cancelWriting()
            throw why ?? PhobrosError.exportFailed
        }
        if writer.status == .failed { throw writer.error ?? PhobrosError.exportFailed }
        writer.endSession(atSourceTime: b.duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? PhobrosError.exportFailed }
    }

    /// A base video as a picture-only asset for the player (AudioRig plays its sound), plus the full duration.
    static func picture(_ url: URL) async -> (AVAsset, Double) {
        let asset = AVURLAsset(url: url)
        let dur = (try? await asset.load(.duration)) ?? .zero
        let seconds = dur.isNumeric ? dur.seconds : 0
        guard let t = try? await asset.loadTracks(withMediaType: .video).first,
              let pref = try? await t.load(.preferredTransform) else {
            return (asset, seconds)
        }
        let comp = AVMutableComposition()
        guard dur.isNumeric, let got = try? await lay(t, CMTimeRange(start: .zero, duration: dur), at: .zero,
                                                      in: comp, .video) else {
            return (asset, seconds)
        }
        got.track.preferredTransform = pref
        return (comp, seconds)
    }

    private static func orientedSize(_ track: AVAssetTrack) async throws -> CGSize {
        let natural = try await track.load(.naturalSize)
        let pref = try await track.load(.preferredTransform)
        let r = CGRect(origin: .zero, size: natural).applying(pref)
        return CGSize(width: abs(r.width), height: abs(r.height))
    }

    /// Aspect-fit a track into the frame, honoring its rotation.
    private static func fit(_ track: AVAssetTrack, into frame: CGSize) async throws -> CGAffineTransform {
        let natural = try await track.load(.naturalSize)
        let pref = try await track.load(.preferredTransform)
        let r = CGRect(origin: .zero, size: natural).applying(pref)
        let size = CGSize(width: abs(r.width), height: abs(r.height))
        guard size.width > 0, size.height > 0 else { return .identity }
        let scale = min(frame.width / size.width, frame.height / size.height)
        var t = pref.concatenating(CGAffineTransform(translationX: -r.minX, y: -r.minY))
        t = t.concatenating(CGAffineTransform(scaleX: scale, y: scale))
        return t.concatenating(CGAffineTransform(
            translationX: (frame.width - size.width * scale) / 2,
            y: (frame.height - size.height * scale) / 2))
    }
}

/// An error as its whole chain of causes: "AVFoundation -11800 > OSStatus -12780 (reason)".
enum Diag {
    static func chain(_ error: Error) -> String {
        if let f = error as? Bounce.Failure { return f.trail.joined(separator: " | ") }
        var parts: [String] = []
        var next: NSError? = error as NSError
        while let e = next, parts.count < 4 {
            var domain = e.domain
            if domain == NSOSStatusErrorDomain { domain = "OSStatus" }
            if domain.hasSuffix("ErrorDomain") { domain = String(domain.dropLast("ErrorDomain".count)) }
            parts.append("\(domain) \(e.code)")
            next = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        var s = parts.joined(separator: " > ")
        if let why = (error as NSError).localizedFailureReason, !why.isEmpty { s += " (\(why))" }
        return s
    }
}

/// A photo as a silent video of a given length, so it can be a base like any video.
enum StillVideo {
    static func make(_ image: UIImage, duration: CMTime) async throws -> URL {
        let url = Scratch.file("still-\(UUID().uuidString).mp4")
        let cg = normalized(image)
        let scale = min(1, 1920 / max(CGFloat(cg.width), CGFloat(cg.height)))
        let w = Int((CGFloat(cg.width) * scale / 2).rounded()) * 2
        let h = Int((CGFloat(cg.height) * scale / 2).rounded()) * 2

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: w, AVVideoHeightKey: h,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        guard let pb = pixelBuffer(cg, w, h) else { throw PhobrosError.exportFailed }
        var times = [CMTime.zero]
        let last = duration - CMTime(value: 1, timescale: 30)
        if last > .zero { times.append(last) }
        for t in times {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            adaptor.append(pb, withPresentationTime: t)
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? PhobrosError.exportFailed }
        return url
    }

    private static func normalized(_ image: UIImage) -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let drawn = UIGraphicsImageRenderer(size: image.size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: image.size))
        }
        return drawn.cgImage!
    }

    private static func pixelBuffer(_ cg: CGImage, _ w: Int, _ h: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferCGImageCompatibilityKey: true,
                             kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.setFillColor(UIColor.black.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return pb
    }
}

/// Whose picture is on screen, as a plain rule anyone can reason about:
/// start on theirs, each swap marker toggles, and where only one video exists, that one shows.
enum PictureLogic {
    struct Seg: Identifiable {
        var start: Double
        var end: Double
        var mine: Bool
        var id: Double { start }
    }

    static func segments(baseEnd: Double?, takeStart: Double, takeEnd: Double,
                         total: Double, swaps: [Double]) -> [Seg] {
        guard total > 0 else { return [] }
        var cuts: Set<Double> = [0, total, takeStart, takeEnd]
        if let baseEnd { cuts.insert(baseEnd) }
        for s in swaps { cuts.insert(s) }
        let pts = cuts.filter { $0 >= 0 && $0 <= total }.sorted()
        var out: [Seg] = []
        for (s, e) in zip(pts, pts.dropFirst()) where e > s {
            let mid = (s + e) / 2
            let hasBase = baseEnd.map { mid < $0 } ?? false
            let hasTake = mid >= takeStart && mid < takeEnd
            let flipped = swaps.filter { $0 <= mid }.count % 2 == 1
            let mine = (hasBase && hasTake) ? flipped : hasTake
            if let last = out.last, last.mine == mine {
                out[out.count - 1].end = e
            } else {
                out.append(Seg(start: s, end: e, mine: mine))
            }
        }
        return out
    }
}

enum AudioConvert {
    /// Same samples, same rate, as interleaved 16-bit little-endian WAV.
    static func wav(_ src: URL) throws -> URL {
        let inF = try AVAudioFile(forReading: src)
        let fmt = inF.processingFormat
        let out = Scratch.file("pcm16-\(UUID().uuidString).wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: fmt.sampleRate,
            AVNumberOfChannelsKey: Int(fmt.channelCount),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let outF = try AVAudioFile(forWriting: out, settings: settings,
                                   commonFormat: fmt.commonFormat, interleaved: fmt.isInterleaved)
        guard let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 32_768) else { throw PhobrosError.exportFailed }
        while inF.framePosition < inF.length {
            try inF.read(into: buf)
            if buf.frameLength == 0 { break }
            try outF.write(from: buf)
        }
        return out
    }
}
