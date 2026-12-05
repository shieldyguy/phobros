// Can a faint, delayed copy of the playing sound be found under a loud performance?
// Fake "video sound", a fake beatboxer on top, a leak at various levels arriving 430 ms late,
// and takes with no leak at all (the answer there must be "not found").
import Foundation

var seed: UInt64 = 0x9E3779B97F4A7C15
func rnd() -> Float { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Float(Int64(bitPattern: seed >> 11) % 2_000_001) / 1_000_000 - 1 }

setvbuf(stdout, nil, _IONBF, 0)
let rate = Bleed.rate
let n = Int(rate * 20)

/// Something like music: pitched tones that change every beat plus hiss, with a pulse.
func music(_ variant: Int) -> [Float] {
    var x = [Float](repeating: 0, count: n)
    var lp: Float = 0
    for i in 0..<n {
        let t = Double(i) / rate
        let beat = Int(t * 2)
        let f = 110.0 * pow(2, Double((beat * 7 + variant * 3) % 24) / 12)
        let env = Float(exp(-6 * (t * 2 - Double(beat))))
        lp += 0.2 * (rnd() - lp)
        x[i] = 0.25 * env * Float(sin(2 * .pi * f * t) + 0.5 * sin(2 * .pi * 2.01 * f * t)) + 0.05 * lp
    }
    return x
}

/// A beatboxer: a loud burst four times a second, in time with the music.
func performance() -> [Float] {
    var x = [Float](repeating: 0, count: n)
    for i in 0..<n {
        let t = Double(i) / rate
        let phase = t * 4 - floor(t * 4)
        if phase < 0.35 { x[i] = 0.6 * Float(exp(-10 * phase)) * rnd() }
    }
    return x
}

func take(ref: [Float], leakDB: Double?, delay: Double, room: Float, loud: Bool) -> [Float] {
    var x = loud ? performance() : [Float](repeating: 0, count: n)
    for i in 0..<n { x[i] += room * rnd() }
    if let leakDB {
        let g = Float(pow(10, leakDB / 20)), d = Int(delay * rate)
        // A leak is thin and coloured, not a clean copy: a one-pole highpass stands in for that.
        var prevIn: Float = 0, prevOut: Float = 0
        for i in max(0, d)..<min(n, n + d) {
            let s = ref[i - d]
            let hp = 0.9 * (prevOut + s - prevIn)
            prevIn = s; prevOut = hp
            x[i] += g * hp
        }
    }
    return x
}

func show(_ name: String, _ mic: [Float], _ ref: [Float]) {
    let t = Date()
    guard let f = Bleed.find(mic: mic, ref: ref) else { print(name, "-> nil"); return }
    print(String(format: "%-52@ lag %+7.1f ms   confidence %6.1f   (%.2fs)", name as NSString, f.lag * 1000, f.confidence, Date().timeIntervalSince(t)))
}

let ref = music(0)
for d in [0.012, -0.012, -0.05, -0.15, -0.012] {
    let mic = take(ref: ref, leakDB: -30, delay: d, room: 0.0005, loud: d != -0.15)
    if let f = Bleed.find(mic: mic, ref: ref, search: -1.0...1.2) {
        print(String(format: "leak -30 dB at %+.0f ms, wide search: lag %+7.1f ms   confidence %6.1f", d * 1000, f.lag * 1000, f.confidence))
    }
    show(String(format: "leak -30 dB at %+.0f ms", d * 1000), mic, ref)
}
