import CoreAudio
import Foundation

enum RetireChecks {
    private static let a = SourceID.bundle("test.a")
    private static let b = SourceID.bundle("test.b")

    private final class Clock { var tenths = 0 }

    private struct Counts: Equatable, CustomStringConvertible {
        var aggregatesCreated: Int
        var aggregatesDestroyed: Int
        var tapsCreated: Int
        var tapsDestroyed: Int

        var description: String {
            "aggregates +\(aggregatesCreated) -\(aggregatesDestroyed), taps +\(tapsCreated) -\(tapsDestroyed)"
        }
        func fewerTaps(than other: Counts) -> Bool {
            tapsCreated < other.tapsCreated && tapsDestroyed < other.tapsDestroyed
        }
        func fewerAggregates(than other: Counts) -> Bool {
            aggregatesCreated < other.aggregatesCreated && aggregatesDestroyed < other.aggregatesDestroyed
        }
        func noMoreAggregates(than other: Counts) -> Bool {
            aggregatesCreated <= other.aggregatesCreated && aggregatesDestroyed <= other.aggregatesDestroyed
        }
    }

    private struct Outcome: Equatable {
        var members: [AudioObjectID]?
        var requested: [AudioObjectID]?
        var behavior: CATapMuteBehavior?
        var control: SourceControlState?
        var running: Bool
        var failed: Bool
    }

    private final class Bench {
        let hardware = FakeAudioHardware()
        let core: AudioCoordinator
        private let clock = Clock()

        init(_ churn: ChurnPolicy = .standard) {
            let clock = self.clock
            core = AudioCoordinator(hardware: hardware, churn: churn, now: { Double(clock.tenths) / 10 })
        }

        var counts: Counts {
            Counts(aggregatesCreated: hardware.builds + hardware.primingBuilds,
                   aggregatesDestroyed: hardware.aggregateDestructions,
                   tapsCreated: hardware.tapCreations, tapsDestroyed: hardware.tapDestructions)
        }

        var outcome: Outcome {
            Outcome(members: core.taps[a]?.members, requested: core.requests[a]?.members,
                    behavior: core.taps[a]?.behavior, control: core.controls[a],
                    running: core.running, failed: core.lastError != nil)
        }

        func advance(to tenths: Int, each: () -> Void = {}) {
            while clock.tenths < tenths {
                clock.tenths += 1
                hardware.deliver()
                core.tick()
                each()
            }
        }

        func advance(by tenths: Int) { advance(to: clock.tenths + tenths) }

        func start(_ gain: Float, members: [AudioObjectID] = [11], playing: Set<SourceID> = [a]) {
            core.setGain(gain, key: a, members: members)
            core.updateActivity(playing)
            core.tick()
        }

        func lose(_ key: SourceID = a, playing: Set<SourceID> = []) {
            core.syncMembers([], key: key)
            core.updateActivity(playing)
            core.tick()
        }

        func sync(_ members: [AudioObjectID], playing: Set<SourceID> = [a]) {
            core.syncMembers(members, key: a)
            core.updateActivity(playing)
            core.tick()
        }
    }

    static func run(_ check: (Bool, String) -> Void, note: (String) -> Void) {
        checkTraces(check, note: note)
        checkGrace(check)
        checkEarlyEnds(check)
        checkDeadReturns(check)
        checkMutedRetirement(check)
        checkGuardedReturn(check)
        checkPrimingRetry(check)
        checkPrune(check)
        checkRefusals(check)
        checkLiveAttach(check)
    }

    private static func trace(_ churn: ChurnPolicy, gain: Float, companion: Bool) -> Counts {
        let bench = Bench(churn)
        let others: Set<SourceID> = companion ? [b] : []
        if companion { bench.core.setGain(0.5, key: b, members: [50]) }
        for cycle in 0..<6 {
            let member = AudioObjectID(11 + cycle)
            if cycle == 0 {
                bench.start(gain, members: [member], playing: others.union([a]))
            } else {
                bench.sync([member], playing: others.union([a]))
            }
            bench.advance(by: 4)
            bench.lose(playing: others)
            bench.advance(by: 3)
        }
        bench.advance(by: 50)
        let counts = bench.counts
        bench.core.shutdown()
        return counts
    }

    private static func checkTraces(_ check: (Bool, String) -> Void, note: (String) -> Void) {
        let traces: [(name: String, gain: Float, companion: Bool)] = [
            ("one app at 30%", 0.3, false), ("two apps", 0.3, true), ("one app at 0%", 0, false),
        ]
        for (name, gain, companion) in traces {
            let baseline = trace(.rebuildAlways, gain: gain, companion: companion)
            let standard = trace(.standard, gain: gain, companion: companion)
            let live = trace(.liveAttach, gain: gain, companion: companion)
            note("churn \(name): rebuildAlways \(baseline) | standard \(standard) | liveAttach \(live)")
            check(standard.fewerTaps(than: baseline) && live.fewerTaps(than: baseline),
                  "\(name): a kept tap saves tap creations and destructions")
            check(standard.noMoreAggregates(than: baseline), "\(name): keeping the tap never costs aggregates")
            if companion {
                check(standard.fewerAggregates(than: baseline), "\(name): a cycle rebuilds the shared graph once, not twice")
            }
            if gain == 0 {
                check(live.noMoreAggregates(than: baseline), "\(name): live attach never costs aggregates")
            } else {
                check(live.fewerAggregates(than: baseline), "\(name): live attach saves aggregates")
            }
        }
    }

    private static func checkGrace(_ check: (Bool, String) -> Void) {
        let bench = Bench()
        bench.start(0.3)
        let tap = bench.core.taps[a]?.id
        bench.lose()
        check(bench.core.running && bench.core.taps[a]?.id == tap && bench.core.taps[a]?.members == []
              && bench.core.controls[a] == .held, "an app that lost its objects keeps an empty tap")
        bench.advance(to: 14)
        check(bench.core.running, "the idle rule holds the output graph until its deadline")
        bench.advance(to: 15)
        check(!bench.core.running && bench.hardware.aggregate == nil && bench.core.taps[a]?.id == tap,
              "the idle rule releases the output graph while the tap is retired")
        bench.advance(to: 29)
        check(bench.core.taps[a]?.id == tap, "a retired tap lives for the whole grace")
        bench.advance(to: 30)
        check(bench.hardware.taps.isEmpty && bench.core.taps.isEmpty && bench.core.controls[a] == .waiting,
              "a retired tap is destroyed when its grace ends")
        bench.core.shutdown()
    }

    private static func checkEarlyEnds(_ check: (Bool, String) -> Void) {
        let endings: [(name: String, end: (Bench) -> Void)] = [
            ("release", { $0.core.release([a]) }),
            ("unity gain", { $0.core.setGain(1, key: a, members: []) }),
            ("a default output change", {
                $0.hardware.output = OutputRoute(id: 2, uid: "output.two", name: "Second")
                $0.core.invalidate(reason: "default output changed")
            }),
            ("reassignment of its object", { $0.core.setGain(0.5, key: b, members: [11]) }),
            ("shutdown", { $0.core.shutdown() }),
        ]
        for (name, end) in endings {
            for gain: Float in [0, 0.3] {
                let bench = Bench()
                bench.start(gain)
                bench.lose()
                bench.advance(to: 5)
                let retained = bench.core.taps[a]?.id
                end(bench)
                bench.core.tick()
                check(retained != nil && bench.core.taps[a] == nil
                      && !bench.hardware.taps.values.contains { $0.key == a } && bench.core.lastError == nil,
                      "\(name) removes a retired tap at \(Int(gain * 100))% at once")
                bench.core.shutdown()
            }
        }

        let bench = Bench()
        bench.start(0.3)
        bench.core.setGain(0.5, key: b, members: [11, 12])
        bench.lose()
        check(bench.core.taps[a] == nil && bench.core.taps[b]?.members == [11, 12],
              "a tap whose object already belongs to another app is not retired")
        bench.core.shutdown()
    }

    private static func checkDeadReturns(_ check: (Bool, String) -> Void) {
        for (name, churn) in [("standard", ChurnPolicy.standard), ("live attach", .liveAttach)] {
            for gain: Float in [0, 0.3] {
                let label = "\(name) at \(Int(gain * 100))%"
                let bench = Bench(churn)
                bench.start(gain)
                bench.lose()
                bench.advance(to: 20)
                let before = bench.counts
                bench.hardware.deadMembers = [12]
                bench.sync([12])
                var idle = !bench.hardware.hasIO
                bench.advance(to: 49) { idle = idle && !bench.hardware.hasIO }
                check(idle && bench.counts == before && bench.core.taps[a]?.members == [],
                      "\(label): a member that returns dead starts no IO and renews the grace")
                bench.advance(to: 50)
                check(bench.core.taps[a] == nil && bench.core.controls[a] == .waiting,
                      "\(label): the renewed grace also ends")
                bench.core.shutdown()
            }
        }
    }

    private static func checkMutedRetirement(_ check: (Bool, String) -> Void) {
        let bench = Bench()
        bench.start(0)
        let primed = bench.core.priming
        let before = bench.hardware.events.count
        bench.lose(playing: [a])
        let builds = bench.hardware.primingBuilds
        var idle = !bench.core.priming && !bench.hardware.hasIO
        bench.advance(to: 28) {
            bench.core.invalidate()
            bench.core.preRoll([a])
            bench.core.updateActivity([a])
            bench.core.tick()
            idle = idle && !bench.hardware.hasIO
        }
        check(primed && idle && bench.hardware.primingBuilds == builds && bench.hardware.builds == 0
              && bench.core.controls[a] == .muted, "a retired muted tap neither keeps nor starts IO")
        bench.sync([12])
        let events = bench.hardware.events.dropFirst(before)
        check(bench.core.priming && bench.core.taps[a]?.members == [12] && bench.core.taps[a]?.behavior == .muted
              && bench.hardware.tapCreations == 1, "a member that returns to a muted tap primes the kept tap")
        check(!events.contains("mute:test.a:unmuted") && !events.contains("mute:test.a:mutedWhenTapped"),
              "an explicit mute holds through retirement and return")
        bench.core.shutdown()
    }

    private static func checkGuardedReturn(_ check: (Bool, String) -> Void) {
        let bench = Bench()
        bench.start(0.3)
        bench.lose()
        bench.advance(to: 3)
        let builds = bench.hardware.builds
        let before = bench.hardware.events.count
        bench.sync([12])
        let events = Array(bench.hardware.events.dropFirst(before))
        let guardIndex = events.firstIndex(of: "mute:test.a:muted")
        let stopIndex = events.firstIndex(of: "stopIO")
        check(guardIndex != nil && stopIndex != nil && guardIndex! < stopIndex!
              && bench.hardware.builds == builds + 1, "a returning member rebuilds the graph behind the mute guard")
        check(bench.hardware.tapCreations == 1 && bench.core.running && bench.core.controls[a] == .rendering
              && bench.core.taps[a]?.members == [12], "a returning member renders through the kept tap")
        bench.core.shutdown()
    }

    private static func checkPrimingRetry(_ check: (Bool, String) -> Void) {
        let bench = Bench()
        bench.start(0)
        bench.lose()
        bench.advance(to: 5)
        bench.hardware.failure = "startIO"
        bench.hardware.failuresLeft = 4
        bench.sync([12])
        let failed = bench.core.lastError != nil
        bench.advance(to: 36)
        check(failed && bench.core.lastError == nil && bench.core.priming && bench.core.taps[a]?.members == [12],
              "a returned muted member is primed on retry after its first pre-roll expired")
        bench.core.shutdown()
    }

    private static func checkPrune(_ check: (Bool, String) -> Void) {
        for gain: Float in [0, 0.3] {
            let bench = Bench()
            bench.start(gain, members: [11, 13])
            bench.advance(to: gain == 0 ? 20 : 5)
            let before = bench.counts
            let running = bench.core.running
            bench.sync([11])
            bench.advance(by: 5)
            check(bench.counts == before && bench.core.running == running && !bench.core.priming
                  && bench.core.taps[a]?.members == [11], "losing one of two members at \(Int(gain * 100))% leaves the graph alone")
            bench.core.shutdown()
        }
    }

    private static func checkRefusals(_ check: (Bool, String) -> Void) {
        func outcome(_ churn: ChurnPolicy, from: [AudioObjectID], to: [AudioObjectID],
                     _ inject: (FakeAudioHardware, AudioObjectID) -> Void) -> Outcome {
            let bench = Bench(churn)
            bench.start(0.3, members: from)
            bench.advance(to: 5)
            inject(bench.hardware, to.last!)
            bench.sync(to)
            bench.advance(to: 100)
            let outcome = bench.outcome
            bench.core.shutdown()
            return outcome
        }
        let injections: [(name: String, inject: (FakeAudioHardware, AudioObjectID) -> Void)] = [
            ("a refused process", { hardware, member in hardware.rejectedMembers = [member] }),
            ("one failed update", { hardware, _ in hardware.failure = "updateTap" }),
            ("repeated failed updates", { hardware, _ in hardware.failure = "updateTap"; hardware.failuresLeft = 3 }),
        ]
        for (name, inject) in injections {
            check(outcome(.standard, from: [11, 13], to: [11], inject)
                  == outcome(.rebuildAlways, from: [11, 13], to: [11], inject),
                  "\(name) during an in-place prune ends like the full reconcile")
            check(outcome(.liveAttach, from: [11], to: [11, 12], inject)
                  == outcome(.rebuildAlways, from: [11], to: [11, 12], inject),
                  "\(name) during a live attach ends like the full reconcile")
        }
    }

    private static func checkLiveAttach(_ check: (Bool, String) -> Void) {
        do {
            let bench = Bench(.liveAttach)
            bench.start(0.3)
            bench.lose()
            bench.advance(to: 5)
            let before = bench.counts
            bench.sync([12], playing: [])
            check(bench.counts == before && bench.core.running && bench.core.controls[a] == .rendering
                  && bench.core.taps[a]?.members == [12], "live attach joins a running graph without a rebuild")
            bench.advance(to: 19)
            check(bench.counts == before && bench.core.running, "a live attach keeps output IO for its pre-roll")
            bench.advance(to: 20)
            check(!bench.core.running && bench.core.taps[a]?.members == [12], "the live attach pre-roll expires")
            bench.core.shutdown()
        }

        do {
            let bench = Bench(.liveAttach)
            bench.core.setGain(0, key: b, members: [50])
            bench.start(0, playing: [])
            bench.lose()
            bench.advance(to: 5)
            let before = bench.counts
            bench.core.preRoll([a])
            bench.sync([12], playing: [])
            bench.advance(to: 19)
            check(bench.counts == before && bench.core.priming && bench.core.taps[a]?.members == [12]
                  && bench.core.taps[a]?.behavior == .muted, "live attach joins a priming graph and holds it for its pre-roll")
            bench.advance(to: 20)
            check(!bench.core.priming && !bench.hardware.hasIO, "the priming graph ends after the attach pre-roll")
            let builds = bench.hardware.primingBuilds
            bench.sync([12, 13], playing: [])
            check(bench.core.priming && bench.hardware.primingBuilds == builds + 1
                  && bench.hardware.tapCreations == 2, "live attach without a live graph goes through reconcile")
            bench.core.shutdown()
        }
    }
}
