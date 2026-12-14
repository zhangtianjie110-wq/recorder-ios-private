import Foundation

let manual = UUID(), interrupted = UUID()
let legacy = RecordingPolicy.restore(stopped: nil, active: nil, pending: [interrupted, interrupted])
precondition(legacy.interrupted == [interrupted] && legacy.held == [interrupted])
let first = RecordingPolicy.restore(stopped: [manual], active: [interrupted], pending: [])
precondition(first.held == [manual, interrupted] && first.interrupted == [interrupted])
let second = RecordingPolicy.restore(stopped: first.held, active: [], pending: [interrupted, manual])
precondition(second.held == first.held && second.interrupted.isEmpty)
for permitted in [true, false] {
    precondition(RecordingPolicy.decision(stopped: true, expired: false, permitted: permitted) == .stop)
    precondition(RecordingPolicy.decision(stopped: false, expired: true, permitted: permitted) == .stop)
    precondition(RecordingPolicy.decision(stopped: false, expired: false, permitted: permitted) == (permitted ? .connect : .wait))
}
precondition(RecordingPolicy.delays == [2, 4, 8, 30, 60, 120])
print("Recording policy checks passed")
