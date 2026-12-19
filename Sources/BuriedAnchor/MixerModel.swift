import AppKit
import CoreAudio
import Foundation
import Observation

@MainActor
@Observable
final class MixerModel {
    struct Row: Identifiable {
        let id: SourceID
        var name: String
        var icon: NSImage?
        var objectIDs: [AudioObjectID]
        var isPlaying: Bool
        var percent: Double
        var level: Float
        var isControlled: Bool
        var isActive: Bool
        var controlState: SourceControlState = .bypassed
    }

    let hookSounds: HookSounds
    private(set) var rows: [Row] = []
    private(set) var permission: CapturePermission = .unknown(noErr)
    private(set) var clipping = false
    private(set) var engineError: String?
    private(set) var launchAtLogin = false
    private(set) var loginItemNotice: String?
    private(set) var outputDeviceName = "-"
    private(set) var outputDevices: [OutputDevice] = []

    var softClip: Bool {
        didSet {
            UserDefaults.standard.set(softClip, forKey: Self.softClipKey)
            engine.setSoftClip(softClip)
        }
    }

    var limitBoost: Bool {
        didSet {
            UserDefaults.standard.set(limitBoost, forKey: Self.limitBoostKey)
            engine.setLimiter(limitBoost)
        }
    }

    var perAppOutput: Bool {
        didSet {
            UserDefaults.standard.set(perAppOutput, forKey: Self.perAppOutputKey)
            engine.setOutputRouting(perAppOutput)
            outputRoutingChanged()
        }
    }

    private struct Presentation {
        let name: String
        let icon: NSImage?
    }

    private var discovery: DiscoveryWorker!
    private let engine = TapEngine()
    private var percents: [SourceID: Double] = [:]
    private var premute: [SourceID: Double] = [:]
    private var savedOutputs: [SourceID: String] = [:]
    private var knownDeviceNames: [String: String] = [:]
    private var timer: Timer?
    private var processListListener: PropertyListener?
    private var objectOwners: [AudioObjectID: SourceID] = [:]
    private var snapshotPending = false
    private var snapshotQueued = false
    private var permissionProbePending = false
    private var firstSeen: [AudioObjectID: Date] = [:]
    private var settledObjects: Set<AudioObjectID> = []
    private var settleRefreshPending = false
    private let memberSettle: TimeInterval = 1
    private var objectBaseline = false
    private var reconcilePending = false
    private var tick = 0
    private var discoveryGeneration = 0
    private var engineGeneration = 0
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var loggedGroups: [SourceID: String] = [:]
    private var isMetering = false
    private var started = false
    private var presentation: [SourceID: Presentation] = [:]
    private var lastPlaying: [SourceID: Date] = [:]
    private var lastLive: [SourceID: Date] = [:]
    private var liveKeys: Set<SourceID> = []
    private var playingKeys: Set<SourceID> = []

    private let meterFloor: Float = 0.0002
    private let lingerInterval: TimeInterval = 300
    private let tapRetention: TimeInterval = 300
    private static let defaultsKey = "appVolumePercents"
    private static let premuteKey = "appVolumePremute"
    private static let softClipKey = "softClip"
    private static let limitBoostKey = "limitBoost"
    private static let perAppOutputKey = "perAppOutput"
    private static let savedOutputsKey = "appOutputDevices"
    private static let deviceNamesKey = "outputDeviceNames"

    init() {
        let saved = Self.loadPercents(Self.defaultsKey)
        hookSounds = HookSounds(initialPercent: saved[.executable("/usr/bin/afplay")] ?? 100)
        percents = saved
        premute = Self.loadPercents(Self.premuteKey)
        savedOutputs = Self.loadDurable(Self.savedOutputsKey)
        knownDeviceNames = UserDefaults.standard.dictionary(forKey: Self.deviceNamesKey) as? [String: String] ?? [:]
        softClip = UserDefaults.standard.bool(forKey: Self.softClipKey)
        limitBoost = UserDefaults.standard.object(forKey: Self.limitBoostKey) as? Bool ?? true
        perAppOutput = UserDefaults.standard.bool(forKey: Self.perAppOutputKey)
        launchAtLogin = LoginItem.isEnabled
        normalizeStorage(Self.defaultsKey, percents)
        normalizeStorage(Self.premuteKey, premute)
        normalizeStorage(Self.savedOutputsKey, savedOutputs)
        discovery = DiscoveryWorker { [weak self] generation in
            Task { @MainActor in
                guard let self, self.discoveryGeneration == generation else { return }
                self.handleActivityChange()
            }
        }
    }

    func start() {
        guard !started else { return }
        started = true
        probePermission("startup")
        DiagnosticLog.record("model.start", "permission=\(permission) saved=\(percents.sorted { $0.key.raw < $1.key.raw }.map { "\($0.key.raw)=\($0.value)" }.joined(separator: ","))")
        engine.onUpdate = { [weak self] in self?.refreshControlState() }
        engine.start()
        engine.setSoftClip(softClip)
        engine.setLimiter(limitBoost)
        engine.setOutputRouting(perAppOutput)
        installDiscoveryListener()
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                DiagnosticLog.record("system.wake")
                self?.engine.wake()
                self?.refreshList()
            }
        }
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                DiagnosticLog.record("system.sleep")
                self?.engine.willSleep()
            }
        }
        isMetering = SelfTest.isRequested
        refreshList()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.onTick() }
        }
    }

    func shutdown() {
        timer?.invalidate()
        timer = nil
        processListListener = nil
        discovery.shutdown()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        sleepObserver = nil
        engine.onUpdate = nil
        engine.shutdown()
    }

    func savedPercent(for id: SourceID) -> Double? { percents[id] }

    func setPercent(_ value: Double, for id: SourceID) {
        guard value.isFinite else { return }
        let clamped = min(max(value, 0), 150).rounded()
        DiagnosticLog.record("user.volume", "source=\(id.raw) percent=\(clamped)")
        percents[id] = clamped
        persist(percents, forKey: Self.defaultsKey)
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[index].percent = clamped
        applyUserChange(toRowAt: index, permissionReason: "volume")
    }

    func destination(for id: SourceID) -> OutputDestination {
        guard perAppOutput, let uid = savedOutputs[id] else { return .systemDefault }
        return .device(uid: uid)
    }

    func outputName(for uid: String) -> String {
        outputDevices.first { $0.uid == uid }?.name ?? knownDeviceNames[uid] ?? "Unknown device"
    }

    func setDestination(_ destination: OutputDestination, for id: SourceID) {
        guard perAppOutput, destination != self.destination(for: id) else { return }
        switch destination {
        case .systemDefault:
            DiagnosticLog.record("user.output", "source=\(id.raw) device=default")
            savedOutputs.removeValue(forKey: id)
        case .device(let uid):
            DiagnosticLog.record("user.output", "source=\(id.raw) device=\(uid)")
            savedOutputs[id] = uid
            knownDeviceNames[uid] = outputName(for: uid)
            UserDefaults.standard.set(knownDeviceNames, forKey: Self.deviceNamesKey)
        }
        persist(savedOutputs, forKey: Self.savedOutputsKey)
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        applyUserChange(toRowAt: index, permissionReason: "output")
    }

    private func applyUserChange(toRowAt index: Int, permissionReason: String) {
        let id = rows[index].id
        if !permission.isGranted {
            probePermission(permissionReason)
        }
        if hasAdjustment(id) {
            _ = claimSlot(for: id, force: true)
        }
        applyGain(rows[index].percent, for: id, objectIDs: settledMembers(rows[index].objectIDs, at: Date()))
        rows[index].isControlled = engine.isControlled(id)
        rows[index].isActive = engine.isActive(id)
        engineError = engine.lastError
        updateSuspension()
    }

    func toggleMute(_ id: SourceID) {
        let current = rows.first { $0.id == id }?.percent ?? percents[id] ?? 100
        if current > 0 {
            premute[id] = current
            persist(premute, forKey: Self.premuteKey)
            setPercent(0, for: id)
        } else {
            let restored = premute[id].flatMap { $0 > 0 ? $0 : nil } ?? 100
            premute.removeValue(forKey: id)
            persist(premute, forKey: Self.premuteKey)
            setPercent(restored, for: id)
        }
    }

    func reset(_ id: SourceID, keepingOutput: Bool = false) {
        DiagnosticLog.record("user.reset", "source=\(id.raw)")
        percents.removeValue(forKey: id)
        persist(percents, forKey: Self.defaultsKey)
        premute.removeValue(forKey: id)
        persist(premute, forKey: Self.premuteKey)
        if !keepingOutput {
            savedOutputs.removeValue(forKey: id)
            persist(savedOutputs, forKey: Self.savedOutputsKey)
        }
        engine.release(id)
        lastLive.removeValue(forKey: id)
        lastPlaying.removeValue(forKey: id)
        engineError = engine.lastError
        rows.removeAll { $0.id == id && !$0.isPlaying }
        if let index = rows.firstIndex(where: { $0.id == id }) {
            rows[index].percent = 100
            rows[index].isControlled = false
            rows[index].isActive = false
            rows[index].level = 0
        }
    }

    func recheckPermission() {
        probePermission("recheck")
    }

    func refreshSettingsState() {
        launchAtLogin = LoginItem.isEnabled
        probePermission("settings")
    }

    private func probePermission(_ reason: String) {
        guard !permissionProbePending else { return }
        permissionProbePending = true
        AudioCapturePermission.probe { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                self.permissionProbePending = false
                DiagnosticLog.record("permission.check", "reason=\(reason) result=\(result)")
                guard self.permission != result else { return }
                self.permission = result
                self.refreshControlState()
                if result.isGranted { self.refreshList() }
            }
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        DiagnosticLog.record("user.loginItem", "enabled=\(enabled)")
        do {
            try LoginItem.setEnabled(enabled)
            loginItemNotice = LoginItem.requiresApproval
                ? "Buried Anchor is waiting for approval in System Settings › General › Login Items."
                : nil
        } catch {
            loginItemNotice = "Could not \(enabled ? "enable" : "disable") it: \(error.localizedDescription)"
            log.error("login item toggle failed: \(error.localizedDescription, privacy: .public)")
        }
        launchAtLogin = LoginItem.isEnabled
    }

    func engineDiagnostics() -> [String] { engine.diagnostics() }

    private static func loadPercents(_ key: String) -> [SourceID: Double] {
        let stored: [SourceID: Double] = loadDurable(key)
        return stored.filter(\.value.isFinite).mapValues { min(max($0, 0), 150).rounded() }
    }

    private static func loadDurable<Value>(_ key: String) -> [SourceID: Value] {
        let stored = (UserDefaults.standard.dictionary(forKey: key) as? [String: Value]) ?? [:]
        var result: [SourceID: Value] = [:]
        for (raw, value) in stored {
            let id = SourceID(raw: raw)
            guard id.isDurable else { continue }
            if case .executable(let path) = id, !path.hasPrefix("/") { continue }
            if case .executable(let path) = id, !path.hasPrefix("/Volumes/"),
               !FileManager.default.fileExists(atPath: path) { continue }
            result[id] = value
        }
        return result
    }

    private func normalizeStorage<Value: Equatable>(_ key: String, _ values: [SourceID: Value]) {
        let stored = (UserDefaults.standard.dictionary(forKey: key) as? [String: Value]) ?? [:]
        let normalized = Self.encode(values)
        guard stored != normalized else { return }
        log.debug("normalized \(key, privacy: .public): \(stored.count) -> \(normalized.count) entries")
        UserDefaults.standard.set(normalized, forKey: key)
    }

    private static func encode<Value>(_ values: [SourceID: Value]) -> [String: Value] {
        values.reduce(into: [String: Value]()) { result, entry in
            guard entry.key.isDurable else { return }
            result[entry.key.raw] = entry.value
        }
    }

    private func persist<Value>(_ values: [SourceID: Value], forKey key: String) {
        UserDefaults.standard.set(Self.encode(values), forKey: key)
    }

    private func applyGain(_ percent: Double, for id: SourceID, objectIDs: [AudioObjectID]) {
        guard permission.isGranted || engine.isControlled(id) else { return }
        engine.setGain(Float(percent / 100), for: id, objectIDs: objectIDs, destination: destination(for: id))
        if engine.isControlled(id) { lastLive[id] = Date() }
    }

    private func claimSlot(for id: SourceID, force: Bool = false) -> Bool {
        if engine.isControlled(id) { return true }
        guard engine.controlledCount >= MixRenderer.maxSlots else { return true }
        guard force || playingKeys.contains(id) else { return false }
        let victims = engine.controlledKeys
            .filter { !playingKeys.contains($0) }
            .sorted { (lastLive[$0] ?? .distantPast) < (lastLive[$1] ?? .distantPast) }
        guard let victim = victims.first else { return false }
        log.debug("evicting \(victim.raw, privacy: .public) to make room for \(id.raw, privacy: .public)")
        engine.release(victim)
        lastLive.removeValue(forKey: victim)
        return true
    }

    private func updateSuspension() {
        engine.updateActivity(playingKeys)
    }

    private func outputRoutingChanged() {
        guard started else { return }
        let now = Date()
        for row in rows where savedOutputs[row.id] != nil {
            if hasAdjustment(row.id), !claimSlot(for: row.id) { continue }
            applyGain(row.percent, for: row.id, objectIDs: settledMembers(row.objectIDs, at: now))
        }
        let listed = Set(rows.map(\.id))
        let unlisted = savedOutputs.keys.filter { !listed.contains($0) }
        if !unlisted.isEmpty { engine.release(unlisted) }
        updateSuspension()
        refreshControlState()
        refreshList()
    }

    func setPanelVisible(_ visible: Bool) {
        isMetering = visible || SelfTest.isRequested
    }

    private func installDiscoveryListener() {
        processListListener = nil
        let generation = discoveryGeneration
        processListListener = PropertyListener(systemObject, propertyAddress(kAudioHardwarePropertyProcessObjectList)) { [weak self] in
            Task { @MainActor in
                guard let self, self.discoveryGeneration == generation else { return }
                self.handleProcessListChange()
            }
        }
    }

    private func isHeld(_ key: SourceID) -> Bool {
        engine.isControlled(key) && (percents[key] != nil || destination(for: key) != .systemDefault)
    }

    private func hasAdjustment(_ key: SourceID) -> Bool {
        (percents[key] ?? 100) != 100 || destination(for: key) != .systemDefault
    }

    private func controlState(for row: Row) -> SourceControlState {
        if row.objectIDs.isEmpty { return .bypassed }
        let key = row.id
        let percent = row.percent
        let adjusted = hasAdjustment(key)
        if adjusted && !permission.isGranted {
            return .failed("System audio permission is required to apply this \(percent != 100 ? "volume" : "output")")
        }
        if Float(percent / 100) != engine.gain(for: key) { return .waiting }
        let state = engine.controlState(key)
        return adjusted && state == .bypassed ? .waiting : state
    }

    private func refreshControlState() {
        if engineGeneration != engine.generation {
            engineGeneration = engine.generation
            discoveryGeneration += 1
            objectOwners.removeAll()
            firstSeen.removeAll()
            settledObjects.removeAll()
            objectBaseline = false
            discovery.reset()
            installDiscoveryListener()
            refreshList()
        }
        for index in rows.indices {
            let key = rows[index].id
            let controlled = engine.isControlled(key)
            let active = engine.isActive(key)
            let state = controlState(for: rows[index])
            if rows[index].isControlled != controlled { rows[index].isControlled = controlled }
            if rows[index].isActive != active { rows[index].isActive = active }
            if !active && rows[index].level != 0 { rows[index].level = 0 }
            if rows[index].controlState != state { rows[index].controlState = state }
        }
        if engineError != engine.lastError { engineError = engine.lastError }
        refreshOutputDevices()
    }

    private func refreshOutputDevices() {
        if outputDeviceName != engine.outputDeviceName { outputDeviceName = engine.outputDeviceName }
        if outputDevices != engine.outputDevices { outputDevices = engine.outputDevices }
    }

    private func scheduleReconcile() {
        guard !reconcilePending else { return }
        reconcilePending = true
        Task { @MainActor in
            self.reconcilePending = false
            self.refreshList()
        }
    }

    private func handleProcessListChange() {
        let generation = discoveryGeneration
        discovery.cover(known: Set(objectOwners.keys)) { [weak self] coverage in
            Task { @MainActor in
                guard let self, self.discoveryGeneration == generation else { return }
                self.coverNewObjects(coverage)
            }
        }
        scheduleReconcile()
    }

    private func coverNewObjects(_ coverage: DiscoveryCoverage) {
        let now = Date()
        var deferred = false
        var promoted = false
        for object in coverage.fresh where isManaged(object.key) {
            if object.isDirect {
                if firstSeen[object.objectID] == .distantPast { continue }
                DiagnosticLog.record("discovery.fresh", "source=\(object.key.raw) object=\(object.objectID) pid=\(object.pid) settleAfter=0")
                firstSeen[object.objectID] = .distantPast
                promoted = true
                continue
            }
            if firstSeen[object.objectID] != nil { continue }
            DiagnosticLog.record("discovery.fresh", "source=\(object.key.raw) object=\(object.objectID) pid=\(object.pid) settleAfter=\(memberSettle)")
            firstSeen[object.objectID] = now
            deferred = true
        }
        if promoted { scheduleReconcile() }
        if deferred { scheduleSettleRefresh() }
    }

    private func settledMembers(_ objectIDs: [AudioObjectID], at now: Date) -> [AudioObjectID] {
        var settled: [AudioObjectID] = []
        var waiting = false
        for objectID in objectIDs {
            let seen = firstSeen[objectID] ?? now
            firstSeen[objectID] = seen
            if now.timeIntervalSince(seen) >= memberSettle {
                settled.append(objectID)
            } else {
                waiting = true
            }
        }
        if waiting { scheduleSettleRefresh() }
        return settled
    }

    private func scheduleSettleRefresh() {
        guard !settleRefreshPending else { return }
        settleRefreshPending = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(Int(memberSettle * 1000) + 50))
            self.settleRefreshPending = false
            self.refreshList()
        }
    }

    private func handleActivityChange() {
        scheduleReconcile()
    }

    private func isManaged(_ key: SourceID) -> Bool {
        engine.isControlled(key) || hasAdjustment(key)
    }

    private func needsRendering(_ key: SourceID) -> Bool {
        let percent = percents[key] ?? Double(engine.gain(for: key)) * 100
        return percent != 100 || destination(for: key) != .systemDefault
    }

    private func onTick() {
        hookSounds.removeFinished()
        tick += 1
        if tick % 10 == 0 {
            refreshList()
            discovery.forgetTerminated()
        }
        if isMetering { refreshMeters() }
        refreshOutputDevices()
        if engineError != engine.lastError {
            engineError = engine.lastError
        }
    }

    private func refreshList() {
        guard !snapshotPending else {
            snapshotQueued = true
            return
        }
        snapshotPending = true
        let generation = discoveryGeneration
        discovery.snapshot(generation: generation) { [weak self] groups in
            Task { @MainActor in
                guard let self else { return }
                self.snapshotPending = false
                if self.discoveryGeneration == generation, self.started {
                    self.applySnapshot(groups)
                }
                if self.snapshotQueued {
                    self.snapshotQueued = false
                    self.refreshList()
                }
            }
        }
    }

    private func applySnapshot(_ groups: [AudioAppGroup]) {
        var currentGroups: [SourceID: String] = [:]
        for group in groups {
            let state = "source=\(group.id.raw) members=\(group.objectIDs) direct=\(group.directObjectIDs.sorted()) playing=\(group.isPlaying)"
            currentGroups[group.id] = state
            if loggedGroups[group.id] != state {
                DiagnosticLog.record("discovery.source", "\(state) pids=\(group.pids)")
            }
        }
        for key in loggedGroups.keys where currentGroups[key] == nil {
            DiagnosticLog.record("discovery.removed", "source=\(key.raw)")
        }
        loggedGroups = currentGroups
        let now = Date()
        liveKeys = Set(groups.filter { !$0.objectIDs.isEmpty }.map(\.id))
        playingKeys = Set(groups.filter(\.isPlaying).map(\.id))

        let owners = groups.reduce(into: [AudioObjectID: SourceID]()) { map, group in
            for objectID in group.objectIDs { map[objectID] = group.id }
        }
        firstSeen = firstSeen.filter { owners[$0.key] != nil }
        if !objectBaseline {
            objectBaseline = true
            for objectID in owners.keys { firstSeen[objectID] = .distantPast }
            settledObjects = Set(owners.keys)
        }
        objectOwners = owners
        for group in groups {
            for objectID in group.directObjectIDs { firstSeen[objectID] = .distantPast }
        }
        let settledNow = Set(settledMembers(Array(owners.keys), at: now))
        let waking = Set(settledNow.subtracting(settledObjects).compactMap { owners[$0] }.filter(needsRendering))
        settledObjects = settledNow
        if !waking.isEmpty { engine.preRoll(waking) }

        for group in groups {
            presentation[group.id] = Presentation(name: group.name, icon: group.icon)
            if group.isPlaying { lastPlaying[group.id] = now }
            let members = group.objectIDs.filter(settledObjects.contains)
            if engine.isControlled(group.id) {
                engine.syncObjectIDs(members, for: group.id)
                lastLive[group.id] = now
                continue
            }
            guard hasAdjustment(group.id), !members.isEmpty, claimSlot(for: group.id)
            else { continue }
            applyGain(percents[group.id] ?? 100, for: group.id, objectIDs: members)
        }

        var next: [Row] = []
        next.reserveCapacity(groups.count)
        for group in groups {
            let saved = percents[group.id] ?? 100
            let recent = lastPlaying[group.id].map { now.timeIntervalSince($0) < lingerInterval } ?? false
            guard group.isPlaying || recent || isHeld(group.id) || hasAdjustment(group.id)
            else { continue }
            next.append(
                Row(
                    id: group.id,
                    name: group.name,
                    icon: group.icon,
                    objectIDs: group.objectIDs,
                    isPlaying: group.isPlaying,
                    percent: saved,
                    level: rows.first { $0.id == group.id }?.level ?? 0,
                    isControlled: engine.isControlled(group.id),
                    isActive: engine.isActive(group.id)
                )
            )
        }

        for key in engine.controlledKeys where !liveKeys.contains(key) {
            engine.syncObjectIDs([], for: key)
        }

        let known = Set(next.map(\.id))
        let absent = Set(engine.controlledKeys.filter(isHeld)).union(
            lastPlaying.filter { now.timeIntervalSince($0.value) < lingerInterval }.keys
        ).subtracting(known)
        for key in absent {
            next.append(
                Row(
                    id: key,
                    name: presentation[key]?.name ?? key.fallbackName,
                    icon: presentation[key]?.icon,
                    objectIDs: [],
                    isPlaying: false,
                    percent: percents[key] ?? 100,
                    level: 0,
                    isControlled: engine.isControlled(key),
                    isActive: false
                )
            )
        }

        next.sort {
            if $0.isPlaying != $1.isPlaying { return $0.isPlaying }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        lastPlaying = lastPlaying.filter { now.timeIntervalSince($0.value) < lingerInterval }
        presentation = presentation.filter {
            liveKeys.contains($0.key) || lastPlaying[$0.key] != nil
                || percents[$0.key] != nil || savedOutputs[$0.key] != nil || engine.isControlled($0.key)
        }
        for index in next.indices { next[index].controlState = controlState(for: next[index]) }
        rows = next
        sweepRetention(now)
        engineError = engine.lastError
        refreshOutputDevices()
        updateSuspension()
    }

    private func sweepRetention(_ now: Date) {
        let controlled = engine.controlledKeys
        guard !controlled.isEmpty else { return }
        for key in controlled where liveKeys.contains(key) { lastLive[key] = now }
        let expired = controlled.filter { now.timeIntervalSince(lastLive[$0] ?? now) > tapRetention }
        guard !expired.isEmpty else { return }
        let busy = controlled.contains { playingKeys.contains($0) }
        guard engine.isSuspended || !busy else { return }
        log.debug("retention released \(expired.map(\.raw).joined(separator: ","), privacy: .public)")
        engine.release(expired)
        for key in expired { lastLive.removeValue(forKey: key) }
        for index in rows.indices where expired.contains(rows[index].id) {
            rows[index].isControlled = false
            rows[index].isActive = false
            rows[index].level = 0
        }
    }

    private func refreshMeters() {
        let keys = engine.controlledKeys
        guard !keys.isEmpty else {
            if clipping { clipping = false }
            return
        }
        for key in keys {
            let peak = engine.takePeak(for: key)
            guard let index = rows.firstIndex(where: { $0.id == key }) else { continue }
            guard rows[index].isActive else {
                if rows[index].level != 0 { rows[index].level = 0 }
                continue
            }
            var next = max(peak, rows[index].level * 0.7)
            if next < meterFloor { next = 0 }
            guard next != rows[index].level else { continue }
            rows[index].level = next
        }
        let isClipping = engine.takeClip()
        if isClipping != clipping { clipping = isClipping }
    }
}
