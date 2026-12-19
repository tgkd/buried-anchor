import Foundation

enum OutputDestination: Hashable, Sendable {
    case systemDefault
    case device(uid: String)
}

struct OutputDevice: Identifiable, Equatable, Sendable {
    let uid: String
    let name: String
    let isSupported: Bool

    var id: String { uid }
}
