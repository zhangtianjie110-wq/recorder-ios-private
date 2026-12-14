import SwiftUI
import AVKit
import LocalAuthentication

struct LiveView: View {
    @Environment(Recorder.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    let channel: Channel
    @State private var player = AVPlayer()
    @State private var frame: CGImage?
    @State private var message = "连接中…"
    private var job: Job? { store.jobs[channel.id] }
    var body: some View {
        NavigationStack {
            VStack {
                if let frame { Image(decorative: frame, scale: 1).resizable().scaledToFit() }
                else if message.isEmpty { VideoPlayer(player: player) }
                else { ContentUnavailableView(message, systemImage: "video") }
                if let job = store.jobs[channel.id] {
                    Text("\(job.status) · \(job.seconds.clock) · \(sizeText(job.bytes))").monospacedDigit()
                    Button("停止录制", role: .destructive) { job.stop(); dismiss() }.buttonStyle(.bordered)
                } else if !channel.missingAddress {
                    Button("开始录制") { store.start(channel) }.buttonStyle(.borderedProminent)
                }
                Text(job != nil ? "录制中显示本地抽帧，无声音，不额外拉流。关闭预览不停止录制。" : channel.direct ? "授权直链使用短片预览，有延迟。关闭后停止接收。" : "预览会使用网络流量。").font(.footnote).foregroundStyle(.secondary)
            }.padding().navigationTitle(channel.name).toolbar { Button("关闭") { dismiss() } }
        }.onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
        .onChange(of: phase) { if phase == .background { dismiss() } }
        .onChange(of: job != nil) { wasRecording, recording in
            if wasRecording && !recording { dismiss() }
        }
        .task(id: "\(store.permitted)-\(job != nil)-\(job?.currentClip?.id.uuidString ?? "")-\(phase)") {
            player.pause(); player.replaceCurrentItem(with: nil); frame = nil; message = "连接中…"
            guard phase == .active else { return }
            guard !channel.missingAddress, !channel.expired else { message = "请左滑更新授权地址"; return }
            if let job {
                message = "等待首个可播放片段…"
                guard let clip = job.currentClip else { return }
                var previous: Date?
                while !Task.isCancelled {
                    if let write = job.lastWrite, write != previous {
                        previous = write
                        let asset = AVURLAsset(url: clip.url)
                        if let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0 {
                            let generator = AVAssetImageGenerator(asset: asset)
                            generator.maximumSize = CGSize(width: 800, height: 800)
                            let time = CMTime(seconds: max(0, duration - 1), preferredTimescale: 600)
                            if let result = try? await generator.image(at: time), !Task.isCancelled { frame = result.image }
                        }
                    }
                    if Date().timeIntervalSince(job.lastWrite ?? clip.date) > 15 { frame = nil; message = "等待视频写入…" }
                    try? await Task.sleep(for: .seconds(3))
                }
                return
            }
            guard store.permitted else { message = "等待可用网络"; return }
            if channel.direct { await previewDirect(); return }
            let wifiOnly = !store.defaults.bool(forKey: "cellular")
            do {
                guard let url = try await StreamReader(wifiOnly: wifiOnly).inspect(channel, quality: store.defaults.integer(forKey: "quality")) else { message = "暂未开播"; return }
                try Task.checkCancellation()
                let asset = AVURLAsset(url: url, options: [AVURLAssetAllowsCellularAccessKey: !wifiOnly])
                guard try await asset.load(.isPlayable) else { message = "此来源无法预览"; return }
                try Task.checkCancellation()
                player.replaceCurrentItem(with: AVPlayerItem(asset: asset)); message = ""; player.play()
            } catch { if !Task.isCancelled { message = "预览失败，请检查来源和网络" } }
        }
    }
    private func previewDirect() async {
        guard let bridge = Bridge() else { message = "预览无法启动"; return }
        var last: URL?
        defer {
            if let last {
                if (player.currentItem?.asset as? AVURLAsset)?.url == last {
                    player.pause(); player.replaceCurrentItem(with: nil)
                }
                try? FileManager.default.removeItem(at: last)
            }
        }
        while !Task.isCancelled && store.permitted && job == nil {
            store.storage()
            guard store.available > 1_100_000_000 else { message = "预览空间不足"; return }
            let file = URL.temporaryDirectory.appending(path: UUID().uuidString + ".mp4")
            let code = await withTaskCancellationHandler {
                await bridge.run(channel.url, file, 12_000_000, 25, preview: true)
            } onCancel: { capture_stop(bridge.pointer) }
            guard !Task.isCancelled, job == nil, code >= 0, capture_seconds(bridge.pointer) > 0 else {
                try? FileManager.default.removeItem(at: file)
                if !Task.isCancelled { player.pause(); player.replaceCurrentItem(with: nil); message = "预览失败，请检查授权及网络" }
                return
            }
            player.replaceCurrentItem(with: AVPlayerItem(url: file)); player.play(); message = ""
            if let last { try? FileManager.default.removeItem(at: last) }
            last = file
            if code != 1 {
                try? await Task.sleep(for: .seconds(capture_seconds(bridge.pointer) + 1))
                if !Task.isCancelled { player.replaceCurrentItem(with: nil); message = "预览已结束" }
                return
            }
        }
    }
}

struct Notices: View {
    @Environment(Recorder.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var removed: Notice?
    var open: (Notice, Bool) -> Void
    @State private var path: [UUID] = []
    func group(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? "今天" : Calendar.current.isDateInYesterday(date) ? "昨天" : "更早"
    }
    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(["今天", "昨天", "更早"], id: \.self) { name in
                    let notices = store.library.notices.filter { group($0.date) == name }
                    if !notices.isEmpty {
                        Section(name) {
                            ForEach(notices) { item in
                                NavigationLink(value: item.id) {
                                    HStack {
                                        Image(systemName: item.title == "录制完成" ? "checkmark.circle.fill" : item.title == "开始录制" ? "record.circle" : "exclamationmark.triangle.fill")
                                            .foregroundStyle(item.title == "录制完成" ? Color.green : item.title == "开始录制" ? .red : .orange).font(.title2)
                                        VStack(alignment: .leading) {
                                            HStack { Text(item.title).bold(); if item.unread { Circle().fill(.blue).frame(width: 7, height: 7) }; Spacer(); Text(item.date, style: .time).font(.caption) }
                                            Text(item.text).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                }.swipeActions { Button("删除", role: .destructive) { removed = item; store.library.notices.removeAll { $0.id == item.id }; store.save() } }
                            }
                        }
                    }
                }
            }.scrollContentBackground(.hidden).backdrop().navigationTitle("通知")
                .navigationDestination(for: UUID.self) { id in
                    if let item = store.library.notices.first(where: { $0.id == id }) { detail(item) }
                }
                .overlay { if store.library.notices.isEmpty { ContentUnavailableView("暂无通知", systemImage: "bell") } }
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { Button("返回") { dismiss() } }
                    if store.library.notices.contains(where: { $0.unread }) {
                        ToolbarItem(placement: .topBarTrailing) { Button("全部已读") { for index in store.library.notices.indices { store.library.notices[index].unread = false }; store.save() } }
                    }
                }
                .safeAreaInset(edge: .bottom) {
                    if let removed { Button("已删除通知 · 撤销") { store.library.notices.append(removed); store.library.notices.sort { $0.date > $1.date }; store.save(); self.removed = nil }.buttonStyle(.borderedProminent) }
                }
        }
    }
    func detail(_ item: Notice) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(item.date.formatted()).font(.caption).foregroundStyle(.secondary)
            Text(item.text)
            if ["录制失败", "录制意外中断", "录制中断，已有录像已保存"].contains(item.title),
               let channel = store.library.channels.first(where: { $0.id == item.channel }), store.jobs[channel.id] == nil {
                Button("重新开始录制") { dismiss(); store.start(channel) }.buttonStyle(.borderedProminent)
            }
            if let clip = store.library.clips.first(where: { $0.id == item.clip }) {
                Button { open(item, false) } label: { Thumbnail(clip: clip) }.buttonStyle(.plain)
                Button("播放录像") { open(item, false) }.buttonStyle(.borderedProminent)
                Button("在图库查看") { open(item, true) }
                ShareLink(item: clip.url) { Label("分享", systemImage: "square.and.arrow.up") }
            } else if item.clip != nil { Text("这段录像已经从图库删除。") }
            else if let id = item.channel {
                if let job = store.jobs[id] { Text(job.seconds.clock).monospacedDigit(); Button("停止录制", role: .destructive) { job.stop() } }
                Button("查看主播") { open(item, false) }
            } else if item.title == "存储快满" { Button("去清理") { open(item, false) } }
            Button("删除这条通知", role: .destructive) {
                path = []; removed = item; store.library.notices.removeAll { $0.id == item.id }; store.save()
            }
            Spacer()
        }.padding(24).frame(maxWidth: .infinity, alignment: .leading).backdrop().navigationTitle(item.title)
            .onAppear { if let index = store.library.notices.firstIndex(where: { $0.id == item.id }) { store.library.notices[index].unread = false; store.save() } }
    }
}

struct Gallery: View {
    @Environment(Recorder.self) private var store
    @Binding var playing: Clip?
    @State private var filter = "全部"
    var body: some View {
        let clips = store.library.clips.filter { $0.id != store.trash?.id }
        let visible = clips.filter { filter == "全部" || $0.name == filter || (filter == "本周" && Calendar.current.isDate($0.date, equalTo: Date(), toGranularity: .weekOfYear)) }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("图库").font(.largeTitle.bold())
                Text("\(clips.count) 个视频 · \(sizeText(clips.reduce(Int64(0)) { $0 + $1.bytes }))").foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack { ForEach(["全部"] + Set(clips.map(\.name)).sorted() + ["本周"], id: \.self) { name in
                        Button(name) { filter = name }.font(.subheadline.bold()).padding(.horizontal, 14).padding(.vertical, 9)
                            .background(filter == name ? Color.ocean : .gray.opacity(0.13), in: Capsule()).foregroundStyle(filter == name ? Color.white : .primary)
                    } }
                }
                if visible.isEmpty { ContentUnavailableView("这里还没有录像", systemImage: "photo.on.rectangle") }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 20) {
                    ForEach(visible) { clip in Button { playing = clip } label: { Thumbnail(clip: clip) }.buttonStyle(.plain) }
                }
            }.padding(20)
        }.backdrop().safeAreaInset(edge: .bottom) {
            if store.trash != nil { Button("已移除录像 · 撤销") { store.trash = nil }.buttonStyle(.borderedProminent) }
        }
    }
}

struct Thumbnail: View {
    let clip: Clip
    @State private var image: CGImage?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.indigo.opacity(0.12).aspectRatio(4.0/3, contentMode: .fit)
                .overlay { if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() } }
                .overlay(alignment: .bottomTrailing) { Text(clip.seconds.clock).font(.caption2.bold()).padding(5).background(.black.opacity(0.6), in: Capsule()).foregroundStyle(.white).padding(7) }
                .clipShape(RoundedRectangle(cornerRadius: 20))
            Text(clip.name).bold().lineLimit(1)
            Text("\(clip.date.formatted(date: .numeric, time: .shortened)) · \(sizeText(clip.bytes))").font(.caption2).foregroundStyle(.secondary)
        }.task(id: clip.id) {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: clip.url))
            generator.appliesPreferredTrackTransform = true; generator.maximumSize = CGSize(width: 480, height: 360)
            image = try? await generator.image(at: .zero).image
        }
    }
}

struct PlayerPage: View {
    @Environment(Recorder.self) private var store
    @Environment(\.dismiss) private var dismiss
    let clip: Clip
    @State private var player = AVPlayer()
    @State private var deleting = false
    @State private var position = 0.0
    @State private var dragging = false
    @State private var playing = true
    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Button("返回", systemImage: "chevron.left") { dismiss() }.labelStyle(.iconOnly)
                Spacer(); Text(clip.name).bold(); Spacer()
                Button("删除", systemImage: "trash", role: .destructive) { deleting = true }.labelStyle(.iconOnly)
            }.padding()
            VideoPlayer(player: player)
            VStack {
                Slider(value: $position, in: 0...max(clip.seconds, 1)) { editing in dragging = editing; if !editing { seek(position) } }
                HStack { Text(position.clock); Spacer(); Text(clip.seconds.clock) }.font(.caption.monospacedDigit())
                HStack {
                    ShareLink(item: clip.url) { Image(systemName: "square.and.arrow.up") }; Spacer()
                    Button { seek(position - 10) } label: { Image(systemName: "gobackward.10") }; Spacer()
                    Button { if playing { player.pause() } else { if position >= clip.seconds - 0.25 { seek(0) }; player.play() }; playing.toggle() } label: { Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill").font(.largeTitle) }; Spacer()
                    Button { seek(position + 10) } label: { Image(systemName: "goforward.10") }; Spacer()
                    Button { Task { await store.export(clip) } } label: { Image(systemName: "square.and.arrow.down") }
                }.font(.title2)
            }.panel().padding()
        }.background(.black).preferredColorScheme(.dark).tint(.white)
            .task {
                player.replaceCurrentItem(with: AVPlayerItem(url: clip.url)); player.play()
                while !Task.isCancelled {
                    let seconds = player.currentTime().seconds
                    if !dragging && seconds.isFinite { position = seconds }
                    playing = player.timeControlStatus != .paused
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }.onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
            .confirmationDialog("永久删除这段录像？", isPresented: $deleting, titleVisibility: .visible) {
                Button("删除录像", role: .destructive) { player.pause(); store.stageRemoval(clip); dismiss() }
            }
    }
    func seek(_ seconds: Double) { player.seek(to: CMTime(seconds: max(0, min(clip.seconds, seconds)), preferredTimescale: 600)) }
}

struct SettingsView: View {
    @Environment(Recorder.self) private var store
    @Binding var section: Int
    @AppStorage("quality") private var quality = 0
    @AppStorage("auto") private var automatic = true
    @AppStorage("interval") private var interval = 60
    @AppStorage("split") private var split = 2.0
    @AppStorage("concurrent") private var concurrent = 2
    @AppStorage("minutes") private var minutes = 180
    @AppStorage("retention") private var retention = 30
    @AppStorage("deleteOldest") private var deleteOldest = false
    @AppStorage("photos") private var photos = false
    @AppStorage("appearance") private var appearance = 0
    @AppStorage("cellular") private var cellular = false
    @AppStorage("face") private var face = false
    @State private var confirmCleanup = false
    @State private var confirmAuto = false
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("设置").font(.largeTitle.bold())
                Picker("分类", selection: $section) { Text("录制").tag(0); Text("存储").tag(1); Text("通用").tag(2) }.pickerStyle(.segmented)
                if section == 0 { recording } else if section == 1 { storage } else { general }
            }.padding(20)
        }.backdrop().onAppear { store.storage() }
    }
    @ViewBuilder var recording: some View {
        VStack(spacing: 14) {
            HStack { Text("默认画质"); Spacer(); Picker("画质", selection: $quality) { Text("最佳").tag(0); Text("1080p").tag(1080); Text("720p").tag(720) }.pickerStyle(.segmented).frame(maxWidth: 200) }
            Divider(); Toggle("开播自动录制", isOn: $automatic)
        }.panel()
        adjust("检测间隔", "\(interval) 秒", Binding(get: { Double(interval) }, set: { interval = Int($0) }), 15...300, 5)
        adjust("自动分段", String(format: "%.1f GB", split), $split, 1.8...5, 0.1)
        Stepper("同时录制上限　\(concurrent)", value: $concurrent, in: 1...5).panel()
        Stepper("录制时限　\(minutes) 分钟", value: $minutes, in: 5...720, step: 5).panel()
        Text("自动监控仅在前台执行。手动启动会申请后台时间，锁屏或切换应用仍可能中断。RTMP 直链需手动启动。").font(.footnote).foregroundStyle(.secondary)
    }
    func adjust(_ label: String, _ value: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double) -> some View {
        VStack {
            HStack { Text(label); Spacer(); Text(value).bold().foregroundStyle(.indigo) }
            HStack {
                Button { binding.wrappedValue = max(range.lowerBound, binding.wrappedValue - step) } label: { Image(systemName: "minus") }
                Slider(value: binding, in: range, step: step)
                Button { binding.wrappedValue = min(range.upperBound, binding.wrappedValue + step) } label: { Image(systemName: "plus") }
            }.buttonStyle(.bordered).buttonBorderShape(.circle).buttonRepeatBehavior(.enabled)
        }.panel()
    }
    @ViewBuilder var storage: some View {
        CapacityCard()
        Text("约还能录 \(Int(max(0, store.available - store.spaceReserve) / 1_000_000_000) / (quality == 720 ? 1 : quality == 1080 ? 2 : 3)) 小时 · 按单路默认画质估算").font(.caption).foregroundStyle(.secondary)
        VStack(spacing: 14) {
            Text("录像保留").frame(maxWidth: .infinity, alignment: .leading)
            Picker("保留", selection: $retention) { ForEach([7,14,30,0], id: \.self) { days in Text(days == 0 ? "永久" : "\(days) 天").tag(days) } }.pickerStyle(.segmented)
            Divider()
            Picker("空间不足时", selection: Binding(get: { deleteOldest }, set: { if $0 { confirmAuto = true } else { deleteOldest = false } })) {
                Text("停止录制").tag(false); Text("删最旧的").tag(true)
            }.pickerStyle(.segmented).disabled(retention == 0)
                .onChange(of: retention) { if retention == 0 { deleteOldest = false } }
            Toggle("录完存到“照片”", isOn: $photos)
        }.panel().confirmationDialog("空间不足时将永久删除最旧录像，是否允许？", isPresented: $confirmAuto, titleVisibility: .visible) {
            Button("允许自动删除", role: .destructive) { deleteOldest = true }
        }
        Button(retention == 0 ? "已选择永久保留" : "清理 \(retention) 天前的录像", role: .destructive) { confirmCleanup = true }.buttonStyle(.bordered)
            .disabled(retention == 0 || oldClips.isEmpty)
            .confirmationDialog("将永久删除 \(oldClips.count) 个旧录像", isPresented: $confirmCleanup, titleVisibility: .visible) {
                if !oldClips.isEmpty { Button("确认清理", role: .destructive) { for clip in oldClips { store.remove(clip) }; store.storage() } }
            }
        Text("保留期限用于筛选清理范围，不会定时删除。默认空间不足时停止录制。").font(.caption).foregroundStyle(.secondary)
    }
    var oldClips: [Clip] { retention == 0 ? [] : store.library.clips.filter { $0.date < Date().addingTimeInterval(-Double(retention) * 86400) } }
    @ViewBuilder var general: some View {
        VStack(spacing: 16) {
            Picker("外观", selection: $appearance) { Text("跟随系统").tag(0); Text("浅色").tag(1); Text("深色").tag(2) }.pickerStyle(.segmented)
            Toggle("仅在 Wi-Fi 下录制", isOn: Binding(get: { !cellular }, set: { cellular = !$0 }))
            Toggle("允许蜂窝网络", isOn: $cellular)
            Toggle("面容 ID 锁定", isOn: Binding(get: { face }, set: { value in
                Task { if (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "更改应用锁定设置")) == true { face = value } }
            }))
        }.panel()
        ShareLink(item: (["iOS " + UIDevice.current.systemVersion] + store.library.events).joined(separator: "\n")) { Label("导出录制诊断报告", systemImage: "square.and.arrow.up") }.panel()
    }
}
