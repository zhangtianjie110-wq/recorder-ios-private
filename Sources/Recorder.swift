import SwiftUI
import BackgroundTasks
import AVFoundation
import Photos
import Network
import UserNotifications

struct Channel: Identifiable, Codable {
    var id = UUID()
    var name: String
    var url: URL
    var missingAddress: Bool { url.host == "missing.invalid" }
    var needsVault: Bool { !profile || url.query != nil || url.fragment != nil }
    var saved = false
    var duocai: Bool?
    var expired: Bool {
        guard direct, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        for item in items where ["expire", "expires"].contains(item.name.lowercased()) {
            if let value = item.value, let stamp = Double(value), stamp > 0, stamp.isFinite {
                return (stamp >= 1e12 ? stamp / 1000 : stamp) <= Date().timeIntervalSince1970
            }
        }
        return false
    }
    var directLabel: String { duocai == true ? "多彩" : "RTMP" }
    var direct: Bool { ["rtmp", "rtmps"].contains(url.scheme ?? "") }
    var profile: Bool { !direct && url.pathExtension.lowercased() != "m3u8" }
    var key: String {
        if profile { return url.lastPathComponent.lowercased() }
        guard direct, url.path.range(of: "^/live/[0-9]+$", options: .regularExpression) != nil,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        let remaining = parts.queryItems?.filter { !["token", "t", "expire", "expires"].contains($0.name.lowercased()) } ?? []
        parts.queryItems = remaining.isEmpty ? nil : remaining
        parts.fragment = nil
        return parts.string ?? url.absoluteString
    }
}

struct Clip: Codable, Identifiable {
    var id = UUID()
    let source: UUID
    let name: String
    var date = Date()
    var bytes: Int64 = 0
    var seconds = 0.0
    var url: URL { URL.documentsDirectory.appending(path: id.uuidString + ".mp4") }
}

struct Notice: Identifiable, Codable {
    var id = UUID()
    var date = Date()
    var title: String
    var text: String
    var channel: UUID?
    var clip: UUID?
    var unread = true
}

struct Library: Codable {
    var channels: [Channel] = []
    var clips: [Clip] = []
    var events: [String] = []
    var notices: [Notice] = []
    var pending: [Clip] = []
}

extension Double {
    var clock: String {
        let value = Int(max(0, self))
        return String(format: "%02d:%02d:%02d", value / 3600, value / 60 % 60, value % 60)
    }
}
func sizeText(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

final class Bridge: @unchecked Sendable {
    let pointer: OpaquePointer
    init?() { guard let ptr = capture_create() else { return nil }; pointer = ptr }
    deinit { capture_destroy(pointer) }
    func run(_ url: URL, _ file: URL, _ limit: Int64, _ duration: Double, preview: Bool = false) async -> Int32 {
        await Task.detached(priority: .utility) { [self] in
            capture_run(pointer, url.absoluteString, file.path, limit, duration, preview ? 1 : 0)
        }.value
    }
}

@MainActor @Observable final class Job {
    let channel: Channel
    let start = Date()
    let duration: Double
    var bytes: Int64 = 0
    var seconds = 0.0
    var status = "正在连接"
    var reason: String?
    var media: Bridge?
    var background: BGContinuedProcessingTask?
    var identifier: String?
    var lastWrite: Date?
    var attempts = 0
    var lastClip: UUID?
    var currentClip: Clip?
    var worker: Task<Void, Never>?
    var networkInterrupted = false
    var backgroundExpired = false
    var finalizing = false
    init(_ channel: Channel, minutes: Int) { self.channel = channel; duration = Double(min(720, max(5, minutes))) * 60 }
    func stop(_ message: String = "手动停止") {
        reason = reason ?? message; status = "正在保存"
        if media == nil && !finalizing { worker?.cancel() }
        if let media { capture_stop(media.pointer) }
    }
}

@MainActor @Observable final class Recorder {
    private let index = URL.documentsDirectory.appending(path: "library.json")
    private var vaulted: [UUID: URL] = [:]
    let defaults = UserDefaults.standard
    var library = Library()
    var jobs: [UUID: Job] = [:]
    var warning: String?
    var locked = false
    var available: Int64 = 0
    var capacity: Int64 = 0
    var online: Set<UUID> = []
    var held: Set<UUID> = []
    var states: [UUID: String] = [:]
    var trash: Clip?
    private var exporting: Set<UUID> = []
    private var lastCleanup: Date?
    private var lastStorageCheck = Date.distantPast
    func stageRemoval(_ clip: Clip) {
        trash = clip
        Task {
            try? await Task.sleep(for: .seconds(5))
            guard trash?.id == clip.id else { return }
            trash = nil; remove(clip); storage()
        }
    }
    var wifi = false
    private let network = NWPathMonitor()
    private var low = false
    var connected = false
    var permitted: Bool { connected && (wifi || defaults.bool(forKey: "cellular")) }
    private var offlineOnce: Set<UUID> = []
    private var retryAfter: [UUID: ContinuousClock.Instant] = [:]
    private var monitorReader: StreamReader?
    private var monitorWiFiOnly = true
    var used: Double { capacity > 0 ? 1 - Double(available) / Double(capacity) : 0 }
    init() {
        defaults.register(defaults: ["minutes": 180, "split": 2.0, "concurrent": 2, "interval": 60, "auto": true, "retention": 30])
        if FileManager.default.fileExists(atPath: index.path) {
            do {
                library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: index))
                var migrate = false
                for index in library.channels.indices {
                    let channel = library.channels[index]
                    if channel.missingAddress {
                        if let url = AddressVault.read(channel.id) {
                            library.channels[index].url = url; vaulted[channel.id] = url
                        } else { states[channel.id] = "请左滑更新授权地址" }
                    } else if channel.needsVault { migrate = true }
                }
                if migrate { save() }
            }
            catch { locked = true; warning = "目录读取失败，已保护原文件"; return }
        }
        network.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                self.wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
                self.connected = path.status == .satisfied
                self.enforceNetwork()
            }
        }
        network.start(queue: DispatchQueue(label: "recorder.path"))
        storage()
        let interrupted = library.pending
        Task { for clip in interrupted { await finalize(clip, recovery: true) } }
    }
    func enforceNetwork() {
        if !permitted {
            for job in jobs.values {
                guard job.reason == nil else { continue }
                job.networkInterrupted = true
                if let media = job.media { capture_stop(media.pointer) }
                job.status = "等待可用网络"
            }
        }
    }
    func storage(shared: Bool = false) {
        if shared && Date().timeIntervalSince(lastStorageCheck) < 0.9 { return }
        lastStorageCheck = Date()
        let info = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        available = Int64(info?.volumeAvailableCapacity ?? 0)
        capacity = Int64(info?.volumeTotalCapacity ?? 0)
        if used > 0.85 && !low { notice("存储快满", "手机已用 \(Int(used * 100))%，建议清理录像") }
        low = used > 0.85
    }
    func save() {
        guard !locked else { return }
        do {
            var snapshot = library
            for index in snapshot.channels.indices {
                let channel = snapshot.channels[index]
                guard channel.needsVault, !channel.missingAddress else { continue }
                if vaulted[channel.id] != channel.url {
                    try AddressVault.store(channel)
                    vaulted[channel.id] = channel.url
                }
                let placeholder = channel.direct ? "rtmps://missing.invalid/live" : "https://missing.invalid/media.m3u8"
                guard let url = URL(string: placeholder) else { throw StreamIssue("无法保护地址") }
                snapshot.channels[index].url = url
            }
            try JSONEncoder().encode(snapshot).write(to: index, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            for id in Array(vaulted.keys) where !snapshot.channels.contains(where: { $0.id == id && $0.missingAddress }) {
                AddressVault.remove(id); vaulted[id] = nil
            }
        }
        catch { locked = true; warning = (error as? StreamIssue)?.message ?? "目录写入失败"; for job in jobs.values { job.stop("写入异常") } }
    }
    func log(_ text: String) {
        library.events.insert(Date().formatted(date: .numeric, time: .standard) + "  " + text, at: 0)
        library.events = Array(library.events.prefix(200)); save()
    }
    func notice(_ title: String, _ text: String, _ channel: UUID? = nil, _ clip: UUID? = nil) {
        let item = Notice(title: title, text: text, channel: channel, clip: clip)
        library.notices.insert(item, at: 0); library.notices = Array(library.notices.prefix(300)); save()
        let content = UNMutableNotificationContent(); content.title = title; content.body = "打开录制助手查看详情"
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: item.id.uuidString, content: content, trigger: nil), withCompletionHandler: nil)
    }
    func check() async {
        guard permitted, !locked else { return }
        let monitored = Set(library.channels.filter { !$0.saved }.map(\.id))
        retryAfter = retryAfter.filter { monitored.contains($0.key) }
        let wifiOnly = !defaults.bool(forKey: "cellular")
        if monitorReader == nil || monitorWiFiOnly != wifiOnly {
            monitorWiFiOnly = wifiOnly
            monitorReader = StreamReader(wifiOnly: wifiOnly)
        }
        guard let reader = monitorReader else { return }
        let quality = defaults.integer(forKey: "quality")
        let queue = library.channels.filter { !$0.saved && !$0.direct && !$0.missingAddress && jobs[$0.id] == nil }
        await withTaskGroup(of: (Channel, URL?, Bool).self) { group in
            var next = 0
            while next < queue.count || !group.isEmpty {
                guard !Task.isCancelled, permitted, !locked else { group.cancelAll(); return }
                if next < queue.count {
                    let channel = queue[next]
                    next += 1
                    group.addTask {
                        do { return (channel, try await reader.inspect(channel, quality: quality), true) }
                        catch { return (channel, nil, false) }
                    }
                    if next < 3 && next < queue.count { continue }
                }
                guard let (channel, url, valid) = await group.next() else { break }
                let id = channel.id
                guard !Task.isCancelled, permitted, !locked, jobs[id] == nil, library.channels.contains(where: { $0.id == id && !$0.saved && $0.url == channel.url }) else { continue }
                guard valid else {
                    offlineOnce.remove(id); states[id] = "状态未知，稍后重试"; continue
                }
                if let url {
                    offlineOnce.remove(id)
                    if online.insert(id).inserted { notice("开播提醒", channel.name + " · 已开播", id) }
                    if !held.contains(id), let deadline = retryAfter[id], ContinuousClock.now < deadline {
                        states[id] = "连接失败 · 等待补试"
                        continue
                    }
                    states[id] = held.contains(id) ? "本场已停止 · 可手动录制" : "直播中 · 等待录制"
                    if jobs[id] == nil && !held.contains(id) && defaults.bool(forKey: "auto") && jobs.count < defaults.integer(forKey: "concurrent") {
                        start(channel, resolved: url)
                    }
                } else if !offlineOnce.insert(id).inserted {
                    online.remove(id); held.remove(id); retryAfter[id] = nil; states[id] = "未开播"
                } else {
                    states[id] = "等待确认下播"
                }
            }
        }
    }
    func start(_ channel: Channel, resolved: URL? = nil) {
        guard library.channels.contains(where: { $0.id == channel.id && $0.url == channel.url }) else {
            warning = "来源已变更，请重新选择"; return
        }
        guard !channel.missingAddress else { warning = "请左滑更新授权地址"; return }
        offlineOnce.remove(channel.id)
        guard !channel.expired else { warning = "\(channel.directLabel)授权地址已过期，请更新地址"; return }
        guard permitted else { warning = "请连接 Wi-Fi 或在通用中允许蜂窝网络"; return }
        guard !locked, jobs[channel.id] == nil, jobs.count < defaults.integer(forKey: "concurrent") else { warning = "任务已启动或已达同时录制上限"; return }
        let job = Job(channel, minutes: defaults.integer(forKey: "minutes"))
        jobs[channel.id] = job; held.insert(channel.id)
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        log("开始任务 · 目标 \(job.duration.clock)")
        guard !locked, job.reason == nil else {
            jobs[channel.id] = nil; held.remove(channel.id)
            if jobs.isEmpty { UIApplication.shared.isIdleTimerDisabled = false; UIDevice.current.isBatteryMonitoringEnabled = false }
            return
        }
        if resolved == nil { requestBackground(job) }
        job.worker = Task { await record(job, resolved) }
    }
    private func record(_ job: Job, _ resolved: URL?) async {
        let channel = job.channel
        let battery = UIDevice.current.batteryLevel
        var source = resolved
        var continuation: Bridge?
        var invalidSegment = false
        var reason = "达到设定时间"
        var announced = false
        var consecutiveRetries = 0
        var connectionFailed = false
        let deadline = ContinuousClock.now.advanced(by: .seconds(job.duration))
        let splitGB = defaults.double(forKey: "split")
        let splitBytes = Int64((splitGB.isFinite ? min(5, max(1.8, splitGB)) : 2) * 1e9)
        while job.reason == nil && ContinuousClock.now < deadline {
            if !permitted {
                continuation = nil; source = nil
                job.status = "等待可用网络"
                let until = min(deadline, ContinuousClock.now.advanced(by: .seconds(120)))
                while !permitted && job.reason == nil && ContinuousClock.now < until {
                    try? await Task.sleep(for: .seconds(1))
                }
                guard job.reason == nil, ContinuousClock.now < deadline else { break }
                guard permitted else { reason = "网络等待超时"; connectionFailed = true; break }
                continue
            }
            job.networkInterrupted = false
            if continuation == nil && channel.expired { reason = "授权地址已过期，请更新地址"; break }
            do {
                guard permitted else { throw StreamIssue("等待可用网络") }
                if source == nil {
                    let reader = StreamReader(wifiOnly: !defaults.bool(forKey: "cellular"))
                    source = try await reader.inspect(channel, quality: defaults.integer(forKey: "quality"))
                }
                guard let address = source else { reason = job.lastClip == nil ? "未开播或已结束" : "直播结束"; break }
                guard job.reason == nil, let bridge = continuation ?? Bridge() else { reason = "无法启动录制"; break }
                guard ContinuousClock.now < deadline else { reason = "达到设定时间"; break }
                continuation = nil
                guard permitted, !job.networkInterrupted else { throw StreamIssue("等待可用网络") }
                storage()
                guard ensureSpace() else { reason = "存储不足"; break }
                let clip = Clip(source: channel.id, name: channel.name)
                try Data().write(to: clip.url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
                library.pending.append(clip); save()
                guard !locked else { break }
                job.media = bridge; job.currentClip = clip
                let base = job.bytes, elapsed = job.seconds
                let watcher = Task {
                    var previous: Int64 = 0
                    var firstWrite: ContinuousClock.Instant?
                    var writeDeadline = ContinuousClock.now.advanced(by: .seconds(60))
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        if Task.isCancelled || job.reason != nil || job.networkInterrupted { return }
                        let bytes = capture_size(bridge.pointer)
                        if bytes > previous && capture_seconds(bridge.pointer) > 0 {
                            let now = ContinuousClock.now
                            writeDeadline = now.advanced(by: .seconds(60))
                            if let firstWrite {
                                if now - firstWrite >= .seconds(30) { consecutiveRetries = 0 }
                            } else { firstWrite = now }
                            job.lastWrite = Date(); previous = bytes; job.bytes = base + bytes
                            job.seconds = elapsed + capture_seconds(bridge.pointer); job.status = "录制中"
                            job.background?.progress.completedUnitCount = Int64(min(job.seconds, job.duration))
                            if !announced {
                                announced = true; online.insert(channel.id); log("首片已写入")
                                notice("开始录制", channel.name + " · 已开始保存", channel.id)
                            }
                        }
                        storage(shared: true)
                        if !ensureSpace() { job.stop("存储不足"); return }
                        if ContinuousClock.now >= writeDeadline { capture_stop(bridge.pointer); job.status = "写入超时"; return }
                    }
                }
                let remaining = ContinuousClock.now.duration(to: deadline).components
                let secondsLeft = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
                let result = await bridge.run(address, clip.url, splitBytes, max(0, secondsLeft))
                watcher.cancel(); job.media = nil; job.currentClip = nil; job.status = "正在校验"; job.finalizing = true
                if let saved = await finalize(clip) {
                    job.lastClip = saved.id; job.bytes = base + saved.bytes; job.seconds = elapsed + saved.seconds
                } else {
                    job.bytes = base; job.seconds = elapsed
                    if library.pending.contains(where: { $0.id == clip.id }) { invalidSegment = true }
                }
                job.finalizing = false
                if result == -2 { reason = "写入失败，已停止录制"; invalidSegment = true; break }
                guard job.reason == nil else { break }
                if job.networkInterrupted { throw StreamIssue("网络中断") }
                if result == 1 && permitted { continuation = bridge; job.lastWrite = nil; job.status = "切换分段"; continue }
                source = nil
                if ContinuousClock.now >= deadline.advanced(by: .milliseconds(-100)) { reason = "达到设定时间"; break }
                if result == 2 && !channel.direct {
                    let reader = StreamReader(wifiOnly: !defaults.bool(forKey: "cellular"))
                    guard let refreshed = try await reader.inspect(channel, quality: defaults.integer(forKey: "quality")) else {
                        reason = "直播结束"; break
                    }
                    source = refreshed
                }
                throw StreamIssue("流连接中断")
            } catch {
                continuation = nil
                if job.networkInterrupted || !permitted { source = nil }
                if error is CocoaError { reason = "文件访问失败，请检查存储空间"; break }
                reason = (error as? StreamIssue)?.message ?? "无法访问来源或写入文件"
                guard job.reason == nil else { break }
                guard consecutiveRetries < 3 else { connectionFailed = true; break }
                consecutiveRetries += 1
                job.attempts += 1; job.status = "重连中 · \(consecutiveRetries)/3"; job.lastWrite = nil
                reason = "达到设定时间"
                for _ in 0..<(1 << consecutiveRetries) {
                    if job.reason != nil || ContinuousClock.now >= deadline { break }
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }
        reason = invalidSegment ? "部分片段未通过校验，请检查存储及录像" : job.reason ?? reason
        let success = job.lastClip != nil && ["达到设定时间", "录制结束", "直播结束", "手动停止"].contains(reason)
        if let bg = job.background {
            bg.expirationHandler = nil
            if success && !job.backgroundExpired { bg.progress.completedUnitCount = bg.progress.totalUnitCount }
            bg.setTaskCompleted(success: success && !job.backgroundExpired)
        }
        else if let identifier = job.identifier { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        job.identifier = nil; job.background = nil
        let end = UIDevice.current.batteryLevel
        let power = battery < 0 || end < 0 ? "未知" : "\(Int(((battery - end) * 100).rounded()))%"
        log("\(reason) · 历时 \(Date().timeIntervalSince(job.start).clock) · 媒体 \(job.seconds.clock) · \(job.bytes) 字节 · 最后写入 \(job.lastWrite?.formatted(date: .omitted, time: .standard) ?? "无") · 重试 \(job.attempts) · 电量变化 \(power)")
        notice(success ? "录制完成" : "录制失败", "\(channel.name) · \(reason) · \(job.seconds.clock) · \(sizeText(job.bytes))", channel.id, job.lastClip)
        job.worker = nil; jobs[channel.id] = nil
        if resolved != nil, connectionFailed, job.reason == nil, !invalidSegment,
           !announced, job.lastClip == nil, retryAfter[channel.id] == nil,
           ContinuousClock.now < deadline {
            retryAfter[channel.id] = ContinuousClock.now.advanced(by: .seconds(60))
            held.remove(channel.id)
        }
        if channel.direct { online.remove(channel.id); held.remove(channel.id) }
        states[channel.id] = success ? "已停止" : reason
        if jobs.isEmpty { UIApplication.shared.isIdleTimerDisabled = false; UIDevice.current.isBatteryMonitoringEnabled = false }
    }
    @discardableResult func finalize(_ item: Clip, recovery: Bool = false) async -> Clip? {
        var clip = item
        let asset = AVURLAsset(url: clip.url)
        do {
            let duration = try await asset.load(.duration).seconds
            let tracks = try await asset.load(.tracks)
            guard duration.isFinite, duration > 0, tracks.contains(where: { $0.mediaType == .video }), tracks.contains(where: { $0.mediaType == .audio }) else { throw StreamIssue("音视频不完整") }
            clip.seconds = duration; clip.bytes = Int64(try clip.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            library.clips.insert(clip, at: 0); library.pending.removeAll { $0.id == clip.id }; save()
            if recovery { log("已恢复 \(duration.clock) 录像") }
            if defaults.bool(forKey: "photos") && !recovery { Task { await export(clip) } }
            return clip
        } catch {
            if !FileManager.default.fileExists(atPath: clip.url.path) && recovery {
                log("待恢复文件不可用，已保留索引")
            } else if (try? clip.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0 {
                try? FileManager.default.removeItem(at: clip.url); library.pending.removeAll { $0.id == clip.id }; save()
            } else { log("片段校验未通过，保留原文件待恢复") }
            return nil
        }
    }
    func export(_ clip: Clip) async {
        guard exporting.insert(clip.id).inserted else { return }
        defer { exporting.remove(clip.id) }
        do {
            try await PHPhotoLibrary.shared().performChanges { _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: clip.url) }
            warning = "已存到照片"
        } catch { warning = "无法存到照片，请检查权限和容量" }
    }
    func remove(_ clip: Clip) {
        guard !locked else { return }
        guard !exporting.contains(clip.id) else { warning = "正在导出，暂不能删除"; return }
        do { try FileManager.default.removeItem(at: clip.url); library.clips.removeAll { $0.id == clip.id }; save() }
        catch { warning = "无法删除该文件" }
    }
    func ensureSpace() -> Bool {
        guard capacity > 0, available > 0, available <= capacity, !locked else { return false }
        if available > 1_100_000_000 { return true }
        let days = defaults.integer(forKey: "retention")
        guard defaults.bool(forKey: "deleteOldest"), days > 0,
              Date().timeIntervalSince(lastCleanup ?? .distantPast) > 60,
              let clip = library.clips.min(by: { $0.date < $1.date }),
              clip.date < Date().addingTimeInterval(-Double(days) * 86400),
              clip.id != trash?.id, !exporting.contains(clip.id),
              !jobs.values.contains(where: { $0.channel.id == clip.source && clip.date >= $0.start }) else { return false }
        lastCleanup = Date()
        remove(clip); storage(); return available > 1_100_000_000
    }
    private func requestBackground(_ job: Job) {
        let identifier = (Bundle.main.bundleIdentifier ?? "app.personal.localrecorder") + ".record." + UUID().uuidString
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: identifier, using: .main, launchHandler: { [weak self, weak job] task in
            Task { @MainActor in
                guard let self, let job, let bg = task as? BGContinuedProcessingTask, job.identifier == identifier else {
                    task.setTaskCompleted(success: false); return
                }
                job.background = bg; bg.progress.totalUnitCount = Int64(job.duration)
                bg.expirationHandler = { [weak job] in
                    Task { @MainActor in
                        guard let job, job.identifier == identifier else { return }
                        job.backgroundExpired = true
                        job.stop("后台任务到期或取消")
                    }
                }
                self.log("后台任务获准")
            }
        }) else { log("仅前台录制，后台注册失败"); return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: "保存授权录像", subtitle: "正在保存视频分片")
        request.strategy = .fail; job.identifier = identifier
        do { try scheduler.submit(request) }
        catch { job.identifier = nil; log("后台申请未获准"); warning = "请保持前台，后台任务未获准" }
    }
}
