import SwiftUI
import LocalAuthentication
import UserNotifications

extension Color {
    static let ocean = Color(red: 0.12, green: 0.25, blue: 0.69)
}
extension View {
    func panel(_ radius: CGFloat = 22) -> some View {
        padding(16).background(.thinMaterial, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).stroke(.white.opacity(0.35)))
            .shadow(color: .black.opacity(0.05), radius: 12, y: 6)
    }
    func backdrop() -> some View {
        background { LinearGradient(colors: [Color(.systemBackground), Color.blue.opacity(0.12), Color(.systemBackground)], startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea() }
    }
}

@main struct RecorderApp: App {
    @State private var store = Recorder()
    var body: some Scene { WindowGroup { Root().environment(store) } }
}

struct Root: View {
    @Environment(Recorder.self) private var store
    @Environment(\.scenePhase) private var phase
    @AppStorage("appearance") private var appearance = 0
    @AppStorage("face") private var face = false
    @AppStorage("interval") private var interval = 60
    @AppStorage("auto") private var automatic = true
    @AppStorage("quality") private var quality = 0
    @AppStorage("cellular") private var cellular = false
    @State private var unlocked = false
    @State private var tab = 0
    @State private var section = 0
    @State private var showNotices = false
    @State private var playing: Clip?
    @State private var focus: UUID?
    var body: some View {
        TabView(selection: $tab) {
            Tab("首页", systemImage: "house", value: 0) {
                Home(showNotices: $showNotices, focus: $focus) { section = 1; tab = 2 }
            }
            Tab("图库", systemImage: "photo", value: 1) { Gallery(playing: $playing) }
            Tab("设置", systemImage: "gearshape", value: 2) { SettingsView(section: $section) }
        }
        .tint(.indigo)
        .sheet(isPresented: $showNotices) {
            Notices { item, galleryOnly in
                showNotices = false
                if let id = item.clip, let clip = store.library.clips.first(where: { $0.id == id }) {
                    tab = 1; if !galleryOnly { playing = clip }
                } else if let id = item.channel { tab = 0; focus = id }
                else { tab = 2; section = 1 }
            }
        }
        .fullScreenCover(item: $playing) { clip in PlayerPage(clip: clip) }
        .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
        .overlay {
            if face && !unlocked {
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    Button("解锁录制助手", systemImage: "faceid") { authenticate() }.buttonStyle(.borderedProminent)
                }
            }
        }
        .alert("录制助手", isPresented: Binding(get: { store.warning != nil && (!face || unlocked) }, set: { if !$0 { store.warning = nil } })) {
            Button("知道了") { store.warning = nil }
        } message: { Text(store.warning ?? "") }
        .onChange(of: phase, initial: true) { _, value in
            if !store.jobs.isEmpty { store.log(value == .active ? "前台" : value == .background ? "后台" : "暂时离开") }
            if value == .background && face { unlocked = false; showNotices = false; playing = nil }
            if value == .active { store.storage() }
        }
        .onChange(of: cellular) { store.enforceNetwork() }
        .onChange(of: face) { unlocked = false }
        .task(id: "\(phase)-\(interval)-\(automatic)-\(quality)-\(cellular)-\(store.permitted)-\(store.library.channels.map(\.id))-\(store.library.channels.map(\.saved))-\(face && !unlocked)") {
            guard phase == .active, !face || unlocked else { return }
            while !Task.isCancelled {
                let started = ContinuousClock.now
                await store.check()
                let remaining = Duration.seconds(max(15, interval)) - started.duration(to: .now)
                try? await Task.sleep(for: max(.seconds(2), remaining))
            }
        }
    }
    func authenticate() {
        Task {
            let context = LAContext()
            unlocked = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "查看私人录像和任务")) == true
        }
    }
}

struct CapacityCard: View {
    @Environment(Recorder.self) private var store
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Text("存储已用 · \(Int(store.used * 100))%"); Spacer(); Image(systemName: "chevron.right") }.font(.caption).foregroundStyle(.secondary)
            Text("\(sizeText(store.capacity - store.available)) / \(sizeText(store.capacity))").bold()
            ProgressView(value: store.used).tint(store.used > 0.85 ? .red : .ocean)
        }.panel()
    }
}

struct Home: View {
    @Environment(Recorder.self) private var store
    @Binding var showNotices: Bool
    @Binding var focus: UUID?
    var storage: () -> Void
    @State private var address = ""
    @State private var duocai = false
    @State private var updating: UUID?
    @State private var saved = false
    @State private var editing: UUID?
    @State private var nickname = ""
    @State private var first: Channel?
    @State private var undo: Channel?
    @State private var preview: Channel?
    @AppStorage("reminded") private var reminded = false
    private var channels: [Channel] { store.library.channels.filter { $0.saved == saved } }
    var body: some View {
        ScrollViewReader { proxy in
            List {
                VStack(spacing: 15) {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("自动录制").font(.caption).foregroundStyle(.secondary)
                            Menu {
                                Button("Stripchat") { duocai = false; updating = nil; address = "" }
                                Button("多彩") { duocai = true; updating = nil; address = "" }
                            } label: {
                                HStack { Text(duocai ? "多彩" : "Stripchat").font(.largeTitle.bold()); Image(systemName: "chevron.down").font(.caption.bold()) }
                            }.accessibilityLabel("切换添加来源")
                        }
                        Spacer()
                        Button { showNotices = true } label: {
                            Image(systemName: "bell").frame(width: 44, height: 44).background(.thinMaterial, in: Circle())
                                .overlay(alignment: .topTrailing) {
                                    let count = store.library.notices.filter(\.unread).count
                                    if count > 0 { Text("\(count)").font(.caption2.bold()).padding(4).background(.red, in: Capsule()).foregroundStyle(.white) }
                                }
                        }.accessibilityLabel("通知")
                    }
                    Stats()
                    Button(action: storage) { CapacityCard() }
                    HStack {
                        Image(systemName: "link").foregroundStyle(.secondary)
                        TextField(duocai ? "粘贴多彩 RTMP(S) 授权地址" : "粘贴主播链接或直播直链", text: $address).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().onSubmit(add)
                        Button(action: add) { Image(systemName: "plus").font(.title2).frame(width: 44, height: 44).foregroundStyle(.white).background(Color.ocean, in: Circle()) }.accessibilityLabel("添加主播")
                    }.padding(6).padding(.leading, 10).background(.regularMaterial, in: Capsule())
                    if updating != nil { Button("取消更新地址") { updating = nil; address = "" } }
                    Picker("列表", selection: $saved) {
                        Text("监控中 \(store.library.channels.filter { !$0.saved }.count)").tag(false)
                        Text("已保存 \(store.library.channels.filter(\.saved).count)").tag(true)
                    }.pickerStyle(.segmented)
                }.buttonStyle(.plain).listRowInsets(EdgeInsets(top: 12, leading: 20, bottom: 12, trailing: 20)).listRowBackground(Color.clear).listRowSeparator(.hidden)
                if channels.isEmpty {
                    ContentUnavailableView(saved ? "已保存列表是空的" : "还没有监控中的主播", systemImage: "video", description: Text(saved ? "在监控中向左滑动即可移入" : "粘贴已授权的主页、HLS 或 RTMP(S) 地址"))
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                ForEach(channels) { channel in
                    row(channel).id(channel.id).buttonStyle(.plain).listRowBackground(Color.clear).listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 4, leading: 20, bottom: 4, trailing: 20))
                        .swipeActions(allowsFullSwipe: false) {
                            if store.jobs[channel.id] == nil {
                                if channel.direct || channel.missingAddress || !channel.profile {
                                    Button("更新地址", systemImage: "link") {
                                        duocai = channel.duocai == true; updating = channel.id; address = ""; undo = nil
                                        store.warning = "在顶部粘贴新授权地址并点＋，原昵称和录像会保留"
                                    }.tint(.teal)
                                }
                                Button("删除", systemImage: "trash", role: .destructive) { change(channel, delete: true) }
                                if !saved { Button("已保存", systemImage: "archivebox") { change(channel) }.tint(.orange) }
                            }
                            Button("改名", systemImage: "pencil") { editing = channel.id; nickname = channel.name }.tint(.blue)
                        }
                }
            }.listStyle(.plain).scrollContentBackground(.hidden).backdrop().scrollDismissesKeyboard(.interactively)
            .onChange(of: focus, initial: true) { _, id in
                if let id { saved = store.library.channels.first { $0.id == id }?.saved ?? false; Task { await Task.yield(); proxy.scrollTo(id); focus = nil } }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let undo { Button("已更新主播列表 · 撤销") {
                guard store.jobs[undo.id] == nil, !store.library.channels.contains(where: { $0.id != undo.id && $0.key == undo.key }) else { self.undo = nil; return }
                store.library.channels.removeAll { $0.id == undo.id }; store.library.channels.append(undo); store.save(); self.undo = nil
            }.buttonStyle(.borderedProminent).task(id: undo.id) { try? await Task.sleep(for: .seconds(3)); if !Task.isCancelled { self.undo = nil } } }
        }
        .sheet(item: $preview) { channel in LiveView(channel: channel) }
        .alert("录制时请留在 App 里", isPresented: Binding(get: { first != nil }, set: { if !$0 { first = nil } })) {
            if let first { Button("开始录制") { reminded = true; store.start(first) } }
            Button("取消", role: .cancel) {}
        } message: { Text("未获后台许可时会保持常亮。锁屏或切换应用仍可能中断录制。") }
    }
    func row(_ channel: Channel) -> some View {
        let job = store.jobs[channel.id]
        let last = store.library.clips.first { $0.source == channel.id }?.date.formatted(date: .numeric, time: .omitted) ?? "暂无"
        return HStack {
            Text(String(channel.name.suffix(1)).uppercased()).bold().frame(width: 40, height: 40).background(.indigo.opacity(0.12), in: Circle())
            if editing == channel.id {
                TextField("昵称", text: $nickname).onSubmit { rename(channel) }
                Button("完成") { rename(channel) }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(channel.name).bold().lineLimit(1)
                    HStack(spacing: 5) {
                        Circle().fill(job != nil ? Color.red : store.online.contains(channel.id) ? .orange : .gray).frame(width: 7, height: 7)
                        if let job { Text("\(job.status) · \(job.seconds.clock) · \(sizeText(job.bytes))") }
                        else if channel.direct { Text("\(channel.directLabel) · \(channel.expired ? "地址已过期，左滑更新" : saved ? "上次录制 \(last)" : store.states[channel.id] ?? "手动录制")") }
                        else { Text(saved ? "上次录制 \(last)" : store.states[channel.id] ?? (store.permitted ? "等待检测" : "等待 Wi-Fi")) }
                    }.font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }.contentShape(Rectangle()).onTapGesture { if !saved { preview = channel } }
                    .accessibilityHint("轻点预览直播")
                Spacer()
                Button {
                    if saved { change(channel) } else if let job { job.stop() }
                    else if !reminded { first = channel } else { store.start(channel) }
                } label: {
                    Image(systemName: saved ? "plus" : job == nil ? "play.fill" : "stop.fill").frame(width: 44, height: 44).background((job == nil ? Color.indigo : .red).opacity(0.13), in: Circle()).foregroundStyle(job == nil ? Color.indigo : .red)
                }.accessibilityLabel(saved ? "加入监控" : job == nil ? "开始录制" : "停止录制")
            }
        }.padding(7).background(.regularMaterial, in: Capsule())
    }
    func add() {
        var input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if input.range(of: "^[a-zA-Z0-9_-]+$", options: .regularExpression) != nil { input = "https://stripchat.com/" + input }
        if input.hasPrefix("stripchat.com/") { input = "https://" + input }
        guard let url = URL(string: input), let host = url.host?.lowercased(), !url.lastPathComponent.isEmpty, url.user == nil, url.password == nil,
              ["rtmp", "rtmps"].contains(url.scheme ?? "") || (url.scheme == "https" && (host == "stripchat.com" || host.hasSuffix(".stripchat.com") || url.pathExtension.lowercased() == "m3u8")) else {
            store.warning = "请粘贴有效的主播主页、HTTPS m3u8 或 RTMP(S) 链接"; return
        }
        var item = Channel(name: host, url: url)
        if duocai || store.library.channels.first(where: { $0.id == updating })?.direct == true {
            guard item.direct, !url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else {
                store.warning = "请粘贴授权 RTMP 或 RTMPS 直链，不能使用网页链接"; return
            }
        }
        guard !item.expired else { store.warning = "地址已过期，请使用新的授权地址"; return }
        item.duocai = duocai
        if let updating {
            guard let index = store.library.channels.firstIndex(where: { $0.id == updating }), store.jobs[updating] == nil,
                  !store.library.channels.contains(where: { $0.id != updating && $0.key == item.key }) else {
                store.warning = "任务不存在、正在录制或该链接已添加"; return
            }
            let old = store.library.channels[index]
            item.id = old.id; item.name = old.name; item.saved = old.saved; item.duocai = old.duocai
            store.library.channels[index] = item; store.states[updating] = nil; store.online.remove(updating); store.save()
            self.updating = nil; address = ""; undo = nil; return
        }
        item.name = item.profile ? url.lastPathComponent : "\(host) · \(store.library.channels.count + 1)"
        if duocai { item.name = "多彩 · \(store.library.channels.count + 1)" }
        guard !store.library.channels.contains(where: { $0.key == item.key }) else { store.warning = "该来源已在列表中"; return }
        undo = nil; saved = false; address = ""; store.library.channels.append(item); store.save()
        Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
    }
    func rename(_ channel: Channel) {
        let value = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = store.library.channels.firstIndex(where: { $0.id == channel.id }), !value.isEmpty {
            store.library.channels[index].name = value; store.save()
        }
        editing = nil
    }
    func change(_ channel: Channel, delete: Bool = false) {
        guard store.jobs[channel.id] == nil, let index = store.library.channels.firstIndex(where: { $0.id == channel.id }) else { return }
        undo = channel; store.online.remove(channel.id)
        if delete { store.library.channels.remove(at: index) } else { store.library.channels[index].saved.toggle() }
        store.save()
    }
}

struct Stats: View {
    @Environment(Recorder.self) private var store
    var body: some View {
        let today = store.library.clips.filter { Calendar.current.isDateInToday($0.date) }.reduce(0.0) { $0 + $1.seconds }
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                Text("录制中").font(.caption).foregroundStyle(.secondary)
                Text("\(store.jobs.count)").font(.largeTitle.bold()); Spacer()
                if store.jobs.isEmpty { Text("暂无录制").foregroundStyle(.secondary) }
                ForEach(Array(store.jobs.values.sorted { $0.start < $1.start }.prefix(2)), id: \.channel.id) { job in
                    Text(job.channel.name).lineLimit(1).font(.caption.bold()); Text(job.seconds.clock).monospacedDigit().foregroundStyle(.indigo)
                }
                if store.jobs.count > 2 { Text("还有 \(store.jobs.count - 2) 个").font(.caption) }
            }.frame(maxWidth: .infinity, alignment: .leading).panel()
            VStack(spacing: 10) {
                metric("直播中", "\(store.online.count)")
                metric("今日时长", today.clock)
            }
        }.frame(minHeight: 176)
    }
    func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.caption).foregroundStyle(.secondary); Text(value).font(.title2.bold()).minimumScaleFactor(0.65).lineLimit(1)
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).panel()
    }
}
