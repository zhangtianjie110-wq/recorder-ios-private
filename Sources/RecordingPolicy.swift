import Foundation

struct BackgroundTime {
    static let title = "后台时间"
    private var accumulated: Duration = .zero
    private var started: ContinuousClock.Instant?

    mutating func resume(at now: ContinuousClock.Instant = .now) {
        if started == nil { started = now }
    }

    mutating func pause(at now: ContinuousClock.Instant = .now) {
        accumulated = elapsed(at: now)
        started = nil
    }

    private func elapsed(at now: ContinuousClock.Instant) -> Duration {
        accumulated + (started?.duration(to: now) ?? .zero)
    }

    func display(at now: ContinuousClock.Instant = .now) -> (subtitle: String, refreshAfter: Duration) {
        let duration = elapsed(at: now)
        let minutes = Int(duration.components.seconds / 60)
        let subtitle = minutes < 60 ? "\(minutes) 分钟" : "\(minutes / 60) 小时 \(minutes % 60) 分钟"
        return (subtitle, .seconds((minutes + 1) * 60) - duration)
    }
}

enum RoomRestriction: Equatable {
    case paid, ticket, privateRoom, group, other

    var displayName: String { self == .other ? "非公开" : "收费中" }
}

enum ChannelStatus: Equatable {
    case pending, confirming, offline, restricted(RoomRestriction), live, waitingForStream, liveUnavailable(String), failed(String)
    case verificationRequired, advertOnly

    var offersWebPreview: Bool {
        self == .verificationRequired || self == .advertOnly || self == .waitingForStream
    }

    var isLive: Bool {
        switch self {
        case .live, .restricted, .waitingForStream, .liveUnavailable: return true
        default: return false
        }
    }

    var issue: String? {
        switch self {
        case .liveUnavailable(let reason), .failed(let reason): return reason
        default: return nil
        }
    }

    var afterOfflineReport: Self {
        self == .confirming || self == .offline ? .offline : .confirming
    }

    var badge: String {
        switch self {
        case .pending: return "待检测"
        case .confirming: return "待确认"
        case .offline: return "未开播"
        case .restricted(let kind): return kind.displayName
        case .live: return "直播中"
        case .waitingForStream: return "等待直播源"
        case .verificationRequired: return "需年龄验证"
        case .advertOnly: return "仅有广告"
        case .liveUnavailable: return "直播中 · 暂不可录"
        case .failed(let reason):
            if reason.contains("拒绝访问") { return "访问被拒" }
            if reason.contains("不是公开") { return "非公开直播" }
            if reason.contains("超时") { return "连接超时" }
            if reason.contains("频率") { return "请求过频" }
            if reason.contains("找不到") { return "来源不存在" }
            if reason.contains("授权地址") { return "请更新地址" }
            if reason.contains("网络") || reason.contains("连接") { return "网络异常" }
            if reason.contains("主页") { return "状态不明" }
            if reason.contains("加密") { return "媒体受限" }
            return "来源异常"
        }
    }
}

struct ProfileSnapshot {
    static func qualityHeight(_ key: String) -> Int? {
        guard key.range(of: #"^[1-9][0-9]{2,3}([pP]([1-9][0-9]{0,2})?)?$"#, options: .regularExpression) != nil else { return nil }
        return Int(key.prefix(while: { $0.isNumber }))
    }

    static func mediaAddresses(_ links: [String], relativeTo base: URL? = nil) -> [URL] {
        var seen = Set<URL>()
        return links.compactMap { link in
            guard !link.contains("{"), !link.contains("}"), !link.contains("\\"),
                  let media = URL(string: link, relativeTo: base)?.absoluteURL,
                  media.scheme == "https", let host = media.host, !host.isEmpty,
                  media.user == nil, media.password == nil, media.pathExtension.lowercased() == "m3u8",
                  seen.insert(media).inserted else { return nil }
            return media
        }
    }

    static func requiresAgeVerification(_ page: String) -> Bool {
        let prompts = ["请验证您的年龄后观看", "请先验证年龄", "請驗證您的年齡後觀看", "verify your age to watch", "verify your age to continue"]
        guard page.contains("<"), page.contains("年龄") || page.contains("年齡") || page.range(of: "verify", options: .caseInsensitive) != nil else { return false }
        let visible = page.replacingOccurrences(of: #"(?is)<!--.*?-->|<(script|style|template|noscript)\b[^>]*>.*?</\1\s*>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+|&nbsp;"#, with: " ", options: .regularExpression).lowercased()
        return prompts.contains { visible.contains($0) }
    }

    static func previewURL(for url: URL) -> URL? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "https", let host = parts.host?.lowercased(),
              host == "stripchat.com" || host.hasSuffix(".stripchat.com"),
              parts.port == nil || parts.port == 443, parts.user == nil, parts.password == nil,
              !url.lastPathComponent.isEmpty, url.pathExtension.lowercased() != "m3u8" else { return nil }
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }

    enum State: Equatable { case offline, restricted(RoomRestriction), unknown, live, liveOnly }
    private static let restrictedFlags = ["isPrivate", "privateShow", "isPrivateShow", "isPaid", "isPaidShow", "isTicketShow", "isGroupShow", "isTicketOnly"]
    let state: State
    let playlists: [String]
    var playlist: String? { playlists.first }
    let streamName: String?
    let modelID: Int?
    let username: String?

    static func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("ShiZhen/0.1 (iOS; public profile status)", forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml,application/json;q=0.9", forHTTPHeaderField: "Accept")
        return request
    }

    init?(page: String) {
        guard let (fields, camera) = Self.targetFields(page) else { return nil }
        modelID = fields["id"] as? Int
        username = fields["username"] as? String
        let labels = ["status", "modelStatus", "showStatus"].compactMap { key in
            (fields[key] as? String)?.lowercased().filter { !$0.isWhitespace && $0 != "_" && $0 != "-" }
        }
        let live = fields["isLive"] as? Bool
        func matches(_ names: [String], flags: [String]) -> Bool {
            labels.contains(where: names.contains) || flags.contains { fields[$0] as? Bool == true }
        }
        let offline = labels.contains { ["off", "offline", "ended"].contains($0) }
        let publicLive = labels.contains { ["live", "public", "online"].contains($0) }
        if matches(["ticket", "ticketshow", "ticketonly"], flags: ["isTicketShow", "isTicketOnly"]) {
            state = .restricted(.ticket)
        } else if matches(["group", "groupshow"], flags: ["isGroupShow"]) {
            state = .restricted(.group)
        } else if matches(["private", "privateshow", "virtualprivate", "p2p"], flags: ["isPrivate", "privateShow", "isPrivateShow"]) {
            state = .restricted(.privateRoom)
        } else if matches(["paid", "paidshow"], flags: ["isPaid", "isPaidShow"]) {
            state = .restricted(.paid)
        } else if labels.contains("restricted") || labels.contains("nonpublic") {
            state = .restricted(.other)
        } else if (offline && (publicLive || live == true)) || (publicLive && live == false) {
            state = .unknown
        } else if offline || live == false {
            state = .offline
        } else if publicLive && labels.allSatisfy({ ["live", "public", "online"].contains($0) }) {
            state = labels.contains("public") ? .live : .liveOnly
        } else if labels.isEmpty && live == true {
            state = .liveOnly
        } else {
            state = .unknown
        }
        var seen = Set<String>()
        let links = Self.playbackLinks(fields) + Self.playbackLinks(camera)
        playlists = links.compactMap { raw in
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "&amp;", with: "&")
            return !value.isEmpty && seen.insert(value).inserted ? value : nil
        }
        streamName = fields["streamName"] as? String
    }

    private static func playbackLinks(_ fields: [String: Any], depth: Int = 0) -> [String] {
        guard depth <= 4 else { return [] }
        var keys = ["hlsPlaylist", "hlsUrl", "playlistUrl", "masterPlaylistUrl", "hls", "playback", "stream", "sources", "urls"]
        if depth > 0 {
            keys += ["src", "url", "original", "master", "playlist"]
            keys += fields.keys.filter { qualityHeight($0) != nil }.sorted()
        }
        var links: [String] = []
        for key in keys {
            guard let value = fields[key] else { continue }
            for entry in (value as? [Any]) ?? [value] {
                if let link = entry as? String { links.append(link) }
                else if let nested = entry as? [String: Any] {
                    links += playbackLinks(nested, depth: depth + 1)
                }
            }
        }
        return links
    }

    private static func targetFields(_ page: String) -> ([String: Any], [String: Any])? {
        typealias Object = [String: Any]
        guard let marker = page.range(of: #""viewCamBase"\s*:\s*\{"#, options: [.regularExpression, .caseInsensitive]) else {
            guard let root = try? JSONSerialization.jsonObject(with: Data(page.utf8)) as? Object,
                  root["viewCamBase"] == nil, root["modelStatus"] != nil || root["showStatus"] != nil || root["isLive"] != nil else { return nil }
            return (root, [:])
        }
        let bytes = page.utf8
        let start = bytes.index(before: marker.upperBound)
        var depth = 0, quoted = false, escaped = false
        for index in bytes[start...].indices {
            let byte = bytes[index]
            if escaped { escaped = false; continue }
            if quoted && byte == 92 { escaped = true; continue }
            if byte == 34 { quoted.toggle(); continue }
            if quoted { continue }
            if byte == 123 { depth += 1 }
            if byte == 125 {
                depth -= 1
                if depth != 0 { continue }
                guard let camera = try? JSONSerialization.jsonObject(with: Data(bytes[start...index])) as? Object,
                      var model = camera["model"] as? Object else { return nil }
                for key in restrictedFlags where camera[key] as? Bool == true {
                    model[key] = true
                }
                for key in ["status", "modelStatus", "showStatus", "isLive"] {
                    guard let value = camera[key], !(value is NSNull) else { continue }
                    if let original = model[key] as? NSObject, !(original is NSNull), !original.isEqual(value) {
                        return nil
                    }
                    model[key] = value
                }
                for key in ["hlsPlaylist", "hlsUrl", "playlistUrl", "streamName"] where (model[key] as? String ?? "").isEmpty {
                    model[key] = camera[key]
                }
                return (model, camera)
            }
        }
        return nil
    }
}

struct HLSVariant {
    static func isAdvertOnly(_ lines: [String]) -> Bool {
        lines.contains("#EXT-X-ENDLIST") && lines.contains("#EXT-X-PLAYLIST-TYPE:VOD") &&
        lines.contains { $0 == "#EXT-X-MOUFLON-ADVERT" || $0.hasPrefix("#EXT-X-MOUFLON-ADVERT:") } &&
        lines.filter { $0.hasPrefix("#EXTINF:") }.count == 1
    }

    let width: Int
    let height: Int
    let bandwidth: Int
    let averageBandwidth: Int?
    let frameRate: Double
    let url: URL
    private var pixels: Int { width * height }

    init(info: String, url: URL) {
        let fields = info.dropFirst("#EXT-X-STREAM-INF:".count).split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
        func value(_ name: String) -> String {
            guard let field = fields.first(where: { $0.hasPrefix(name + "=") }) else { return "" }
            return field.dropFirst(name.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        }
        let dimensions = value("RESOLUTION").split(separator: "X", omittingEmptySubsequences: false)
        if dimensions.count == 2, let horizontal = Int32(dimensions[0]), let vertical = Int32(dimensions[1]),
           horizontal > 0, vertical > 0 {
            width = Int(horizontal); height = Int(vertical)
        } else {
            width = 0; height = 0
        }
        averageBandwidth = Int(value("AVERAGE-BANDWIDTH"))
        bandwidth = averageBandwidth ?? Int(value("BANDWIDTH")) ?? 0
        let rate = Double(value("FRAME-RATE")) ?? 0
        frameRate = rate.isFinite && rate > 0 ? rate : 0
        self.url = url
    }

    func acceptsBackup(fps: Double, bitrate: Int64) -> Bool {
        let minimumFPS = frameRate == 60 ? 59.94 : frameRate
        return fps >= minimumFPS && bitrate >= Int64(averageBandwidth ?? 0)
    }

    var rank: (Int, Double, Int) { (pixels, frameRate, bandwidth) }

    var reconnectRank: (Int, Int, Double) {
        guard pixels > 0 else { return (pixels, bandwidth, frameRate) }
        let rate = (29...30).contains(frameRate) ? 30.0 : frameRate
        return (pixels, 0, rate)
    }

    func matchesQuality(of best: Self) -> Bool {
        rank == best.rank || (pixels > 0 && width == best.width && height == best.height && frameRate == best.frameRate)
    }

    static func select(_ variants: [Self]) -> Self? {
        variants.max { $0.rank < $1.rank }
    }
}

struct DirectPreviewBuffer {
    static let queueLimit = 4
    private var seconds = 0.0
    private(set) var playing = false

    mutating func enqueue(seconds duration: Double, count: Int, ended: Bool) {
        if count == 1 {
            playing = false
            seconds = 0
        }
        guard !playing else { return }
        seconds += duration
        playing = ended || count >= 3 || (count >= 2 && seconds >= 5.5)
    }
}

struct PreviewRetry {
    private(set) var bufferDuration = 6.0
    var canRetry: Bool { attempt < 3 }

    static func isTerminalFailure(_ code: Int32) -> Bool {
        code == -2 || code == -3
    }

    private(set) var attempt = 0
    private var playingSince: ContinuousClock.Instant?
    private var stalledSince: ContinuousClock.Instant?

    mutating func observe(advancing: Bool, at now: ContinuousClock.Instant = .now) -> Bool {
        if advancing {
            stalledSince = nil
            if playingSince == nil { playingSince = now }
            if let playingSince, now - playingSince >= .seconds(30) { attempt = 0; bufferDuration = 6 }
            return false
        }
        playingSince = nil
        if stalledSince == nil { stalledSince = now }
        if now - (stalledSince ?? now) >= .seconds(2) { bufferDuration = 12 }
        return now - (stalledSince ?? now) >= .seconds(12)
    }

    mutating func retry() -> Bool {
        playingSince = nil
        stalledSince = nil
        guard canRetry else { return false }
        attempt += 1
        return true
    }
}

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

struct WriteStability {
    private var first: ContinuousClock.Instant?
    private var last: ContinuousClock.Instant?

    mutating func advanced(at now: ContinuousClock.Instant = .now) -> Bool {
        if let last, now - last > .seconds(12) { first = nil }
        last = now
        if first == nil { first = now }
        return now - (first ?? now) >= .seconds(30)
    }
}

struct InspectionBackoff {
    private var failures: [UUID: (count: Int, until: ContinuousClock.Instant)] = [:]

    mutating func failed(_ id: UUID, transient: Bool, now: ContinuousClock.Instant = .now) {
        let count = min(5, (failures[id]?.count ?? 0) + 1)
        let delay = min(300, (transient ? 15 : 60) << (count - 1))
        failures[id] = (count, now.advanced(by: .seconds(delay)))
    }

    mutating func clear(_ id: UUID) { failures[id] = nil }

    func ready(_ id: UUID, now: ContinuousClock.Instant = .now) -> Bool {
        guard let entry = failures[id] else { return true }
        return now >= entry.until
    }
}

struct InspectionPass {
    private(set) var current = UUID()
    private var invalidated = Set<UUID>()

    mutating func begin() -> UUID {
        current = UUID()
        invalidated.removeAll(keepingCapacity: true)
        return current
    }

    mutating func invalidate(_ id: UUID) { invalidated.insert(id) }

    func accepts(_ id: UUID, pass: UUID) -> Bool {
        current == pass && !invalidated.contains(id)
    }
}

struct RecordingQueue {
    private(set) var waiting: [UUID] = []
    private var recovery: [UUID: (retryAt: ContinuousClock.Instant, deadline: ContinuousClock.Instant)] = [:]
    private var roomPauses: [UUID: Duration] = [:]

    mutating func remove(_ id: UUID) {
        waiting.removeAll { $0 == id }
        recovery[id] = nil
        roomPauses[id] = nil
    }

    mutating func pauseForRoom(_ id: UUID, remaining: Duration) {
        remove(id)
        if remaining > .zero { roomPauses[id] = remaining }
    }

    mutating func deferRecovery(_ id: UUID, deadline: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) {
        remove(id)
        let retryAt = now.advanced(by: .seconds(60))
        if retryAt < deadline { recovery[id] = (retryAt, deadline) }
    }

    enum Admission: Equatable {
        case start, resume(ContinuousClock.Instant), skip
    }

    func admission(_ id: UUID, held: Bool, now: ContinuousClock.Instant = .now) -> Admission {
        guard held else { return .start }
        if let remaining = roomPauses[id] { return .resume(now.advanced(by: remaining)) }
        guard let entry = recovery[id], entry.retryAt <= now, now < entry.deadline else { return .skip }
        return .resume(entry.deadline)
    }

    mutating func order(_ ids: [UUID], pinned: Set<UUID>, held: Set<UUID> = [], now: ContinuousClock.Instant = .now) -> [UUID] {
        let eligible = Set(ids)
        roomPauses = roomPauses.filter { eligible.contains($0.key) }
        waiting.removeAll { !eligible.contains($0) }
        recovery = recovery.filter { eligible.contains($0.key) && now < $0.value.deadline }
        var seen = Set(waiting)
        let candidates = waiting + ids.filter { seen.insert($0).inserted }
        var priority: [UUID] = [], regular: [UUID] = [], monitorOnly: [UUID] = []
        for id in candidates {
            if admission(id, held: held.contains(id), now: now) == .skip { monitorOnly.append(id) }
            else if pinned.contains(id) { priority.append(id) }
            else { regular.append(id) }
        }
        return priority + regular + monitorOnly
    }

    mutating func enqueue(_ id: UUID) {
        if !waiting.contains(id) { waiting.append(id) }
    }

    mutating func dequeue(_ id: UUID) { waiting.removeAll { $0 == id } }
}

enum RecordingPolicy {
    static func limit(_ value: Int) -> Int { min(5, max(1, value)) }

    static func confirmedMissing(_ error: Error) -> Bool {
        guard let error = error as? CocoaError else { return false }
        return error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile
    }

    static func validMedia(playable: Bool, duration: Double, audio: Double, video: Double, bytes: Int) -> Bool {
        playable && bytes > 0 && [duration, audio, video].allSatisfy { $0.isFinite && $0 > 0 }
    }

    static func shouldFinishInBackground(continued: Bool, expired: Bool, timeRemaining: Double) -> Bool {
        !continued && (expired || timeRemaining <= 8)
    }

    static let delays = [2, 4, 8, 30, 60, 120]

    enum Retry: Equatable { case stop, reconnect(Int), deferRecovery }

    static func retry(transient: Bool, attempts: Int, automatic: Bool) -> Retry {
        guard transient else { return .stop }
        if delays.indices.contains(attempts) { return .reconnect(delays[attempts]) }
        return automatic ? .deferRecovery : .stop
    }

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
