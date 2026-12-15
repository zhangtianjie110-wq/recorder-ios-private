import SwiftUI
import UIKit
import BackgroundTasks
import AVFoundation
import Photos
import Network

struct Channel: Identifiable, Codable, Equatable {
    var id = UUID()
    var name: String
    var url: URL
    var missingAddress: Bool { url.host == "missing.invalid" }
    var needsVault: Bool { !profile || url.query != nil || url.fragment != nil }
    var saved = false
    var duocai: Bool?
    var pinned: Bool?
    var notifyOnLive: Bool?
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
    var favorite: Bool?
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

    var displayTitle: String {
        switch title {
        case "录制中断，已有录像已保存": return "任务中断，已有片段已保存"
        case "录制意外中断": return "任务意外中断"
        default: return title.replacingOccurrences(of: "录制", with: "保存")
        }
    }

    var displayText: String {
        let split = channel == nil ? text.startIndex : (text.range(of: " · ")?.upperBound ?? text.endIndex)
        let detail = String(text[split...]).replacingOccurrences(of: "录制", with: "保存").replacingOccurrences(of: "录像", with: "视频")
        return String(text[..<split]) + detail
    }
}

struct Library: Codable {
    var channels: [Channel] = []
    var clips: [Clip] = []
    var events: [String] = []
    var notices: [Notice] = []
    var pending: [Clip] = []
    var stoppedChannels: Set<UUID>?
    var activeChannels: Set<UUID>?
    var deletingClips: Set<UUID>?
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
    private let recording: Bridge?
    init?(sharing recording: Bridge? = nil) {
        self.recording = recording
        if let recording {
            guard let ptr = capture_preview(recording.pointer) else { return nil }
            pointer = ptr
        } else {
            guard let ptr = capture_create() else { return nil }
            pointer = ptr
        }
    }
    deinit { withExtendedLifetime(recording) { capture_destroy(pointer) } }
    func run(_ url: URL, _ file: URL, _ limit: Int64, _ duration: Double, preview: Bool = false) async -> Int32 {
        await Task.detached(priority: preview ? .userInitiated : .utility) { [self] in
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
    var roomPause: (status: ChannelStatus, time: ContinuousClock.Instant)?
    var media: Bridge?
    var continuationID: String?
    var continuedTask: BGContinuedProcessingTask?
    private var backgroundTime = BackgroundTime()
    private var timeUpdates: Task<Void, Never>?
    func startTimeUpdates() {
        guard let continuedTask, timeUpdates == nil, reason == nil else { return }
        backgroundTime.resume()
        timeUpdates = Task { [weak self] in
            while !Task.isCancelled, let display = self?.backgroundTime.display() {
                continuedTask.updateTitle(BackgroundTime.title, subtitle: display.subtitle)
                do { try await Task.sleep(for: display.refreshAfter) } catch { return }
            }
        }
    }
    func pauseTimeUpdates() {
        timeUpdates?.cancel()
        timeUpdates = nil
        backgroundTime.pause()
    }
    var attempts = 0
    var lastClip: UUID?
    var currentClip: Clip?
    var worker: Task<Void, Never>?
    var networkInterrupted = false
    let diagnosticID = String(UUID().uuidString.prefix(8))
    var payloadBytes: Int64 = 0
    var interruptions = 0
    var pathChanges = 0
    var savedSegments = 0
    var finalizing = false
    var onStop: (() -> Void)?
    init(_ channel: Channel, duration: Double) { self.channel = channel; self.duration = duration }
    func pauseForRoom(_ state: ChannelStatus) {
        guard reason == nil, state != .live else { return }
        roomPause = (state, .now)
        switch state {
        case .restricted(let kind): stop("\(kind.displayName)，已停止录制")
        case .confirming: stop("直播已离线，等待确认")
        case .waitingForStream: stop("等待可用的直播源")
        case .verificationRequired: stop("网站要求年龄验证，已暂停录制")
        case .advertOnly: stop("仅收到广告，等待恢复直播")
        default: stop("暂时无法确认公开状态")
        }
    }
    func stop(_ message: String = "手动停止") {
        guard reason == nil else { return }
        reason = message; status = "正在保存"
        if media == nil && !finalizing { worker?.cancel() }
        if let media { capture_stop(media.pointer) }
        onStop?()
    }
}

@MainActor @Observable final class Recorder {
    private let index = URL.documentsDirectory.appending(path: "library.json")
    private var vaulted: [UUID: URL] = [:]
    let defaults = UserDefaults.standard
    var library = Library()
    var jobs: [UUID: Job] = [:]
    var verifyingMinute = false
    private let recordingClock = RecordingClockController()
    private(set) var clockHidden = false
    func setClockHidden(_ hidden: Bool) {
        clockHidden = hidden
        syncClock(reportFailure: true)
    }
    func syncClock(reportFailure: Bool = false) {
        let oldest = jobs.values.filter { $0.reason == nil }.min { $0.start < $1.start }
        let enabled = defaults.bool(forKey: "clockActivity")
        if oldest == nil || !enabled { clockHidden = false }
        let problem = recordingClock.sync(enabled && !clockHidden ? oldest : nil, foreground: !inBackground,
                                          showIcon: !defaults.bool(forKey: "hideClockIcon"))
        if reportFailure, let problem { warning = problem }
    }
    var warning: String?
    var locked = false
    var available: Int64 = 0
    var capacity: Int64 = 0
    private var announcedLive: Set<UUID> = []
    private var held: Set<UUID> = []
    private var recordingQueue = RecordingQueue()
    private var inspection = InspectionPass()
    private var backoff = InspectionBackoff()
    private var recordingLimit: Int { RecordingPolicy.limit(defaults.integer(forKey: "concurrent")) }
    private var statuses: [UUID: ChannelStatus] = [:]
    private(set) var refreshID = UUID()
    func status(_ id: UUID) -> ChannelStatus { statuses[id] ?? .pending }
    func canAutoRecord(_ id: UUID) -> Bool {
        defaults.bool(forKey: "auto") && recordingQueue.admission(id, held: held.contains(id)) != .skip
    }
    func resetStatus(_ id: UUID) {
        backoff.clear(id)
        inspection.invalidate(id)
        statuses[id] = nil
        announcedLive.remove(id)
        recordingQueue.remove(id)
    }
    func retry(_ id: UUID) {
        guard permitted, !locked, jobs[id] == nil, status(id).issue != nil || status(id).offersWebPreview else { return }
        backoff.clear(id)
        inspection.invalidate(id)
        statuses[id] = .pending
        refreshID = UUID()
    }
    private(set) var removals = PendingRemovals()
    private var exporting: Set<UUID> = []
    private var lastCleanup: Date?
    private var lastStorageCheck = ContinuousClock.now.advanced(by: .seconds(-5))
    func stageRemoval(_ clip: Clip) {
        guard !locked, !removals.contains(clip.id) else { return }
        guard !library.pending.contains(where: { $0.id == clip.id }) else { warning = "正在恢复，暂不能删除"; return }
        guard !exporting.contains(clip.id) else { warning = "正在导出，暂不能删除"; return }
        let ticket = removals.stage(clip.id)
        Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard removals.finish(clip.id, ticket: ticket) else { return }
            removeClips([clip]); storage()
        }
    }
    func undoRemovals() { removals.undoAll() }

    func availableClip(_ id: UUID) -> Clip? {
        guard !removals.contains(id) else { return nil }
        return library.clips.first { $0.id == id }
    }
    var wifi = false
    private let network = NWPathMonitor()
    private var low = false
    private var batteryWarned = false
    private var lastPowerCheck = ContinuousClock.now.advanced(by: .seconds(-30))
    var connected = false
    var permitted: Bool { connected && (wifi || defaults.bool(forKey: "cellular")) }
    private var logFlush: Task<Void, Never>?
    private var cachedReader: StreamReader?
    private var saveTask: UIBackgroundTaskIdentifier = .invalid
    private var budgetWatcher: Task<Void, Never>?
    private var inBackground = false
    private(set) var conserveResources = false
    private var pressureRecovery: Task<Void, Never>?
    private(set) var pathRevision = 0
    func updateResources(memoryWarning: Bool = false) {
        if memoryWarning {
            pressureRecovery?.cancel()
            pressureRecovery = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.pressureRecovery = nil
                self?.updateResources()
            }
        }
        let thermal = ProcessInfo.processInfo.thermalState
        conserveResources = pressureRecovery != nil || inBackground || thermal == .serious || thermal == .critical
        if conserveResources { CoverImages.cache.removeAllObjects() }
    }
    func streamReader() -> StreamReader {
        let wifiOnly = !defaults.bool(forKey: "cellular")
        if let cachedReader, cachedReader.wifiOnly == wifiOnly { return cachedReader }
        let reader = StreamReader(wifiOnly: wifiOnly)
        cachedReader = reader
        return reader
    }
    var used: Double { capacity > 0 ? 1 - Double(available) / Double(capacity) : 0 }
    init() {
        Task.detached(priority: .utility) { try? PreviewFiles.clean(olderThan: Date().addingTimeInterval(-3600)) }
        ToggleClockIcon.refresh = { [weak self] in
            guard let self else { return }
            self.syncClock()
            await self.recordingClock.waitForUpdate()
        }
        defaults.register(defaults: ["minutes": 180, "split": 2.0, "concurrent": 2, "interval": 30, "auto": true, "retention": 30, "liveNotify": true, "mini": true])
        do {
            let data: Data?
            do { data = try Data(contentsOf: index) }
            catch where RecordingPolicy.confirmedMissing(error) { data = nil }
            if let data {
                library = try JSONDecoder().decode(Library.self, from: data)
                let journal = library.deletingClips ?? []
                if !journal.isEmpty {
                    library.clips.removeAll { clip in
                        guard journal.contains(clip.id) else { return false }
                        do { _ = try clip.url.resourceValues(forKeys: [.fileSizeKey]); return false }
                        catch { return RecordingPolicy.confirmedMissing(error) }
                    }
                    library.deletingClips = nil
                }
                let restored = RecordingPolicy.restore(stopped: library.stoppedChannels, active: library.activeChannels, pending: library.pending.map(\.source))
                held = restored.held
                let interruptedIDs = restored.interrupted
                for channel in library.channels where interruptedIDs.contains(channel.id) {
                    library.notices.insert(Notice(title: "录制意外中断", text: "\(channel.name) · 请检查图库，确认后可重新开始录制。", channel: channel.id), at: 0)
                }
                var migrate = false
                for index in library.channels.indices {
                    let channel = library.channels[index]
                    if channel.missingAddress {
                        if let url = AddressVault.read(channel.id) {
                            library.channels[index].url = url; vaulted[channel.id] = url
                        } else { statuses[channel.id] = .failed("授权地址不可用，请更新链接") }
                    } else if channel.needsVault { migrate = true }
                }
                if migrate || library.activeChannels == nil || !interruptedIDs.isEmpty || !journal.isEmpty { save() }
            }
        } catch { locked = true; warning = "目录读取失败，已保护原文件"; return }
        network.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let wasWiFi = self.wifi
                let wasConnected = self.connected
                self.wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
                self.connected = path.status == .satisfied
                if wasWiFi != self.wifi || wasConnected != self.connected {
                    self.pathRevision &+= 1
                    self.inspection = InspectionPass()
                    self.backoff = InspectionBackoff()
                    self.refreshID = UUID()
                    for job in self.jobs.values { job.pathChanges += 1 }
                }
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
                guard job.reason == nil, !job.networkInterrupted else { continue }
                job.interruptions += 1
                job.networkInterrupted = true
                if let media = job.media { capture_stop(media.pointer) }
                job.status = "等待可用网络"
            }
        }
    }
    private func checkPower() {
        let now = ContinuousClock.now
        guard now - lastPowerCheck >= .seconds(15) else { return }
        lastPowerCheck = now
        let device = UIDevice.current
        let level = device.batteryLevel
        guard level >= 0, device.batteryState == .unplugged else { batteryWarned = false; return }
        if level <= 0.15 && !batteryWarned {
            batteryWarned = true
            notice("电量不足", "请接入电源，电量降至 3% 时会停止并保存录像")
        } else if level > 0.18 { batteryWarned = false }
        if level <= 0.03 {
            for job in jobs.values where job.reason == nil { job.stop("电量过低，停止并保存") }
        }
    }
    func storage(shared: Bool = false) {
        let now = ContinuousClock.now
        let interval: Duration = available > 3_000_000_000 ? .seconds(3) : .milliseconds(900)
        if shared && now - lastStorageCheck < interval { return }
        lastStorageCheck = now
        let info = try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
        available = Int64(info?.volumeAvailableCapacity ?? 0)
        capacity = Int64(info?.volumeTotalCapacity ?? 0)
        if used > 0.85 && !low { notice("存储快满", "手机已用 \(Int(used * 100))%，建议清理录像") }
        low = used > 0.85
    }
    func save() {
        guard !locked else { return }
        logFlush?.cancel(); logFlush = nil
        do {
            library.stoppedChannels = held.intersection(library.channels.map(\.id))
            library.activeChannels = Set(jobs.values.filter { $0.reason == nil }.map { $0.channel.id })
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
            let protectedIDs = Set(snapshot.channels.filter(\.missingAddress).map(\.id))
            for id in Array(vaulted.keys) where !protectedIDs.contains(id) {
                AddressVault.remove(id); vaulted[id] = nil
            }
        }
        catch { locked = true; warning = (error as? StreamIssue)?.message ?? "目录写入失败"; for job in jobs.values { job.stop("写入异常") } }
    }
    func log(_ text: String) {
        library.events.insert(Date().formatted(date: .numeric, time: .standard) + "  " + text, at: 0)
        library.events = Array(library.events.prefix(200))
        guard logFlush == nil, !locked else { return }
        logFlush = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.save()
        }
    }
    func notice(_ title: String, _ text: String, _ channel: UUID? = nil, _ clip: UUID? = nil) {
        let item = Notice(title: title, text: text, channel: channel, clip: clip)
        library.notices.insert(item, at: 0); library.notices = Array(library.notices.prefix(300)); save()
    }
    func check() async {
        guard !Task.isCancelled, permitted, !locked, !inBackground else { return }
        let pass = inspection.begin()
        let channels = library.channels.filter { !$0.saved && !$0.direct && !$0.missingAddress && jobs[$0.id] == nil }
        let byID = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pinned = Set(channels.filter { $0.pinned == true }.map(\.id))
        let queue = recordingQueue.order(channels.map(\.id), pinned: pinned, held: held)
            .compactMap { backoff.ready($0) ? byID[$0] : nil }
        guard !queue.isEmpty else { return }
        let reader = streamReader()
        typealias Inspection = Result<(url: URL?, started: ContinuousClock.Instant), StreamIssue>
        await withTaskGroup(of: (Int, Inspection).self) { group in
            var results: [Int: Inspection] = [:]
            var next = 0
            for (index, channel) in queue.enumerated() {
                guard !Task.isCancelled, inspection.current == pass, !inBackground, permitted, !locked else { group.cancelAll(); return }
                while next < queue.count && next < index + 3 {
                    let position = next
                    let candidate = queue[position]
                    next += 1
                    guard inspection.accepts(candidate.id, pass: pass) else { continue }
                    group.addTask {
                        let started = ContinuousClock.now
                        do { return (position, .success((try await reader.inspect(candidate), started))) }
                        catch { return (position, .failure(StreamIssue.inspection(error))) }
                    }
                }
                let id = channel.id
                guard inspection.accepts(id, pass: pass) else { continue }
                while results[index] == nil, let (position, result) = await group.next() {
                    results[position] = result
                }
                guard let result = results.removeValue(forKey: index), !Task.isCancelled, inspection.accepts(id, pass: pass),
                      !inBackground, permitted, !locked, jobs[id] == nil,
                      let current = library.channels.first(where: { $0.id == id && !$0.saved && $0.url == channel.url }) else { continue }
                switch result {
                case .failure(let issue):
                    if case .restricted(let kind) = issue.roomStatus {
                        backoff.clear(id)
                        recordingQueue.dequeue(id)
                        statuses[id] = .restricted(kind)
                        continue
                    }
                    if let state = issue.roomStatus, state.offersWebPreview {
                        if state == .advertOnly && status(id) != .advertOnly {
                            log("[\(id.uuidString.prefix(6))] \(issue.message)")
                        }
                        backoff.clear(id)
                        if state == .verificationRequired || !canAutoRecord(id) { recordingQueue.dequeue(id) }
                        statuses[id] = state
                        continue
                    }
                    backoff.failed(id, transient: issue.transient)
                    if !issue.transient { recordingQueue.dequeue(id) }
                    statuses[id] = issue.profileLive ? .liveUnavailable(issue.message) : .failed(issue.message)
                case .success((.some(let url), let started)):
                    backoff.clear(id)
                    if status(id) == .advertOnly { log("[\(id.uuidString.prefix(6))] 已重新取得直播播放列表") }
                    statuses[id] = .live
                    if announcedLive.insert(id).inserted, defaults.bool(forKey: "liveNotify"), current.notifyOnLive != false {
                        notice("开播提醒", current.name + " · 已开播", id)
                    }
                    guard defaults.bool(forKey: "auto"), !locked else { recordingQueue.dequeue(id); continue }
                    let deadline: ContinuousClock.Instant?
                    switch recordingQueue.admission(id, held: held.contains(id)) {
                    case .skip: recordingQueue.dequeue(id); continue
                    case .resume(let until): deadline = until
                    case .start: deadline = nil
                    }
                    recordingQueue.enqueue(id)
                    if jobs.count < recordingLimit {
                        start(current, resolved: url, until: deadline, inspectedAt: started)
                    }
                case .success((nil, _)):
                    backoff.clear(id)
                    recordingQueue.dequeue(id)
                    let nextStatus = status(id).afterOfflineReport
                    statuses[id] = nextStatus
                    guard nextStatus == .offline else { continue }
                    recordingQueue.remove(id)
                    announcedLive.remove(id)
                    if held.remove(id) != nil { save() }
                }
            }
        }
    }
    func start(_ channel: Channel, resolved: URL? = nil, until: ContinuousClock.Instant? = nil, inspectedAt: ContinuousClock.Instant? = nil) {
        guard !inBackground, !verifyingMinute else { return }
        guard library.channels.contains(where: { $0.id == channel.id && $0.url == channel.url }) else {
            warning = "来源已变更，请重新选择"; return
        }
        guard !channel.missingAddress else { warning = "请长按主播，选择“编辑”更新授权地址"; return }
        guard !channel.expired else { warning = "\(channel.directLabel)授权地址已过期，请更新地址"; return }
        guard permitted else { warning = "请连接 Wi-Fi 或在通用中允许蜂窝网络"; return }
        guard !locked, jobs[channel.id] == nil, jobs.count < recordingLimit else { warning = "任务已启动或已达同时录制上限"; return }
        let now = ContinuousClock.now
        let minutes = min(720, max(5, defaults.integer(forKey: "minutes")))
        let deadline = until ?? now.advanced(by: .seconds(minutes * 60))
        guard deadline > now else { recordingQueue.remove(channel.id); return }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let device = UIDevice.current
        if device.batteryState == .unplugged && (0...0.03).contains(device.batteryLevel) {
            if jobs.isEmpty { device.isBatteryMonitoringEnabled = false }
            if resolved == nil { warning = "电量过低，请接入电源后录制" }
            return
        }
        let job = Job(channel, duration: Double(max(1, now.duration(to: deadline).components.seconds)))
        recordingQueue.remove(channel.id)
        inspection.invalidate(channel.id)
        jobs[channel.id] = job; held.insert(channel.id)
        job.onStop = { [weak self] in self?.syncClock(); self?.save() }
        updateIdleTimer()
        log("[\(job.diagnosticID)] \(resolved == nil ? "手动" : "自动") · 目标 \(job.duration.clock)")
        save()
        guard !locked, job.reason == nil else {
            jobs[channel.id] = nil; held.remove(channel.id)
            if jobs.isEmpty { UIApplication.shared.isIdleTimerDisabled = false; UIDevice.current.isBatteryMonitoringEnabled = false }
            return
        }
        syncClock()
        job.worker = Task {
            if channel.profile, let inspectedAt, inspectedAt.duration(to: .now) >= .seconds(15) {
                let state = await streamReader().roomStatus(channel.url)
                if state != .live { job.pauseForRoom(state) }
            }
            await record(job, resolved, deadline: deadline)
        }
    }
    private func monitorRoom(_ job: Job) async {
        let channel = job.channel
        while !Task.isCancelled && job.reason == nil {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard job.reason == nil, permitted, !job.networkInterrupted, let media = job.media else { continue }
            let state = await streamReader().roomStatus(channel.url)
            guard !Task.isCancelled, jobs[channel.id] === job, job.reason == nil else { return }
            guard job.media === media, !job.networkInterrupted, permitted else { continue }
            if state != .live { job.pauseForRoom(state); return }
        }
    }
    private func record(_ job: Job, _ resolved: URL?, deadline: ContinuousClock.Instant) async {
        let channel = job.channel
        let battery = UIDevice.current.batteryLevel
        var source = resolved
        var minimumEdge: Int32 = 0
        var continuation: Bridge?
        var invalidSegment = false
        var reason = "达到设定时间"
        var announced = false
        var consecutiveRetries = 0
        var roomMonitor: Task<Void, Never>?
        let splitGB = defaults.double(forKey: "split")
        let splitBytes = Int64((splitGB.isFinite ? min(5, max(1.8, splitGB)) : 2) * 1e9)
        while job.reason == nil && ContinuousClock.now < deadline {
            checkPower()
            guard job.reason == nil else { break }
            if !permitted {
                continuation = nil; source = nil; job.media = nil
                job.status = "等待可用网络"
                while RecordingPolicy.decision(stopped: job.reason != nil, expired: ContinuousClock.now >= deadline, permitted: permitted) == .wait {
                    checkPower()
                    if job.reason != nil { break }
                    try? await Task.sleep(for: .seconds(2))
                }
                guard job.reason == nil, ContinuousClock.now < deadline else { reason = "等待网络时达到时限"; break }
                continue
            }
            job.networkInterrupted = false
            if continuation == nil && channel.expired { reason = "授权地址已过期，请更新地址"; break }
            do {
                if source == nil {
                    let reader = streamReader()
                    source = try await reader.inspect(channel)
                    if source == nil, !channel.direct {
                        guard permitted, !job.networkInterrupted else { throw StreamIssue("网络中断", transient: true) }
                        job.status = "正在确认直播状态"
                        try await Task.sleep(for: .seconds(2))
                        guard job.reason == nil, ContinuousClock.now < deadline else { break }
                        guard permitted, !job.networkInterrupted else { throw StreamIssue("网络中断", transient: true) }
                        source = try await reader.inspect(channel)
                    }
                }
                guard permitted, !job.networkInterrupted else { throw StreamIssue("网络中断", transient: true) }
                guard let address = source else { reason = job.lastClip == nil ? "未开播或已结束" : "直播结束"; break }
                guard job.reason == nil, let bridge = continuation ?? Bridge() else { reason = "无法启动录制"; break }
                guard ContinuousClock.now < deadline else { reason = "达到设定时间"; break }
                continuation = nil
                storage()
                guard ensureSpace() else { reason = "存储不足"; break }
                let clip = Clip(source: channel.id, name: channel.name)
                try Data().write(to: clip.url, options: [.withoutOverwriting, .completeFileProtectionUntilFirstUserAuthentication])
                library.pending.append(clip); save()
                guard !locked else { break }
                job.media = bridge; job.currentClip = clip
                if channel.profile && roomMonitor == nil {
                    roomMonitor = Task { await monitorRoom(job) }
                }
                let base = job.bytes, elapsed = job.seconds
                let watcher = Task {
                    var previous: Int64 = 0
                    var stability = WriteStability()
                    var writeDeadline = ContinuousClock.now.advanced(by: .seconds(60))
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        if Task.isCancelled || job.reason != nil || job.networkInterrupted { return }
                        checkPower()
                        guard job.reason == nil else { return }
                        let bytes = capture_size(bridge.pointer)
                        let seconds = capture_seconds(bridge.pointer)
                        if bytes > previous && seconds > 0 {
                            let now = ContinuousClock.now
                            writeDeadline = now.advanced(by: .seconds(60))
                            if consecutiveRetries > 0 && stability.advanced(at: now) { consecutiveRetries = 0 }
                            previous = bytes; job.bytes = base + bytes
                            job.seconds = elapsed + seconds; job.status = "录制中"
                            job.continuedTask?.progress.completedUnitCount = Int64(min(job.seconds, job.duration))
                            if !announced {
                                announced = true; announcedLive.insert(channel.id); log("首片已写入")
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
                let selectedEdge = await streamReader().minimumEdge(for: channel.url)
                minimumEdge = max(minimumEdge, selectedEdge)
                capture_minimum_edge(bridge.pointer, minimumEdge)
                let result = await bridge.run(address, clip.url, splitBytes, max(0, secondsLeft))
                job.payloadBytes += capture_payload(bridge.pointer)
                watcher.cancel()
                if result != 1 { job.media = nil }
                job.currentClip = nil; job.status = "正在校验"; job.finalizing = true
                if let saved = await finalize(clip) {
                    job.savedSegments += 1
                    job.lastClip = saved.id; job.bytes = base + saved.bytes; job.seconds = elapsed + saved.seconds
                } else {
                    job.bytes = base; job.seconds = elapsed
                    if library.pending.contains(where: { $0.id == clip.id }) { invalidSegment = true }
                }
                job.finalizing = false
                if result == -5 { reason = "实际视频低于 \(minimumEdge)p，未降档录制"; break }
                if result == -2 { job.roomPause = nil; reason = "写入失败，已停止录制"; break }
                guard job.reason == nil else { break }
                if result == -3 {
                    if channel.profile { job.pauseForRoom(await streamReader().roomStatus(channel.url)) }
                    reason = "来源拒绝访问，请检查授权和链接有效期"; break
                }
                if job.networkInterrupted { throw StreamIssue("网络中断", transient: true) }
                if result == 1 && permitted { continuation = bridge; job.status = "切换分段"; continue }
                if ContinuousClock.now >= deadline.advanced(by: .milliseconds(-100)) { reason = "达到设定时间"; break }
                throw StreamIssue("流连接中断", transient: true)
            } catch {
                continuation = nil
                job.media = nil
                source = nil
                guard job.reason == nil else { break }
                if error is CocoaError { reason = "文件访问失败，请检查存储空间"; break }
                if !job.networkInterrupted { job.interruptions += 1 }
                let issue = StreamIssue.inspection(error)
                if channel.profile, let state = issue.roomStatus {
                    job.pauseForRoom(state); break
                }
                reason = issue.message
                let retry = RecordingPolicy.retry(transient: issue.transient, attempts: consecutiveRetries,
                                                  automatic: resolved != nil && defaults.bool(forKey: "auto"))
                guard retry != .stop else { break }
                if !permitted { continue }
                guard case .reconnect(let delay) = retry else {
                    recordingQueue.deferRecovery(channel.id, deadline: deadline)
                    break
                }
                consecutiveRetries += 1
                job.attempts += 1; job.status = "重连中 · \(consecutiveRetries)/\(RecordingPolicy.delays.count)"
                reason = "重连时达到时限"
                let wake = min(deadline, ContinuousClock.now.advanced(by: .seconds(delay)))
                let revision = pathRevision
                while job.reason == nil && permitted && revision == pathRevision && ContinuousClock.now < wake {
                    checkPower()
                    try? await Task.sleep(until: min(wake, ContinuousClock.now.advanced(by: .seconds(2))), clock: .continuous)
                }
                if ContinuousClock.now < deadline { reason = "达到设定时间" }
            }
        }
        roomMonitor?.cancel()
        job.media = nil
        reason = job.reason ?? reason
        if let pause = job.roomPause, resolved != nil, !locked, defaults.bool(forKey: "auto") {
            recordingQueue.pauseForRoom(channel.id, remaining: pause.time.duration(to: deadline))
            backoff.clear(channel.id)
        }
        if invalidSegment { reason += "，部分片段未通过校验，已保留待恢复" }
        let success = job.lastClip != nil && !invalidSegment && (job.roomPause != nil || ["达到设定时间", "直播结束", "手动停止", "进入后台，停止录制"].contains(reason))
        let end = UIDevice.current.batteryLevel
        let power = battery < 0 || end < 0 ? "未知" : "\(Int(((battery - end) * 100).rounded()))%"
        log("[\(job.diagnosticID)] \(reason) · 历时 \(Date().timeIntervalSince(job.start).clock) · 媒体 \(job.seconds.clock) · 保存 \(job.savedSegments) 段 \(job.bytes) 字节 · 媒体载荷 \(job.payloadBytes) 字节（非计费流量） · 连接异常 \(job.interruptions) · 网络变化 \(job.pathChanges) · 重试 \(job.attempts) · 电量变化 \(power)")
        job.worker = nil; jobs[channel.id] = nil
        syncClock()
        if channel.direct { announcedLive.remove(channel.id); held.remove(channel.id) }
        if !recordingQueue.waiting.isEmpty && defaults.bool(forKey: "auto") && jobs.count < recordingLimit {
            refreshID = UUID()
        }
        let title = job.roomPause != nil && !invalidSegment ? "录制暂停" : success ? "录制完成" : job.lastClip != nil ? "录制中断，已有录像已保存" : "录制失败"
        notice(title, "\(channel.name) · \(reason) · \(job.seconds.clock) · \(sizeText(job.bytes))", channel.id, job.lastClip)
        finishContinuation(job, success: success)
        statuses[channel.id] = job.roomPause?.status ?? .pending
        updateIdleTimer()
        if jobs.isEmpty { UIDevice.current.isBatteryMonitoringEnabled = false }
        if !needsSaveTime { endSaveTask() }
    }
    func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = !inBackground && (verifyingMinute || jobs.values.contains { $0.reason == nil && $0.continuedTask == nil })
    }
    @discardableResult func finalize(_ item: Clip, recovery: Bool = false) async -> Clip? {
        if let existing = library.clips.first(where: { $0.id == item.id }) {
            library.pending.removeAll { $0.id == item.id }
            save()
            return existing
        }
        var clip = item
        let asset = AVURLAsset(url: clip.url)
        do {
            let duration = try await asset.load(.duration).seconds
            let tracks = try await asset.load(.tracks)
            guard let audio = tracks.first(where: { $0.mediaType == .audio }),
                  let video = tracks.first(where: { $0.mediaType == .video }) else { throw StreamIssue("音视频不完整") }
            let playable = try await asset.load(.isPlayable)
            let audioSeconds = try await audio.load(.timeRange).duration.seconds
            let videoSeconds = try await video.load(.timeRange).duration.seconds
            let size = try clip.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard RecordingPolicy.validMedia(playable: playable, duration: duration, audio: audioSeconds,
                                             video: videoSeconds, bytes: size) else { throw StreamIssue("片段校验未通过") }
            guard !locked else { return nil }
            clip.seconds = duration; clip.bytes = Int64(size)
            library.clips.insert(clip, at: 0); library.pending.removeAll { $0.id == clip.id }; save()
            if locked {
                library.clips.removeAll { $0.id == clip.id }
                library.pending.append(item)
                return nil
            }
            if recovery { log("已恢复 \(duration.clock) 录像") }
            if defaults.bool(forKey: "photos") && !recovery { Task { await export(clip) } }
            return clip
        } catch {
            if !FileManager.default.fileExists(atPath: clip.url.path) && recovery {
                log("待恢复文件不可用，已保留索引")
            } else if (try? clip.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) == 0 {
                do {
                    try FileManager.default.removeItem(at: clip.url)
                    library.pending.removeAll { $0.id == clip.id }
                    save()
                } catch { log("空片段删除失败，已保留索引") }
            } else { log("片段校验未通过，保留原文件待恢复") }
            return nil
        }
    }
    func export(_ clip: Clip) async {
        guard availableClip(clip.id) != nil, exporting.insert(clip.id).inserted else { return }
        defer { exporting.remove(clip.id) }
        do {
            try await PHPhotoLibrary.shared().performChanges { _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: clip.url) }
            warning = "已存到照片"
        } catch { warning = "无法存到照片，请检查权限和容量" }
    }
    private func removeClips(_ clips: [Clip]) {
        guard !locked, !clips.isEmpty else { return }
        let pending = Set(library.pending.map(\.id))
        let requested = Set(clips.map(\.id)).subtracting(pending).subtracting(exporting)
        let targets = library.clips.filter { requested.contains($0.id) && !removals.contains($0.id) }
        guard !targets.isEmpty else { return }
        library.deletingClips = Set(targets.map(\.id))
        save()
        guard !locked else { return }
        var deleted = Set<UUID>()
        for clip in targets {
            do { try FileManager.default.removeItem(at: clip.url); deleted.insert(clip.id) }
            catch {
                if RecordingPolicy.confirmedMissing(error) { deleted.insert(clip.id) }
                else { warning = "无法删除该文件" }
            }
        }
        library.clips.removeAll { deleted.contains($0.id) }
        library.deletingClips = nil
        save()
    }
    func cleanupCandidates(days: Int) -> [Clip] {
        guard days > 0, !locked else { return [] }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        let pendingIDs = Set(library.pending.map(\.id))
        return library.clips.filter { clip in
            RecordingPolicy.canClean(date: clip.date, before: cutoff, favorite: clip.favorite == true,
                                     pending: pendingIDs.contains(clip.id) || removals.contains(clip.id), exporting: exporting.contains(clip.id),
                                     recordingStart: jobs[clip.source]?.start)
        }
    }

    func cleanConfirmed(_ ids: Set<UUID>, days: Int) {
        removeClips(cleanupCandidates(days: days).filter { ids.contains($0.id) })
        storage()
    }
    var spaceReserve: Int64 { 1_100_000_000 + Int64(max(0, jobs.count - 1)) * 100_000_000 }
    func ensureSpace() -> Bool {
        guard capacity > 0, available > 0, available <= capacity, !locked else { return false }
        if available > spaceReserve { return true }
        if available > 1_100_000_000 { return false }
        let days = defaults.integer(forKey: "retention")
        guard defaults.bool(forKey: "deleteOldest"), days > 0,
              Date().timeIntervalSince(lastCleanup ?? .distantPast) > 60,
              let clip = cleanupCandidates(days: days).min(by: { $0.date < $1.date }) else { return false }
        lastCleanup = Date()
        removeClips([clip]); storage(); return !locked && available > spaceReserve
    }
    func requestContinuation(_ job: Job) {
        guard !inBackground, jobs[job.channel.id] === job, job.reason == nil, job.continuationID == nil,
              let bundle = Bundle.main.bundleIdentifier else { return }
        let identifier = bundle + ".record." + UUID().uuidString
        let scheduler = BGTaskScheduler.shared
        guard scheduler.register(forTaskWithIdentifier: identifier, using: .main, launchHandler: { [weak self, weak job] task in
            Task { @MainActor in
                guard let self, let job, let continued = task as? BGContinuedProcessingTask,
                      job.continuationID == identifier, job.reason == nil, self.jobs[job.channel.id] === job else {
                    task.setTaskCompleted(success: false)
                    return
                }
                job.continuedTask = continued
                if self.inBackground { job.startTimeUpdates() }
                continued.progress.totalUnitCount = Int64(job.duration)
                continued.progress.completedUnitCount = Int64(min(job.seconds, job.duration))
                continued.expirationHandler = { [weak self, weak job] in
                    Task { @MainActor in
                        guard let self, let job, job.continuationID == identifier else { return }
                        if self.inBackground { self.beginSaveTask() }
                        job.stop("后台续录已到期或取消")
                        self.finishContinuation(job, success: false)
                    }
                }
                self.updateIdleTimer()
                if !self.needsSaveTime { self.endSaveTask() }
                self.log("[\(job.diagnosticID)] 本场后台续录已获准")
            }
        }) else { warning = "无法申请后台续录，请保持前台"; return }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: BackgroundTime.title, subtitle: BackgroundTime().display().subtitle)
        request.strategy = .fail
        job.continuationID = identifier
        do { try scheduler.submit(request) }
        catch {
            job.continuationID = nil
            warning = "系统未批准后台续录，本场仍在前台录制"
        }
    }
    private func finishContinuation(_ job: Job, success: Bool) {
        guard let identifier = job.continuationID else { return }
        job.pauseTimeUpdates()
        job.continuationID = nil
        if let task = job.continuedTask {
            task.expirationHandler = nil
            if success { task.progress.completedUnitCount = task.progress.totalUnitCount }
            task.setTaskCompleted(success: success)
            job.continuedTask = nil
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
    }
    private var needsSaveTime: Bool { jobs.values.contains { $0.continuedTask == nil } }
    func prepareToSuspend() {
        inspection = InspectionPass()
        inBackground = true
        updateResources()
        if !jobs.isEmpty && !locked { save() }
        for job in jobs.values { job.startTimeUpdates() }
        updateIdleTimer()
        if needsSaveTime { beginSaveTask() }
    }
    private func beginSaveTask() {
        guard saveTask == .invalid else { return }
        saveTask = UIApplication.shared.beginBackgroundTask(withName: "Finish recording files") { [weak self] in
            self?.stopForSuspension(expired: true)
            self?.endSaveTask()
        }
        guard saveTask != .invalid else { stopForSuspension(expired: true); return }
        budgetWatcher = Task { [weak self] in
            while !Task.isCancelled, let self, self.inBackground, self.needsSaveTime {
                self.stopForSuspension(expired: false)
                guard self.jobs.values.contains(where: { $0.continuedTask == nil && $0.reason == nil }) else { return }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
    private func stopForSuspension(expired: Bool) {
        guard inBackground else { return }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        for job in jobs.values where RecordingPolicy.shouldFinishInBackground(
            continued: job.continuedTask != nil, expired: expired, timeRemaining: remaining
        ) { job.stop("进入后台，停止录制") }
    }
    func resumeForeground() {
        inBackground = false
        updateResources()
        syncClock()
        for job in jobs.values { job.pauseTimeUpdates() }
        endSaveTask()
        updateIdleTimer()
    }
    private func endSaveTask() {
        budgetWatcher?.cancel()
        budgetWatcher = nil
        guard saveTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(saveTask)
        saveTask = .invalid
    }
}
