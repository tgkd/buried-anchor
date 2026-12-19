import AVFAudio
import Foundation
import Observation

@MainActor
protocol ClipPlayer: AnyObject {
    var volume: Float { get set }
    var isPlaying: Bool { get }
    func play() -> Bool
}

extension AVAudioPlayer: ClipPlayer {}

@MainActor
@Observable
final class HookSounds {
    private let defaults: UserDefaults
    private static let volumeKey = "hookSoundPercent"
    private static let restoreKey = "hookSoundBeforeMute"
    private var players: [URL: any ClipPlayer] = [:]
    private(set) var percent: Double
    var isPlaying: Bool { !players.isEmpty }

    init(defaults: UserDefaults = .standard, initialPercent: Double) {
        self.defaults = defaults
        let saved = defaults.object(forKey: Self.volumeKey) as? Double ?? initialPercent
        percent = saved.isFinite ? min(max(saved, 0), 100).rounded() : 0
    }

    func saveInitialVolume() {
        if defaults.object(forKey: Self.volumeKey) == nil {
            defaults.set(percent, forKey: Self.volumeKey)
        }
    }

    func setPercent(_ value: Double) {
        guard value.isFinite else { return }
        percent = min(max(value, 0), 100).rounded()
        defaults.set(percent, forKey: Self.volumeKey)
        for player in players.values { player.volume = Float(percent / 100) }
    }

    func toggleMute() {
        if percent > 0 {
            defaults.set(percent, forKey: Self.restoreKey)
            setPercent(0)
        } else {
            let previous = defaults.double(forKey: Self.restoreKey)
            setPercent(previous > 0 ? previous : 100)
        }
    }

    func removeFinished() {
        guard !players.isEmpty else { return }
        for (url, player) in players where !player.isPlaying {
            players.removeValue(forKey: url)
        }
    }

    func play(_ url: URL, makePlayer: @MainActor (URL) throws -> any ClipPlayer = HookSounds.load) {
        guard url.isFileURL, percent > 0, players[url]?.isPlaying != true else { return }
        removeFinished()
        guard players.count < 8 else { return }
        do {
            let player = try makePlayer(url)
            player.volume = Float(percent / 100)
            guard player.play() else {
                DiagnosticLog.record("clip.failed", "start")
                return
            }
            players[url] = player
            DiagnosticLog.record("clip.started", "percent=\(percent) volume=\(player.volume)")
        } catch {
            DiagnosticLog.record("clip.failed", "code=\((error as NSError).code)")
        }
    }

    private static func load(_ url: URL) throws -> any ClipPlayer {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize, size <= 10_000_000 else {
            throw CocoaError(.fileReadTooLarge)
        }
        let player = try AVAudioPlayer(contentsOf: url)
        guard player.duration <= 30 else { throw CocoaError(.fileReadTooLarge) }
        return player
    }
}
