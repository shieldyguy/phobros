import AVFoundation
import UIKit

/// Throwaway working files. Cleared whenever a new base is opened; iOS may purge it too.
enum Scratch {
    static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("phobros-scratch")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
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
    }

    static let fade = CMTime(value: 2, timescale: 1000) // 2 ms in and out on every take

    /// `audio: false` gives a picture-only composition for the preview player (AudioRig plays the sound).
    static func build(_ p: Pass, audio: Bool = true) async throws -> Built {
        let comp = AVMutableComposition()
        let take = AVURLAsset(url: p.takeURL)
        let takeDur = try await take.load(.duration)
        var from = CMTime.zero
        var at = p.punch
        if at < .zero { from = .zero - at; at = .zero }
        let takeLen = takeDur - from
        guard takeLen > .zero else { throw PhobrosError.emptyTake }

        var aFrom = CMTime.zero
        var aAt = p.audioPunch
        var aLen = CMTime.zero
        var aSrc: AVAssetTrack?
        if let u = p.takeAudioURL {
            let sound = AVURLAsset(url: u)
            let d = try await sound.load(.duration)
            if aAt < .zero { aFrom = .zero - aAt; aAt = .zero }
            aLen = d - aFrom
            if aLen > .zero { aSrc = try await sound.loadTracks(withMediaType: .audio).first }
        }
        if aSrc == nil { aLen = .zero }
        let aEnd = aAt + aLen

        let baseURL: URL?
        switch p.base {
        case .none: baseURL = nil
        case .video(let u): baseURL = u
        case .still(let img): baseURL = try await StillVideo.make(img, duration: CMTimeMaximum(at + takeLen, aEnd))
        }

        var baseDur = CMTime.zero
        var bv: AVMutableCompositionTrack?
        var ba: AVMutableCompositionTrack?
        var bSrc: AVAssetTrack?
        if let baseURL {
            let base = AVURLAsset(url: baseURL)
            baseDur = try await base.load(.duration)
            let r = CMTimeRange(start: .zero, duration: baseDur)
            if let t = try await base.loadTracks(withMediaType: .video).first {
                bv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                try bv?.insertTimeRange(r, of: t, at: .zero)
                bSrc = t
            }
            if audio, let t = try await base.loadTracks(withMediaType: .audio).first {
                ba = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                try ba?.insertTimeRange(r, of: t, at: .zero)
            }
        }

        let takeRange = CMTimeRange(start: at, duration: takeLen)
        let src = CMTimeRange(start: from, duration: takeLen)
        var tv: AVMutableCompositionTrack?
        var ta: AVMutableCompositionTrack?
        var tSrc: AVAssetTrack?
        if let t = try await take.loadTracks(withMediaType: .video).first {
            tv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            try tv?.insertTimeRange(src, of: t, at: at)
            tSrc = t
        }
        if audio, let t = aSrc {
            ta = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            try ta?.insertTimeRange(CMTimeRange(start: aFrom, duration: aLen), of: t, at: aAt)
        }
        let total = CMTimeMaximum(baseDur, CMTimeMaximum(takeRange.end, aEnd))

        // Picture: one at a time, decided by PictureLogic from the swap markers.
        let pictureSrc = bSrc ?? tSrc
        var render = CGSize(width: 1080, height: 1920)
        if let pictureSrc { render = try await orientedSize(pictureSrc) }
        render = CGSize(width: (render.width / 2).rounded() * 2, height: (render.height / 2).rounded() * 2)
        let bT = bSrc == nil ? CGAffineTransform.identity : try await fit(bSrc!, into: render)
        let tT = tSrc == nil ? CGAffineTransform.identity : try await fit(tSrc!, into: render)
        let baseEnd: Double? = bv == nil ? nil : baseDur.seconds
        let tStart = takeRange.start.seconds, tEnd = takeRange.end.seconds

        let picture: ([Double]) -> AVVideoComposition = { swaps in
            let segs = PictureLogic.segments(baseEnd: baseEnd, takeStart: tStart, takeEnd: tEnd,
                                             total: total.seconds, swaps: swaps)
            // Exact, contiguous boundaries: first starts at zero, last ends at `total`.
            var instructions: [AVMutableVideoCompositionInstruction] = []
            var cursor = CMTime.zero
            for (i, seg) in segs.enumerated() {
                let end = i == segs.count - 1 ? total : CMTime(seconds: seg.end, preferredTimescale: 600)
                guard end > cursor else { continue }
                let ins = AVMutableVideoCompositionInstruction()
                ins.timeRange = CMTimeRange(start: cursor, end: end)
                ins.backgroundColor = UIColor.black.cgColor
                var layers: [AVMutableVideoCompositionLayerInstruction] = []
                func add(_ track: AVMutableCompositionTrack?, _ t: CGAffineTransform, visible: Bool) {
                    guard let track else { return }
                    let l = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
                    l.setTransform(t, at: cursor)
                    l.setOpacity(visible ? 1 : 0, at: cursor)
                    layers.append(l)
                }
                if seg.mine {
                    add(tv, tT, visible: true); add(bv, bT, visible: false)
                } else {
                    add(bv, bT, visible: true); add(tv, tT, visible: false)
                }
                ins.layerInstructions = layers
                instructions.append(ins)
                cursor = end
            }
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
            if aLen <= fade + fade {
                pm.setVolume(mine, at: .zero)
            } else {
                pm.setVolumeRamp(fromStartVolume: 0, toEndVolume: mine, timeRange: CMTimeRange(start: aAt, duration: fade))
                pm.setVolumeRamp(fromStartVolume: mine, toEndVolume: 0,
                                 timeRange: CMTimeRange(start: aEnd - fade, duration: fade))
            }
            params.append(pm)
        }
        let mix = AVMutableAudioMix()
        mix.inputParameters = params

        return Built(composition: comp, videoComposition: vc, audioMix: mix, takeRange: takeRange,
                     duration: total, baseDuration: baseDur, picture: picture)
    }

    static func export(_ b: Built, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let ex = AVAssetExportSession(asset: b.composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw PhobrosError.noExporter
        }
        ex.videoComposition = b.videoComposition
        ex.audioMix = b.audioMix
        ex.outputURL = url
        ex.outputFileType = .mp4
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            ex.exportAsynchronously { c.resume() }
        }
        if ex.status != .completed { throw ex.error ?? PhobrosError.exportFailed }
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
        guard let v = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              (try? v.insertTimeRange(CMTimeRange(start: .zero, duration: dur), of: t, at: .zero)) != nil else {
            return (asset, seconds)
        }
        v.preferredTransform = pref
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
        let scale = min(frame.width / size.width, frame.height / size.height)
        var t = pref.concatenating(CGAffineTransform(translationX: -r.minX, y: -r.minY))
        t = t.concatenating(CGAffineTransform(scaleX: scale, y: scale))
        return t.concatenating(CGAffineTransform(
            translationX: (frame.width - size.width * scale) / 2,
            y: (frame.height - size.height * scale) / 2))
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
