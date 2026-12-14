import Foundation

struct StreamIssue: LocalizedError {
    let message: String
    let profileLive: Bool
    let transient: Bool
    let roomStatus: ChannelStatus?
    static let pendingMedia = StreamIssue("主页已开播，等待可用的直播源", profileLive: true, roomStatus: .waitingForStream)
    static let advertOnly = StreamIssue("只收到广告，尚未取得直播画面", profileLive: true, roomStatus: .advertOnly)
    static let verification = StreamIssue("请在官方网页完成年龄验证", roomStatus: .verificationRequired)
    init(_ message: String, profileLive: Bool = false, transient: Bool = false, roomStatus: ChannelStatus? = nil) {
        self.message = message
        self.profileLive = profileLive
        self.transient = transient
        self.roomStatus = roomStatus
    }
    var errorDescription: String? { message }

    static func inspection(_ error: Error) -> StreamIssue {
        if let issue = error as? StreamIssue { return issue }
        guard let network = error as? URLError else { return StreamIssue("读取来源失败，请检查链接后重试") }
        switch network.code {
        case .timedOut: return StreamIssue("连接超时，请检查网络后重试", transient: true)
        case .notConnectedToInternet, .networkConnectionLost: return StreamIssue("网络连接已断开，请恢复网络后重试", transient: true)
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost: return StreamIssue("无法连接服务器，请检查链接和网络", transient: true)
        case .cancelled: return StreamIssue("下载中止，资源可能超过大小限制")
        default: return StreamIssue("连接来源失败（网络错误 \(network.errorCode)）")
        }
    }
}

struct Playlist {
    var variants: [HLSVariant] = []
    var hasMedia = false
    var ended = false
    let advertOnly: Bool

    init(_ data: Data, base: URL) throws {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.first != "#EXTM3U", ProfileSnapshot.requiresAgeVerification(text) { throw StreamIssue.verification }
        guard lines.first == "#EXTM3U" else { throw StreamIssue("需要 HLS 播放列表，不支持主播网页") }
        advertOnly = HLSVariant.isAdvertOnly(lines)
        func link(_ value: String) throws -> URL {
            guard let url = URL(string: value, relativeTo: base)?.absoluteURL,
                  url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else {
                throw StreamIssue("仅支持 HTTPS 媒体地址")
            }
            return url
        }
        var duration: Double?
        var variantInfo: String?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                variantInfo = line
            } else if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                guard let value = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)), value >= 0,
                      value < Int.max - lines.count else { throw StreamIssue("分片序号无效") }
            } else if line.hasPrefix("#EXT-X-KEY:"), line != "#EXT-X-KEY:METHOD=NONE" {
                throw StreamIssue("不支持加密或受保护的媒体")
            } else if line.contains("BYTERANGE") || line.hasPrefix("#EXT-X-SKIP:") {
                throw StreamIssue("暂不支持字节范围或增量播放列表")
            } else if line.hasPrefix("#EXT-X-MAP:") {
                guard let value = line.components(separatedBy: "URI=\"").dropFirst().first?.split(separator: "\"").first else {
                    throw StreamIssue("缺少初始化片段")
                }
                _ = try link(String(value))
            } else if line.hasPrefix("#EXTINF:") {
                duration = Double(line.dropFirst(8).split(separator: ",").first ?? "")
            } else if line == "#EXT-X-ENDLIST" { ended = true }
            else if !line.isEmpty && !line.hasPrefix("#") {
                if let info = variantInfo {
                    variants.append(HLSVariant(info: info, url: try link(line)))
                    variantInfo = nil
                } else {
                    guard let seconds = duration, seconds.isFinite, seconds > 0, seconds <= 600 else {
                        throw StreamIssue("播放列表分片时长无效")
                    }
                    _ = try link(line)
                    hasMedia = true
                    duration = nil
                }
            }
        }
    }
}

private final class DownloadLimit: NSObject, URLSessionDownloadDelegate {
    let limit: Int64
    init(_ limit: Int) { self.limit = Int64(limit); super.init() }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit { downloadTask.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}

actor StreamReader {
    private let session: URLSession
    nonisolated let wifiOnly: Bool
    init(wifiOnly: Bool) {
        self.wifiOnly = wifiOnly
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = !wifiOnly
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 35
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        session = URLSession(configuration: config)
    }
    deinit { session.invalidateAndCancel() }

    private func load(_ request: URLRequest, limit: Int) async throws -> (data: Data, url: URL) {
        try Task.checkCancellation()
        let (file, response) = try await session.download(for: request, delegate: DownloadLimit(limit))
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, let finalURL = http.url,
              finalURL.scheme == "https", finalURL.host != nil, finalURL.user == nil, finalURL.password == nil else {
            throw StreamIssue("来源未返回有效的 HTTPS 响应")
        }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw StreamIssue("来源拒绝访问（\(http.statusCode)），请检查授权和链接有效期")
        case 404, 410: throw StreamIssue("找不到该来源（\(http.statusCode)），请检查链接")
        case 429: throw StreamIssue("来源限制了请求频率，请稍后再试", transient: true)
        default: throw StreamIssue("来源响应异常（HTTP \(http.statusCode)）", transient: (500...599).contains(http.statusCode))
        }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= limit else { throw StreamIssue("资源为空或超过单片大小限制") }
        return (try Data(contentsOf: file, options: .mappedIfSafe), finalURL)
    }

    private func resolve(_ url: URL, quality: Int) async throws -> (URL, Playlist) {
        let master = try await load(URLRequest(url: url), limit: 2_000_000)
        let first = try Playlist(master.data, base: master.url)
        guard let selected = HLSVariant.select(first.variants, quality: quality) else { return (master.url, first) }
        let media = try await load(URLRequest(url: selected.url), limit: 2_000_000)
        return (media.url, try Playlist(media.data, base: media.url))
    }

    private func publicProfile(_ address: URL) async throws -> (ProfileSnapshot, String)? {
        let response = try await load(ProfileSnapshot.request(for: address), limit: 6_000_000)
        let source = String(decoding: response.data, as: UTF8.self)
        guard let profile = ProfileSnapshot(page: source) else {
            if ProfileSnapshot.requiresAgeVerification(source) { throw StreamIssue.verification }
            throw StreamIssue("主页未返回可识别的主播信息，请检查主页链接", roomStatus: .pending)
        }
        switch profile.state {
        case .offline: return nil
        case .restricted(let kind): throw StreamIssue("\(kind.displayName)，等待恢复公开", roomStatus: .restricted(kind))
        case _ where ProfileSnapshot.requiresAgeVerification(source): throw StreamIssue.verification
        case .unknown: throw StreamIssue("主页的开播信息不完整或相互矛盾，请重新检测", roomStatus: .pending)
        case .liveOnly: throw StreamIssue("主页显示已开播，但无法确认是否为公开直播", profileLive: true, roomStatus: .pending)
        case .live: return (profile, source)
        }
    }

    func roomStatus(_ address: URL) async -> ChannelStatus {
        do { return try await publicProfile(address) == nil ? .confirming : .live }
        catch { return StreamIssue.inspection(error).roomStatus ?? .pending }
    }

    func inspect(_ channel: Channel, quality: Int) async throws -> URL? {
        guard !channel.missingAddress else { throw StreamIssue("请更新授权地址") }
        if channel.direct { return channel.url }
        var address = channel.url
        if channel.profile {
            guard let (profile, source) = try await publicProfile(address) else { return nil }
            func field(_ pattern: String, in text: String) -> String? {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                      let range = Range(match.range(at: 1), in: text) else { return nil }
                return String(text[range])
            }
            var link = profile.playlist?.replacingOccurrences(of: "&amp;", with: "&")
            if link == nil, let rawTemplate = field(#""hlsStreamUrlTemplate"\s*:\s*"([^"]+)""#, in: source),
               let host = field(#""hlsStreamHost"\s*:\s*"([a-z0-9.-]+)""#, in: source),
               let stream = profile.streamName, stream.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil {
                let template = rawTemplate
                    .replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\u002F", with: "/")
                    .replacingOccurrences(of: "\\u0026", with: "&").replacingOccurrences(of: "&amp;", with: "&")
                link = template.replacingOccurrences(of: "{cdnHost}", with: host).replacingOccurrences(of: "{streamName}", with: stream).replacingOccurrences(of: "{suffix}", with: "_auto")
            }
            guard let link, !link.isEmpty else { throw StreamIssue.pendingMedia }
            guard let media = URL(string: link), media.scheme == "https", media.host != nil,
                  media.user == nil, media.password == nil, media.pathExtension.lowercased() == "m3u8" else {
                throw StreamIssue("主页未提供有效的公开 HLS 播放地址", profileLive: true)
            }
            address = media
        }
        do {
            let (media, playlist) = try await resolve(address, quality: quality)
            if channel.profile && playlist.advertOnly { throw StreamIssue.advertOnly }
            if channel.profile && !playlist.ended && !playlist.hasMedia {
                throw StreamIssue.pendingMedia
            }
            if playlist.ended {
                if channel.profile { throw StreamIssue("主页显示已开播，但当前播放列表已结束", transient: true) }
                return nil
            }
            guard playlist.hasMedia else { throw StreamIssue("播放列表暂时没有可用分片", transient: true) }
            return media
        } catch {
            let issue = StreamIssue.inspection(error)
            if channel.profile && issue.roomStatus != nil { throw issue }
            throw StreamIssue(issue.message, profileLive: channel.profile, transient: issue.transient)
        }
    }
}
