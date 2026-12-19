import CoreAudio
import Foundation

private final class ProgressRig {
    let hardware = FakeAudioHardware()
    private(set) var time: TimeInterval = 0
    private(set) lazy var core = AudioCoordinator(hardware: hardware, now: { [unowned self] in self.time })

    func play(_ gains: [(key: SourceID, gain: Float, member: AudioObjectID)]) {
        for source in gains { core.setGain(source.gain, key: source.key, members: [source.member]) }
        core.updateActivity(Set(gains.map(\.key)))
        core.tick()
    }

    func advance(_ seconds: TimeInterval, _ delivery: FakeAudioHardware.Delivery? = nil) {
        for _ in 0..<Int((seconds * 10).rounded()) { step(delivery) }
    }

    func step(_ delivery: FakeAudioHardware.Delivery? = nil) {
        time += 0.1
        if let delivery { hardware.deliver(delivery) }
        core.tick()
    }

    func switchOutput(_ output: OutputRoute) {
        hardware.output = output
        core.invalidate(reason: "default output changed")
        core.tick()
    }

    func target(_ key: SourceID) -> Float {
        core.renderer.gainTarget(slot: core.order.firstIndex(of: key) ?? -1)
    }

    func staysMuted(_ key: SourceID) -> Bool {
        let changes = hardware.events.filter { $0.hasPrefix("mute:\(key.raw):") }
        return core.taps[key]?.behavior == .muted && !changes.isEmpty
            && changes.allSatisfy { $0 == "mute:\(key.raw):muted" }
    }
}

enum ProgressChecks {
    private static let app = SourceID.bundle("test.a")
    private static let muted = SourceID.bundle("test.b")
    private static let other = SourceID.bundle("test.c")
    private static let speakers = OutputRoute(id: 1, uid: "output.one", name: "Speakers")
    private static let headphones = OutputRoute(id: 2, uid: "output.two", name: "Headphones")

    static func run(_ check: (Bool, String) -> Void, note: (String) -> Void) {
        checkRendererProgress(check)
        checkStallRestart(check)
        checkQuietGraphs(check)
        checkStallCap(check)
        checkObservationReset(check)
        checkGainHandoff(check)
        checkInterruptedHandoff(check)
        checkReductionsDuringHandoff(check)
    }

    private static func stallRig() -> ProgressRig {
        let rig = ProgressRig()
        rig.play([(app, 0.5, 11), (muted, 0, 12)])
        return rig
    }

    private static func confirmedRig() -> ProgressRig {
        let rig = ProgressRig()
        rig.play([(app, 0.4, 11), (other, 0.5, 13)])
        rig.advance(0.2, .audio(0.25))
        return rig
    }

    private static func checkRendererProgress(_ check: (Bool, String) -> Void) {
        let rig = stallRig()
        let renderer = rig.core.renderer
        let oldEpoch = renderer.epoch
        rig.hardware.deliver(.audio(0.25))
        check(renderer.progress == RenderProgress(epoch: oldEpoch, callbacks: 1, frames: 512),
              "delivered audio advances rendered frames")
        rig.hardware.deliver(.silence)
        check(renderer.progress == RenderProgress(epoch: oldEpoch, callbacks: 2, frames: 1024),
              "digital silence advances rendered frames")
        rig.hardware.deliver(.empty)
        check(renderer.progress == RenderProgress(epoch: oldEpoch, callbacks: 3, frames: 1024),
              "empty buffers count a callback without frames")

        rig.core.invalidate(reason: "format changed")
        rig.core.tick()
        let fresh = renderer.progress
        check(fresh.epoch != oldEpoch && fresh.callbacks == 0 && fresh.frames == 0,
              "a new graph starts a new epoch at zero")
        let input = SyntheticBuffers([2, 2], frames: 512, prefill: 0.5)
        let output = SyntheticBuffers([2], frames: 512, prefill: 0.5)
        renderer.render(input: input.list.unsafePointer, output: output.list.unsafeMutablePointer, epoch: oldEpoch)
        check(renderer.progress == fresh && (0..<1024).allSatisfy { output.sample(0, $0) == 0 },
              "a callback of an old graph writes silence and counts nothing")
        rig.core.shutdown()
    }

    private static func checkStallRestart(_ check: (Bool, String) -> Void) {
        let causes: [(name: String, delivery: FakeAudioHardware.Delivery?)] = [
            ("missing callbacks", nil), ("empty buffers", .empty)
        ]
        for cause in causes {
            let rig = stallRig()
            rig.advance(1.3, cause.delivery)
            check(rig.hardware.builds == 1, "\(cause.name) inside the stall window keep the graph")
            rig.advance(0.5, cause.delivery)
            check(rig.hardware.builds == 2 && rig.core.running && rig.core.lastError == nil,
                  "\(cause.name) for the stall window rebuild the graph once")
            check(rig.staysMuted(muted), "a stall rebuild after \(cause.name) never releases an explicit mute")
            rig.core.shutdown()
        }

        let rig = stallRig()
        rig.advance(1.8)
        rig.advance(1, .audio(0.25))
        check(rig.hardware.builds == 2 && rig.core.lastError == nil && rig.core.running,
              "audio after a stall rebuild recovers without another rebuild")
        rig.core.shutdown()

        let sparse = stallRig()
        for _ in 0..<3 {
            sparse.advance(1.8)
            sparse.advance(RenderMonitor.stallChainWindow + 1, .audio(0.25))
        }
        check(sparse.hardware.builds == 4 && sparse.core.running && sparse.core.lastError == nil,
              "stalls further apart than the chain window never abandon the graph")
        sparse.core.shutdown()
    }

    private static func checkQuietGraphs(_ check: (Bool, String) -> Void) {
        let silent = stallRig()
        silent.advance(5, .silence)
        check(silent.hardware.builds == 1 && silent.core.running, "digital silence is not a stall")
        silent.core.shutdown()

        let preroll = ProgressRig()
        preroll.core.setGain(0.5, key: app, members: [11])
        preroll.core.preRoll([app])
        preroll.core.tick()
        for _ in 0..<50 {
            preroll.core.preRoll([app])
            preroll.step()
        }
        check(preroll.hardware.builds == 1 && preroll.core.running, "pre-roll without playback is not a stall")
        preroll.advance(5)
        check(preroll.hardware.builds == 1 && !preroll.core.running && preroll.core.lastError == nil,
              "an idle source is not a stall")
        preroll.core.shutdown()

        let priming = ProgressRig()
        priming.play([(app, 0, 11)])
        let started = priming.core.priming
        priming.advance(5)
        check(started && priming.hardware.primingBuilds == 1 && priming.hardware.builds == 0
              && priming.core.lastError == nil, "a priming graph is not a stall")
        priming.core.shutdown()
    }

    private static func checkStallCap(_ check: (Bool, String) -> Void) {
        for recovery in ["gain change", "invalidation"] {
            let rig = stallRig()
            rig.advance(10)
            check(rig.hardware.builds == 3 && rig.core.lastError != nil && rig.core.retryAt == nil,
                  "a persistent stall stops after two rebuilds without a retry")
            check(rig.core.taps[app]?.behavior == .unmuted && rig.staysMuted(muted) && !rig.hardware.hasIO,
                  "an abandoned graph restores direct playback and keeps the explicit mute")
            let events = rig.hardware.events.count
            rig.advance(60)
            check(rig.hardware.events.count == events, "an abandoned graph makes no further HAL calls")
            if recovery == "gain change" {
                rig.core.setGain(0.6, key: app, members: [11])
            } else {
                rig.core.invalidate(reason: "wake")
            }
            rig.advance(0.5, .audio(0.25))
            check(rig.core.running && rig.core.lastError == nil && rig.hardware.builds == 4,
                  "a \(recovery) recovers an abandoned graph")
            rig.core.shutdown()
        }

        let flapping = stallRig()
        for _ in 0..<RenderMonitor.maxStallRestarts {
            let builds = flapping.hardware.builds
            for _ in 0..<30 where flapping.hardware.builds == builds { flapping.step() }
            flapping.advance(0.5, .audio(0.25))
        }
        check(flapping.hardware.builds == 1 + RenderMonitor.maxStallRestarts && flapping.core.lastError == nil,
              "a flapping graph is rebuilt up to the cap")
        flapping.advance(3)
        check(flapping.hardware.builds == 1 + RenderMonitor.maxStallRestarts
              && flapping.core.lastError != nil && flapping.core.retryAt == nil
              && flapping.core.taps[app]?.behavior == .unmuted && flapping.staysMuted(muted),
              "brief audio between stalls does not extend the cap")
        let flappingEvents = flapping.hardware.events.count
        flapping.advance(60)
        check(flapping.hardware.events.count == flappingEvents, "an abandoned flapping graph makes no further HAL calls")
        flapping.core.shutdown()

        let rig = stallRig()
        rig.advance(3.6)
        check(rig.hardware.builds == 3 && rig.core.lastError == nil, "the second stall rebuild is still running")
        rig.hardware.failure = "destroyIO"
        for _ in 0..<20 where rig.core.lastError == nil { rig.step() }
        check(rig.core.lastError != nil && rig.core.retryAt != nil && rig.hardware.hasIO
              && rig.core.taps[app]?.behavior == .muted && rig.staysMuted(muted),
              "a failed teardown of an abandoned graph keeps its guards and its retry")
        rig.core.shutdown()
    }

    private static func checkObservationReset(_ check: (Bool, String) -> Void) {
        let moved = stallRig()
        moved.advance(1)
        moved.switchOutput(headphones)
        moved.advance(1.3)
        check(moved.hardware.builds == 2, "a route change restarts the stall window")
        moved.advance(0.5)
        check(moved.hardware.builds == 3, "the graph on the new route is still supervised")
        moved.core.shutdown()

        let slept = stallRig()
        slept.advance(1)
        slept.core.systemWillSleep()
        slept.advance(1.3)
        check(slept.hardware.builds == 1, "sleep clears the stall observation")
        slept.core.shutdown()

        let restarted = stallRig()
        restarted.advance(3.6)
        restarted.hardware.resetService()
        restarted.core.serviceRestarted()
        restarted.play([(app, 0.5, 11), (muted, 0, 12)])
        let builds = restarted.hardware.builds
        restarted.advance(1.3)
        check(restarted.hardware.builds == builds, "a service restart clears the stall observation")
        restarted.advance(2.3)
        check(restarted.hardware.builds == builds + 2 && restarted.core.lastError == nil,
              "a service restart clears the stall count")
        restarted.core.shutdown()
    }

    private static func checkGainHandoff(_ check: (Bool, String) -> Void) {
        let boosted = ProgressRig()
        boosted.play([(app, 1.4, 11)])
        check(boosted.target(app) == 1 && boosted.core.snapshot().gains[app] == 1.4,
              "a boost starts at unity on an unconfirmed graph and reports the requested gain")
        boosted.step(.audio(0.25))
        check(boosted.target(app) == 1.4, "rendered frames on the default output release the boost")
        boosted.core.shutdown()

        let rig = confirmedRig()
        rig.core.setGain(0.45, key: app, members: [11])
        check(rig.target(app) == 0.45, "an increase on a confirmed graph applies at once")
        var targets: [Float] = []
        rig.switchOutput(headphones)
        targets.append(rig.target(app))
        for gain: Float in [0.6, 0.8] {
            rig.core.setGain(gain, key: app, members: [11])
            targets.append(rig.target(app))
            rig.step()
            targets.append(rig.target(app))
        }
        rig.switchOutput(speakers)
        targets.append(rig.target(app))
        rig.core.setGain(0.9, key: app, members: [11])
        rig.step()
        targets.append(rig.target(app))
        check(targets.allSatisfy { $0 == 0.45 }, "an increase waits through a switch to headphones and back")
        rig.step(.audio(0.25))
        check(rig.target(app) == 0.9 && rig.core.route?.uid == speakers.uid,
              "frames on the final route release only the latest request")
        rig.core.shutdown()

        let unnotified = confirmedRig()
        let builds = unnotified.hardware.builds
        unnotified.hardware.output = headphones
        unnotified.core.setGain(0.8, key: app, members: [11])
        check(unnotified.target(app) == 0.4 && unnotified.core.dirty,
              "an increase before the route notification waits and requests a reconcile")
        unnotified.step()
        check(unnotified.core.route?.uid == headphones.uid && unnotified.hardware.builds == builds + 1
              && unnotified.target(app) == 0.4, "the requested reconcile moves the graph at the old gain")
        unnotified.step(.silence)
        check(unnotified.target(app) == 0.8, "the waiting increase applies on the new route")
        unnotified.core.shutdown()
    }

    private static func checkInterruptedHandoff(_ check: (Bool, String) -> Void) {
        let returned = confirmedRig()
        returned.switchOutput(headphones)
        returned.core.setGain(0.8, key: app, members: [11])
        returned.hardware.output = speakers
        returned.step(.audio(0.25))
        check(returned.target(app) == 0.4 && returned.core.route?.uid == speakers.uid,
              "frames on a route that is no longer the default release nothing")
        returned.step(.audio(0.25))
        check(returned.target(app) == 0.8, "frames after the return to the default route release the increase")
        returned.core.shutdown()

        let failed = confirmedRig()
        failed.hardware.failure = "startIO"
        failed.switchOutput(headphones)
        failed.core.setGain(0.8, key: app, members: [11])
        check(failed.core.lastError != nil && !failed.core.running && failed.target(app) == 0.4,
              "a failed start on the new route releases nothing")
        failed.advance(1.2)
        check(failed.core.running && failed.core.lastError == nil && failed.target(app) == 0.4,
              "a successful retry still waits for frames")
        failed.step(.audio(0.25))
        check(failed.target(app) == 0.8, "frames after the retry release the latest gain")
        failed.core.shutdown()

        let late = confirmedRig()
        let oldEpoch = late.hardware.ioEpoch
        late.switchOutput(headphones)
        late.core.setGain(0.8, key: app, members: [11])
        late.hardware.deliver(.audio(0.25), epoch: oldEpoch)
        late.step()
        check(late.target(app) == 0.4 && late.core.renderer.progress.frames == 0,
              "a late callback of the old graph confirms nothing")
        late.step(.audio(0.25))
        check(late.target(app) == 0.8, "a callback of the current graph confirms it")
        late.core.shutdown()
    }

    private static func checkReductionsDuringHandoff(_ check: (Bool, String) -> Void) {
        let mutedRig = confirmedRig()
        mutedRig.switchOutput(headphones)
        mutedRig.core.setGain(0.8, key: app, members: [11])
        mutedRig.core.setGain(0, key: app, members: [11])
        check(mutedRig.target(app) == 0 && mutedRig.core.taps[app]?.behavior == .muted,
              "a mute during the handoff applies at once")
        mutedRig.advance(0.5, .audio(0.25))
        check(mutedRig.core.running && mutedRig.target(app) == 0 && mutedRig.core.taps[app]?.behavior == .muted,
              "confirmation keeps the mute")
        mutedRig.core.shutdown()

        let reduced = confirmedRig()
        reduced.switchOutput(headphones)
        reduced.core.setGain(0.8, key: app, members: [11])
        reduced.core.setGain(0.2, key: app, members: [11])
        check(reduced.target(app) == 0.2, "a reduction during the handoff applies at once")
        reduced.step(.audio(0.25))
        check(reduced.target(app) == 0.2, "confirmation does not restore a replaced increase")
        reduced.core.shutdown()
    }
}
