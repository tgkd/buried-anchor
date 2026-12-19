import Foundation

final class BoostLimiter {
    static let ceiling: Float = 0.944
    static let lookaheadMilliseconds = 5
    static let releaseSeconds = 0.16
    static let maxLookaheadFrames = 192_000 * lookaheadMilliseconds / 1000
    private static let maxWindow = maxLookaheadFrames + 1
    private static let defaultSampleRate: Double = 48_000

    private let laneCapacity: Int
    private let history: UnsafeMutablePointer<Float>
    private let laneSamples: UnsafeMutablePointer<UnsafeMutablePointer<Float>?>
    private let laneStride: UnsafeMutablePointer<Int>
    private var laneCount = 0
    private var envelope: GainEnvelope
    private var lookahead: Int
    private var position = 0
    private var blend = 0
    private var isFresh = true

    init(laneCapacity: Int) {
        self.laneCapacity = laneCapacity
        history = .allocate(capacity: laneCapacity * Self.maxWindow)
        history.initialize(repeating: 0, count: laneCapacity * Self.maxWindow)
        laneSamples = .allocate(capacity: laneCapacity)
        laneSamples.initialize(repeating: nil, count: laneCapacity)
        laneStride = .allocate(capacity: laneCapacity)
        laneStride.initialize(repeating: 1, count: laneCapacity)
        envelope = GainEnvelope(capacity: Self.maxWindow)
        lookahead = Self.lookaheadFrames(sampleRate: Self.defaultSampleRate)
        configure(sampleRate: Self.defaultSampleRate)
    }

    deinit {
        history.deallocate()
        laneSamples.deallocate()
        laneStride.deallocate()
        envelope.deallocate()
    }

    static func lookaheadFrames(sampleRate: Double) -> Int {
        let frames = (sampleRate * Double(lookaheadMilliseconds) / 1000).rounded()
        return Int(min(max(frames, 1), Double(maxLookaheadFrames)))
    }

    func configure(sampleRate: Double) {
        lookahead = Self.lookaheadFrames(sampleRate: sampleRate)
        envelope.configure(window: lookahead + 1, releaseFrames: sampleRate * Self.releaseSeconds)
        reset()
    }

    func reset() {
        history.update(repeating: 0, count: laneCapacity * Self.maxWindow)
        envelope.reset()
        laneCount = 0
        position = 0
        blend = 0
        isFresh = true
    }

    func beginBlock() {
        laneCount = 0
    }

    func addLane(_ samples: UnsafeMutablePointer<Float>, stride: Int) {
        guard laneCount < laneCapacity else { return }
        laneSamples[laneCount] = samples
        laneStride[laneCount] = stride
        laneCount += 1
    }

    func process(frames: Int, engaged: Bool) -> Bool {
        let window = lookahead + 1
        let lanes = laneCount
        var envelope = self.envelope
        var position = self.position
        var blend = isFresh && engaged ? lookahead : self.blend
        let altersOutput = engaged || blend > 0

        for frame in 0..<frames {
            var peak: Float = 0
            for lane in 0..<lanes {
                guard let samples = laneSamples[lane] else { continue }
                let sample = samples[frame * laneStride[lane]]
                let stored = sample.isFinite ? sample : 0
                history[lane * Self.maxWindow + position] = stored
                peak = max(peak, abs(stored))
            }
            let gain = envelope.advance(peak: peak)
            position = position + 1 == window ? 0 : position + 1

            if engaged {
                blend = min(blend + 1, lookahead)
            } else {
                blend = max(blend - 1, 0)
            }
            guard blend > 0 else { continue }

            let share = Float(blend) / Float(lookahead)
            for lane in 0..<lanes {
                guard let samples = laneSamples[lane] else { continue }
                let index = frame * laneStride[lane]
                let delayed = history[lane * Self.maxWindow + position] * gain
                let limited = min(max(delayed, -Self.ceiling), Self.ceiling)
                let direct = samples[index]
                samples[index] = blend == lookahead ? limited : direct + (limited - direct) * share
            }
        }

        self.envelope = envelope
        self.position = position
        self.blend = blend
        isFresh = false
        return altersOutput
    }
}

private struct GainEnvelope {
    private static let unity: Int64 = 1 << 30
    private static let settledDistance: Double = 16384

    private let minimumGain: UnsafeMutablePointer<Int64>
    private let minimumFrame: UnsafeMutablePointer<Int>
    private let averaged: UnsafeMutablePointer<Int64>
    private var window = 1
    private var releaseShare: Double = 1
    private var frame = 0
    private var minimumHead = 0
    private var minimumCount = 0
    private var averagedIndex = 0
    private var averagedSum = Self.unity
    private var released = Double(Self.unity)

    init(capacity: Int) {
        minimumGain = .allocate(capacity: capacity)
        minimumGain.initialize(repeating: Self.unity, count: capacity)
        minimumFrame = .allocate(capacity: capacity)
        minimumFrame.initialize(repeating: 0, count: capacity)
        averaged = .allocate(capacity: capacity)
        averaged.initialize(repeating: Self.unity, count: capacity)
    }

    func deallocate() {
        minimumGain.deallocate()
        minimumFrame.deallocate()
        averaged.deallocate()
    }

    mutating func configure(window: Int, releaseFrames: Double) {
        self.window = window
        releaseShare = 1 - exp(-1 / max(releaseFrames, 1))
    }

    mutating func reset() {
        frame = 0
        minimumHead = 0
        minimumCount = 0
        averagedIndex = 0
        averaged.update(repeating: Self.unity, count: window)
        averagedSum = Self.unity * Int64(window)
        released = Double(Self.unity)
    }

    mutating func advance(peak: Float) -> Float {
        let lowest = slidingMinimum(adding: Self.requiredGain(peak: peak))
        let unity = Double(Self.unity)
        let recovered = released + (unity - released) * releaseShare
        let settled = unity - recovered < Self.settledDistance ? unity : recovered
        released = min(Double(lowest), settled)

        let entering = Int64(released)
        averagedSum += entering - averaged[averagedIndex]
        averaged[averagedIndex] = entering
        averagedIndex = wrapped(averagedIndex + 1)
        return Float(Double(averagedSum) / Double(Self.unity * Int64(window)))
    }

    private static func requiredGain(peak: Float) -> Int64 {
        guard peak > BoostLimiter.ceiling else { return unity }
        return Int64(Double(BoostLimiter.ceiling) / Double(peak) * Double(unity))
    }

    private mutating func slidingMinimum(adding gain: Int64) -> Int64 {
        if minimumCount > 0, minimumFrame[minimumHead] <= frame - window {
            minimumHead = wrapped(minimumHead + 1)
            minimumCount -= 1
        }
        while minimumCount > 0, minimumGain[wrapped(minimumHead + minimumCount - 1)] >= gain {
            minimumCount -= 1
        }
        let tail = wrapped(minimumHead + minimumCount)
        minimumGain[tail] = gain
        minimumFrame[tail] = frame
        minimumCount += 1
        frame += 1
        return minimumGain[minimumHead]
    }

    private func wrapped(_ index: Int) -> Int {
        index >= window ? index - window : index
    }
}
