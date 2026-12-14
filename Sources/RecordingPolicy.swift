import Foundation

enum RecordingPolicy {
    static let delays = [2, 4, 8, 30, 60, 120]

    enum Decision: Equatable { case stop, wait, connect }

    static func decision(stopped: Bool, expired: Bool, permitted: Bool) -> Decision {
        if stopped || expired { return .stop }
        return permitted ? .connect : .wait
    }

    static func restore(stopped: Set<UUID>?, active: Set<UUID>?, pending: [UUID]) -> (held: Set<UUID>, interrupted: Set<UUID>) {
        let interrupted = active ?? Set(pending)
        return ((stopped ?? []).union(interrupted), interrupted)
    }
}
