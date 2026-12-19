import CoreAudio
import Foundation

struct RenderMonitor {
}

extension AudioCoordinator {
    func pushGain(_ key: SourceID) {
        guard let slot = order.firstIndex(of: key), let gain = requests[key]?.gain else { return }
        renderer.setGain(gain, slot: slot)
    }

    func startGain(_ key: SourceID) -> Float {
        requests[key]?.gain ?? 1
    }

    func superviseRendering() {
    }

    func systemWillSleep() {
    }

    func monitorDiagnostics() -> [String] {
        []
    }
}
