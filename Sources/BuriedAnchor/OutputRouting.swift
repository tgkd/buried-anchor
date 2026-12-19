import Foundation

enum OutputDestination: Hashable, Sendable {
    case systemDefault
    case device(uid: String)

    var uid: String? {
        guard case .device(let uid) = self else { return nil }
        return uid
    }
}

struct OutputDevice: Identifiable, Equatable, Sendable {
    let uid: String
    let name: String
    let isSupported: Bool

    var id: String { uid }
}

enum OutputPlacement: Equatable, Sendable {
    enum HoldReason: String, Sendable {
        case missing, unsupported

        var notice: String {
            switch self {
            case .missing: "The chosen output is not connected; this app is muted"
            case .unsupported: "The chosen output is not supported; this app is muted"
            }
        }
    }

    case primary
    case routed(uid: String)
    case held(uid: String, reason: HoldReason)

    init(_ destination: OutputDestination, systemDefault: String?, devices: [OutputDevice]) {
        guard let uid = destination.uid, uid != systemDefault else {
            self = .primary
            return
        }
        guard let device = devices.first(where: { $0.uid == uid }) else {
            self = .held(uid: uid, reason: .missing)
            return
        }
        self = device.isSupported ? .routed(uid: uid) : .held(uid: uid, reason: .unsupported)
    }

    var sinkUID: String? {
        switch self {
        case .primary: nil
        case .routed(let uid), .held(let uid, _): uid
        }
    }

    var holdReason: HoldReason? {
        guard case .held(_, let reason) = self else { return nil }
        return reason
    }
}
