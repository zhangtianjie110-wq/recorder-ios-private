import SwiftUI
import UIKit
import LocalAuthentication
import SafariServices

struct OfficialPreview: UIViewControllerRepresentable {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    @MainActor final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        let dismiss: DismissAction
        init(dismiss: DismissAction) { self.dismiss = dismiss }
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { dismiss() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(dismiss: dismiss) }
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let browser = SFSafariViewController(url: url)
        browser.delegate = context.coordinator
        return browser
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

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
        background {
            ZStack {
                Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.04, green: 0.06, blue: 0.12, alpha: 1) : UIColor(red: 0.976, green: 0.982, blue: 0.995, alpha: 1) })
                RadialGradient(colors: [.gray.opacity(0.18), .clear], center: .topLeading, startRadius: 0, endRadius: 310)
                RadialGradient(colors: [.blue.opacity(0.13), .clear], center: UnitPoint(x: 0.9, y: 0.68), startRadius: 0, endRadius: 260)
            }.ignoresSafeArea()
        }
    }
}

@main struct RecorderApp: App {
    @State private var store = Recorder()
    var body: some Scene { WindowGroup { Root().environment(store) } }
}

private struct LaunchBrand: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let dark = scheme == .dark
        ZStack {
            (dark ? Color(red: 11/255, green: 16/255, blue: 32/255) : Color(red: 251/255, green: 252/255, blue: 254/255))
            RadialGradient(colors: [Color(red: 253/255, green: 230/255, blue: 138/255).opacity(dark ? 0.15 : 0.35), .clear], center: UnitPoint(x: 0.16, y: 0.08), startRadius: 24, endRadius: 255)
            RadialGradient(colors: [Color(red: 249/255, green: 115/255, blue: 22/255).opacity(dark ? 0.18 : 0.25), .clear], center: UnitPoint(x: 0.85, y: 0.69), startRadius: 20, endRadius: 260)
            VStack(spacing: 18) {
                Image("Brand").resizable().frame(width: 112, height: 112).clipShape(RoundedRectangle(cornerRadius: 25))
                    .shadow(color: .black.opacity(0.22), radius: 15, y: 6).accessibilityHidden(true)
                Text("时针").font(.system(size: 30, weight: .bold)).tracking(3.6)
            }
        }.ignoresSafeArea().overlay(alignment: .bottom) {
            Text("准点不错过").font(.footnote).tracking(2.6).foregroundStyle(.secondary).padding(.bottom, 26)
        }
    }
}

struct Root: View {
    @Environment(Recorder.self) private var store
    @Environment(\.scenePhase) private var phase
    @AppStorage("appearance") private var appearance = 0
    @AppStorage("face") private var face = false
    @AppStorage("interval") private var interval = 30
    @AppStorage("auto") private var automatic = true
    @AppStorage("concurrent") private var concurrentLimit = 2
    @AppStorage("cellular") private var cellular = false
    @State private var unlocked = false
    @State private var tab = 0
    @State private var showNotices = false
    @State private var playing: Clip?
    @State private var adding = false
    @State private var live: Channel?
    @State private var mini = false
    @State private var splash = true
    @AppStorage("mini") private var allowMini = true
    private struct MonitorKey: Equatable {
        let refreshID: UUID
        let enabled: Bool
        let interval: Int
        let automatic: Bool
        let concurrentLimit: Int
        let cellular: Bool
        let channels: [Channel]
    }
    private var monitorKey: MonitorKey {
        MonitorKey(refreshID: store.refreshID, enabled: phase == .active && (!face || unlocked) && store.permitted,
                   interval: interval, automatic: automatic, concurrentLimit: concurrentLimit, cellular: cellular,
                   channels: store.library.channels)
    }
    private var tabs: some View {
        TabView(selection: $tab) {
            Tab("首页", systemImage: "house", value: 0) {
                Home(showNotices: $showNotices, adding: $adding) { live = $0; mini = false }
                    .tint(.ocean)
            }
            Tab("图库", systemImage: "photo", value: 1) { Gallery(playing: $playing) { tab = 0; adding = true }.tint(.ocean) }
            Tab("设置", systemImage: "gearshape", value: 2) { SettingsView().tint(.ocean) }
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
        .fullScreenCover(isPresented: $showNotices) { Notices().privacyShield() }
        .fullScreenCover(item: $playing) { clip in PlayerPage(clip: clip).privacyShield() }
    }
    var body: some View {
        tabs
        .preferredColorScheme(appearance == 0 ? nil : appearance == 1 ? .light : .dark)
        .overlay {
            if face && !unlocked {
                ZStack {
                    Color(.systemBackground).ignoresSafeArea()
                    Button("解锁时针", systemImage: "faceid") { authenticate() }.buttonStyle(.borderedProminent)
                }
            }
        }
        .overlay {
            if splash {
                LaunchBrand()
                .task { try? await Task.sleep(for: .milliseconds(550)); splash = false }
            }
        }
        .privacyShield()
        .alert("时针", isPresented: Binding(get: { store.warning != nil && (!face || unlocked) }, set: { if !$0 { store.warning = nil } })) {
            Button("知道了") { store.warning = nil }
        } message: { Text(store.warning ?? "") }
        .onChange(of: phase, initial: true) { _, value in
            if !store.jobs.isEmpty { store.log(value == .active ? "前台" : value == .background ? "后台" : "暂时离开") }
            if value == .background {
                live = nil
                store.prepareToSuspend()
                if face { unlocked = false; showNotices = false; playing = nil }
            }
            if value == .active { store.resumeForeground(); store.storage() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            store.updateResources(memoryWarning: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            store.updateResources()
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
            let remaining = Duration.seconds(min(300, max(15, interval))) - started.duration(to: .now)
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
    @State private var feedback: String?
    @State private var issue: (channel: Channel, message: String)?
    @State private var webPreview: Channel?
    @State private var qualityPreview: Channel?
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
        let status = store.status(channel.id)
        switch index {
        case 1: return status.isLive || busy
        case 2: return busy && store.jobs[channel.id]?.roomPause == nil
        case 3: return !busy && !channel.direct && status == .offline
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
                            .anchorPreference(key: PosterBounds.self, value: .bounds) { [channel.id: $0] }
                            .gesture(LongPressGesture(minimumDuration: 0.5).exclusively(before: TapGesture()).onEnded { gesture in
                                if case .first = gesture { UIImpactFeedbackGenerator(style:.light).impactOccurred(); selected = channel; return }
                                if archived { update(channel) { $0.saved = false };archived = false }
                                else if channel.missingAddress { editing = channel }
                                else if case .restricted(let kind) = store.jobs[channel.id]?.roomPause?.status ?? store.status(channel.id) {
                                    let waiting = store.canAutoRecord(channel.id)
                                    feedback = kind.displayName + (waiting ? "，恢复免费公开且有可用直播源后自动录制" : "，当前不录制")
                                }
                                else if channel.direct || store.jobs[channel.id] != nil || store.status(channel.id) == .live || store.status(channel.id) == .advertOnly || store.status(channel.id) == .waitingForStream { preview(channel) }
                                else if store.status(channel.id).offersWebPreview {
                                    if store.permitted, ProfileSnapshot.previewURL(for: channel.url) != nil { webPreview = channel }
                                    else { feedback = store.permitted ? "正在等待直播源" : "等待可用网络" }
                                }
                                else if let reason = store.status(channel.id).issue { issue = (channel, reason) }
                                else if store.status(channel.id) == .offline { feedback = automatic ? "开播后会自动录制" : "主播暂未开播" }
                                else { feedback = store.permitted ? "正在确认直播状态" : "等待可用网络" }
                            })
                            .accessibilityElement(children: .combine).accessibilityAddTraits(.isButton)
                            .accessibilityAction(named: "主播操作") { selected = channel }
                        }
                    }
                }.scrollDismissesKeyboard(.immediately)
            }
        }.padding(.horizontal,20).padding(.top,12).backdrop()
        .sheet(isPresented:$adding) { ChannelForm(existing:nil, seed:query, done:{query = "";filter = 0;archived = false}).presentationDetents([.medium,.large]).privacyShield() }
        .overlayPreferenceValue(PosterBounds.self) { bounds in
            if let selected, let anchor = bounds[selected.id] {
                GeometryReader { proxy in menu(selected, rect: proxy[anchor], size: proxy.size) }
            }
        }
        .overlay {
            if let editing { ModalCard(close:{self.editing = nil}) { ChannelForm(existing:editing,seed:"",cancel:{self.editing = nil},done:{self.editing = nil; feedback = "已保存"}) } }
        }
        .overlay(alignment: .top) {
            if let feedback {
                Text(feedback).font(.subheadline.bold()).padding(12).background(.regularMaterial, in: Capsule()).padding(.top, 48).allowsHitTesting(false)
                    .task(id: feedback) { do { try await Task.sleep(for: .seconds(1.6)); self.feedback = nil } catch {} }
            }
        }
        .fullScreenCover(item: $webPreview) { channel in
            if let url = ProfileSnapshot.previewURL(for: channel.url) {
                OfficialPreview(url: url).ignoresSafeArea().privacyShield()
            }
        }
        .onChange(of: webPreview) { previous, current in
            if let previous, current == nil, phase == .active { store.retry(previous.id) }
        }
        .fullScreenCover(item: $qualityPreview) { channel in
            if let url = ProfileSnapshot.previewURL(for: channel.url) {
                WebQualityPreview(url: url, channel: channel).privacyShield()
            }
        }
        .onChange(of: store.permitted) { if !store.permitted { webPreview = nil; qualityPreview = nil } }
        .alert("检测提示", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } }), presenting: issue) { detail in
            if ProfileSnapshot.previewURL(for: detail.channel.url) != nil {
                Button("官方网页预览") { webPreview = detail.channel }.disabled(!store.permitted)
            }
            Button("重新检测") { store.retry(detail.channel.id) }.disabled(!store.permitted)
            Button("编辑") { editing = detail.channel }
            Button("取消", role: .cancel) {}
        } message: { detail in Text(detail.message) }
        .alert("删除主播？已保存的录像不会删除。",isPresented:Binding(get:{deleting != nil},set:{if !$0 {deleting = nil}})) {
            Button("删除",role:.destructive) {
                if let deleting, store.jobs[deleting.id] == nil { store.library.channels.removeAll { $0.id == deleting.id };store.resetStatus(deleting.id);store.save();editing = nil;selected = nil }
            }
            Button("取消",role:.cancel) {}
        }
        .onChange(of:phase) { if phase == .background { qualityPreview = nil;webPreview = nil;adding = false;editing = nil;selected = nil;deleting = nil } }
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
    func menu(_ channel: Channel, rect: CGRect, size: CGSize) -> some View {
        let width = min(292, size.width - 16)
        let center = min(size.width - width / 2 - 8, max(width / 2 + 8, rect.midX))
        let above = rect.minY > 76
        let busy = store.jobs[channel.id] != nil
        return ZStack {
            Rectangle().fill(.ultraThinMaterial).overlay(.black.opacity(0.24)).ignoresSafeArea().onTapGesture { selected = nil }
            VStack(alignment: .leading, spacing: 6) {
                Poster(channel: channel).aspectRatio(0.73, contentMode: .fit)
                Text(channel.name).font(.caption.bold()).lineLimit(1)
            }.frame(width: rect.width, height: rect.height).scaleEffect(1.06).shadow(radius: 12)
                .position(x: rect.midX, y: rect.midY).allowsHitTesting(false)
            HStack(spacing: 0) {
                if ProfileSnapshot.previewURL(for: channel.url) != nil {
                    Button("画质", systemImage: "video") { qualityPreview = channel; selected = nil }
                        .disabled(!store.permitted)
                    Divider().frame(height: 18)
                }
                Button("编辑", systemImage: "pencil") { editing = channel; selected = nil }.disabled(busy)
                Divider().frame(height: 18)
                Button(channel.pinned == true ? "取消置顶" : "置顶", systemImage: "pin.fill") {
                    update(channel) { $0.pinned = $0.pinned != true }; selected = nil
                }
                Divider().frame(height: 18)
                Button("删除", systemImage: "trash", role: .destructive) { deleting = channel }.disabled(busy).tint(.red)
            }.labelStyle(PosterActionLabelStyle()).font(.subheadline.bold()).buttonStyle(.borderless)
                .frame(width: width, height: 50).background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.16), radius: 14, y: 6)
                .position(x: center, y: above ? rect.minY - 46 : rect.maxY + 46)
        }.accessibilityAction(.escape) { selected = nil }
    }
}

private struct PosterActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                configuration.icon
                configuration.title
            }.fixedSize()
            configuration.title.minimumScaleFactor(0.65)
        }
        .lineLimit(1)
        .padding(.horizontal, 4)
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
    }
}

private struct PosterBounds: PreferenceKey {
    static let defaultValue: [UUID: Anchor<CGRect>] = [:]
    static func reduce(value: inout [UUID: Anchor<CGRect>], nextValue: () -> [UUID: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct PrivacyShield: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.overlay {
            if phase != .active {
                Color(.systemBackground).ignoresSafeArea().overlay { Image(systemName: "lock.fill").font(.largeTitle).foregroundStyle(.secondary) }
            }
        }
    }
}

extension View {
    func privacyShield() -> some View { modifier(PrivacyShield()) }
}
