import AVFoundation
import Accelerate

// MARK: - Bleed (when did the mic really hear what was playing?)

/// A take is recorded while the video plays in your ears, and a little of that sound leaks into
/// the phone's mic. That faint copy sits in the take exactly where you really heard it, which is
/// the one thing no reported latency can be trusted to say on Bluetooth. `find` looks for it.
enum Bleed {
    struct Found: Sendable {
        /// How much later than expected the mic heard the reference, in seconds.
        let lag: Double
        /// Height of the match over the background of the search. Chance tops out around 5.
        let confidence: Double
    }

    static let rate = 16_000.0

    /// `mic` and `ref` are at `rate` and start at the same nominal instant: if every reported
    /// number were true, the copy of `ref` inside `mic` would sit at lag zero.
    static func find(mic: [Float], ref: [Float], rate: Double = Bleed.rate, search: ClosedRange<Double> = -0.2...1.2) -> Found? {
        let n = min(mic.count, ref.count)
        guard n >= Int(rate * 2) else { return nil }
        // Level out the mic so the loud performance counts no more than the quiet gaps around it,
        // where the leak is most of what there is.
        let m = leveled(Array(mic[0..<n]), frame: Int(rate * 0.02))
        let r = Array(ref[0..<n])
        let log2n = vDSP_Length((Double(2 * n)).log2Ceil)
        let size = 1 << Int(log2n)
        guard let fft = vDSP.FFT(log2n: log2n, radix: .radix2, ofType: DSPSplitComplex.self) else { return nil }
        func spectrum(_ x: [Float]) -> ([Float], [Float]) {
            var re = [Float](repeating: 0, count: size), im = [Float](repeating: 0, count: size)
            re.replaceSubrange(0..<x.count, with: x)
            return run(fft, &re, &im, forward: true, size: size)
        }
        let (mr, mi) = spectrum(m)
        let (rr, ri) = spectrum(r)
        // Only phase is kept (each frequency gets one vote), inside the band a headphone leaks
        // and a phone mic hears, and only where the reference has something to say.
        var cr = [Float](repeating: 0, count: size), ci = [Float](repeating: 0, count: size)
        var refMag = [Float](repeating: 0, count: size)
        for k in 0..<size { refMag[k] = (rr[k] * rr[k] + ri[k] * ri[k]).squareRoot() }
        let lo = Int(300 / rate * Double(size)), hi = Int(5_000 / rate * Double(size))
        let floorMag = refMag[lo...hi].sorted()[(hi - lo) / 2] * 0.1
        for k in 0..<size {
            let f = k <= size / 2 ? k : size - k
            guard f >= lo, f <= hi, refMag[k] > floorMag else { continue }
            let re = mr[k] * rr[k] + mi[k] * ri[k]       // mic times the conjugate of ref
            let im = mi[k] * rr[k] - mr[k] * ri[k]
            let mag = (re * re + im * im).squareRoot()
            guard mag > 0 else { continue }
            cr[k] = re / mag
            ci[k] = im / mag
        }
        let (corr, _) = run(fft, &cr, &ci, forward: false, size: size)
        let a = Int((search.lowerBound * rate).rounded()), b = Int((search.upperBound * rate).rounded())
        func at(_ lag: Int) -> Float { corr[lag >= 0 ? lag : size + lag] }
        var best = a, peak: Float = 0
        for lag in a...b where abs(at(lag)) > peak { peak = abs(at(lag)); best = lag }
        var sum = 0.0, count = 0.0
        for lag in a...b where abs(lag - best) > Int(rate * 0.005) { sum += Double(at(lag)) * Double(at(lag)); count += 1 }
        guard count > 0, sum > 0 else { return nil }
        let background = (sum / count).squareRoot()
        // Between-sample position of the peak, from its two neighbours.
        var fine = Double(best)
        if best > a, best < b {
            let y0 = Double(abs(at(best - 1))), y1 = Double(abs(at(best))), y2 = Double(abs(at(best + 1)))
            let d = y0 - 2 * y1 + y2
            if d != 0 { fine += 0.5 * (y0 - y2) / d }
        }
        return Found(lag: fine / rate, confidence: Double(peak) / background)
    }

    private static func run(_ fft: vDSP.FFT<DSPSplitComplex>, _ re: inout [Float], _ im: inout [Float],
                            forward: Bool, size: Int) -> ([Float], [Float]) {
        var outR = [Float](repeating: 0, count: size), outI = [Float](repeating: 0, count: size)
        re.withUnsafeMutableBufferPointer { rp in
            im.withUnsafeMutableBufferPointer { ip in
                outR.withUnsafeMutableBufferPointer { orp in
                    outI.withUnsafeMutableBufferPointer { oip in
                        let input = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                        var output = DSPSplitComplex(realp: orp.baseAddress!, imagp: oip.baseAddress!)
                        if forward { fft.forward(input: input, output: &output) } else { fft.inverse(input: input, output: &output) }
                    }
                }
            }
        }
        return (outR, outI)
    }

    /// Every 20 ms frame is brought to about the same loudness (silence is left alone).
    private static func leveled(_ x: [Float], frame: Int) -> [Float] {
        var out = x
        var levels: [Float] = []
        var i = 0
        while i < x.count {
            let j = min(x.count, i + frame)
            var s: Float = 0
            for k in i..<j { s += x[k] * x[k] }
            levels.append((s / Float(j - i)).squareRoot())
            i = j
        }
        let typical = levels.sorted()[levels.count / 2]
        guard typical > 0 else { return x }
        for (f, level) in levels.enumerated() {
            let g = 1 / max(level, typical * 0.3)
            for k in (f * frame)..<min(x.count, (f + 1) * frame) { out[k] = x[k] * g }
        }
        return out
    }

    /// `seconds` of a sound file from `from`, mixed to one channel at `rate`.
    static func load(_ url: URL, from: Double, seconds: Double) -> [Float]? {
        guard from >= 0, seconds > 0, let f = try? AVAudioFile(forReading: url) else { return nil }
        let fmt = f.processingFormat
        let sr = fmt.sampleRate
        let start = AVAudioFramePosition((from * sr).rounded())
        guard start < f.length else { return nil }
        let want = AVAudioFrameCount(min(Double(f.length - start), seconds * sr))
        guard want > 0, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: want) else { return nil }
        f.framePosition = start
        guard (try? f.read(into: buf, frameCount: want)) != nil, let ch = buf.floatChannelData else { return nil }
        let n = Int(buf.frameLength)
        guard n > 0,
              let monoFmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1),
              let outFmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let mono = AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: AVAudioFrameCount(n)),
              let mp = mono.floatChannelData?[0] else { return nil }
        mono.frameLength = AVAudioFrameCount(n)
        for i in 0..<n { mp[i] = 0 }
        for c in 0..<Int(fmt.channelCount) { for i in 0..<n { mp[i] += ch[c][i] } }
        guard let conv = AVAudioConverter(from: monoFmt, to: outFmt),
              let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: AVAudioFrameCount(Double(n) * rate / sr) + 4_096) else { return nil }
        var fed = false
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if fed { status.pointee = .endOfStream; return nil }
            fed = true
            status.pointee = .haveData
            return mono
        }
        guard err == nil, let op = out.floatChannelData?[0], out.frameLength > 0 else { return nil }
        return Array(UnsafeBufferPointer(start: op, count: Int(out.frameLength)))
    }

    /// Mic second `micFrom` and reference second `refFrom` are the same instant if the reported
    /// latencies are true. Up to `seconds` of both are compared.
    static func measure(mic: URL, micFrom: Double, ref: URL, refFrom: Double, seconds: Double = 20) -> Found? {
        guard let m = load(mic, from: micFrom, seconds: seconds), let r = load(ref, from: refFrom, seconds: seconds) else { return nil }
        return find(mic: m, ref: r)
    }
}

private extension Double {
    var log2Ceil: Double { Foundation.log2(self).rounded(.up) }
}
