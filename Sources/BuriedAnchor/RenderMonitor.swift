import CoreAudio
import Foundation

struct RenderMonitor {
    static let stallWindow: TimeInterval = 1.5
    static let maxStallRestarts = 2
    static let stallChainWindow: TimeInterval = 30
    static let abandonChainWindow: TimeInterval = 120

    struct Observation {
        var progress: RenderProgress
        var since: TimeInterval
    }

    var observation: Observation?
    var stalledGraphs = 0
    var lastStall: TimeInterval?
    var awaitingRecovery = false
    var abandonedGraphs = 0
    var lastAbandon: TimeInterval?
    var confirmedEpoch: UInt64?
    var applied: [SourceID: Float] = [:]

    func acceptedGain(_ key: SourceID) -> Float {
        applied[key] ?? 1
    }

    mutating func recordStall(at time: TimeInterval) {
        if let lastStall, time - lastStall >= Self.stallChainWindow { stalledGraphs = 0 }
        stalledGraphs += 1
        lastStall = time
        observation = nil
        awaitingRecovery = true
    }

    mutating func clearStalls() {
        stalledGraphs = 0
        lastStall = nil
        awaitingRecovery = false
    }
}

extension AudioCoordinator {
    func pushGain(_ key: SourceID) {
        guard let gain = requests[key]?.gain else { return }
        if gain <= monitor.acceptedGain(key) {
            acceptGain(gain, key: key)
            return
        }
        let output = hardware.defaultOutputUID()
        let confirmed = !running || monitor.confirmedEpoch == renderer.epoch
        if confirmed, let output, output == route?.uid {
            acceptGain(gain, key: key)
            return
        }
        DiagnosticLog.record("gain.pending", "source=\(key.raw) requested=\(gain) applied=\(monitor.acceptedGain(key)) epoch=\(renderer.epoch) confirmed=\(confirmed) route=\(route?.uid ?? "-") output=\(output ?? "unknown")")
        if let output, output != route?.uid {
            invalidate(reason: "default output differs from the graph route")
        }
    }

    func startGain(_ key: SourceID) -> Float {
        guard let requested = requests[key]?.gain else { return 1 }
        let gain = min(requested, monitor.acceptedGain(key))
        monitor.applied[key] = gain
        return gain
    }

    func superviseRendering() {
        monitor.applied = monitor.applied.filter { key, _ in
            requests[key].map { !bypasses($0.gain) } ?? false
        }
        guard !dirty else { return }
        confirmGains()
        guard !dirty else { return }
        detectStall()
    }

    func systemWillSleep() {
        monitor.observation = nil
    }

    func monitorDiagnostics() -> [String] {
        let progress = renderer.progress
        let stalledFor = monitor.observation.map { String(format: "%.1f", now() - $0.since) } ?? "-"
        let lastStall = monitor.lastStall.map { String(format: "%.1f", now() - $0) } ?? "-"
        let confirmed = running && monitor.confirmedEpoch == progress.epoch
        return ["render epoch=\(progress.epoch) callbacks=\(progress.callbacks) frames=\(progress.frames) confirmed=\(confirmed) sinceProgress=\(stalledFor) stalledGraphs=\(monitor.stalledGraphs) sinceStall=\(lastStall)"]
            + pendingGains.map { key, gain in
                "pending \(key.raw) requested=\(gain) applied=\(monitor.acceptedGain(key))"
            }
    }

    private var pendingGains: [(key: SourceID, gain: Float)] {
        order.compactMap { key in
            guard let gain = requests[key]?.gain, !bypasses(gain), gain > monitor.acceptedGain(key) else { return nil }
            return (key, gain)
        }
    }

    private func acceptGain(_ gain: Float, key: SourceID) {
        monitor.applied[key] = gain
        guard let slot = order.firstIndex(of: key) else { return }
        renderer.setGain(gain, slot: slot)
    }

    private func confirmGains() {
        let progress = renderer.progress
        guard running, lastError == nil, progress.frames > 0 else { return }
        let pending = pendingGains
        let unconfirmed = monitor.confirmedEpoch != progress.epoch
        guard unconfirmed || !pending.isEmpty, let output = hardware.defaultOutputUID() else { return }
        guard output == route?.uid else {
            invalidate(reason: "default output differs from the graph route")
            return
        }
        if unconfirmed {
            monitor.confirmedEpoch = progress.epoch
            DiagnosticLog.record("gain.confirmed", "epoch=\(progress.epoch) route=\(output) frames=\(progress.frames)")
        }
        for (key, gain) in pending {
            DiagnosticLog.record("gain.released", "source=\(key.raw) from=\(monitor.acceptedGain(key)) to=\(gain) epoch=\(progress.epoch)")
            acceptGain(gain, key: key)
        }
    }

    private func detectStall() {
        guard running, lastError == nil, hasAudiblePlayback else {
            monitor.observation = nil
            return
        }
        let progress = renderer.progress
        guard let observation = monitor.observation, observation.progress.epoch == progress.epoch else {
            monitor.observation = .init(progress: progress, since: now())
            return
        }
        guard observation.progress.frames == progress.frames else {
            if monitor.awaitingRecovery {
                monitor.awaitingRecovery = false
                DiagnosticLog.record("render.recovered", "epoch=\(progress.epoch) frames=\(progress.frames) stalledGraphs=\(monitor.stalledGraphs)")
            }
            monitor.observation = .init(progress: progress, since: now())
            return
        }
        guard now() - observation.since >= RenderMonitor.stallWindow else { return }
        monitor.recordStall(at: now())
        let detail = "epoch=\(progress.epoch) callbacks=\(progress.callbacks - observation.progress.callbacks) frames=\(progress.frames) attempt=\(monitor.stalledGraphs)"
        DiagnosticLog.record("render.stalled", detail)
        if monitor.stalledGraphs > RenderMonitor.maxStallRestarts {
            abandonStalledGraph(detail)
        } else {
            invalidate(reason: "rendering stalled")
        }
    }

    private func abandonStalledGraph(_ detail: String) {
        DiagnosticLog.record("render.stallAbandoned", detail)
        monitor.clearStalls()
        do {
            for key in sortedTapKeys { try setBehavior(.muted, key: key) }
            try stopGraph()
        } catch {
            recordFailure(error)
            return
        }
        let failure = AudioFailure(message: "Audio rendering stopped again after \(RenderMonitor.maxStallRestarts) restarts")
        guard sink == .systemDefault else {
            if let lastAbandon = monitor.lastAbandon, now() - lastAbandon >= RenderMonitor.abandonChainWindow {
                monitor.abandonedGraphs = 0
            }
            monitor.lastAbandon = now()
            retryIndex = monitor.abandonedGraphs
            monitor.abandonedGraphs += 1
            recordFailure(failure)
            return
        }
        recordFailure(failure)
        retryAt = nil
    }
}
