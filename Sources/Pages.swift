import SwiftUI
import AVKit
import LocalAuthentication

struct MediaSurface: UIViewRepresentable {
    let player: AVPlayer
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ uiView: Surface, context: Context) { (uiView.layer as? AVPlayerLayer)?.player = player }
}

struct LiveView: View {
    @Environment(Recorder.self) private var store
    let channel: Channel
    @Binding var mini: Bool
    let close: () -> Void
    let play: (Clip) -> Void
    @AppStorage("mini") private var allowMini = true
    @State private var player = AVPlayer()
    @State private var message = "正在连接直播…"
    @State private var muted = false
    @State private var rotate = false
    @State private var retry = 0
    @State private var recordingStart: Date?
    @State private var right = true
    @State private var vertical: CGFloat = 0
    @GestureState private var drag: CGSize = .zero
    private var job: Job? { store.jobs[channel.id] }
    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let width = min(204, size.width - 24)
            let height = width * 9/16
            let margin = width / 2 + 14
            let bottom = max(height/2,size.height - height/2 - 90)
            let position = min(bottom, max(height/2, bottom + vertical))
            ZStack {
                Color.black
                MediaSurface(player:player)
                    .frame(width:rotate && !mini ? size.height : nil,height:rotate && !mini ? size.width : nil)
                    .rotationEffect(.degrees(rotate && !mini ? 90 : 0))
                if mini {
                    VStack {
                        HStack { if let job { Text(job.seconds.clock).font(.caption2).padding(5).background(.black.opacity(0.6),in:Capsule()) };Spacer();Button("关闭小窗",systemImage:"xmark.circle.fill",action:close) }
                        Spacer();HStack {Spacer();Button("放大",systemImage:"arrow.up.left.and.arrow.down.right.circle.fill"){mini = false}}
                    }.labelStyle(.iconOnly).padding(9).font(.title2)
                } else { controls }
            }.foregroundStyle(.white).tint(.white)
            .frame(width:mini ? width : size.width,height:mini ? height : size.height)
            .clipShape(RoundedRectangle(cornerRadius:mini ? 20 : 0))
            .shadow(radius:mini ? 15 : 0)
            .position(x:mini ? (right ? size.width-margin : margin) + drag.width : size.width/2,y:mini ? position + drag.height : size.height/2)
            .simultaneousGesture(DragGesture().updating($drag){value,state,_ in state = value.translation}.onEnded { value in
                guard mini else {return}
                withAnimation(.snappy) {right = (right ? size.width-margin : margin) + value.translation.width > size.width/2;vertical = min(0,max(height/2-bottom,position + value.translation.height-bottom))}
            },including:mini ? .all : .subviews)
        }.background { if !mini {Color.black.ignoresSafeArea()} }
        .onDisappear {player.pause();player.replaceCurrentItem(with:nil)}
        .onChange(of:muted) {player.isMuted = muted}
        .onChange(of: job?.start, initial: true) { _, start in
            if let start { recordingStart = start }
        }
        .task(id:"\(store.permitted)-\(retry)") {await connect()}
    }
    var controls: some View {
        VStack {
            Text(channel.name).bold().frame(maxWidth:.infinity).overlay(alignment:.leading){
                Button("返回",systemImage:"chevron.left"){if allowMini && message.isEmpty {mini = true} else {close()}}.labelStyle(.iconOnly).padding(12).background(.ultraThinMaterial,in:Circle())
            }
            Spacer()
            if !message.isEmpty {
                if message.contains("正在") { ProgressView().tint(.white) }
                if message == "直播已结束" {
                    Image(systemName: "checkmark.circle.fill").font(.largeTitle).foregroundStyle(.green)
                } else if message == "无法连接直播" {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle).foregroundStyle(.orange)
                }
                Text(message).font(.title3.bold())
                if message == "直播已结束" {
                    let clips = store.library.clips.filter {
                        !store.removals.contains($0.id) && RecordingPolicy.belongsToSession(clipSource: $0.source, clipDate: $0.date, channel: channel.id, started: recordingStart)
                    }
                    if let first = clips.min(by: { $0.date < $1.date }) {
                        let seconds = clips.reduce(0.0) { $0 + $1.seconds }
                        let bytes = clips.reduce(Int64(0)) { $0 + $1.bytes }
                        Text("本场录了 \(seconds.clock) · \(sizeText(bytes))\n已存入图库").multilineTextAlignment(.center)
                        Button("去图库播放") { play(first) }.buttonStyle(.bordered)
                    }
                } else if !message.contains("正在") {
                    if message == "无法连接直播" { Text("主播可能刚下播，或者网络不稳定。").font(.subheadline) }
                    Button("重试", systemImage: "arrow.clockwise") { retry += 1 }.buttonStyle(.bordered)
                }
            }
            Spacer()
            if let job {Text("\(sizeText(job.bytes)) · 第 \(job.savedSegments+1) 段 · \(job.status)").font(.caption)}
            HStack(spacing:20) {
                Button(muted ? "取消静音" : "静音", systemImage:muted ? "speaker.slash.fill" : "speaker.wave.2.fill"){muted.toggle()}.labelStyle(.iconOnly)
                Button {if let job {job.stop()} else {store.start(channel)}} label: {
                    Label(job?.seconds.clock ?? "开始录制",systemImage:job == nil ? "circle.fill" : "stop.fill").bold().monospacedDigit().padding().background(job == nil ? Color.white : Color.red,in:Capsule()).foregroundStyle(job == nil ? Color.red : Color.white)
                }
                Button("切换方向",systemImage:rotate ? "rectangle.portrait" : "rectangle"){rotate.toggle()}.labelStyle(.iconOnly)
            }.padding(10).padding(.horizontal,12).background(.ultraThinMaterial,in:Capsule())
        }.padding(20)
    }
    func connect() async {
        player.pause();player.replaceCurrentItem(with:nil)
        guard !channel.expired, !channel.missingAddress else {message = "请更新授权地址";return}
        guard store.permitted else {message = "等待可用网络";return}
        let wifiOnly = !store.defaults.bool(forKey:"cellular")
        for attempt in 0...3 {
            if Task.isCancelled {return}
            message = attempt == 0 ? "正在连接直播…" : "正在断线重连 · 第 \(attempt) 次尝试"
            if attempt > 0 {do {try await Task.sleep(for:.seconds(1 << attempt))} catch {return}}
            if channel.direct {
                await previewDirect()
                if message == "预览已结束" {message = "直播已结束";return}
            } else {
                do {
                    let address = try await StreamReader(wifiOnly:wifiOnly).inspect(channel,quality:store.defaults.integer(forKey:"quality"))
                    try Task.checkCancellation()
                    guard let address else {message = "直播已结束";return}
                    let asset = AVURLAsset(url:address,options:[AVURLAssetAllowsCellularAccessKey:!wifiOnly])
                    guard try await asset.load(.isPlayable) else {continue}
                    try Task.checkCancellation()
                    let item = AVPlayerItem(asset:asset)
                    player.replaceCurrentItem(with:item);player.play();message = ""
                    var stalled = 0
                    while !Task.isCancelled && item.status != .failed {
                        try await Task.sleep(for:.seconds(1))
                        stalled = player.timeControlStatus == .playing ? 0 : stalled + 1
                        if stalled > 12 {break}
                    }
                } catch {if Task.isCancelled {return}}
            }
            guard !Task.isCancelled else {return}
            player.pause();player.replaceCurrentItem(with:nil)
        }
        message = "无法连接直播"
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
        while !Task.isCancelled && store.permitted {
            store.storage()
            guard store.available > 1_100_000_000 else { message = "预览空间不足"; return }
            let file = URL.temporaryDirectory.appending(path: "suilu-preview-" + UUID().uuidString + ".mp4")
            let code = await withTaskCancellationHandler {
                await bridge.run(channel.url, file, 12_000_000, 25, preview: true)
            } onCancel: { capture_stop(bridge.pointer) }
            guard !Task.isCancelled, store.permitted, code >= 0, capture_seconds(bridge.pointer) > 0 else {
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
                .overlay {
                    if store.library.notices.isEmpty {
                        EmptyState(icon: "bell", title: "没有通知", detail: "主播开播、录制完成和连接中断\n都会在这里提醒你。") { EmptyView() }
                    }
                }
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
            Image(systemName:item.clip != nil ? "checkmark.circle.fill" : item.title == "开播提醒" ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(item.clip != nil ? Color.green : Color.orange).frame(maxWidth:.infinity)
            Text(item.title).font(.headline).frame(maxWidth:.infinity)
            Text(item.date.formatted()).font(.caption).foregroundStyle(.secondary).frame(maxWidth:.infinity)
            Text(item.text)
            if ["录制失败", "录制意外中断", "录制中断，已有录像已保存"].contains(item.title),
               let channel = store.library.channels.first(where: { $0.id == item.channel }), store.jobs[channel.id] == nil {
                Button("重新开始录制") { dismiss(); store.start(channel) }.buttonStyle(.borderedProminent)
            }
            if let id = item.clip, let clip = store.availableClip(id) {
                Button { open(item, false) } label: { Thumbnail(clip: clip) }.buttonStyle(.plain)
                Button("去图库播放") { open(item, false) }.buttonStyle(.borderedProminent)
                Button("在图库查看") { open(item, true) }
                ShareLink(item: clip.url) { Label("分享", systemImage: "square.and.arrow.up") }
            } else if item.clip != nil { Text("这段录像已经从图库删除。") }
            else if let id = item.channel {
                if let job = store.jobs[id] { Text(job.seconds.clock).monospacedDigit(); Button("停止录制", role: .destructive) { job.stop() } }
                if store.library.channels.contains(where:{$0.id == id}) { Button("观看直播") { open(item, false) }.buttonStyle(.borderedProminent) }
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
    let add: () -> Void
    @State private var filter = "全部"
    @AppStorage("auto") private var automatic = true
    var body: some View {
        let clips = store.removals.count == 0 ? store.library.clips : store.library.clips.filter { !store.removals.contains($0.id) }
        let visible = filter == "全部" ? clips : clips.filter { filter == "收藏" ? $0.favorite == true : $0.name == filter }
        VStack(alignment: .leading, spacing: 16) {
            Text("图库").font(.largeTitle.bold())
            if clips.isEmpty {
                Text("0 个视频").font(.subheadline).foregroundStyle(.secondary)
                EmptyState(icon: "film", title: "还没有录像",
                           detail: automatic ? "主播开播后会自动录制，\n录好的视频会保存在这里。" : "录好的视频会保存在这里。") {
                    Button("去添加主播", action: add).buttonStyle(.bordered)
                }
            } else {
                Text("\(clips.count) 个视频 · \(sizeText(clips.reduce(Int64(0)) { $0 + $1.bytes }))").font(.subheadline).foregroundStyle(.secondary)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack { ForEach(["全部","收藏"] + Set(clips.map(\.name)).subtracting(["全部","收藏"]).sorted(), id: \.self) { name in
                        FilterChip(text:name,active:filter == name) {filter = name}
                    } }
                }
                if visible.isEmpty && filter == "收藏" {
                    EmptyState(icon: "star", title: "还没有收藏", detail: "播放视频时点右上角的星标，\n就能收藏到这里。") { EmptyView() }
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 20) {
                            ForEach(visible) { clip in Button { playing = clip } label: { Thumbnail(clip: clip).padding(8).background(.regularMaterial,in:RoundedRectangle(cornerRadius:22)) }.buttonStyle(.plain) }
                        }
                    }
                }
            }
        }.padding(.horizontal, 20).padding(.top, 12).backdrop()
        .onChange(of: clips.map(\.id)) {
            if clips.isEmpty || (filter != "收藏" && visible.isEmpty) { filter = "全部" }
        }
        .safeAreaInset(edge: .bottom) {
            if store.removals.count > 0 {
                Button("已移除 \(store.removals.count) 段录像 · 全部撤销") { store.undoRemovals() }.buttonStyle(.borderedProminent)
            }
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
                .overlay(alignment:.topLeading) { if clip.favorite == true { Image(systemName:"star.fill").foregroundStyle(.yellow).padding(8) } }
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
    @State private var rotate = false
    var body: some View {
        let favorite = store.library.clips.first(where:{$0.id == clip.id})?.favorite == true
        ZStack {
            Color.black.ignoresSafeArea()
            GeometryReader { proxy in
                MediaSurface(player:player).frame(width:rotate ? proxy.size.height : proxy.size.width,height:rotate ? proxy.size.width : proxy.size.height).rotationEffect(.degrees(rotate ? 90 : 0)).position(x:proxy.size.width/2,y:proxy.size.height/2)
            }
            VStack(spacing:16) {
                HStack {
                    Button("返回",systemImage:"chevron.left"){dismiss()};Spacer()
                    VStack {Text(clip.name).bold();Text("\(clip.date.formatted()) · \(sizeText(clip.bytes))").font(.caption2)}
                    Spacer();Button("收藏",systemImage:favorite ? "star.fill" : "star") {
                        if let index = store.library.clips.firstIndex(where:{$0.id == clip.id}) {store.library.clips[index].favorite = !favorite;store.save()}
                    }.foregroundStyle(favorite ? Color.yellow : Color.white)
                    Button("删除",systemImage:"trash"){deleting = true}
                }.labelStyle(.iconOnly)
                Spacer()
                HStack {Text(position.clock);Slider(value:$position,in:0...max(1,clip.seconds)) { editing in dragging = editing;if !editing {seek(position)} };Text(clip.seconds.clock)}.font(.caption2.monospacedDigit())
                HStack(spacing:22) {
                    Button("后退15秒",systemImage:"gobackward.15"){seek(position-15)}
                    Button("播放暂停",systemImage:playing ? "pause.circle.fill" : "play.circle.fill"){if playing {player.pause()} else {if position >= clip.seconds-0.25 {seek(0)};player.play()};playing.toggle()}.font(.largeTitle)
                    Button("前进15秒",systemImage:"goforward.15"){seek(position+15)}
                    Button("旋转",systemImage:rotate ? "rectangle.portrait" : "rectangle"){rotate.toggle()}
                    Menu {ShareLink(item:clip.url);Button("保存到照片"){Task {await store.export(clip)}}} label:{Image(systemName:"ellipsis")}
                }.labelStyle(.iconOnly).padding().background(.ultraThinMaterial,in:Capsule())
            }.padding(20)
        }.preferredColorScheme(.dark).tint(.white)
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
    @AppStorage("interval") private var interval = 30
    @AppStorage("mini") private var mini = true
    @AppStorage("liveNotify") private var liveNotify = true
    @State private var selectedDays = 30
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
    @State private var cleanupIDs: Set<UUID> = []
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
            Picker("空间不足时自动清理",selection:Binding(get:{deleteOldest ? retention : 0},set:{ days in
                if days == 0 {deleteOldest = false} else {selectedDays = days;confirmAuto = true}
            })) {
                Text("关").tag(0);Text("30 天").tag(30);Text("90 天").tag(90)
                if [7,14].contains(retention) {Text("\(retention) 天").tag(retention)}
            }.pickerStyle(.segmented)
            Toggle("录完存到“照片”", isOn: $photos)
        }.panel().confirmationDialog("空间不足时将永久删除最旧录像，是否允许？", isPresented: $confirmAuto, titleVisibility: .visible) {
            Button("允许自动删除", role: .destructive) { retention = selectedDays; deleteOldest = true }
        }
        let candidates = store.cleanupCandidates(days: retention)
        Button(retention == 0 ? "已选择永久保留" : "清理 \(retention) 天前的录像", role: .destructive) {
            cleanupIDs = Set(candidates.map(\.id)); confirmCleanup = true
        }.buttonStyle(.bordered)
            .disabled(candidates.isEmpty)
            .confirmationDialog("将永久删除 \(cleanupIDs.count) 个旧录像", isPresented: $confirmCleanup, titleVisibility: .visible) {
                Button("确认清理", role: .destructive) { store.cleanConfirmed(cleanupIDs, days: retention) }
            }
        Button("清理缓存") {
            do {
                let files = try FileManager.default.contentsOfDirectory(at:URL.temporaryDirectory,includingPropertiesForKeys:[.contentModificationDateKey])
                for file in files where file.lastPathComponent.hasPrefix("suilu-preview-") && file.pathExtension == "mp4" {
                    if let date = try file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate, date.timeIntervalSinceNow < -3600 {try FileManager.default.removeItem(at:file)}
                }
                store.storage();store.warning = "已清理一小时前的预览缓存，不影响录像"
            } catch {store.warning = "部分缓存无法清理"}
        }.panel()
        Text("空间不足时才自动清理，收藏的录像不会被清理。").font(.caption).foregroundStyle(.secondary)
    }
    @ViewBuilder var general: some View {
        VStack(spacing: 16) {
            Picker("外观", selection: $appearance) { Text("跟随系统").tag(0); Text("浅色").tag(1); Text("深色").tag(2) }.pickerStyle(.segmented)
            Toggle("小窗播放",isOn:$mini)
            Toggle("开播通知",isOn:$liveNotify)
            LabeledContent("随录 · 版本",value:Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—")
            Toggle("允许蜂窝网络", isOn: $cellular)
            Toggle("面容 ID 锁定", isOn: Binding(get: { face }, set: { value in
                Task { if (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "更改应用锁定设置")) == true { face = value } }
            }))
        }.panel()
        ShareLink(item: (["iOS " + UIDevice.current.systemVersion] + store.library.events).joined(separator: "\n")) { Label("导出录制诊断报告", systemImage: "square.and.arrow.up") }.panel()
    }
}
