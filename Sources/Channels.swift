import SwiftUI
import AVFoundation
import UserNotifications

extension Channel {
    var handle: String { profile ? "@" + url.lastPathComponent : direct ? directLabel : "HLS" }
}

struct FilterChip: View {
    let text: String
    let active: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(text).font(.subheadline.bold()).padding(.horizontal,13).padding(.vertical,10)
                .foregroundStyle(active ? Color.white : Color.primary)
                .background(active ? Color.ocean : Color(.secondarySystemGroupedBackground),in: Capsule())
        }
    }
}

struct ModalCard<Content: View>: View {
    let close: () -> Void
    @ViewBuilder var content: () -> Content
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial).overlay(.black.opacity(0.25)).ignoresSafeArea().onTapGesture(perform:close)
            VStack(spacing:14,content:content).padding(16).background(Color(.systemBackground),in:RoundedRectangle(cornerRadius:30)).shadow(radius:28).padding(20)
        }
    }
}

struct Poster: View {
    @Environment(Recorder.self) private var store
    let channel: Channel
    @State private var image: CGImage?
    var body: some View {
        let job = store.jobs[channel.id]
        let live = store.online.contains(channel.id)
        let clip = job?.currentClip ?? store.library.clips.first { $0.source == channel.id }
        Color.secondary.opacity(0.11).overlay {
            if let image, live || job != nil { Image(decorative:image,scale:1).resizable().scaledToFill() }
            else { Text(String(channel.name.prefix(1)).uppercased()).font(.title2.bold()).foregroundStyle(Color.ocean).padding(14).background(.blue.opacity(0.11),in:RoundedRectangle(cornerRadius:15)) }
        }.overlay(alignment:.topLeading) {
            if let job { Text(job.seconds > 0 ? "🔴 " + job.seconds.clock : job.status).font(.caption2.bold()).padding(5).foregroundStyle(.white).background(.black.opacity(0.6),in:Capsule()).padding(6) }
            else if live { Text("LIVE").font(.caption2.bold()).padding(5).foregroundStyle(.white).background(.red,in:Capsule()).padding(6) }
        }.clipShape(RoundedRectangle(cornerRadius:18))
        .task(id:"\(clip?.id.uuidString ?? "")-\(live)") {
            image = nil
            guard let clip, live || job != nil else { return }
            repeat {
                let generator = AVAssetImageGenerator(asset:AVURLAsset(url:clip.url))
                generator.maximumSize = CGSize(width:400,height:400)
                generator.appliesPreferredTrackTransform = true
                if let frame = try? await generator.image(at:.zero), !Task.isCancelled { image = frame.image; return }
                if job == nil { return }
                try? await Task.sleep(for:.seconds(5))
            } while !Task.isCancelled
        }
    }
}

struct ChannelForm: View {
    @Environment(Recorder.self) private var store
    @Environment(\.dismiss) private var dismiss
    let existing: Channel?
    let seed: String
    let linkFirst: Bool
    let done: () -> Void
    let remove: () -> Void
    @State private var name = ""
    @State private var address = ""
    @State private var notify = true
    @State private var page = 0
    @State private var error = ""
    @State private var shake = 0
    @FocusState private var focus: Int?
    var body: some View {
        VStack(spacing:14) {
            HStack {Text(existing == nil ? "添加主播" : "编辑配置").font(.headline);Spacer();Button("关闭",systemImage:"xmark.circle.fill"){if existing == nil {dismiss()} else {done()}}.labelStyle(.iconOnly) }
            if existing != nil { Picker("配置",selection:$page){Text("基本").tag(0);Text("通知").tag(1)}.pickerStyle(.segmented) }
            if page == 0 {
                if let existing, focus == nil { Poster(channel:existing).frame(height:112) }
                TextField(existing == nil ? "名称（选填）" : "名称",text:$name).focused($focus,equals:0).textFieldStyle(.roundedBorder)
                TextField("直播链接或 RTMP(S) 地址",text:$address).focused($focus,equals:1).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).textFieldStyle(.roundedBorder).onSubmit(save)
            } else {Toggle("开播提醒",isOn:$notify)}
            if !error.isEmpty {Text(error).font(.footnote).foregroundStyle(.red)}
            HStack {
                if let existing { Button("删除主播",role:.destructive,action:remove).disabled(store.jobs[existing.id] != nil) }
                Spacer();Button(existing == nil ? "添加" : "保存",action:save).buttonStyle(.borderedProminent)
            }
        }.padding(existing == nil ? 20 : 0).onAppear {
            name = existing?.name ?? "";address = existing.map { $0.missingAddress ? "" : $0.url.absoluteString } ?? seed
            notify = existing?.notifyOnLive ?? true;focus = linkFirst ? 1 : 0
        }.keyframeAnimator(initialValue: CGFloat.zero, trigger: shake) { view, offset in
            view.offset(x: offset)
        } keyframes: { _ in
            LinearKeyframe(-7.0,duration:0.06);LinearKeyframe(7.0,duration:0.1);LinearKeyframe(0.0,duration:0.06)
        }
    }
    func reject(_ message:String) {error = message;shake += 1;page = 0}
    func save() {
        guard !store.locked else {return reject("目录不可写")}
        var input = address.trimmingCharacters(in:.whitespacesAndNewlines)
        let title = name.trimmingCharacters(in:.whitespacesAndNewlines)
        if existing != nil && title.isEmpty {return reject("名称不能为空")}
        if input.range(of:"^[a-zA-Z0-9_-]+$",options:.regularExpression) != nil {input = "https://stripchat.com/" + input}
        if input.hasPrefix("stripchat.com/") {input = "https://" + input}
        guard let url = URL(string:input), let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil,
              !url.path.trimmingCharacters(in:CharacterSet(charactersIn:"/")).isEmpty,
              ["rtmp","rtmps"].contains(url.scheme ?? "") || (url.scheme == "https" && (host == "stripchat.com" || host.hasSuffix(".stripchat.com") || url.pathExtension.lowercased() == "m3u8")) else {return reject("请输入有效的授权直播链接")}
        var item = existing ?? Channel(name:"",url:url)
        item.url = url;item.duocai = item.direct;item.notifyOnLive = notify
        item.name = title.isEmpty ? (item.profile ? url.lastPathComponent : (item.direct ? "多彩" : host) + " · \(store.library.channels.count+1)") : title
        guard !item.expired, !item.missingAddress else {return reject("请更新授权地址")}
        guard !store.library.channels.contains(where:{$0.id != item.id && $0.key == item.key}) else {return reject("该主播已添加")}
        if let existing {
            guard store.jobs[item.id] == nil, let index = store.library.channels.firstIndex(where:{$0.id == item.id}) else {return reject("请先停止录制再编辑")}
            store.library.channels[index] = item
            if existing.url != url {store.states[item.id] = nil;store.online.remove(item.id)}
        } else {store.library.channels.append(item)}
        store.save();guard !store.locked else {return reject("保存失败，请检查存储权限")}
        if existing == nil {dismiss();Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options:[.alert,.sound]) }}
        done()
    }
}
