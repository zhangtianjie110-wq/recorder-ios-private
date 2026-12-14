import ActivityKit
import AppIntents
import Foundation

struct ClockAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let start: Date
        let end: Date
        var isNew = false
        var showIcon = true
    }
}

struct ToggleClockIcon: LiveActivityIntent {
    static var title: LocalizedStringResource = "切换计时图标"
    static var isDiscoverable: Bool { false }
    @MainActor static var refresh: (@MainActor () async -> Void)?

    @MainActor func perform() async throws -> some IntentResult {
        let defaults = UserDefaults.standard
        defaults.set(!defaults.bool(forKey: "hideClockIcon"), forKey: "hideClockIcon")
        await Self.refresh?()
        return .result()
    }
}
