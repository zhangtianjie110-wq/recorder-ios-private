import SwiftUI
import AVFoundation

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
        let status = job?.roomPause?.status ?? store.status(channel.id)
        let live = status == .live
        let clip = job?.currentClip ?? store.library.clips.first { $0.source == channel.id }
        LinearGradient(colors: [Color.gray.opacity(0.16), Color.blue.opacity(0.12), Color.mint.opacity(0.16)], startPoint: .topLeading, endPoint: .bottomTrailing).overlay {
            if let image, live || job != nil { Image(decorative:image,scale:1).resizable().scaledToFill() }
            else {
                VStack(spacing: 9) {
                    Text(String(channel.name.prefix(1)).uppercased()).font(.title2.bold()).foregroundStyle(Color.oceanInk).frame(width: 48, height: 48).background(.regularMaterial,in:RoundedRectangle(cornerRadius:15))
                    if status == .offline && job == nil { Text("未开播").font(.caption2).foregroundStyle(.secondary) }
                }
            }
        }.overlay(alignment:.topLeading) {
            if case .restricted(let kind) = status, !channel.saved {
                Label(kind.displayName, systemImage: "lock.fill")
                    .font(.caption2.bold()).lineLimit(1).minimumScaleFactor(0.8)
                    .foregroundStyle(.black).padding(.horizontal, 8).padding(.vertical, 5)
                    .background(Color.orange, in: Capsule()).padding(6)
            } else if let job {
                HStack(spacing: 4) {
                    Circle().fill(.red).frame(width: 6, height: 6)
                    Text(job.seconds > 0 ? job.seconds.clock : job.status).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
                }.font(.caption2.bold()).padding(5).foregroundStyle(.white).background(.black.opacity(0.6),in:Capsule()).padding(6)
            }
            else if live { Text("LIVE").font(.caption2.bold()).padding(5).foregroundStyle(.white).background(.red,in:Capsule()).padding(6) }
            else if status != .offline && !channel.saved && (!channel.direct || channel.missingAddress) {
                Text(status.badge).font(.caption2.bold()).padding(6)
                    .background(.regularMaterial, in: Capsule()).padding(6)
            }
        }.clipShape(RoundedRectangle(cornerRadius:18))
        .task(id:"\(clip?.id.uuidString ?? "")-\(live)-\(store.conserveResources)") {
            image = nil
            guard !store.conserveResources, let clip, live || job != nil else { return }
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
    var cancel: (() -> Void)? = nil
    let done: () -> Void
    @State private var name = ""
    @State private var address = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var error = ""
    @State private var shake = 0
    @FocusState private var focus: Int?
    var body: some View {
        VStack(spacing:14) {
            HStack {
                Text(existing == nil ? "添加主播" : "编辑主播").font(.title3.bold()); Spacer()
                Button("关闭", systemImage: "xmark.circle.fill") {
                    if let cancel { cancel() } else { dismiss() }
                }.labelStyle(.iconOnly).tint(.secondary).frame(width: 44, height: 44)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("名称").font(.caption.bold()).foregroundStyle(.secondary)
                TextField(existing == nil ? "名称（选填）" : "名称",text:$name).focused($focus,equals:0).submitLabel(.next).onSubmit { focus = 1 }
                    .padding(12).background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
                Text("直播链接").font(.caption.bold()).foregroundStyle(.secondary)
                TextField("主播名、主页或直播地址",text:$address).focused($focus,equals:1).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).onSubmit(save)
                    .privacySensitive().padding(12).background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 14))
            }
            if !error.isEmpty {Text(error).font(.footnote).foregroundStyle(.red)}
            Button(action: save) { Text(existing == nil ? "添加" : "保存").bold().frame(maxWidth: .infinity) }.controlSize(.large).buttonStyle(.borderedProminent).tint(.ocean)
        }.padding(existing == nil ? 20 : 0).onAppear {
            name = existing?.name ?? "";address = existing.map { $0.missingAddress ? "" : $0.url.absoluteString } ?? seed
            focus = existing == nil || existing?.missingAddress == true ? 1 : 0
        }.keyframeAnimator(initialValue: CGFloat.zero, trigger: shake) { view, offset in
            view.offset(x: offset)
        } keyframes: { _ in
            LinearKeyframe(-7.0,duration:0.06);LinearKeyframe(7.0,duration:0.1);LinearKeyframe(0.0,duration:0.06)
        }
    }
    func reject(_ message:String) {error = message;if !reduceMotion { shake += 1 }}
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
        item.url = url;item.duocai = item.direct
        item.name = title.isEmpty ? (item.profile ? url.lastPathComponent : (item.direct ? "多彩" : host) + " · \(store.library.channels.count+1)") : title
        guard !item.expired, !item.missingAddress else {return reject("请更新授权地址")}
        guard !store.library.channels.contains(where:{$0.id != item.id && $0.key == item.key}) else {return reject("该主播已添加")}
        if let existing {
            guard store.jobs[item.id] == nil, let index = store.library.channels.firstIndex(where:{$0.id == item.id}) else {return reject("请先停止录制再编辑")}
            store.library.channels[index] = item
            if existing.url != url { store.resetStatus(item.id) }
        } else {store.library.channels.append(item)}
        store.save();guard !store.locked else {return reject("保存失败，请检查存储权限")}
        if existing == nil { dismiss() }
        done()
    }
}
