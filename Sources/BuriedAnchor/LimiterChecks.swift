import CoreAudio
import Foundation

enum LimiterChecks {
    private static let ceiling = BoostLimiter.ceiling
    private static let lookahead = BoostLimiter.lookaheadFrames(sampleRate: 48000)
    private static let callback = 480

    static func run(_ check: (Bool, String) -> Void, note: (String) -> Void) {
        checkImpulse(check)
        checkLinkedChannels(check)
        checkSustainedOverload(check)
        checkRecovery(check)
        checkGainChanges(check)
        checkSwitchDuringPlayback(check)
        checkReplacement(check)
        checkLimiterOff(check)
        checkSaturationOrder(check)
        checkUnevenCallbacks(check)
        checkLatency(check, note: note)
    }

    private static func checkImpulse(_ check: (Bool, String) -> Void) {
        let rig = LimiterRig(gain: 1.5, outputs: [1, 1])
        let start = 10
        let output = rig.play(callbacks: 3) { frame, _ in frame == start ? 1 : 0 }
        let arrival = start + lookahead
        let exact = output.allSatisfy { channel in
            channel.indices.allSatisfy { $0 == arrival || channel[$0] == 0 }
                && channel[arrival] <= ceiling && channel[arrival] > 0.94
        }
        check(exact, "limiter: full-scale impulse at 150% stays under the ceiling, only the lookahead late")
    }

    private static func checkLinkedChannels(_ check: (Bool, String) -> Void) {
        for (name, outputs, pair) in [("interleaved", [2], [0, 1]), ("split", [1, 1], [0, 1]),
                                      ("8-channel pair", [8], [2, 3])] {
            let rig = LimiterRig(gain: 1.5, outputs: outputs, pair: pair)
            let output = rig.play(callbacks: 20) { frame, channel in
                sine(frame, amplitude: channel == 0 ? 0.9 : 0.3)
            }
            let left = output[pair[0]]
            let right = output[pair[1]]
            let preserved = left.indices.allSatisfy { abs(left[$0] - right[$0] * 3) < 0.0001 }
            let unusedSilent = output.indices.filter { !pair.contains($0) }
                .allSatisfy { peak(output[$0][...]) == 0 }
            check(preserved && unusedSilent && peak(left[...]) <= ceiling && peak(left[...]) > 0.9,
                  "limiter: one gain for all mix channels, stereo ratio kept (\(name))")
        }
    }

    private static func checkSustainedOverload(_ check: (Bool, String) -> Void) {
        let rig = LimiterRig(gain: 1.5)
        let output = rig.play(callbacks: 100) { frame, _ in sine(frame, amplitude: 1) }
        let loudest = peak(output[0][...])
        check(loudest <= ceiling && loudest > 0.9 && rig.renderer.takeClipCount() == 0,
              "limiter: sustained overload never passes the ceiling or counts as clipping")
    }

    private static func checkRecovery(_ check: (Bool, String) -> Void) {
        let rig = LimiterRig(gain: 1.5)
        let loudFrames = 20 * callback
        let output = rig.play(callbacks: 120) { frame, _ in
            frame < loudFrames ? sine(frame, amplitude: 1) : 0.2
        }[0]
        let full: Float = 0.3
        let quiet = output[(loudFrames + lookahead)...]
        let release = Int(48000 * BoostLimiter.releaseSeconds)
        let initialLoss = full * (1 - ceiling / 1.5)
        let afterRelease = quiet[quiet.startIndex + release + 2 * lookahead]
        let rises = zip(quiet, quiet.dropFirst()).allSatisfy { $1 >= $0 - 0.00001 && $1 - $0 < 0.001 }
        check(quiet.first! < full * 0.7 && rises && full - afterRelease <= initialLoss * 0.37,
              "limiter: gain recovers smoothly with the release time constant")
        check(abs(output.last! - full) < 0.001, "limiter: a quiet signal returns to its full boosted level")
    }

    private static func checkGainChanges(_ check: (Bool, String) -> Void) {
        let limited = LimiterRig(gain: 1.5)
        let plain = LimiterRig(gain: 1.5, limiter: false)
        var phases: [(limited: [Float], plain: [Float])] = []
        for gain: Float in [1.5, 1, 1.5] {
            limited.renderer.setGain(gain, slot: 0)
            plain.renderer.setGain(gain, slot: 0)
            phases.append((limited.play(callbacks: 60) { frame, _ in sine(frame, amplitude: 0.9) }[0],
                           plain.play(callbacks: 60) { frame, _ in sine(frame, amplitude: 0.9) }[0]))
        }
        let settled = 30 * callback
        check(phases[1].limited[settled...] == phases[1].plain[settled...],
              "limiter: at 100% the output equals the unlimited render with no delay")
        check(largestStep(phases.flatMap(\.limited)) < 0.075,
              "limiter: boost start and boost end put no step into a sine")
        check(peak(phases[2].limited[...]) <= 1 && peak(phases[2].limited[lookahead...]) <= ceiling,
              "limiter: a boost during playback is under the ceiling after one lookahead")
    }

    private static func checkSwitchDuringPlayback(_ check: (Bool, String) -> Void) {
        let rig = LimiterRig(gain: 1.5)
        var output: [Float] = []
        for enabled in [true, false, true] {
            rig.renderer.setLimiter(enabled)
            output += rig.play(callbacks: 10) { frame, _ in sine(frame, amplitude: 0.6) }[0]
        }
        check(largestStep(output) < 0.075, "limiter: the switch puts no step into a playing sine")
    }

    private static func checkReplacement(_ check: (Bool, String) -> Void) {
        for clears in [true, false] {
            let name = clears ? "clearSlots" : "a new layout"
            let rig = LimiterRig(gain: 1.5)
            _ = rig.play(callbacks: 10) { frame, _ in sine(frame, amplitude: 1) }
            if clears { rig.renderer.clearSlots() }
            rig.renderer.apply(rig.layout, gains: [1.5])
            let silence = rig.play(callbacks: 3) { _, _ in 0 }
            check(silence.allSatisfy { peak($0[...]) == 0 }, "limiter: no old audio after \(name)")

            _ = rig.play(callbacks: 10) { frame, _ in sine(frame, amplitude: 1) }
            if clears { rig.renderer.clearSlots() }
            rig.renderer.apply(rig.layout, gains: [1.5])
            let quiet = rig.play(callbacks: 3) { _, _ in 0.2 }[0]
            check(quiet[lookahead...].allSatisfy { abs($0 - 0.3) < 0.0001 },
                  "limiter: no old gain reduction after \(name)")
        }
    }

    private static func checkLimiterOff(_ check: (Bool, String) -> Void) {
        let rig = LimiterRig(gain: 1.5, limiter: false)
        let output = rig.play(callbacks: 10) { frame, _ in sine(frame, amplitude: 0.9) }[0]
        let unchanged = output.indices.allSatisfy { frame in
            output[frame] == min(max(sine(frame, amplitude: 0.9) * 1.5, -1), 1)
        }
        check(unchanged && rig.renderer.takeClipCount() > 0,
              "limiter: off, 150% is hard-clipped at full scale with no delay")
    }

    private static func checkSaturationOrder(_ check: (Bool, String) -> Void) {
        let rig = LimiterRig(gain: 1.5)
        rig.renderer.setSoftClip(true)
        let output = rig.play(callbacks: 50) { frame, _ in sine(frame, amplitude: 1) }[0]
        let knee = MixRenderer.softClipKnee
        let shapedCeiling = knee + (1 - knee) * tanh((ceiling - knee) / (1 - knee))
        let loudest = peak(output[...])
        check(loudest <= shapedCeiling + 0.0001 && loudest > shapedCeiling - 0.02,
              "limiter: with soft saturation on, the limiter works first")
    }

    private static func checkUnevenCallbacks(_ check: (Bool, String) -> Void) {
        let sizes = Array(repeating: [64, 480, 512, 37], count: 8).flatMap { $0 }
        let signal: (Int, Int) -> Float = { frame, _ in
            sine(frame, amplitude: frame / 2000 % 2 == 0 ? 1 : 0.3)
        }
        let uneven = LimiterRig(gain: 1.5).play(sizes, signal)[0]
        let whole = LimiterRig(gain: 1.5).play([sizes.reduce(0, +)], signal)[0]
        check(zip(uneven, whole).allSatisfy { abs($0 - $1) < 0.00001 },
              "limiter: uneven callback sizes match one continuous stream")
    }

    private static func checkLatency(_ check: (Bool, String) -> Void, note: (String) -> Void) {
        for rate: Double in [16000, 24000, 44100, 48000, 88200, 96000, 176_400, 192_000] {
            let rig = LimiterRig(gain: 1.5, sampleRate: rate)
            let output = rig.play([2048]) { frame, _ in frame == 0 ? 0.5 : 0 }[0]
            let delay = output.firstIndex { $0 != 0 } ?? -1
            let milliseconds = Double(delay) * 1000 / rate
            note("limiter latency \(Int(rate)) Hz: \(delay) frames, \(String(format: "%.3f", milliseconds)) ms")
            check(abs(milliseconds - Double(BoostLimiter.lookaheadMilliseconds)) <= 501 / rate,
                  "limiter: latency at \(Int(rate)) Hz is the lookahead")
        }
    }

    private static func sine(_ frame: Int, amplitude: Float) -> Float {
        amplitude * Float(sin(2 * Double.pi * 440 * Double(frame) / 48000))
    }

    private static func peak(_ samples: ArraySlice<Float>) -> Float {
        samples.reduce(0) { max($0, abs($1)) }
    }

    private static func largestStep(_ samples: [Float]) -> Float {
        zip(samples, samples.dropFirst()).reduce(0) { max($0, abs($1.1 - $1.0)) }
    }
}

private final class LimiterRig {
    let renderer = MixRenderer()
    let layout: GraphLayout
    private let outputs: [Int]
    private var nextFrame = 0

    init(gain: Float, outputs: [Int] = [2], pair: [Int] = [0, 1], sampleRate: Double = 48000,
         limiter: Bool = true) {
        self.outputs = outputs
        layout = try! GraphLayout.resolve(
            taps: [TapFormat(key: .bundle("limiter"), channels: 2, sampleRate: sampleRate, isFloat32: true)],
            input: BufferLayout(bufferChannels: [2], isFloat32: true, sampleRate: sampleRate),
            output: BufferLayout(bufferChannels: outputs, isFloat32: true, sampleRate: sampleRate),
            stereoChannels: pair
        ).get()
        renderer.apply(layout, gains: [gain])
        renderer.configure(sampleRate: sampleRate, framesPerBuffer: 480)
        renderer.setLimiter(limiter)
    }

    func play(callbacks: Int, _ signal: (Int, Int) -> Float) -> [[Float]] {
        play(Array(repeating: 480, count: callbacks), signal)
    }

    func play(_ sizes: [Int], _ signal: (Int, Int) -> Float) -> [[Float]] {
        var rendered = [[Float]](repeating: [], count: layout.outputChannels.count)
        for frames in sizes {
            let input = SyntheticBuffers([2], frames: frames)
            let output = SyntheticBuffers(outputs, frames: frames, prefill: 9)
            input.fill(0) { signal(nextFrame + $0 / 2, $0 % 2) }
            renderer.render(input: input.list.unsafePointer, output: output.list.unsafeMutablePointer)
            for (index, channel) in layout.outputChannels.enumerated() {
                for frame in 0..<frames {
                    rendered[index].append(
                        output.sample(channel.buffer, frame * channel.stride + channel.offset))
                }
            }
            nextFrame += frames
        }
        return rendered
    }
}
