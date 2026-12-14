import ActivityKit
import Foundation

@MainActor final class RecordingClockController {
    private var activity: Activity<ClockAttributes>?
    private var pendingUpdate: Task<Void, Never>?
    func waitForUpdate() async { await pendingUpdate?.value }
    private var introduction: Task<Void, Never>?
    private var displayedState: ClockAttributes.ContentState?

    init() {
        for previous in Activity<ClockAttributes>.activities {
            Task { await previous.end(nil, dismissalPolicy: .immediate) }
        }
    }

    @discardableResult func sync(_ job: Job?, foreground: Bool, showIcon: Bool) -> String? {
        let next = job.map { ClockAttributes.ContentState(start: $0.start, end: $0.start.addingTimeInterval($0.duration), showIcon: showIcon) }
        guard displayedState != next else { return nil }
        introduction?.cancel(); introduction = nil
        guard let state = next else {
            pendingUpdate?.cancel(); pendingUpdate = nil
            if let old = activity { Task { await old.end(nil, dismissalPolicy: .immediate) } }
            activity = nil; displayedState = nil
            return nil
        }
        var initial = state
        initial.isNew = displayedState?.start != state.start && Date().timeIntervalSince(state.start) < 4
        let content = ActivityContent(state: initial, staleDate: state.end)
        if let activity {
            guard activity.activityState == .active || activity.activityState == .stale else { return nil }
            let previous = pendingUpdate
            pendingUpdate = Task {
                await previous?.value
                guard !Task.isCancelled else { return }
                await activity.update(content)
            }
        } else {
            guard foreground else { return nil }
            guard ActivityAuthorizationInfo().areActivitiesEnabled else { return "系统未允许实时活动，录制不受影响" }
            do {
                activity = try Activity.request(attributes: ClockAttributes(), content: content, pushType: nil)
            } catch {
                return "系统暂时无法显示计时，录制不受影响"
            }
        }
        displayedState = state
        if initial.isNew, let activity {
            let update = pendingUpdate
            introduction = Task {
                await update?.value
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
                await activity.update(ActivityContent(state: state, staleDate: state.end))
            }
        }
        return nil
    }
}
