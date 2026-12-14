import Foundation

struct PendingRemovals {
    private var tickets: [UUID: UUID] = [:]
    var count: Int { tickets.count }
    func contains(_ id: UUID) -> Bool { tickets[id] != nil }

    mutating func stage(_ id: UUID) -> UUID {
        let ticket = UUID()
        tickets[id] = ticket
        return ticket
    }

    mutating func finish(_ id: UUID, ticket: UUID) -> Bool {
        guard tickets[id] == ticket else { return false }
        tickets[id] = nil
        return true
    }

    mutating func undoAll() { tickets.removeAll() }
}

enum RecordingPolicy {
    static let delays = [2, 4, 8, 30, 60, 120]

    enum Decision: Equatable { case stop, wait, connect }

    static func canClean(date: Date, before cutoff: Date, favorite: Bool, pending: Bool,
                         exporting: Bool, recordingStart: Date?) -> Bool {
        guard !favorite, !pending, !exporting, date < cutoff else { return false }
        return recordingStart.map { date < $0 } ?? true
    }

    static func belongsToSession(clipSource: UUID, clipDate: Date, channel: UUID, started: Date?) -> Bool {
        guard let started else { return false }
        return clipSource == channel && clipDate >= started
    }

    static func decision(stopped: Bool, expired: Bool, permitted: Bool) -> Decision {
        if stopped || expired { return .stop }
        return permitted ? .connect : .wait
    }

    static func restore(stopped: Set<UUID>?, active: Set<UUID>?, pending: [UUID]) -> (held: Set<UUID>, interrupted: Set<UUID>) {
        let interrupted = active ?? Set(pending)
        return ((stopped ?? []).union(interrupted), interrupted)
    }
}
