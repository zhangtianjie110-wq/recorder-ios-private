import SwiftUI
import UIKit
import LocalAuthentication
import UserNotifications

extension Color {
    static let ocean = Color(red: 30/255, green: 64/255, blue: 175/255)
    static let oceanInk = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 133/255, green: 183/255, blue: 1, alpha: 1)
            : UIColor(Color.ocean)
    })
}
extension View {
    func panel(_ radius: CGFloat = 22) -> some View {
        padding(16).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: radius))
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
    @AppStorage("interval") private var interval = 30
    @AppStorage("auto") private var automatic = true
    @AppStorage("quality") private var quality = 0
    @AppStorage("cellular") private var cellular = false
    @State private var unlocked = false
    @State private var tab = 0
    @State private var section = 0
    @State private var showNotices = false
    @State private var playing: Clip?
    @State private var adding = false
    @State private var live: Channel?
    @State private var mini = false
    @State private var splash = true
    @AppStorage("mini") private var allowMini = true
    private struct MonitorKey: Equatable {
        let enabled: Bool
        let interval: Int
        let automatic: Bool
        let quality: Int
        let cellular: Bool
        let channels: [Channel]
    }
    private var monitorKey: MonitorKey {
        MonitorKey(enabled: phase == .active && (!face || unlocked) && store.permitted,
                   interval: interval, automatic: automatic, quality: quality, cellular: cellular,
                   channels: store.library.channels)
    }
    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("首页", systemImage: "house", value: 0) {
                Home(showNotices: $showNotices, adding: $adding) { live = $0; mini = false }
                    .tint(.ocean)
            }
            Tab("图库", systemImage: "photo", value: 1) { Gallery(playing: $playing) { tab = 0; adding = true }.tint(.ocean) }
            Tab("设置", systemImage: "gearshape", value: 2) { SettingsView(section: $section).tint(.ocean) }
        }
        .tint(.oceanInk)
        .overlay {
            if let live {
                LiveView(channel: live, mini: $mini, close: { self.live = nil }, play: { playing = $0; self.live = nil }).id(live.id)
            }
        }
        .onChange(of: allowMini) { if !allowMini && mini { live = nil } }
        .onChange(of: store.library.channels.first(where: { $0.id == live?.id })?.url) {
            if let live, !store.library.channels.contains(where: { $0.id == live.id && $0.url == live.url }) { self.live = nil }
        }
        .onChange(of: playing?.id) { if playing != nil { live = nil } }
        .sheet(isPresented: $showNotices) {
            Notices { item, galleryOnly in
                showNotices = false
                if let id = item.clip {
                    tab = 1; if !galleryOnly { playing = store.availableClip(id) }
                } else if let source = store.library.channels.first(where: { $0.id == item.channel }) { tab = 0; mini = false; live = source }
                else { tab = 2; section = 1 }
            }
        }
        .fullScreenCover(item: $playing) { clip in PlayerPage(clip: clip) }
    }
    var body: some View {
        tabs
        .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
        .overlay {
            if face && !unlocked {
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    Button("解锁随录", systemImage: "faceid") { authenticate() }.buttonStyle(.borderedProminent)
                }
            }
        }
        .overlay {
            if splash {
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    VStack(spacing: 14) {
                        Image("Brand").resizable().frame(width: 104, height: 104).clipShape(RoundedRectangle(cornerRadius: 24))
                        Text("随录").font(.largeTitle.bold())
                        Text("直播开播自动录制").foregroundStyle(.secondary)
                    }
                }.task { try? await Task.sleep(for: .milliseconds(550)); splash = false }
            }
        }
        .alert("随录", isPresented: Binding(get: { store.warning != nil && (!face || unlocked) }, set: { if !$0 { store.warning = nil } })) {
            Button("知道了") { store.warning = nil }
        } message: { Text(store.warning ?? "") }
        .onChange(of: phase, initial: true) { _, value in
            if !store.jobs.isEmpty { store.log(value == .active ? "前台" : value == .background ? "后台" : "暂时离开") }
            if value == .background { live = nil }; if value == .background && face { unlocked = false; showNotices = false; playing = nil }
            if value == .active { store.storage() }
        }
        .onChange(of: cellular) { store.enforceNetwork() }
        .onChange(of: face) { unlocked = false }
        .task(id: monitorKey) { await monitor() }
    }
    private func monitor() async {
        guard monitorKey.enabled else { return }
        while !Task.isCancelled {
            let started = ContinuousClock.now
            await store.check()
            let remaining = Duration.seconds(max(15, interval)) - started.duration(to: .now)
            do { try await Task.sleep(for: max(.seconds(2), remaining)) } catch { return }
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

struct EmptyState<Actions: View>: View {
    let icon: String
    let title: String
    let detail: String
    @ViewBuilder var actions: () -> Actions

    var body: some View {
        GeometryReader { bounds in
            ScrollView {
                VStack(spacing: 12) {
                    Image(systemName: icon)
                        .font(.system(size: 42, weight: .medium))
                        .foregroundStyle(Color.oceanInk)
                        .frame(width: 72, height: 72).panel(34)
                        .accessibilityHidden(true).padding(.bottom, 6)
                    Text(title).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    Text(detail).font(.subheadline).foregroundStyle(.secondary).lineSpacing(4)
                    actions().padding(.top, 10).buttonBorderShape(.capsule).controlSize(.large)
                }
                .multilineTextAlignment(.center).padding(.horizontal, 20).padding(.vertical, 20)
                .frame(maxWidth: .infinity, minHeight: max(0, bounds.size.height - 40))
            }.scrollBounceBehavior(.basedOnSize).scrollDismissesKeyboard(.immediately)
        }
    }
}

struct Home: View {
    @Environment(Recorder.self) private var store
    @Binding var showNotices: Bool
    @Binding var adding: Bool
    let preview: (Channel) -> Void
    @State private var query = ""
    @State private var filter = 0
    @State private var selected: Channel?
    @State private var editing: Channel?
    @State private var linkFirst = false
    @State private var deleting: Channel?
    @State private var archived = false
    @AppStorage("auto") private var automatic = true
    @Environment(\.scenePhase) private var phase
    private let titles = ["全部", "直播中", "录制中", "未开播"]
    private var matches: [Channel] {
        store.library.channels.filter { $0.saved == archived && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.handle.localizedCaseInsensitiveContains(query)) }.sorted { $0.pinned == true && $1.pinned != true }
    }
    func accepts(_ channel: Channel, _ index: Int) -> Bool {
        let busy = store.jobs[channel.id] != nil
        let online = store.online.contains(channel.id) || busy
        switch index {
        case 1: return online
        case 2: return busy
        case 3: return !online && !channel.direct
        default: return true
        }
    }
    var body: some View {
        let list = matches
        let visible = filter == 0 ? list : list.filter { accepts($0, filter) }
        VStack(spacing: 16) {
            HStack {
                Text(archived ? "已保存" : "主播").font(.largeTitle.bold()); Spacer()
                if store.library.channels.contains(where: \.saved) {
                    Button(archived ? "返回" : "已保存") { archived.toggle(); filter = 0 }
                }
                Button { adding = true } label: { Image(systemName: "plus").font(.title3.bold()).frame(width: 44,height: 44).background(Color.ocean,in: Circle()).foregroundStyle(.white) }.accessibilityLabel("添加主播")
                Button { showNotices = true } label: {
                    Image(systemName: "bell").frame(width: 44,height: 44).background(.regularMaterial,in: Circle()).overlay(alignment: .topTrailing) {
                        let count = store.library.notices.filter(\.unread).count
                        if count > 0 { Text("\(count)").font(.caption2.bold()).padding(4).foregroundStyle(.white).background(.red,in: Circle()) }
                    }
                }.tint(.oceanInk).accessibilityLabel("通知")
            }
            if !store.permitted { Label(store.connected ? "等待 Wi-Fi 连接" : "网络已断开，恢复后自动重连", systemImage:"wifi.slash").font(.footnote).foregroundStyle(.orange).frame(maxWidth:.infinity).padding(10).background(.orange.opacity(0.1),in: Capsule()) }
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("搜索主播", text: $query).autocorrectionDisabled().textInputAutocapitalization(.never)
                if !query.isEmpty { Button("清除", systemImage: "xmark.circle.fill") { query = "" }.labelStyle(.iconOnly) }
            }.padding(13).background(.regularMaterial, in: Capsule())
            if store.library.channels.contains(where: { $0.saved == archived }) {
                ScrollView(.horizontal, showsIndicators:false) {
                    HStack { ForEach(titles.indices,id:\.self) { index in
                        let count = index == 0 ? list.count : list.reduce(0) { $0 + (accepts($1, index) ? 1 : 0) }
                        FilterChip(text:"\(titles[index]) \(count)", active:filter == index) { filter = index }
                    } }
                }
            }
            if visible.isEmpty {
                emptyHome(noMatches: list.isEmpty)
            } else {
                ScrollView {
                    LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:10),count:3),spacing:16) {
                        ForEach(visible) { channel in
                            VStack(alignment:.leading,spacing:6) {
                                Poster(channel:channel).aspectRatio(0.73,contentMode:.fit)
                                HStack(spacing:3) { if channel.pinned == true { Image(systemName:"pin.fill").foregroundStyle(Color.oceanInk) }; Text(channel.name).lineLimit(1) }.font(.caption.bold())
                            }.opacity(store.permitted ? 1 : 0.5).contentShape(Rectangle())
                            .onLongPressGesture { UIImpactFeedbackGenerator(style:.light).impactOccurred();selected = channel }
                            .onTapGesture {
                                if archived { update(channel) { $0.saved = false };archived = false }
                                else if channel.direct || accepts(channel,1) { preview(channel) }
                                else if store.states[channel.id] == "未开播" {store.warning = store.defaults.bool(forKey:"auto") ? "开播后会自动录制" : "主播暂未开播"}
                                else { store.warning = store.states[channel.id] ?? "等待开播检测" }
                            }
                        }
                    }
                }.scrollDismissesKeyboard(.immediately)
            }
        }.padding(.horizontal,20).padding(.top,12).backdrop()
        .sheet(isPresented:$adding) { ChannelForm(existing:nil, seed:query, linkFirst:true, done:{query = "";filter = 0;archived = false}, remove:{}).presentationDetents([.medium,.large]) }
        .overlay {
            if let selected { menu(selected) }
            if let editing { ModalCard(close:{self.editing = nil}) { ChannelForm(existing:editing,seed:"",linkFirst:linkFirst,done:{self.editing = nil},remove:{deleting = editing}) } }
        }
        .alert("删除主播？已保存的录像不会删除。",isPresented:Binding(get:{deleting != nil},set:{if !$0 {deleting = nil}})) {
            Button("删除",role:.destructive) {
                if let deleting, store.jobs[deleting.id] == nil { store.library.channels.removeAll { $0.id == deleting.id };store.online.remove(deleting.id);store.save();editing = nil;selected = nil }
            }
            Button("取消",role:.cancel) {}
        }
        .onChange(of:phase) { if phase == .background { adding = false;editing = nil;selected = nil;deleting = nil } }
    }
    @ViewBuilder private func emptyHome(noMatches: Bool) -> some View {
        if !noMatches {
            let recording = filter == 2
            EmptyState(icon: recording ? "moon" : "person.2",
                       title: recording ? "现在没有在录制" : "暂无符合条件的主播",
                       detail: recording && automatic ? "主播开播后会自动开始录制，\n这里会显示录制中的主播。" : "试试其他筛选条件。") {
                Button("查看全部主播") { filter = 0; query = "" }.buttonStyle(.bordered)
            }
        } else if !query.isEmpty {
            EmptyState(icon: "magnifyingglass", title: "没有找到“\(query)”", detail: "换个名字或用户名再试试。") {
                Button("添加这个主播") { adding = true }.buttonStyle(.bordered)
            }
        } else {
            EmptyState(icon: "person.2", title: "还没有主播",
                       detail: automatic ? "点下面的按钮粘贴主播链接，\n开播后会自动开始录制。" : "点下面的按钮粘贴主播链接，\n开播后可手动开始录制。") {
                Button("添加主播", systemImage: "plus") { adding = true }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("emptyAdd")
            }
        }
    }

    func update(_ channel:Channel, change:(inout Channel)->Void) {
        if let index = store.library.channels.firstIndex(where:{$0.id == channel.id}) {change(&store.library.channels[index]);store.save()}
    }
    func menu(_ channel: Channel) -> some View {
        let total = store.library.clips.filter { $0.source == channel.id && Calendar.current.isDateInToday($0.date) }.reduce(Int64(0)) {$0 + $1.bytes}
        return ModalCard(close:{selected = nil}) {
            Poster(channel:channel).frame(height:190).overlay(alignment:.bottomLeading){Text(channel.name).bold().padding()}
            HStack {Text(channel.handle);Spacer();Text("今日已录 \(sizeText(total))")}.font(.caption).foregroundStyle(.secondary)
            HStack {
                action("编辑","pencil") {linkFirst = false;editing = channel;selected = nil}
                action("改链接","link") {linkFirst = true;editing = channel;selected = nil}
                action(channel.pinned == true ? "取消置顶" : "置顶","pin") {update(channel){$0.pinned = $0.pinned != true};selected = nil}
                action("删除","trash"){deleting = channel}.foregroundStyle(.red).disabled(store.jobs[channel.id] != nil)
            }
        }
    }
    func action(_ title:String,_ icon:String,run:@escaping ()->Void)->some View {
        Button(action:run){VStack { Image(systemName:icon);Text(title).font(.caption.bold()) }.frame(maxWidth:.infinity).padding(.vertical,12).background(.secondary.opacity(0.1),in:RoundedRectangle(cornerRadius:14))}.buttonStyle(.plain)
    }
}
