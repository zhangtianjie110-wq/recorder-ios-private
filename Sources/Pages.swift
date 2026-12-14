import SwiftUI
import AVKit
import LocalAuthentication

struct MediaSurface: UIViewRepresentable {
    let player: AVPlayer
    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
    }
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ uiView: Surface, context: Context) {
        guard let layer = uiView.layer as? AVPlayerLayer, layer.player !== player else { return }
        layer.player = player
    }
}

enum PreviewFiles {
    static func clean(olderThan cutoff: Date) throws {
        let files = try FileManager.default.contentsOfDirectory(at: .temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])
        for file in files where file.lastPathComponent.hasPrefix("suilu-preview-") && file.pathExtension == "mp4" {
            if let date = try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date < cutoff {
                try FileManager.default.removeItem(at: file)
            }
        }
    }
}

struct LiveView: View {
    @Environment(Recorder.self) private var store
    let channel: Channel
    @Binding var mini: Bool
    let close: () -> Void
    let play: (Clip) -> Void
    @AppStorage("mini") private var allowMini = true
    @AppStorage("cellular") private var cellular = false
    @State private var player = AVPlayer()
    @State private var message = "正在连接直播…"
    @State private var muted = false
    @State private var visible = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotate = false
    @State private var retry = 0
    @State private var recordingStart: Date?
    @State private var confirmContinuation = false
    @State private var webPreview = false
    @State private var right = true
    @State private var vertical: CGFloat = 0
    @GestureState private var drag: CGSize = .zero
    private var job: Job? { store.jobs[channel.id] }
    private struct PreviewKey: Equatable {
        let permitted: Bool
        let cellular: Bool
        let pathRevision: Int
        let retry: Int
        let recording: Bool
        let source: ObjectIdentifier?
    }
    private var previewKey: PreviewKey {
        PreviewKey(permitted: store.permitted, cellular: cellular, pathRevision: store.pathRevision,
                   retry: retry, recording: job != nil, source: job?.media.map(ObjectIdentifier.init))
    }
    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let width = max(0, min(204, size.width - 24))
            let height = width * 9/16
            let margin = width / 2 + 14
            let bottom = max(height/2,size.height - height/2 - 90)
            let position = min(bottom, max(height/2, bottom + vertical))
            ZStack {
                Color.black
                MediaSurface(player:player)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard !mini, message.isEmpty else { return }
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { visible.toggle() }
                    }
                if mini {
                    if !message.isEmpty {
                        Text(message).font(.caption2.bold()).multilineTextAlignment(.center).lineLimit(2)
                            .padding(.horizontal, 8).padding(.vertical, 4).background(.black.opacity(0.65), in: Capsule())
                            .padding(.horizontal, 12).allowsHitTesting(false)
                    }
                    VStack {
                        HStack { if let job { Text(job.seconds.clock).font(.caption2).padding(5).background(.black.opacity(0.6),in:Capsule()) };Spacer();Button("关闭小窗",systemImage:"xmark.circle.fill",action:close) }
                        Spacer();HStack {Spacer();Button("放大",systemImage:"arrow.up.left.and.arrow.down.right.circle.fill"){mini = false}}
                    }.labelStyle(.iconOnly).padding(9).font(.title2)
                } else if visible || !message.isEmpty { controls.transition(.opacity) }
            }.foregroundStyle(.white).tint(.white)
            .frame(width:mini ? width : rotate ? size.height : size.width,height:mini ? height : rotate ? size.width : size.height)
            .rotationEffect(.degrees(rotate && !mini ? 90 : 0))
            .clipShape(RoundedRectangle(cornerRadius:mini ? 20 : 0))
            .shadow(radius:mini ? 15 : 0)
            .position(x:mini ? (right ? size.width-margin : margin) + drag.width : size.width/2,y:mini ? position + drag.height : size.height/2)
            .simultaneousGesture(DragGesture().updating($drag){value,state,_ in state = value.translation}.onEnded { value in
                guard mini else {return}
                withAnimation(.snappy) {right = (right ? size.width-margin : margin) + value.translation.width > size.width/2;vertical = min(0,max(height/2-bottom,position + value.translation.height-bottom))}
            },including:mini ? .all : .subviews)
        }.background { if !mini {Color.black.ignoresSafeArea()} }
        .statusBarHidden(!mini && !visible && message.isEmpty)
        .onChange(of: message) { if !message.isEmpty { visible = true } }
        .onChange(of: mini) { visible = true; rotate = false }
        .accessibilityAction(.escape) { close() }
        .onDisappear {player.pause();player.replaceCurrentItem(with:nil)}
        .onChange(of:muted) {player.isMuted = muted}
        .onChange(of: job?.start, initial: true) { _, start in
            if let start { recordingStart = start }
        }
        .task(id: previewKey) { await connect() }
        .fullScreenCover(isPresented: $webPreview, onDismiss: { retry += 1 }) {
            if let url = ProfileSnapshot.previewURL(for: channel.url) {
                OfficialPreview(url: url).ignoresSafeArea().privacyShield()
            }
        }
        .onChange(of: store.permitted) { if !store.permitted { webPreview = false } }
    }
    var controls: some View {
        VStack {
            Text(channel.name).bold().lineLimit(1).padding(.horizontal, 18).padding(.vertical, 9)
                .background(.black.opacity(0.4), in: Capsule()).padding(.horizontal, 54)
                .frame(maxWidth:.infinity, minHeight: 50).overlay(alignment:.leading){
                Button("返回",systemImage:"chevron.left"){if allowMini && message.isEmpty {mini = true} else {close()}}.buttonStyle(MediaButtonStyle())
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
                    if store.permitted, ProfileSnapshot.previewURL(for: channel.url) != nil {
                        Button("官方网页预览", systemImage: "safari") { webPreview = true }.buttonStyle(.bordered)
                    }
                }
            }
            Spacer()
            if let job {
                if job.reason == nil {
                    if job.continuedTask != nil {
                        Label("本场续录已获准，可锁屏或切换应用", systemImage: "checkmark.circle").font(.subheadline)
                    } else if job.continuationID != nil {
                        Text("正在申请续录，请先不要锁屏或切换应用").font(.subheadline)
                    } else {
                        Button("锁屏续录", systemImage: "lock.rectangle") { confirmContinuation = true }
                            .buttonStyle(.bordered)
                            .confirmationDialog("允许系统显示本场续录进度？", isPresented: $confirmContinuation, titleVisibility: .visible) {
                                Button("申请锁屏续录") { store.requestContinuation(job) }
                                Button("取消", role: .cancel) {}
                            } message: {
                                Text("iOS 会通过实时活动显示进度，不含主播名。请等到显示已获准再锁屏或切换应用。系统仍可能提前结束任务。取消则保持普通录制，离开前台后只能短暂续录。")
                            }
                    }
                }
            }
            HStack(spacing: 32) {
                Button(muted ? "取消静音" : "静音", systemImage: muted ? "speaker.slash.fill" : "speaker.wave.2.fill") { muted.toggle() }
                Button {
                    if let job { job.stop() } else { store.start(channel) }
                } label: {
                    RoundedRectangle(cornerRadius: job == nil ? 24 : 6)
                        .fill(Color(red: 239/255, green: 68/255, blue: 68/255))
                        .frame(width: job == nil ? 46 : 28, height: job == nil ? 46 : 28)
                }.buttonStyle(MediaButtonStyle(primary: true)).accessibilityLabel(job == nil ? "开始录制" : "停止录制")
                    .disabled(job?.reason != nil)
                Button("切换方向", systemImage: rotate ? "rectangle.portrait" : "rectangle") { rotate.toggle() }
            }.buttonStyle(MediaButtonStyle())
            if let job {
                HStack(spacing: 6) {
                    Circle().fill(.red).frame(width: 8, height: 8)
                    Text(job.status == "录制中" ? job.seconds.clock : job.status).font(.subheadline.bold().monospacedDigit())
                }
            }
        }.padding(20)
    }
    func connect() async {
        guard !Task.isCancelled else { return }
        player.pause();player.replaceCurrentItem(with:nil)
        guard !channel.expired, !channel.missingAddress else {message = "请更新授权地址";return}
        guard store.permitted else {message = "等待可用网络";return}
        let wifiOnly = !cellular
        var retries = PreviewRetry()
        repeat {
            let attempt = retries.attempt
            if Task.isCancelled {return}
            message = attempt == 0 ? "正在连接直播…" : "正在断线重连 · 第 \(attempt) 次尝试"
            if attempt > 0 {do {try await Task.sleep(for:.seconds(1 << attempt))} catch {return}}
            if let job, job.media == nil { message = "正在等待录制连接…"; return }
            if channel.direct || job?.media != nil {
                let finished = await previewDirect(sharing: job?.media, retries: &retries)
                guard !Task.isCancelled else { return }
                if finished { return }
            } else {
                do {
                    let quality = store.defaults.integer(forKey: "quality")
                    let address = try await store.streamReader().inspect(channel, quality: quality)
                    try Task.checkCancellation()
                    guard let address else {message = "直播已结束";return}
                    let asset = AVURLAsset(url:address,options:[AVURLAssetAllowsCellularAccessKey:!wifiOnly])
                    guard try await asset.load(.isPlayable) else { throw StreamIssue("当前直播暂时无法播放") }
                    try Task.checkCancellation()
                    let item = AVPlayerItem(asset:asset)
                    item.preferredForwardBufferDuration = retries.bufferDuration
                    if player is AVQueuePlayer { player = AVPlayer() }
                    player.automaticallyWaitsToMinimizeStalling = true
                    player.isMuted = muted
                    player.replaceCurrentItem(with:item);player.play();message = ""
                    var previous = item.currentTime().seconds
                    while !Task.isCancelled && item.status != .failed {
                        try await Task.sleep(for:.seconds(1))
                        let current = item.currentTime().seconds
                        if retries.observe(advancing: current.isFinite && current > previous) { break }
                        if item.preferredForwardBufferDuration != retries.bufferDuration {
                            item.preferredForwardBufferDuration = retries.bufferDuration
                        }
                        previous = current
                    }
                } catch {
                    if Task.isCancelled { return }
                    let issue = StreamIssue.inspection(error)
                    if !issue.transient || !retries.canRetry { message = issue.message; return }
                }
            }
            guard !Task.isCancelled else {return}
            player.pause();player.replaceCurrentItem(with:nil)
        } while retries.retry()
        message = "无法连接直播"
    }
    private func previewDirect(sharing recording: Bridge?, retries: inout PreviewRetry) async -> Bool {
        guard let bridge = Bridge(sharing: recording) else { message = "预览无法启动"; return recording == nil }
        let queue = AVQueuePlayer()
        queue.isMuted = muted
        queue.actionAtItemEnd = .advance
        player = queue
        var buffer = DirectPreviewBuffer()
        var pending: [(item: AVPlayerItem, file: URL)] = []
        defer {
            queue.pause()
            queue.removeAllItems()
            for part in pending { try? FileManager.default.removeItem(at: part.file) }
        }
        while !Task.isCancelled && store.permitted {
            guard queue.status != .failed, queue.currentItem?.status != .failed else { return false }
            store.storage(shared: true)
            guard store.available > store.spaceReserve else { message = "预览空间不足"; return true }
            let file = URL.temporaryDirectory.appending(path: "suilu-preview-" + UUID().uuidString + ".mp4")
            var previousItem = queue.currentItem
            var previousTime = queue.currentTime().seconds
            let code = await withTaskCancellationHandler {
                await bridge.run(channel.url, file, 12_000_000, 25, preview: true)
            } onCancel: { capture_stop(bridge.pointer) }
            let seconds = capture_seconds(bridge.pointer)
            if code == Int32(CAPTURE_PREVIEW_RESYNC), !Task.isCancelled, store.permitted {
                try? FileManager.default.removeItem(at: file)
                let current = queue.timeControlStatus == .playing ? queue.currentItem : nil
                if current == nil { queue.pause() }
                for item in queue.items() where item !== current { queue.remove(item) }
                for part in pending where part.item !== current {
                    try? FileManager.default.removeItem(at: part.file)
                }
                pending.removeAll { $0.item !== current }
                if queue.currentItem == nil { message = "正在缓冲直播…" }
                continue
            }
            guard !Task.isCancelled, store.permitted, code == 1 || code == 2, seconds > 0 else {
                try? FileManager.default.removeItem(at: file)
                if !Task.isCancelled { message = "预览失败，请检查授权及网络" }
                return PreviewRetry.isTerminalFailure(code)
            }
            let item = AVPlayerItem(url: file)
            guard queue.canInsert(item, after: nil) else {
                try? FileManager.default.removeItem(at: file)
                return false
            }
            let wasPlaying = buffer.playing
            if queue.currentItem == nil { queue.pause() }
            queue.insert(item, after: nil)
            pending.append((item, file))
            buffer.enqueue(seconds: seconds, count: queue.items().count, ended: code == 2)
            if buffer.playing {
                if queue.rate == 0 { queue.play() }
                message = ""
            } else {
                message = "正在缓冲直播…"
            }
            let threshold = code == 1 ? DirectPreviewBuffer.queueLimit : 1
            if wasPlaying || queue.items().count >= threshold {
                repeat {
                    guard !Task.isCancelled, store.permitted, queue.status != .failed,
                          queue.currentItem?.status != .failed else { return false }
                    let current = queue.currentTime().seconds
                    let advanced = queue.currentItem !== previousItem || current > previousTime
                    if retries.observe(advancing: advanced) { return false }
                    guard queue.items().count >= threshold else { break }
                    previousItem = queue.currentItem
                    previousTime = current
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return true }
                } while true
            }
            let items = queue.items()
            while let first = pending.first, !items.contains(where: { $0 === first.item }) {
                try? FileManager.default.removeItem(at: first.file)
                pending.removeFirst()
            }
            if code == 2 {
                if recording != nil { return false }
                message = "直播已结束"; return true
            }
        }
        return false
    }
}

struct Notices: View {
    @Environment(Recorder.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var removed: Notice?
    @State private var clearing = false
    @State private var deletingIDs = Set<UUID>()

    var body: some View {
        NavigationStack {
            List {
                ForEach(["今天", "昨天", "更早"], id: \.self) { name in
                    let items = store.library.notices.filter { group($0.date) == name }
                    if !items.isEmpty {
                        Section(name) { ForEach(items) { item in row(item) } }
                    }
                }
            }.listStyle(.insetGrouped).scrollContentBackground(.hidden).backdrop()
            .navigationTitle("通知").navigationBarTitleDisplayMode(.inline)
            .overlay {
                if store.library.notices.isEmpty {
                    EmptyState(icon: "bell", title: "没有通知", detail: "主播开播、保存完成和连接中断\n都会在这里提醒你。") { EmptyView() }
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("返回", systemImage: "chevron.left") { dismiss() }.labelStyle(.iconOnly)
                }
                if !store.library.notices.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("全部删除", role: .destructive) {
                            deletingIDs = Set(store.library.notices.map(\.id)); clearing = true
                        }.tint(.red).disabled(store.locked)
                    }
                }
            }
            .alert("删除全部通知？", isPresented: $clearing) {
                Button("删除", role: .destructive) {
                    guard !store.locked else { return }
                    store.library.notices.removeAll { deletingIDs.contains($0.id) }
                    removed = nil; store.save()
                }
                Button("取消", role: .cancel) {}
            } message: { Text("将删除这 \(deletingIDs.count) 条通知，不会删除图库中的视频。") }
            .safeAreaInset(edge: .bottom) {
                if let removed {
                    Button("已删除通知 · 撤销") {
                        store.library.notices.append(removed)
                        store.library.notices.sort { $0.date > $1.date }
                        self.removed = nil; store.save()
                    }.buttonStyle(.borderedProminent).disabled(store.locked)
                }
            }
        }.tint(.oceanInk)
    }

    private func group(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? "今天" : Calendar.current.isDateInYesterday(date) ? "昨天" : "更早"
    }

    private func row(_ item: Notice) -> some View {
        let finished = item.displayTitle == "保存完成"
        let live = item.displayTitle == "开播提醒" || item.displayTitle == "开始保存"
        let color: Color = finished ? .green : live ? .red : .orange
        return Button {
            guard item.unread, !store.locked, let index = store.library.notices.firstIndex(where: { $0.id == item.id }) else { return }
            store.library.notices[index].unread = false; store.save()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: finished ? "checkmark" : live ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle")
                    .foregroundStyle(color).frame(width: 40, height: 40).background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 13))
                VStack(alignment: .leading, spacing: 5) {
                    HStack { Text(item.displayTitle).font(.subheadline.bold()); Spacer(); Text(item.date, style: .time).font(.caption).foregroundStyle(.secondary) }
                    Text(item.displayText).font(.caption).foregroundStyle(.secondary).lineLimit(item.unread ? 2 : nil)
                }
                if item.unread { Circle().fill(.red).frame(width: 8, height: 8) }
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityValue(item.unread ? "未读" : "已读")
        .swipeActions {
            Button("删除", systemImage: "trash", role: .destructive) {
                guard !store.locked else { return }
                removed = item; store.library.notices.removeAll { $0.id == item.id }; store.save()
            }.disabled(store.locked)
        }
    }
}

struct Gallery: View {
    @Environment(Recorder.self) private var store
    @Binding var playing: Clip?
    let add: () -> Void
    @State private var filter = "全部"
    @State private var selectedID: UUID?
    @State private var deleting: Clip?
    @Environment(\.scenePhase) private var phase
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
                    EmptyState(icon: "star", title: "还没有收藏", detail: "长按录像，选择收藏，\n就能在这里找到它。") { EmptyView() }
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 20) {
                            ForEach(visible) { clip in
                                Thumbnail(clip: clip).padding(8).background(.regularMaterial,in:RoundedRectangle(cornerRadius:22))
                                    .contentShape(Rectangle())
                                    .gesture(LongPressGesture(minimumDuration: 0.5).exclusively(before: TapGesture()).onEnded { event in
                                        if case .first = event {
                                            UIImpactFeedbackGenerator(style: .light).impactOccurred(); selectedID = clip.id
                                        } else { playing = store.availableClip(clip.id) }
                                    })
                                    .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
                                    .accessibilityAction { playing = store.availableClip(clip.id) }
                                    .accessibilityAction(named: "录像操作") { selectedID = clip.id }
                            }
                        }
                    }
                }
            }
        }.padding(.horizontal, 20).padding(.top, 12).backdrop()
        .overlay {
            if let selectedID, let clip = store.availableClip(selectedID) {
                ModalCard(close: { self.selectedID = nil }) {
                    Thumbnail(clip: clip)
                    HStack(spacing: 8) {
                        option(clip.favorite == true ? "取消收藏" : "收藏", "star.fill", .orange) {
                            guard let index = store.library.clips.firstIndex(where: { $0.id == clip.id }) else { return }
                            store.library.clips[index].favorite = clip.favorite != true
                            store.save(); self.selectedID = nil
                        }
                        option("保存", "square.and.arrow.down", .primary) {
                            self.selectedID = nil; Task { await store.export(clip) }
                        }
                        option("删除", "trash", .red) { deleting = clip }
                    }.disabled(store.locked)
                    ShareLink(item: clip.url) { Label("分享录像", systemImage: "square.and.arrow.up").font(.footnote) }
                }.accessibilityAction(.escape) { self.selectedID = nil }
            }
        }
        .alert("删除这段录像？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { clip in
            Button("删除", role: .destructive) {
                selectedID = nil
                if let current = store.availableClip(clip.id) { store.stageRemoval(current) }
            }
            Button("取消", role: .cancel) {}
        } message: { clip in Text("\(clip.name) · \(clip.seconds.clock) · \(sizeText(clip.bytes))\n删除后有 5 秒可以撤销。") }
        .onChange(of: phase) { if phase == .background { selectedID = nil; deleting = nil } }
        .onChange(of: clips.map(\.id)) {
            if clips.isEmpty || (filter != "收藏" && visible.isEmpty) { filter = "全部" }
        }
        .safeAreaInset(edge: .bottom) {
            if store.removals.count > 0 {
                Button("已移除 \(store.removals.count) 段录像 · 全部撤销") { store.undoRemovals() }.buttonStyle(.borderedProminent)
            }
        }
    }

    private func option(_ title: String, _ icon: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) { Image(systemName: icon); Text(title).font(.caption.bold()) }
                .foregroundStyle(color).frame(maxWidth: .infinity).padding(.vertical, 12)
                .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 15))
        }.buttonStyle(.plain)
    }
}

@MainActor enum CoverImages {
    static let cache: NSCache<NSUUID, CGImage> = {
        let cache = NSCache<NSUUID, CGImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        cache.countLimit = 40
        return cache
    }()

    static func load(_ clip: Clip, pixels: CGFloat) async -> CGImage? {
        let key = clip.id as NSUUID
        if let cached = cache.object(forKey: key) { return cached }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: clip.url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pixels, height: pixels)
        let target = CMTime(seconds: min(2, max(0, clip.seconds * 0.15)), preferredTimescale: 600)
        for time in [target, .zero] {
            guard !Task.isCancelled else { return nil }
            if let frame = try? await generator.image(at: time), !Task.isCancelled {
                let image = frame.image
                cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
                return image
            }
        }
        return nil
    }
}

struct Thumbnail: View {
    @Environment(Recorder.self) private var store
    @Environment(\.displayScale) private var scale
    @State private var pixels = 0
    let clip: Clip
    @State private var image: CGImage?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.indigo.opacity(0.12).aspectRatio(4.0/3, contentMode: .fit)
                .overlay {
                    if let image { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                    else { Image(systemName: "film").font(.title2).foregroundStyle(.secondary).accessibilityHidden(true) }
                }
                .overlay(alignment:.topLeading) { if clip.favorite == true { Image(systemName:"star.fill").foregroundStyle(.yellow).padding(8) } }
                .overlay(alignment: .bottomTrailing) { Text(clip.seconds.clock).font(.caption2.bold()).padding(5).background(.black.opacity(0.6), in: Capsule()).foregroundStyle(.white).padding(7) }
                .clipShape(RoundedRectangle(cornerRadius: 20))
            Text(clip.name).bold().lineLimit(1)
            Text("\(clip.date.formatted(date: .numeric, time: .shortened)) · \(sizeText(clip.bytes))").font(.caption2).foregroundStyle(.secondary)
        }.onGeometryChange(for: Int.self) { proxy in
            min(600, max(1, Int((proxy.size.width * scale).rounded(.up))))
        } action: { pixels = $0 }
        .task(id: "\(clip.id)-\(pixels)-\(store.conserveResources)") {
            image = nil
            guard pixels > 0, !store.conserveResources else { return }
            let cover = await CoverImages.load(clip, pixels: CGFloat(pixels))
            if !Task.isCancelled { image = cover }
        }
    }
}

private struct MediaButtonStyle: ButtonStyle {
    var primary = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.labelStyle(.iconOnly).font(primary ? .title : .title3)
            .foregroundStyle(.white).frame(width: primary ? 72 : 50, height: primary ? 72 : 50)
            .background(.white.opacity(configuration.isPressed ? 0.28 : 0.1), in: Circle())
            .overlay(Circle().stroke(.white.opacity(primary ? 0.9 : 0.35), lineWidth: primary ? 3 : 1))
    }
}

struct PlayerPage: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let clip: Clip
    @State private var player = AVPlayer()
    @State private var position = 0.0
    @State private var dragging = false
    @State private var playing = true
    @State private var visible = true
    @State private var failed = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MediaSurface(player: player).ignoresSafeArea().contentShape(Rectangle())
                .onTapGesture { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) { visible.toggle() } }
            if failed { Text("无法播放这段录像，原文件已保留").padding().multilineTextAlignment(.center) }
            if visible || failed {
                VStack(spacing: 14) {
                    VStack(spacing: 2) {
                        Text(clip.name).bold().lineLimit(1)
                        Text(clip.date.formatted(date: .abbreviated, time: .shortened)).font(.caption2)
                    }.padding(.horizontal, 16).padding(.vertical, 8).background(.black.opacity(0.5), in: Capsule())
                        .padding(.horizontal, 54).frame(maxWidth: .infinity, minHeight: 50)
                        .overlay(alignment: .leading) { Button("返回", systemImage: "chevron.left") { player.pause(); dismiss() }.buttonStyle(MediaButtonStyle()) }
                    Spacer()
                    HStack {
                        Text(position.clock)
                        Slider(value: $position, in: 0...max(1, clip.seconds)) { editing in
                            dragging = editing; if !editing { seek(position) }
                        }.accessibilityLabel("播放进度")
                        Text(clip.seconds.clock)
                    }.font(.caption2.monospacedDigit())
                    HStack(spacing: 32) {
                        Button("后退15秒", systemImage: "gobackward.15") { seek(position - 15) }
                        Button(playing ? "暂停" : "播放", systemImage: playing ? "pause.fill" : "play.fill") {
                            if playing { player.pause() } else {
                                if position >= clip.seconds - 0.25 { seek(0) }
                                player.play()
                            }
                            playing.toggle()
                        }.buttonStyle(MediaButtonStyle(primary: true))
                        Button("前进15秒", systemImage: "goforward.15") { seek(position + 15) }
                    }.buttonStyle(MediaButtonStyle()).disabled(failed)
                }.padding(20).transition(.opacity)
            }
        }.preferredColorScheme(.dark).foregroundStyle(.white).tint(.white).statusBarHidden(!visible)
        .accessibilityAction(.escape) { dismiss() }
        .task {
            let item = AVPlayerItem(url: clip.url)
            player.replaceCurrentItem(with: item); player.play()
            while !Task.isCancelled {
                if item.status == .failed { failed = true; playing = false; return }
                let seconds = player.currentTime().seconds
                if !dragging && seconds.isFinite { position = max(0, min(seconds, clip.seconds)) }
                playing = player.timeControlStatus != .paused
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            }
        }
        .onChange(of: phase) { if phase == .background { player.pause() } }
        .onDisappear { player.pause(); player.replaceCurrentItem(with: nil) }
    }

    private func seek(_ seconds: Double) {
        position = max(0, min(clip.seconds, seconds))
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600))
    }
}

struct SettingsView: View {
    @Environment(Recorder.self) private var store
    @State private var section = 0
    @AppStorage("quality") private var quality = 0
    @AppStorage("auto") private var automatic = true
    @AppStorage("interval") private var interval = 30
    @AppStorage("mini") private var mini = true
    @AppStorage("liveNotify") private var liveNotify = true
    @AppStorage("clockActivity") private var clockActivity = false
    @AppStorage("hideClockIcon") private var hideClockIcon = false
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
            Toggle("开播自动录制", isOn: $automatic)
            Divider()
            Text("默认画质").frame(maxWidth: .infinity, alignment: .leading)
            Picker("画质", selection: $quality) { Text("最佳").tag(0); Text("1080p").tag(1080); Text("720p").tag(720) }.pickerStyle(.segmented)
        }.panel()
        adjust("检测间隔", "\(interval) 秒", Binding(get: { Double(interval) }, set: { interval = Int($0) }), 15...300, 5)
        adjust("自动分段", String(format: "%.1f GB", split), $split, 1.8...5, 0.1)
        Stepper("同时录制上限　\(concurrent)", value: $concurrent, in: 1...5).panel()
        Stepper("录制时限　\(minutes) 分钟", value: $minutes, in: 5...720, step: 5).panel()
        Text("默认不显示实时活动，锁屏或切换应用后只能短暂续录。要继续本场录制，请在直播页点“锁屏续录”，等系统批准后再离开。系统会显示进度，仍可能提前中断。开播监控仅在前台运行。RTMP 直链需手动启动。").font(.footnote).foregroundStyle(.secondary)
    }
    func adjust(_ label: String, _ value: String, _ binding: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double) -> some View {
        VStack {
            HStack { Text(label); Spacer(); Text(value).bold().foregroundStyle(Color.oceanInk) }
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
                try PreviewFiles.clean(olderThan: Date().addingTimeInterval(-3600))
                store.storage();store.warning = "已清理一小时前的预览缓存，不影响录像"
            } catch {store.warning = "部分缓存无法清理"}
        }.panel()
        Text("空间不足时才自动清理，收藏的录像不会被清理。").font(.caption).foregroundStyle(.secondary)
    }
    @ViewBuilder var general: some View {
        VStack(spacing: 16) {
            Picker("外观", selection: $appearance) { Text("跟随系统").tag(0); Text("浅色").tag(1); Text("深色").tag(2) }.pickerStyle(.segmented)
            Toggle("小窗播放",isOn:$mini)
            Toggle(isOn: $clockActivity) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("灵动岛与锁屏计时")
                    Text("显示最早开始的录制任务已用时间，不显示主播名。计时不代表获得后台续录权限。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.accessibilityIdentifier("clockActivity").onChange(of: clockActivity) { store.syncClock(reportFailure: true) }
            if clockActivity { clockControls }
            Toggle("应用内开播提醒",isOn:$liveNotify)
            LabeledContent("时针 · 版本",value:Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—")
            Toggle("允许蜂窝网络", isOn: $cellular)
            Toggle("面容 ID 锁定", isOn: Binding(get: { face }, set: { value in
                Task { if (try? await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "更改应用锁定设置")) == true { face = value } }
            }))
        }.panel()
        ShareLink(item: (["iOS " + UIDevice.current.systemVersion] + store.library.events).joined(separator: "\n")) { Label("导出录制诊断报告", systemImage: "square.and.arrow.up") }.panel()
    }

    private var clockControls: some View {
        VStack(spacing: 10) {
            HStack {
                if !hideClockIcon { Image(systemName: "clock").bold() }
                Spacer()
                Text("01:12:08").bold().monospacedDigit()
            }.padding(.horizontal, 18).frame(height: 44).foregroundStyle(.orange).background(.black, in: Capsule())
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 10).exclusively(before: TapGesture()).onEnded { gesture in
                switch gesture {
                case .first(let drag):
                    let delta = drag.translation
                    guard abs(delta.width) > 36, abs(delta.width) > 2 * abs(delta.height) else { return }
                    hideClockIcon = delta.width < 0
                case .second:
                    hideClockIcon.toggle()
                }
            })
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("计时图标").accessibilityValue(hideClockIcon ? "已隐藏" : "已显示")
            .accessibilityAction { hideClockIcon.toggle() }
            .onChange(of: hideClockIcon) { store.syncClock(reportFailure: true) }
            Text(hideClockIcon ? "计时样式预览 · 右滑或轻点显示图标" : "计时样式预览 · 左滑或轻点隐藏图标")
                .font(.caption).foregroundStyle(.secondary)
            if store.jobs.values.contains(where: { $0.reason == nil }) {
                Button(store.clockHidden ? "恢复本次计时" : "隐藏本次计时") { store.setClockHidden(!store.clockHidden) }
                Text("只影响自定义计时，不会停止录制或关闭系统续录进度。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
