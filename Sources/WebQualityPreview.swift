import SwiftUI
import WebKit

struct WebQualityPreview: View {
    let url: URL
    let channel: Channel
    @State private var verifying = false
    @Environment(\.dismiss) private var dismiss
    @State private var status = "网页加载中…"
    @State private var browser: WKWebView?

    var body: some View {
        NavigationStack {
            VStack(spacing: 8) {
                Text(status).font(.headline.monospacedDigit())
                Text("请在网页播放并选择最高档，再打开直播源验证。")
                    .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                if verifying {
                    MinuteVerification(channel: channel, room: url, playback: $status)
                } else {
                    Button("直播源验证") { verifying = true }
                }
                QualityBrowser(url: url, browser: $browser)
            }
            .navigationTitle("网页播放画质")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("重载") { status = "网页加载中…"; browser?.load(URLRequest(url: url)) }.disabled(verifying) }
            }
            .task(id: browser.map { ObjectIdentifier($0) }) {
                guard let browser else { return }
                while !Task.isCancelled {
                    if browser.isLoading { status = "网页加载中…" }
                    else if let current = browser.url, ProfileSnapshot.previewURL(for: current) == url {
                        let result = try? await browser.evaluateJavaScript(Self.sample, in: nil, contentWorld: .defaultClient)
                        guard !Task.isCancelled else { return }
                        status = result as? String ?? "无法读取播放信息"
                    } else { status = "未打开原直播页，请重载" }
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
    }

    private static let sample = """
    (() => {
        let video, largest = 0;
        for (const item of document.querySelectorAll('video')) {
            if (!item.checkVisibility({opacityProperty: true, visibilityProperty: true})) continue;
            const rect = item.getBoundingClientRect();
            const area = Math.max(0, Math.min(innerWidth, rect.right) - Math.max(0, rect.left)) *
                         Math.max(0, Math.min(innerHeight, rect.bottom) - Math.max(0, rect.top));
            if (area > largest) { largest = area; video = item; }
        }
        const last = globalThis.qualitySample;
        globalThis.qualitySample = null;
        if (!video) return '未检测到可见视频';
        if (video.mediaKeys || video.webkitKeys) return '受保护媒体，已停止';
        if (video.error) return '视频播放出错';
        if (video.ended) return '播放结束';
        if (video.paused) return '未播放或已暂停';
        if (video.seeking || video.readyState < 2 || !video.videoWidth || !video.videoHeight) return '缓冲中';
        const size = `${video.videoWidth} × ${video.videoHeight}`;
        globalThis.qualitySample = {video, size, time: video.currentTime};
        if (last?.video !== video || last.size !== size) return '正在确认播放进度';
        if (video.currentTime <= last.time) return '播放时间未前进';
        return `当前播放 ${size}`;
    })()
    """
}

private struct QualityBrowser: UIViewRepresentable {
    let url: URL
    @Binding var browser: WKWebView?

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.load(URLRequest(url: url))
        Task { @MainActor in browser = view }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: ()) {
        view.stopLoading()
        view.pauseAllMediaPlayback(completionHandler: nil)
    }
}
