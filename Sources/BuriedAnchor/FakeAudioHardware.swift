import CoreAudio
import Foundation

final class FakeAudioHardware: AudioHardwareBackend {
    enum Delivery {
        case audio(Float)
        case silence
        case empty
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
    var aggregate: AudioObjectID?
    var hasIO = false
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
        guard aggregate == nil else { throw AudioFailure(message: "Destroyed a tap still in an aggregate") }
        taps.removeValue(forKey: id)
        tapDestructions += 1
    }
    func createAggregate(_ route: OutputRoute, taps: [ManagedTap]) throws -> AudioObjectID {
        try hit("createAggregate")
        nextID += 1
        aggregate = nextID
        builds += 1
        return nextID
    }
    func createPrimingAggregate(taps: [ManagedTap]) throws -> AudioObjectID {
        try hit("createPrimingAggregate")
        nextID += 1
        aggregate = nextID
        primingBuilds += 1
        return nextID
    }
    func destroyAggregate(_ id: AudioObjectID) throws {
        try hit("destroyAggregate")
        guard !hasIO else { throw AudioFailure(message: "Destroyed aggregate with live callback") }
        aggregate = nil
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
        hasIO = true
        rendersOutput = true
        self.renderer = renderer
        ioEpoch = renderer.epoch
        return unsafeBitCast(UInt(1), to: AudioDeviceIOProcID.self)
    }
    func createSilentIO(_ aggregate: AudioObjectID) throws -> AudioDeviceIOProcID {
        try hit("createSilentIO")
        hasIO = true
        rendersOutput = false
        return unsafeBitCast(UInt(2), to: AudioDeviceIOProcID.self)
    }
    func startIO(_ aggregate: AudioObjectID, _ io: AudioDeviceIOProcID) throws { try hit("startIO") }
    func stopIO(_ aggregate: AudioObjectID, _ io: AudioDeviceIOProcID) throws { try hit("stopIO") }
    func destroyIO(_ aggregate: AudioObjectID, _ io: AudioDeviceIOProcID) throws {
        try hit("destroyIO")
        hasIO = false
    }
    func bufferFrames(_ aggregate: AudioObjectID) -> Int { 512 }
    func resetService() { taps.removeAll(); aggregate = nil; hasIO = false }

    @discardableResult
    func deliver(_ delivery: Delivery = .audio(0.25), frames: Int = 512, epoch: UInt64? = nil) -> SyntheticBuffers? {
        guard let renderer, epoch != nil || (hasIO && rendersOutput) else { return nil }
        var count = frames
        if case .empty = delivery { count = 0 }
        let input = SyntheticBuffers(Array(repeating: 2, count: layoutTaps), frames: count)
        if case .audio(let level) = delivery {
            for buffer in 0..<layoutTaps { input.fill(buffer) { _ in level } }
        }
        let rendered = SyntheticBuffers([2], frames: count)
        renderer.render(input: input.list.unsafePointer, output: rendered.list.unsafeMutablePointer,
                        epoch: epoch ?? ioEpoch)
        return rendered
    }
}
