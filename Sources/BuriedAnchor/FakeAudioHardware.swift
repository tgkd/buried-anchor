import CoreAudio
import Foundation

final class FakeAudioHardware: AudioHardwareBackend {
    enum Delivery {
        case audio(Float)
        case silence
        case empty
    }

    struct Graph {
        let output: String?
        let taps: Set<AudioObjectID>
        var hasIO = false
        var isStarted = false
        var rendersOutput = false
        var renderer: MixRenderer?
        var epoch: UInt64 = 0
    }

    var failure: String?
    var failuresLeft = 1
    var skipFailures = 0
    var events: [String] = []
    var taps: [AudioObjectID: ManagedTap] = [:]
    var routes: [AudioObjectID: [AudioObjectID]] = [:]
    var deadMembers: Set<AudioObjectID> = []
    var rejectedMembers: Set<AudioObjectID> = []
    var output = OutputRoute(id: 1, uid: "output.one", name: "Test output")
    var unavailableOutputs: Set<String> = []
    var unknownOutputAvailability = false
    var connectedOutputs: [OutputRoute] = []
    var unsupportedOutputs: Set<String> = []
    private(set) var outputListReads = 0
    private(set) var graphs: [AudioObjectID: Graph] = [:]
    var aggregate: AudioObjectID? { graphs.keys.max() }
    var hasIO: Bool { graphs.values.contains(where: \.hasIO) }
    var builds = 0
    var primingBuilds = 0
    var aggregateDestructions = 0
    var tapCreations = 0
    var tapDestructions = 0
    private(set) var renderer: MixRenderer?
    private(set) var ioEpoch: UInt64 = 0
    private(set) var rendersOutput = false
    private var layoutTaps = 0
    private var nextID: AudioObjectID = 1000

    private func hit(_ operation: String) throws {
        events.append(operation)
        if failure == operation && failuresLeft > 0 {
            if skipFailures > 0 { skipFailures -= 1; return }
            failuresLeft -= 1
            throw AudioFailure(message: "Injected \(operation) failure")
        }
    }
    func defaultOutput() throws -> OutputRoute {
        try hit("defaultOutput")
        return output
    }
    func defaultOutputUID() -> String? { output.uid }
    private var presentOutputs: [OutputRoute] {
        [output] + connectedOutputs.filter { $0.uid != output.uid }
    }
    func availableOutputs() -> [OutputDevice] {
        outputListReads += 1
        return presentOutputs.map {
            OutputDevice(uid: $0.uid, name: $0.name, isSupported: !unsupportedOutputs.contains($0.uid))
        }
    }
    func outputRoute(uid: String) throws -> OutputRoute {
        try hit("outputRoute")
        guard let route = presentOutputs.first(where: { $0.uid == uid }), !unsupportedOutputs.contains(uid) else {
            throw AudioFailure(message: "The chosen output is not usable")
        }
        return route
    }
    func outputIsUnavailable(_ uid: String) throws -> Bool {
        try hit("outputIsUnavailable")
        if unknownOutputAvailability { throw AudioFailure(message: "Could not read output availability") }
        return unavailableOutputs.contains(uid)
    }
    func outputDevices(_ process: AudioObjectID) throws -> [AudioObjectID] {
        guard !deadMembers.contains(process) else { throw AudioFailure(message: "No such process") }
        return routes[process] ?? [output.id]
    }
    func createTap(_ tap: ManagedTap) throws -> AudioObjectID {
        try hit("createTap")
        nextID += 1
        taps[nextID] = tap
        tapCreations += 1
        return nextID
    }
    func updateTap(_ tap: ManagedTap) throws -> [AudioObjectID] {
        try hit("updateTap")
        if unavailableOutputs.contains(tap.route) {
            throw AudioFailure(message: "HAL did not confirm the capture device (returned none)")
        }
        guard taps[tap.id] != nil else { throw AudioFailure(message: "Stale tap") }
        taps[tap.id] = tap
        events.append("mute:\(tap.key.raw):\(behaviorName(tap.behavior))")
        return tap.members.filter { !deadMembers.contains($0) && !rejectedMembers.contains($0) }
    }
    func destroyTap(_ id: AudioObjectID) throws {
        try hit("destroyTap")
        guard !graphs.values.contains(where: { $0.taps.contains(id) }) else { throw AudioFailure(message: "Destroyed a tap still in an aggregate") }
        taps.removeValue(forKey: id)
        tapDestructions += 1
    }
    func createAggregate(_ route: OutputRoute, taps: [ManagedTap]) throws -> AudioObjectID {
        try hit("createAggregate")
        nextID += 1
        graphs[nextID] = Graph(output: route.uid, taps: Set(taps.map(\.id)))
        builds += 1
        return nextID
    }
    func createPrimingAggregate(taps: [ManagedTap]) throws -> AudioObjectID {
        try hit("createPrimingAggregate")
        nextID += 1
        graphs[nextID] = Graph(output: nil, taps: Set(taps.map(\.id)))
        primingBuilds += 1
        return nextID
    }
    func destroyAggregate(_ id: AudioObjectID) throws {
        try hit("destroyAggregate")
        guard graphs[id]?.hasIO != true else { throw AudioFailure(message: "Destroyed aggregate with live callback") }
        graphs.removeValue(forKey: id)
        aggregateDestructions += 1
    }
    func layout(_ aggregate: AudioObjectID, route: OutputRoute, taps: [ManagedTap]) throws -> GraphLayout {
        try hit("layout")
        layoutTaps = taps.count
        return try GraphLayout.resolve(
            taps: taps.map { TapFormat(key: $0.key, channels: 2, sampleRate: 48000, isFloat32: true) },
            input: BufferLayout(bufferChannels: taps.map { _ in 2 }, isFloat32: true, sampleRate: 48000),
            output: BufferLayout(bufferChannels: [2], isFloat32: true, sampleRate: 48000)
        ).get()
    }
    func createIO(_ aggregate: AudioObjectID, renderer: MixRenderer) throws -> AudioDeviceIOProcID {
        try hit("createIO")
        graphs[aggregate]?.hasIO = true
        graphs[aggregate]?.rendersOutput = true
        graphs[aggregate]?.renderer = renderer
        graphs[aggregate]?.epoch = renderer.epoch
        rendersOutput = true
        self.renderer = renderer
        ioEpoch = renderer.epoch
        return unsafeBitCast(UInt(1), to: AudioDeviceIOProcID.self)
    }
    func createSilentIO(_ aggregate: AudioObjectID) throws -> AudioDeviceIOProcID {
        try hit("createSilentIO")
        graphs[aggregate]?.hasIO = true
        rendersOutput = false
        return unsafeBitCast(UInt(2), to: AudioDeviceIOProcID.self)
    }
    func startIO(_ aggregate: AudioObjectID, _ io: AudioDeviceIOProcID) throws {
        try hit("startIO")
        graphs[aggregate]?.isStarted = true
    }
    func stopIO(_ aggregate: AudioObjectID, _ io: AudioDeviceIOProcID) throws {
        try hit("stopIO")
        graphs[aggregate]?.isStarted = false
    }
    func destroyIO(_ aggregate: AudioObjectID, _ io: AudioDeviceIOProcID) throws {
        try hit("destroyIO")
        graphs[aggregate]?.hasIO = false
        graphs[aggregate]?.isStarted = false
    }
    func bufferFrames(_ aggregate: AudioObjectID) -> Int { 512 }
    func resetService() { taps.removeAll(); graphs.removeAll() }

    func outputGraph(on uid: String) -> Graph? {
        graphs.values.first { $0.output == uid && $0.isStarted }
    }

    @discardableResult
    func deliver(_ delivery: Delivery = .audio(0.25), frames: Int = 512, to uid: String) -> SyntheticBuffers? {
        guard let graph = outputGraph(on: uid), graph.rendersOutput, let renderer = graph.renderer else { return nil }
        return render(delivery, through: renderer, taps: graph.taps.count, frames: frames, epoch: graph.epoch)
    }

    @discardableResult
    func deliver(_ delivery: Delivery = .audio(0.25), frames: Int = 512, epoch: UInt64? = nil) -> SyntheticBuffers? {
        guard let renderer, epoch != nil || (hasIO && rendersOutput) else { return nil }
        return render(delivery, through: renderer, taps: layoutTaps, frames: frames, epoch: epoch ?? ioEpoch)
    }

    private func render(_ delivery: Delivery, through renderer: MixRenderer, taps: Int, frames: Int,
                        epoch: UInt64) -> SyntheticBuffers {
        var count = frames
        if case .empty = delivery { count = 0 }
        let input = SyntheticBuffers(Array(repeating: 2, count: taps), frames: count)
        if case .audio(let level) = delivery {
            for buffer in 0..<taps { input.fill(buffer) { _ in level } }
        }
        let rendered = SyntheticBuffers([2], frames: count)
        renderer.render(input: input.list.unsafePointer, output: rendered.list.unsafeMutablePointer, epoch: epoch)
        return rendered
    }
}
