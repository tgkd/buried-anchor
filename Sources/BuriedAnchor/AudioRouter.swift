import CoreAudio
import Foundation

final class AudioRouter: @unchecked Sendable {
    private struct Intent {
        var gain: Float
        var members: [AudioObjectID]
        var destination: OutputDestination
    }

    private struct Move {
        var key: SourceID
        var origin: OutputPlacement
    }

    let primary: AudioCoordinator
    private(set) var devices: [OutputDevice] = []
    private(set) var isRouting = false
    private let hardware: AudioHardwareBackend
    private let churn: ChurnPolicy
    private let now: () -> TimeInterval
    private var sinks: [String: AudioCoordinator] = [:]
    private var intents: [SourceID: Intent] = [:]
    private var placements: [SourceID: OutputPlacement] = [:]
    private var unsettled: Set<SourceID> = []
    private var unplacedPreRolls: [SourceID: TimeInterval] = [:]
    private var activity: Set<SourceID> = []
    private var devicesStale = false
    private var seenFailures: [String: Int] = [:]
    private var retiredRevisions = 0
    private var softClip = false
    private var limiter = false

    init(hardware: AudioHardwareBackend, churn: ChurnPolicy = .standard,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.hardware = hardware
        self.churn = churn
        self.now = now
        primary = AudioCoordinator(hardware: hardware, churn: churn, now: now)
    }

    var generation: Int { primary.generation }
    var revision: Int { coordinators.reduce(retiredRevisions) { $0 + $1.revision } }
    var coordinators: [AudioCoordinator] { [primary] + sortedSinks.map(\.coordinator) }

    func coordinator(for uid: String) -> AudioCoordinator? { sinks[uid] }

    private var sortedSinks: [(uid: String, coordinator: AudioCoordinator)] {
        sinks.sorted { $0.key < $1.key }.map { (uid: $0.key, coordinator: $0.value) }
    }

    func setRouting(_ enabled: Bool) {
        guard enabled != isRouting else { return }
        DiagnosticLog.record("routing.enabled", "enabled=\(enabled)")
        isRouting = enabled
        devicesStale = enabled
        if !enabled {
            devices = []
            unplacedPreRolls.removeAll()
        }
    }

    func devicesChanged() {
        devicesStale = true
    }

    func setSoftClip(_ enabled: Bool) {
        softClip = enabled
        for coordinator in coordinators { coordinator.renderer.setSoftClip(enabled) }
    }

    func setLimiter(_ enabled: Bool) {
        limiter = enabled
        for coordinator in coordinators { coordinator.renderer.setLimiter(enabled) }
    }

    func setGain(_ gain: Float, key: SourceID, members: [AudioObjectID], destination: OutputDestination) {
        guard gain.isFinite, gain >= 0, gain <= 1.5 else { return }
        let previous = intents.updateValue(Intent(gain: gain, members: members, destination: destination), forKey: key)
        let placement = placements[key]
        if !isRouting || destination == .systemDefault, placement?.sinkUID == nil {
            placements[key] = .primary
            unplacedPreRolls.removeValue(forKey: key)
            primary.setGain(gain, key: key, members: members)
        } else if let placement, previous?.destination == destination, !unsettled.contains(key) {
            coordinator(at: placement).setGain(effectiveGain(gain, at: placement), key: key, members: members)
        } else {
            unsettled.insert(key)
        }
    }

    func syncMembers(_ members: [AudioObjectID], key: SourceID) {
        guard intents[key] != nil else { return }
        intents[key]?.members = members
        guard let placement = placements[key] else { return }
        coordinator(at: placement).syncMembers(members, key: key)
    }

    func release(_ keys: [SourceID]) {
        let routed = keys.filter { placements[$0]?.sinkUID != nil }
        let rest = keys.filter { placements[$0]?.sinkUID == nil }
        for (uid, released) in Dictionary(grouping: routed, by: { placements[$0]?.sinkUID }) {
            if let uid { sinks[uid]?.release(released) }
        }
        if !rest.isEmpty || routed.isEmpty { primary.release(rest) }
        for key in keys {
            intents.removeValue(forKey: key)
            placements.removeValue(forKey: key)
            unsettled.remove(key)
            unplacedPreRolls.removeValue(forKey: key)
        }
    }

    func updateActivity(_ keys: Set<SourceID>) {
        activity = keys
        for coordinator in coordinators { forwardActivity(to: coordinator) }
    }

    func preRoll(_ keys: Set<SourceID>) {
        primary.preRoll(keys.filter { placements[$0]?.sinkUID == nil })
        for (uid, coordinator) in sortedSinks {
            let placed = keys.filter { placements[$0]?.sinkUID == uid }
            if !placed.isEmpty { coordinator.preRoll(placed) }
        }
        guard isRouting else { return }
        for key in keys where placements[key] == nil { unplacedPreRolls[key] = now() + 1.5 }
    }

    func invalidate(reason: String = "external") {
        devicesStale = true
        for coordinator in coordinators { coordinator.invalidate(reason: reason) }
    }

    func systemWillSleep() {
        for coordinator in coordinators { coordinator.systemWillSleep() }
    }

    func serviceRestarted() {
        primary.serviceRestarted()
        for (uid, coordinator) in sortedSinks {
            coordinator.serviceRestarted()
            drop(uid, coordinator)
        }
        intents.removeAll()
        placements.removeAll()
        unsettled.removeAll()
        unplacedPreRolls.removeAll()
        activity.removeAll()
        devicesStale = true
    }

    func tick() {
        var ticked: Set<ObjectIdentifier> = []
        if isRouting || !sinks.isEmpty {
            refreshDevices()
            ticked = settlePlacements()
        }
        for coordinator in coordinators where !ticked.contains(ObjectIdentifier(coordinator)) {
            coordinator.tick()
        }
        for (uid, coordinator) in sortedSinks {
            noteFailure(uid, coordinator)
            if coordinator.isDrained { drop(uid, coordinator) }
        }
    }

    func shutdown() {
        for coordinator in coordinators { coordinator.shutdown() }
        for (uid, coordinator) in sortedSinks where coordinator.isDrained { drop(uid, coordinator) }
        intents.removeAll()
        placements.removeAll()
        unsettled.removeAll()
        activity.removeAll()
    }

    func snapshot() -> EngineSnapshot {
        var result = primary.snapshot()
        for (uid, coordinator) in sortedSinks { merge(coordinator.snapshot(), from: uid, into: &result) }
        result.devices = devices
        for (key, intent) in intents { presentIntent(key, intent, in: &result) }
        return result
    }

    func diagnostics() -> [String] {
        var lines = primary.diagnostics()
        for (uid, coordinator) in sortedSinks { lines += coordinator.diagnostics().map { "sink=\(uid) \($0)" } }
        if isRouting {
            let placed = placements.filter { $0.value != .primary }.sorted { $0.key.raw < $1.key.raw }
            lines.append("routing devices=\(devices.map(\.uid)) placements=\(placed.map { "\($0.key.raw):\($0.value)" })")
        }
        return lines
    }

    private func merge(_ part: EngineSnapshot, from uid: String, into result: inout EngineSnapshot) {
        func merged<Value>(_ base: [SourceID: Value], _ addition: [SourceID: Value]) -> [SourceID: Value] {
            addition.reduce(into: base) { values, entry in
                if placements[entry.key]?.sinkUID == uid || values[entry.key] == nil { values[entry.key] = entry.value }
            }
        }
        let listed = Set(result.order)
        result.order += part.order.filter { !listed.contains($0) }
        result.gains = merged(result.gains, part.gains)
        result.controls = merged(result.controls, part.controls)
        result.peaks = merged(result.peaks, part.peaks)
        result.clipping = result.clipping || part.clipping
        result.active = result.active || part.active
        result.error = result.error ?? part.error
    }

    private func presentIntent(_ key: SourceID, _ intent: Intent, in result: inout EngineSnapshot) {
        guard let placement = placements[key] else { return }
        if let reason = placement.holdReason {
            result.gains[key] = intent.gain
            if intent.gain > 0, result.controls[key] == .muted { result.controls[key] = .unsupported(reason.notice) }
        } else if isRouting, placement == .primary, intent.destination != .systemDefault,
                  intent.gain == 1, result.controls[key] == .bypassed {
            result.controls[key] = .held
        }
    }

    private func refreshDevices() {
        guard isRouting, devicesStale else { return }
        devicesStale = false
        let latest = hardware.availableOutputs()
        guard latest != devices else { return }
        devices = latest
        let listing = latest.map { "\($0.uid)\($0.isSupported ? "" : "(unsupported)")" }
        DiagnosticLog.record("routing.devices", "default=\(hardware.defaultOutputUID() ?? "unknown") devices=\(listing)")
    }

    private func settlePlacements() -> Set<ObjectIdentifier> {
        let choosesDevice = isRouting && intents.values.contains { $0.destination != .systemDefault }
        let systemDefault = choosesDevice ? hardware.defaultOutputUID() : nil
        unplacedPreRolls = unplacedPreRolls.filter { $0.value > now() }
        var moves: [Move] = []
        var targets: Set<String?> = []
        for key in intents.keys.sorted(by: { $0.raw < $1.raw }) {
            guard let intent = intents[key] else { continue }
            let current = placements[key]
            let next = placement(for: intent, current: current, systemDefault: systemDefault)
            let isUnsettled = unsettled.remove(key) != nil
            guard isUnsettled || next != current else { continue }
            let moved = current.map { $0.sinkUID != next.sinkUID } ?? true
            journal(key, from: current, to: next)
            placements[key] = next
            let target = coordinator(at: next)
            let members = isUnsettled || moved ? intent.members : target.requests[key]?.members ?? intent.members
            target.setGain(effectiveGain(intent.gain, at: next), key: key, members: members)
            let awaitsPreRoll = unplacedPreRolls.removeValue(forKey: key) != nil
            if awaitsPreRoll, current == nil, case .routed = next { target.preRoll([key]) }
            guard moved else { continue }
            targets.insert(next.sinkUID)
            if let current { moves.append(Move(key: key, origin: current)) }
        }
        return handOver(moves, to: targets)
    }

    private func handOver(_ moves: [Move], to targets: Set<String?>) -> Set<ObjectIdentifier> {
        var ticked: Set<ObjectIdentifier> = []
        for coordinator in coordinators where targets.contains(coordinator.sink.uid) {
            forwardActivity(to: coordinator)
            coordinator.tick()
            ticked.insert(ObjectIdentifier(coordinator))
        }
        for (_, group) in Dictionary(grouping: moves, by: { $0.origin.sinkUID }) {
            let origin = coordinator(at: group[0].origin)
            origin.release(group.map(\.key))
            forwardActivity(to: origin)
            ticked.remove(ObjectIdentifier(origin))
        }
        return ticked
    }

    private func placement(for intent: Intent, current: OutputPlacement?, systemDefault: String?) -> OutputPlacement {
        guard isRouting, intent.destination != .systemDefault else { return .primary }
        if systemDefault == nil, let current { return current }
        return OutputPlacement(intent.destination, systemDefault: systemDefault, devices: devices)
    }

    private func journal(_ key: SourceID, from current: OutputPlacement?, to next: OutputPlacement) {
        if let current, current.sinkUID != next.sinkUID {
            DiagnosticLog.record("routing.moved", "source=\(key.raw) from=\(current.sinkUID ?? "default") to=\(next.sinkUID ?? "default")")
        }
        guard current != next, let uid = next.sinkUID else { return }
        if let reason = next.holdReason {
            DiagnosticLog.record("routing.held", "source=\(key.raw) device=\(uid) reason=\(reason.rawValue)")
        } else if current?.holdReason != nil, current?.sinkUID == uid {
            DiagnosticLog.record("routing.resumed", "source=\(key.raw) device=\(uid)")
        }
    }

    private func effectiveGain(_ gain: Float, at placement: OutputPlacement) -> Float {
        placement.holdReason == nil ? gain : 0
    }

    private func forwardActivity(to coordinator: AudioCoordinator) {
        coordinator.updateActivity(activity.filter { placements[$0]?.sinkUID == coordinator.sink.uid })
    }

    private func coordinator(at placement: OutputPlacement) -> AudioCoordinator {
        guard let uid = placement.sinkUID else { return primary }
        if let existing = sinks[uid] { return existing }
        let created = AudioCoordinator(hardware: hardware, sink: .device(uid: uid), churn: churn, now: now)
        created.renderer.setSoftClip(softClip)
        created.renderer.setLimiter(limiter)
        sinks[uid] = created
        retiredRevisions += 1
        DiagnosticLog.record("routing.sinkCreated", "device=\(uid)")
        return created
    }

    private func noteFailure(_ uid: String, _ coordinator: AudioCoordinator) {
        guard coordinator.lastError != nil else {
            seenFailures.removeValue(forKey: uid)
            return
        }
        guard seenFailures[uid] != coordinator.revision else { return }
        seenFailures[uid] = coordinator.revision
        devicesStale = true
    }

    private func drop(_ uid: String, _ coordinator: AudioCoordinator) {
        sinks.removeValue(forKey: uid)
        seenFailures.removeValue(forKey: uid)
        retiredRevisions += coordinator.revision + 1
        DiagnosticLog.record("routing.sinkDropped", "device=\(uid)")
    }
}
