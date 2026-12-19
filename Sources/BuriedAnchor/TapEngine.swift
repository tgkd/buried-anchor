import CoreAudio
import Foundation
import os

@MainActor
final class TapEngine {
    private var loop: AudioControlLoop!
    private var snapshot = EngineSnapshot()
    private var pendingPeaks: [SourceID: Float] = [:]
    private var pendingClip = false
    private var stopped = false
    var onUpdate: (() -> Void)?

    init() {
        loop = AudioControlLoop { [weak self] snapshot in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                self.snapshot = snapshot
                self.pendingPeaks = self.pendingPeaks.filter { snapshot.controls[$0.key] == .rendering }
                for (key, peak) in snapshot.peaks where snapshot.controls[key] == .rendering {
                    self.pendingPeaks[key] = max(self.pendingPeaks[key] ?? 0, peak)
                }
                self.pendingClip = self.pendingClip || snapshot.clipping
                self.onUpdate?()
            }
        }
    }

    var controlledKeys: [SourceID] { snapshot.order }
    var controlledCount: Int { snapshot.order.count }
    var isSuspended: Bool { !snapshot.active }
    var lastError: String? { snapshot.error }
    var outputDeviceName: String { snapshot.outputName }
    var generation: Int { snapshot.generation }
    var outputDevices: [OutputDevice] { snapshot.devices }

    func start() { stopped = false; loop.start() }
    func shutdown() { stopped = true; loop.stop() }
    func isControlled(_ key: SourceID) -> Bool { snapshot.order.contains(key) }
    func isActive(_ key: SourceID) -> Bool { controlState(key) == .rendering }
    func controlState(_ key: SourceID) -> SourceControlState { snapshot.controls[key] ?? .bypassed }
    func gain(for key: SourceID) -> Float { snapshot.gains[key] ?? 1 }
    func setGain(_ gain: Float, for key: SourceID, objectIDs: [AudioObjectID],
                 destination: OutputDestination = .systemDefault) {
        command { $0.setGain(gain, key: key, members: objectIDs, destination: destination) }
    }
    func syncObjectIDs(_ ids: [AudioObjectID], for key: SourceID) {
        command { $0.syncMembers(ids, key: key) }
    }
    func release(_ key: SourceID) { release([key]) }
    func release(_ keys: [SourceID]) { command { $0.release(keys) } }
    func preRoll(_ keys: Set<SourceID>) { command { $0.preRoll(keys) } }
    func updateActivity(_ keys: Set<SourceID>) { command { $0.updateActivity(keys) } }
    func wake() { command { $0.invalidate(reason: "wake") } }
    func willSleep() { command { $0.systemWillSleep() } }
    func setSoftClip(_ enabled: Bool) { command { $0.setSoftClip(enabled) } }
    func setLimiter(_ enabled: Bool) { command { $0.setLimiter(enabled) } }
    func setOutputRouting(_ enabled: Bool) { command { $0.setRouting(enabled) } }
    func takePeak(for key: SourceID) -> Float { pendingPeaks.removeValue(forKey: key) ?? 0 }
    func takeClip() -> Bool { defer { pendingClip = false }; return pendingClip }
    private func command(_ action: @escaping @Sendable (AudioRouter) -> Void) {
        loop.submit(generation: snapshot.generation, action)
    }
    func diagnostics() -> [String] { loop.diagnostics() }
}

private final class AudioControlLoop: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.buriedanchor.control", qos: .userInitiated)
    private let hardware = CoreAudioBackend()
    private let router: AudioRouter
    private let publish: @Sendable (EngineSnapshot) -> Void
    private var timer: DispatchSourceTimer?
    private var systemListeners: [PropertyListener] = []
    private var deviceListListener: PropertyListener?
    private var observesDeviceList = false
    private var graphListeners: [PropertyListener] = []
    private var listenerEpoch = 0
    private var observedRevision = -1
    private var flushPending = false
    private var started = false
    private var lastDiagnosticState: [String] = []
    private var nextHeartbeat: TimeInterval = 0

    init(publish: @escaping @Sendable (EngineSnapshot) -> Void) {
        self.publish = publish
        router = AudioRouter(hardware: hardware)
    }

    func start() {
        queue.async { [self] in
            guard !self.started else { return }
            self.started = true
            self.installSystemListeners()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(10))
            timer.setEventHandler { [weak self] in self?.flush() }
            self.timer = timer
            self.router.invalidate(reason: "startup")
            timer.resume()
        }
    }

    func submit(generation: Int, _ action: @escaping @Sendable (AudioRouter) -> Void) {
        queue.async {
            guard self.started, self.router.generation == generation else {
                DiagnosticLog.record("control.commandDiscarded", "submitted=\(generation) current=\(self.router.generation) started=\(self.started)")
                return
            }
            action(self.router)
            self.scheduleFlush()
        }
    }

    private func scheduleFlush() {
        guard !flushPending else { return }
        flushPending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(10)) {
            self.flushPending = false
            guard self.started else { return }
            self.flush()
        }
    }

    private func flush() {
        guard started else { return }
        observeDeviceList(router.isRouting)
        router.tick()
        let revision = router.revision
        if observedRevision != revision {
            observedRevision = revision
            installGraphListeners()
        }
        publish(router.snapshot())
        let state = router.diagnostics()
        if state != lastDiagnosticState {
            DiagnosticLog.record("engine.state", state.joined(separator: " | "))
            lastDiagnosticState = state
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now >= nextHeartbeat {
            nextHeartbeat = now + 30
            let counters = router.coordinators.map(Self.counters)
            DiagnosticLog.record("engine.heartbeat", (counters + state).joined(separator: " | "))
            for line in hardware.diagnostics(router.coordinators.flatMap(\.taps.values)) {
                DiagnosticLog.record("hal.readback", line)
            }
        }
    }

    private static func counters(_ coordinator: AudioCoordinator) -> String {
        let progress = coordinator.renderer.progress
        let sink = coordinator.sink.uid.map { "sink=\($0) " } ?? ""
        return "\(sink)callbacks=\(coordinator.renderer.callbackCount) epoch=\(progress.epoch) epochCallbacks=\(progress.callbacks) frames=\(progress.frames)"
    }

    private func observeDeviceList(_ observes: Bool) {
        guard observes != observesDeviceList else { return }
        observesDeviceList = observes
        deviceListListener = !observes ? nil : PropertyListener(systemObject, propertyAddress(kAudioHardwarePropertyDevices), queue: queue) { [weak self] in
            guard let self, self.started, self.observesDeviceList else { return }
            self.router.devicesChanged()
            self.scheduleFlush()
        }
    }

    private func installSystemListeners() {
        systemListeners.removeAll()
        observeDeviceList(false)
        let generation = router.generation
        let route = PropertyListener(systemObject, propertyAddress(kAudioHardwarePropertyDefaultOutputDevice), queue: queue) { [weak self] in
            guard let self, self.started, self.router.generation == generation else { return }
            self.router.invalidate(reason: "default output changed")
            self.scheduleFlush()
        }
        let restart = PropertyListener(systemObject, propertyAddress(kAudioHardwarePropertyServiceRestarted), queue: queue) { [weak self] in
            guard let self, self.started, self.router.generation == generation else { return }
            self.graphListeners.removeAll()
            self.router.serviceRestarted()
            self.installSystemListeners()
            self.scheduleFlush()
        }
        systemListeners = [route, restart].compactMap { $0 }
    }

    private func installGraphListeners() {
        listenerEpoch += 1
        graphListeners.removeAll()
        for coordinator in router.coordinators { installGraphListeners(for: coordinator) }
    }

    private func installGraphListeners(for coordinator: AudioCoordinator) {
        let epoch = listenerEpoch
        let router = self.router
        func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                    _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                    _ react: @escaping @Sendable (AudioCoordinator) -> Void = { $0.graphChanged() }) {
            if let listener = PropertyListener(object, propertyAddress(selector, scope), queue: queue, handler: { [weak self] in
                guard let self, self.started, self.listenerEpoch == epoch else { return }
                DiagnosticLog.record("hal.propertyChanged", "object=\(object) selector=\(fourCC(selector)) scope=\(fourCC(scope))")
                react(coordinator)
                self.scheduleFlush()
            }) { graphListeners.append(listener) }
        }
        for process in Set(coordinator.requests.values.flatMap(\.members)) {
            listen(process, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeOutput) { $0.memberRoutesChanged() }
        }
        func listenToDevice(_ device: AudioObjectID, _ react: @escaping @Sendable (AudioCoordinator) -> Void) {
            listen(device, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, react)
            listen(device, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, react)
            listen(device, kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeOutput, react)
            listen(device, kAudioDevicePropertyPreferredChannelsForStereo, kAudioObjectPropertyScopeOutput, react)
        }
        if let route = coordinator.route { listenToDevice(route.id) { $0.graphChanged() } }
        if let playback = coordinator.sinkRoute, router.devices.contains(where: { $0.uid == playback.uid }) {
            listenToDevice(playback.id) {
                $0.graphChanged()
                router.devicesChanged()
            }
        }
        if let aggregate = coordinator.aggregate {
            listen(aggregate, kAudioDevicePropertyIOStoppedAbnormally)
            listen(aggregate, kAudioDevicePropertyBufferFrameSize)
            for scope in [kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput] {
                listen(aggregate, kAudioDevicePropertyStreamConfiguration, scope)
                for stream in aggregate.streams(scope) { listen(stream, kAudioStreamPropertyVirtualFormat) }
            }
        }
        for tap in coordinator.taps.values { listen(tap.id, kAudioTapPropertyFormat) }
    }

    func stop() {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            started = false
            timer?.cancel()
            timer = nil
            systemListeners.removeAll()
            observeDeviceList(false)
            graphListeners.removeAll()
            router.shutdown()
            DiagnosticLog.record("engine.stopped", router.diagnostics().joined(separator: " | "))
            done.signal()
        }
        if done.wait(timeout: .now() + Self.barrierTimeout) == .timedOut {
            DiagnosticLog.record("engine.stopTimedOut", "control queue unresponsive for \(Self.barrierTimeout)s; exiting without graph teardown")
            DiagnosticLog.flush()
        }
    }

    func diagnostics() -> [String] {
        let result = OSAllocatedUnfairLock<[String]?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            let lines = router.diagnostics()
            result.withLock { $0 = lines }
            done.signal()
        }
        if done.wait(timeout: .now() + Self.barrierTimeout) == .timedOut {
            DiagnosticLog.record("engine.diagnosticsTimedOut", "control queue unresponsive for \(Self.barrierTimeout)s")
            return ["control queue unresponsive: no snapshot within \(Int(Self.barrierTimeout))s, Core Audio may be hung"]
        }
        return result.withLock { $0 } ?? []
    }

    private static let barrierTimeout: TimeInterval = 3
}
