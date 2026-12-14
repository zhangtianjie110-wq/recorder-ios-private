import ActivityKit
import SwiftUI
import WidgetKit

private struct ClockReadout: View {
    let state: ClockAttributes.ContentState
    let size: CGFloat

    var body: some View {
        Text(timerInterval: state.start...state.end, countsDown: false, showsHours: true)
            .font(.system(size: size, weight: .semibold, design: .rounded)).monospacedDigit()
            .foregroundStyle(Color(red: 1, green: 0.73, blue: 0.39))
            .multilineTextAlignment(.trailing).lineLimit(1).minimumScaleFactor(0.72)
    }
}

private struct ClockRing: View {
    let state: ClockAttributes.ContentState
    var body: some View {
        ProgressView(timerInterval: state.start...state.end, countsDown: false)
            .progressViewStyle(.circular).labelsHidden().tint(.orange)
            .accessibilityLabel("计时进度")
    }
}

@main struct RecordingClock: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ClockAttributes.self) { context in
            HStack(spacing: 12) {
                if context.state.showIcon {
                    ClockRing(state: context.state).frame(width: 46, height: 46)
                    Label("时针", systemImage: "clock.fill").font(.caption).foregroundStyle(.white)
                }
                ClockReadout(state: context.state, size: 36)
            }.padding(18).activityBackgroundTint(.black.opacity(0.56)).activitySystemActionForegroundColor(.orange)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) {
                    HStack {
                        if context.state.showIcon {
                            Button(intent: ToggleClockIcon()) {
                                ClockRing(state: context.state).frame(width: 52, height: 52)
                            }.buttonStyle(.plain).accessibilityLabel("隐藏图标")
                        }
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(context.state.isNew ? "新的计时" : "时针").font(.caption).foregroundStyle(.secondary)
                            if context.state.showIcon {
                                ClockReadout(state: context.state, size: 40)
                            } else {
                                Button(intent: ToggleClockIcon()) { ClockReadout(state: context.state, size: 40) }
                                    .buttonStyle(.plain).accessibilityLabel("显示图标")
                            }
                        }
                    }.padding(.horizontal, 10)
                }
            } compactLeading: {
                if context.state.showIcon { Image(systemName: "clock").font(.headline).foregroundStyle(.orange) }
            } compactTrailing: {
                ClockReadout(state: context.state, size: 14).frame(width: 66)
            } minimal: {
                if context.state.showIcon {
                    ClockRing(state: context.state)
                } else {
                    Text(timerInterval: context.state.start...context.state.end, countsDown: false, showsHours: false)
                        .font(.system(size: 9, weight: .bold)).monospacedDigit().foregroundStyle(.orange)
                        .lineLimit(1).minimumScaleFactor(0.6).multilineTextAlignment(.center)
                }
            }.keylineTint(.orange)
        }
    }
}
