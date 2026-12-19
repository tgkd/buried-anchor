import CoreAudio
import Foundation

private protocol ControlSurface: AnyObject {
    func setGain(_ gain: Float, key: SourceID, members: [AudioObjectID], destination: OutputDestination)
    func syncMembers(_ members: [AudioObjectID], key: SourceID)
    func release(_ keys: [SourceID])
    func updateActivity(_ keys: Set<SourceID>)
    func preRoll(_ keys: Set<SourceID>)
    func invalidate(reason: String)
    func serviceRestarted()
    func tick()
    func shutdown()
    func snapshot() -> EngineSnapshot
    func diagnostics() -> [String]
}

extension AudioRouter: ControlSurface {}

extension AudioCoordinator: ControlSurface {
    fileprivate func setGain(_ gain: Float, key: SourceID, members: [AudioObjectID], destination: OutputDestination) {
        setGain(gain, key: key, members: members)
    }
}

private final class RoutingClock {
    var tenths = 0
    var time: TimeInterval { Double(tenths) / 10 }
}

private final class TraceSide {
    struct Operations: Equatable {
        var events: [String]
        var counters: [Int]
    }

    struct State: Equatable {
        var order: [SourceID]
        var gains: [SourceID: Float]
        var controls: [SourceID: SourceControlState]
        var active: Bool
        var outputName: String
        var error: String?
        var generation: Int
    }

    let hardware = FakeAudioHardware()
    let surface: ControlSurface
    private let clock: RoutingClock

    init(_ make: (FakeAudioHardware, @escaping () -> TimeInterval) -> ControlSurface) {
        let clock = RoutingClock()
        self.clock = clock
        surface = make(hardware, { clock.time })
    }

    var operations: Operations {
        Operations(events: hardware.events,
                   counters: [hardware.builds, hardware.primingBuilds, hardware.aggregateDestructions,
                              hardware.tapCreations, hardware.tapDestructions])
    }

    func state() -> State {
        let snapshot = surface.snapshot()
        return State(order: snapshot.order, gains: snapshot.gains, controls: snapshot.controls, active: snapshot.active,
                     outputName: snapshot.outputName, error: snapshot.error, generation: snapshot.generation)
    }

    func advance(_ tenths: Int) {
        for _ in 0..<tenths {
            clock.tenths += 1
            hardware.deliver()
            surface.tick()
        }
    }
}

private final class RouterBench {
    let hardware = FakeAudioHardware()
    let router: AudioRouter
    private let clock: RoutingClock

    init(connected: [OutputRoute]) {
        let clock = RoutingClock()
        self.clock = clock
        hardware.connectedOutputs = connected
        router = AudioRouter(hardware: hardware, now: { clock.time })
        router.setRouting(true)
    }

    var time: TimeInterval { clock.time }

    func advance(_ tenths: Int, delivering: Bool = true) {
        for _ in 0..<tenths {
            clock.tenths += 1
            if delivering {
                for output in Set(hardware.graphs.values.compactMap(\.output)) { hardware.deliver(to: output) }
            }
            router.tick()
        }
    }

    func events(after count: Int) -> [String] { Array(hardware.events.dropFirst(count)) }

    func everUnmuted(_ key: SourceID) -> Bool { hardware.events.contains("mute:\(key.raw):unmuted") }
}

enum RouterChecks {
    private static let a = SourceID.bundle("test.a")
    private static let b = SourceID.bundle("test.b")
    private static let speakers = OutputRoute(id: 1, uid: "output.one", name: "Test output")
    private static let usb = OutputRoute(id: 2, uid: "output.usb", name: "USB")
    private static let display = OutputRoute(id: 3, uid: "output.display", name: "Display")
    private static let toUSB = OutputDestination.device(uid: usb.uid)
    private static let missing = SourceControlState.unsupported("The chosen output is not connected; this app is muted")
    private static let unsupported = SourceControlState.unsupported("The chosen output is not supported; this app is muted")
    private static let failed = SourceControlState.failed("Audio could not be sent to the chosen output; this app is held muted")

    static func run(_ check: (Bool, String) -> Void, note: (String) -> Void) {
        checkRoutingOff(check, note: note)
        checkRoutingWithoutChoice(check)
        checkSeparateGraphs(check)
        checkUnity(check)
        checkHeldOutput(check)
        checkFailures(check)
        checkStall(check)
        checkFirstPreRoll(check)
        checkMoveOrder(check)
        checkDefaultFollowsChoice(check)
        checkSwitchOff(check)
        checkRestartAndShutdown(check)
        checkRendererSettings(check)
    }

    private static func trace(destination: OutputDestination) -> [(name: String, act: (TraceSide) -> Void)] {
        [
            ("start", { side in
                side.surface.invalidate(reason: "startup")
                side.surface.setGain(0.5, key: a, members: [11], destination: destination)
                side.surface.setGain(0, key: b, members: [12], destination: .systemDefault)
                side.surface.updateActivity([a])
                side.surface.preRoll([a])
                side.surface.tick()
            }),
            ("rendering", { $0.advance(20) }),
            ("lost member", { side in
                side.surface.syncMembers([], key: a)
                side.surface.updateActivity([])
                side.surface.tick()
                side.advance(5)
            }),
            ("returned member", { side in
                side.surface.syncMembers([13], key: a)
                side.surface.updateActivity([a])
                side.surface.tick()
                side.advance(5)
            }),
            ("default output change", { side in
                side.hardware.output = display
                side.surface.invalidate(reason: "default output changed")
                side.surface.tick()
                side.advance(5)
            }),
            ("failed build", { side in
                side.hardware.failure = "createAggregate"
                side.surface.invalidate(reason: "wake")
                side.surface.tick()
            }),
            ("retry", { $0.advance(15) }),
            ("unity", { side in
                side.surface.setGain(1, key: a, members: [13], destination: destination)
                side.surface.tick()
                side.advance(3)
            }),
            ("release", { side in
                side.surface.release([b])
                side.surface.tick()
            }),
            ("service restart", { side in
                side.hardware.resetService()
                side.surface.serviceRestarted()
                side.surface.tick()
            }),
            ("rediscovery", { side in
                side.surface.setGain(0.5, key: a, members: [21], destination: destination)
                side.surface.updateActivity([a])
                side.surface.tick()
                side.advance(5)
            }),
            ("shutdown", { $0.surface.shutdown() }),
        ]
    }

    private static func checkRoutingOff(_ check: (Bool, String) -> Void, note: (String) -> Void) {
        let bare = TraceSide { AudioCoordinator(hardware: $0, now: $1) }
        let routed = TraceSide { AudioRouter(hardware: $0, now: $1) }
        var errors: [String: Bool] = [:]
        var listsDevices = false
        for (name, act) in trace(destination: toUSB) {
            act(bare)
            act(routed)
            let state = bare.state()
            errors[name] = state.error != nil
            listsDevices = listsDevices || !routed.surface.snapshot().devices.isEmpty
            check(bare.operations == routed.operations && state == routed.state()
                  && bare.surface.diagnostics() == routed.surface.diagnostics(),
                  "routing off: \(name) equals a bare coordinator")
        }
        note("routing off: compared \(bare.hardware.events.count) HAL operations")
        check(errors["failed build"] == true && errors["retry"] == false && routed.hardware.outputListReads == 0 && !listsDevices,
              "routing off: the trace fails and recovers, and never reads the device list")
    }

    private static func checkRoutingWithoutChoice(_ check: (Bool, String) -> Void) {
        let bare = TraceSide { AudioCoordinator(hardware: $0, now: $1) }
        let routed = TraceSide {
            let router = AudioRouter(hardware: $0, now: $1)
            router.setRouting(true)
            return router
        }
        for (_, act) in trace(destination: .systemDefault) {
            act(bare)
            act(routed)
        }
        check(bare.operations == routed.operations && routed.hardware.outputListReads > 0,
              "routing on without a chosen device makes the HAL operations of a bare coordinator")
    }

    private static func checkSeparateGraphs(_ check: (Bool, String) -> Void) {
        let bench = RouterBench(connected: [usb])
        let hardware = bench.hardware
        bench.router.setGain(0.5, key: a, members: [11], destination: toUSB)
        bench.router.setGain(0.5, key: b, members: [12], destination: .systemDefault)
        bench.router.updateActivity([a, b])
        bench.router.tick()
        bench.advance(5)
        let routedTap = bench.router.coordinator(for: usb.uid)?.taps[a]
        let sharedTap = bench.router.primary.taps[b]
        check(hardware.graphs.count == 2 && hardware.taps.count == 2 && routedTap != nil && sharedTap != nil
              && hardware.outputGraph(on: usb.uid)?.taps == Set([routedTap?.id].compactMap { $0 })
              && hardware.outputGraph(on: speakers.uid)?.taps == Set([sharedTap?.id].compactMap { $0 }),
              "each output device has one graph with only its own tap")
        check(routedTap?.route == speakers.uid, "a routed app is captured on the system default output")
        let before = hardware.events.count
        bench.router.setGain(0.7, key: a, members: [11], destination: toUSB)
        bench.advance(3)
        check(hardware.events.count == before && bench.router.snapshot().gains[a] == 0.7,
              "a gain change on one output makes no HAL operation")
        let shared = hardware.graphs.first { $0.value.output == speakers.uid }?.key
        bench.router.setGain(0, key: a, members: [11], destination: toUSB)
        bench.advance(3)
        check(hardware.outputGraph(on: usb.uid) == nil && hardware.outputGraph(on: speakers.uid) != nil
              && hardware.graphs.count == 1 && hardware.graphs.first?.key == shared
              && bench.router.snapshot().controls == [a: .muted, b: .rendering],
              "muting the routed app releases its output and leaves the other graph alone")
        bench.router.shutdown()
    }

    private static func checkUnity(_ check: (Bool, String) -> Void) {
        let bench = RouterBench(connected: [usb])
        bench.router.setGain(1, key: a, members: [11], destination: toUSB)
        bench.router.setGain(1, key: b, members: [12], destination: .systemDefault)
        bench.router.updateActivity([a, b])
        bench.router.tick()
        bench.advance(3)
        let rendered = bench.hardware.deliver(.audio(0.25), to: usb.uid)
        let unchanged = rendered.map { output in (0..<1024).allSatisfy { output.sample(0, $0) == 0.25 } } ?? false
        check(unchanged && bench.router.snapshot().controls[a] == .rendering, "a routed app at 100% renders at unity")
        check(bench.hardware.taps.values.map(\.key) == [a], "a system-default app at 100% has no tap")
        bench.router.shutdown()
    }

    private static func checkHeldOutput(_ check: (Bool, String) -> Void) {
        let bench = RouterBench(connected: [])
        let hardware = bench.hardware
        bench.router.setGain(0.5, key: a, members: [11], destination: toUSB)
        bench.router.updateActivity([a])
        bench.router.tick()
        func isHeld(_ notice: SourceControlState) -> Bool {
            let snapshot = bench.router.snapshot()
            return hardware.taps.values.map(\.behavior) == [.muted] && hardware.graphs.values.allSatisfy { $0.output == nil }
                && snapshot.gains[a] == 0.5 && snapshot.controls[a] == notice
        }
        check(isHeld(missing) && hardware.builds == 0, "an app whose chosen output is missing is held muted")

        func replug(_ outputs: [OutputRoute]) {
            hardware.connectedOutputs = outputs
            bench.router.devicesChanged()
            bench.advance(3)
        }
        replug([usb])
        check(hardware.outputGraph(on: usb.uid) != nil && hardware.tapCreations == 1
              && bench.router.snapshot().controls[a] == .rendering, "the chosen output returns and the same tap renders on it")
        replug([])
        check(isHeld(missing) && hardware.tapCreations == 1, "an app whose output disappears while it renders is held muted")
        hardware.unsupportedOutputs = [usb.uid]
        replug([usb])
        check(isHeld(unsupported), "an app whose chosen output is not supported is held muted")
        check(!bench.everUnmuted(a), "a held app never plays on the system default output")
        bench.router.shutdown()
    }

    private static func checkFailures(_ check: (Bool, String) -> Void) {
        for operation in ["outputRoute", "createAggregate"] {
            let bench = RouterBench(connected: [usb])
            bench.hardware.failure = operation
            bench.router.setGain(0.5, key: a, members: [11], destination: toUSB)
            bench.router.updateActivity([a])
            bench.router.tick()
            let sink = bench.router.coordinator(for: usb.uid)
            let snapshot = bench.router.snapshot()
            check(snapshot.controls[a] == failed && snapshot.error != nil && sink?.retryAt != nil
                  && sink?.taps[a]?.behavior == .muted, "\(operation) failure on a chosen output holds the app muted")
            bench.advance(12)
            check(bench.hardware.outputGraph(on: usb.uid) != nil && bench.router.snapshot().error == nil
                  && !bench.everUnmuted(a), "\(operation) failure on a chosen output recovers on retry without direct playback")
            bench.router.shutdown()
        }
    }

    private static func checkStall(_ check: (Bool, String) -> Void) {
        let bench = RouterBench(connected: [usb])
        bench.router.setGain(0.5, key: a, members: [11], destination: toUSB)
        bench.router.updateActivity([a])
        bench.router.tick()
        func delayAfterAbandon() -> Int? {
            for _ in 0..<100 where bench.router.snapshot().error == nil { bench.advance(1, delivering: false) }
            let delay = bench.router.coordinator(for: usb.uid)?.retryAt.map { Int(($0 - bench.time).rounded()) }
            for _ in 0..<100 where bench.router.snapshot().error != nil { bench.advance(1, delivering: false) }
            return delay
        }
        var delays: [Int?] = []
        for _ in 0..<3 {
            delays.append(delayAfterAbandon())
            bench.advance(5)
        }
        check(delays == [1, 2, 5], "a chosen output that stalls again after brief audio is retried more and more slowly")
        bench.advance(1200)
        check(delayAfterAbandon() == 1, "a stall long after the previous abandon starts at the first retry delay")
        bench.advance(10)
        check(bench.router.snapshot().controls[a] == .rendering && !bench.everUnmuted(a),
              "a stalled chosen output recovers without direct playback")
        bench.router.shutdown()
    }

    private static func checkFirstPreRoll(_ check: (Bool, String) -> Void) {
        let bench = RouterBench(connected: [usb])
        bench.router.preRoll([a])
        bench.router.setGain(0.5, key: a, members: [11], destination: toUSB)
        bench.router.tick()
        let tap = bench.router.coordinator(for: usb.uid)?.taps[a]?.id
        check(tap.map { bench.hardware.outputGraph(on: usb.uid)?.taps == [$0] } ?? false,
              "the pre-roll of a new app starts its chosen output before playback")
        bench.router.shutdown()
    }

    private static func checkMoveOrder(_ check: (Bool, String) -> Void) {
        let moves: [(name: String, from: OutputDestination, to: OutputDestination)] = [
            ("system default to a device", .systemDefault, toUSB),
            ("a device to the system default", toUSB, .systemDefault),
            ("one device to another", toUSB, .device(uid: display.uid)),
        ]
        for (name, from, to) in moves {
            for gain: Float in [0.5, 0] {
                let bench = RouterBench(connected: [usb, display])
                bench.router.setGain(gain, key: a, members: [11], destination: from)
                bench.router.updateActivity([a])
                bench.router.tick()
                bench.advance(3)
                let before = bench.hardware.events.count
                bench.router.setGain(gain, key: a, members: [11], destination: to)
                bench.router.tick()
                let events = bench.events(after: before)
                let created = events.firstIndex(of: "createTap") ?? .max
                let started = events.firstIndex(of: "startIO") ?? .max
                let unmuted = events.firstIndex(of: "mute:test.a:unmuted") ?? -1
                check(created < started && started < unmuted && bench.hardware.taps.count == 1,
                      "moving from \(name) at \(Int(gain * 100))% starts the new graph before the old tap opens")
                bench.router.shutdown()
            }
        }

        let silent = RouterBench(connected: [usb])
        silent.router.setGain(0.5, key: a, members: [11], destination: .systemDefault)
        silent.router.tick()
        silent.router.setGain(0.5, key: a, members: [11], destination: toUSB)
        silent.advance(3)
        check(silent.hardware.builds == 0 && silent.router.coordinator(for: usb.uid)?.taps[a] != nil,
              "moving a silent app does not start the chosen output")
        silent.router.shutdown()
    }

    private static func checkDefaultFollowsChoice(_ check: (Bool, String) -> Void) {
        let bench = RouterBench(connected: [speakers, usb])
        let hardware = bench.hardware
        bench.router.setGain(0.5, key: a, members: [11], destination: toUSB)
        bench.router.updateActivity([a])
        bench.router.tick()
        bench.advance(3)
        hardware.output = usb
        bench.router.tick()
        check(bench.router.coordinators.count == 1 && bench.router.primary.taps[a]?.route == usb.uid
              && hardware.taps.count == 1 && hardware.graphs.count == 1 && hardware.outputGraph(on: usb.uid) != nil,
              "a chosen output that becomes the system default uses the shared graph")
        bench.router.setGain(1, key: a, members: [11], destination: toUSB)
        bench.advance(3)
        check(hardware.taps.isEmpty && bench.router.snapshot().controls[a] == .held,
              "an app at 100% on the chosen system default needs no tap and shows no warning")
        hardware.output = speakers
        bench.router.tick()
        check(bench.router.coordinator(for: usb.uid)?.taps[a]?.route == speakers.uid && hardware.outputGraph(on: usb.uid) != nil
              && bench.router.primary.requests.isEmpty, "the app keeps its chosen output when the system default moves away")
        bench.router.shutdown()
    }

    private static func checkSwitchOff(_ check: (Bool, String) -> Void) {
        let bench = RouterBench(connected: [usb])
        bench.router.setGain(1, key: a, members: [11], destination: toUSB)
        bench.router.setGain(0, key: b, members: [12], destination: toUSB)
        bench.router.updateActivity([a])
        bench.router.tick()
        bench.advance(3)
        bench.router.setRouting(false)
        bench.advance(3)
        let snapshot = bench.router.snapshot()
        check(snapshot.gains == [a: 1, b: 0] && snapshot.controls == [a: .bypassed, b: .muted]
              && bench.hardware.taps.values.map(\.key) == [b], "switching per-app output off returns every app to the shared graph")
        check(bench.router.coordinators.count == 1 && snapshot.devices.isEmpty,
              "switching per-app output off leaves no device graph and no device list")
        bench.router.shutdown()
    }

    private static func checkRestartAndShutdown(_ check: (Bool, String) -> Void) {
        let bench = RouterBench(connected: [usb])
        func play() {
            bench.router.setGain(0.5, key: a, members: [11], destination: toUSB)
            bench.router.setGain(0.5, key: b, members: [12], destination: .systemDefault)
            bench.router.updateActivity([a, b])
            bench.router.tick()
        }
        play()
        let revision = bench.router.revision
        bench.hardware.resetService()
        let before = bench.hardware.events.count
        bench.router.serviceRestarted()
        bench.router.tick()
        let stale: Set<String> = ["stopIO", "destroyIO", "destroyAggregate", "destroyTap", "updateTap"]
        check(bench.router.generation == 1 && bench.router.coordinators.count == 1 && bench.router.revision > revision
              && stale.isDisjoint(with: bench.events(after: before)), "a service restart discards every graph without touching old objects")
        play()
        let playing = bench.hardware.graphs.count == 2 && bench.hardware.taps.count == 2
        bench.router.shutdown()
        check(playing && bench.hardware.taps.isEmpty && bench.hardware.graphs.isEmpty, "shutdown removes the graphs of every output")
    }

    private static func checkRendererSettings(_ check: (Bool, String) -> Void) {
        func peak(_ configure: (AudioRouter) -> Void) -> Float {
            let bench = RouterBench(connected: [usb])
            configure(bench.router)
            bench.router.setGain(1.5, key: a, members: [11], destination: toUSB)
            bench.router.updateActivity([a])
            bench.router.tick()
            bench.advance(50)
            let rendered = bench.hardware.deliver(.audio(0.7), frames: 4096, to: usb.uid)
            bench.router.shutdown()
            return rendered?.sample(0, 8191) ?? 0
        }
        let plain = peak { _ in }
        let shaped = peak { $0.setSoftClip(true) }
        let limited = peak { $0.setLimiter(true) }
        check(plain > 0.9999 && shaped > 0.9 && shaped < 0.999 && limited > 0.9 && limited <= BoostLimiter.ceiling,
              "a new output graph takes the current saturation and limiter settings")
    }
}
