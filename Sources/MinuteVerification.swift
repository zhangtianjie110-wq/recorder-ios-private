import SwiftUI

struct MinuteVerification: View {
    let channel: Channel
    let room: URL
    @Binding var playback: String
    @Environment(Recorder.self) private var store
    @State private var address = ""
    @State private var authorized = false
    @State private var running = false
    @State private var report = ""
    @State private var stage = 1

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !running {
                SecureField("可选：授权主列表，留空自动匹配", text: $address)
                    .textFieldStyle(.roundedBorder).keyboardType(.URL).textInputAutocapitalization(.never)
                Toggle("已获准录制本场及使用对应直播源", isOn: $authorized)
            }
            HStack {
                Button(running ? "停止验证" : "验证并录制 60 秒") {
                    if running { report += "\n已手动停止" }
                    running.toggle()
                }.disabled(!running && store.verifyingMinute)
                Spacer()
                if !report.isEmpty { ShareLink(item: report) { Text("分享诊断") } }
            }
            if !report.isEmpty {
                ScrollView { Text(report).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 114)
            }
        }.font(.footnote).padding(.horizontal)
        .task(id: running) { if running { await verify() } }
    }

    private func step(_ number: Int, _ text: String) {
        stage = number
        report += (report.isEmpty ? "" : "\n") + "\(number) · \(text)"
    }

    private func checkRoom(_ reader: StreamReader) async throws {
        switch await reader.verificationStatus(room) {
        case .live: return
        case .offline: throw StreamIssue("已离线")
        case .restricted: throw StreamIssue("房间受限")
        case .verificationRequired: throw StreamIssue("需要平台验证")
        case .failed: throw StreamIssue("无法核对目标主播，已停止")
        default: throw StreamIssue("无法确认公开状态")
        }
    }

    private func verify() async {
        report = ""
        defer { running = false; authorized = false; address = "" }
        guard store.jobs.isEmpty, !store.verifyingMinute, !store.locked, store.permitted else {
            report = "未启动：请先停止其他录制并检查网络及存储"; return
        }
        store.verifyingMinute = true
        store.updateIdleTimer()
        defer { store.verifyingMinute = false; store.updateIdleTimer() }
        let reader = store.streamReader()
        do {
            step(1, "直播状态")
            try await checkRoom(reader)
            report += "：公开"
            step(2, playback)
            guard playback.hasPrefix("当前播放 ") else { throw StreamIssue("未确认网页播放，已停止") }
            let size = String(playback.dropFirst("当前播放 ".count))
            step(3, "授权输入")
            guard authorized else { throw StreamIssue("未确认本场录制授权") }
            let raw = address.trimmingCharacters(in: .whitespacesAndNewlines)
            address = ""
            let source: URL
            if raw.isEmpty {
                report += "：自动匹配公开列表"
                source = try await reader.verificationSource(for: room)
            } else {
                guard let supplied = URL(string: raw), supplied.scheme == "https", supplied.host?.isEmpty == false,
                      supplied.user == nil, supplied.password == nil, supplied.fragment == nil,
                      ProfileSnapshot.previewURL(for: supplied) != room else { throw StreamIssue("请输入授权 HTTPS 主列表，不能使用主播主页") }
                source = supplied
                report += "：手动指定"
            }
            try Task.checkCancellation()
            let top = try await reader.verificationVariant(source)
            let target = "\(top.width) × \(top.height)"
            step(4, "最高档 \(target) · \(top.frameRate > 0 ? String(top.frameRate) : "未标注") fps")
            let input = await Task.detached { capture_quality(top.url.absoluteString) }.value
            try Task.checkCancellation()
            guard input.known_promo == 0 else { throw StreamIssue("已匹配宣传片") }
            report += String(format: "，实测 %d × %d · %.2f fps", input.width, input.height, input.fps)
            guard size == target, playback == "当前播放 " + size, Int(input.width) == top.width,
                  Int(input.height) == top.height, input.fps > 0,
                  top.frameRate == 0 || abs(input.fps - top.frameRate) < 0.15 else {
                throw StreamIssue("网页、最高档或实际媒体不一致，未降档")
            }
            try await checkRoom(reader)
            try Task.checkCancellation()
            guard playback == "当前播放 " + size else { throw StreamIssue("网页播放状态或画质已变化") }
            store.storage()
            guard store.permitted, !store.locked, store.available > store.spaceReserve + 500_000_000,
                  let engine = Bridge() else { throw StreamIssue("网络、空间或引擎不可用") }
            step(5, "原码录制中，请保持前台")
            capture_verify_minute(engine.pointer)
            capture_minimum_edge(engine.pointer, min(input.width, input.height))
            let clip = Clip(source: channel.id, name: channel.name + " · 原画验证")
            let temporary = URL.temporaryDirectory.appending(path: clip.id.uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: temporary) }
            let monitor = Task { @MainActor in
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(5))
                    do {
                        try await checkRoom(reader)
                        guard store.permitted, !store.locked, playback == "当前播放 " + size else {
                            throw StreamIssue("网络、锁定状态、网页播放或画质已变化")
                        }
                        let current = try await reader.verificationVariant(source)
                        guard current.rank == top.rank else { throw StreamIssue("最高档已变化") }
                    } catch {
                        try Task.checkCancellation()
                        capture_stop(engine.pointer)
                        throw error
                    }
                }
            }
            let code = await withTaskCancellationHandler {
                await engine.run(top.url, temporary, 500_000_000, 95)
            } onCancel: { monitor.cancel(); capture_stop(engine.pointer) }
            monitor.cancel()
            if case .failure(let error) = await monitor.result, !(error is CancellationError), !Task.isCancelled {
                if let issue = error as? StreamIssue { throw issue }
                throw StreamIssue("无法复核房间或授权输入")
            }
            try Task.checkCancellation()
            guard code == 3 else { throw StreamIssue("未录足双轨 60 秒或写入失败（\(code)）") }
            try await checkRoom(reader)
            try Task.checkCancellation()
            step(6, "成品检查")
            let file = await Task.detached { inspect_minute(temporary.path) }.value
            try Task.checkCancellation()
            guard let video = file.video_codec, let audio = file.audio_codec else { throw StreamIssue("音视频不完整") }
            report += String(format: " %d × %d · %.2f fps · %.3f / %.3f 秒 · 起点差 %.3f 秒", file.width, file.height, file.fps, file.video_seconds, file.audio_seconds, file.offset)
            report += " · \(String(cString: video)) / \(String(cString: audio))"
            guard file.promo == 0, file.repeated == 0 else { throw StreamIssue("宣传片或疑似循环关键帧") }
            guard file.width == input.width, file.height == input.height, abs(file.fps - input.fps) < 0.15,
                  file.continuous != 0, abs(file.offset) < 0.15, abs(file.video_seconds - 60) < 0.15,
                  abs(file.audio_seconds - 60) < 0.15, abs(file.offset + file.video_seconds - file.audio_seconds) < 0.15 else {
                throw StreamIssue("画质、时长或音视频时间戳异常")
            }
            try FileManager.default.moveItem(at: temporary, to: clip.url)
            guard await store.finalize(clip) != nil else {
                if !store.locked { try? FileManager.default.removeItem(at: clip.url) }
                throw StreamIssue("成品未能入库")
            }
            report += "\n已保存，待人工核对主播、口型及循环。"
        } catch {
            if !Task.isCancelled { report += "\n第 \(stage) 步停止：" + ((error as? StreamIssue)?.message ?? "读取或保存失败") }
        }
    }
}
