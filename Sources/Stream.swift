import Foundation

struct StreamIssue: LocalizedError {
    let message: String
    let profileLive: Bool
    let transient: Bool
    let missingResource: Bool
    let roomStatus: ChannelStatus?
    static let pendingMedia = StreamIssue("主页已开播，等待可用的直播源", profileLive: true, roomStatus: .waitingForStream)
    static func advertOnly(_ detail: String) -> StreamIssue {
        StreamIssue("只收到广告，尚未取得直播画面（\(detail)）", profileLive: true, roomStatus: .advertOnly)
    }
    static let verification = StreamIssue("请在官方网页完成年龄验证", roomStatus: .verificationRequired)
    init(_ message: String, profileLive: Bool = false, transient: Bool = false, roomStatus: ChannelStatus? = nil, missingResource: Bool = false) {
        self.missingResource = missingResource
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

private enum UnsupportedPlaylist: String, Error {
    case protectedMedia = "不支持加密或受保护的媒体"
    case partialMedia = "暂不支持增量播放列表"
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
            } else if line.hasPrefix("#EXT-X-SESSION-KEY:") || (line.hasPrefix("#EXT-X-KEY:") && line != "#EXT-X-KEY:METHOD=NONE") {
                throw UnsupportedPlaylist.protectedMedia
            } else if line.hasPrefix("#EXT-X-SKIP:") {
                throw UnsupportedPlaylist.partialMedia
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
    private struct Directory: Decodable {
        struct Entry: Decodable {
            struct Stream: Decodable {
                let url: String?
                let urls: [String: String]?
                let width: Int?
                let height: Int?
            }
            let id: Int
            let username: String
            let status: String
            let isSfwTeaserInStream: Bool?
            let stream: Stream?
        }
        let models: [Entry]
        let total: Int?
    }
    private var pages: [Int: (expires: ContinuousClock.Instant, page: Directory)] = [:]
    private var lastPage: [Int: Int] = [:]

    private func directoryURLs(_ profile: ProfileSnapshot, address: URL) async throws -> [URL] {
        guard ProfileSnapshot.previewURL(for: address) != nil, profile.state == .live,
              let id = profile.modelID, id > 0, let username = profile.username,
              username.lowercased() == address.lastPathComponent.lowercased() else { return [] }
        var next = lastPage[id] ?? 0
        var end = 40_000
        var remaining = 8
        while next < end && remaining > 0 {
            let offsetToLoad = next
            next += 400
            remaining -= 1
            try Task.checkCancellation()
            let page: Directory
            if let cached = pages[offsetToLoad], cached.expires > .now {
                page = cached.page
            } else {
                guard let url = URL(string: "https://go.rmhfrtnd.com/api/models?limit=400&offset=\(offsetToLoad)") else { return [] }
                let response = try await load(URLRequest(url: url, timeoutInterval: 5), limit: 2_000_000)
                guard response.url.host == url.host, let decoded = try? JSONDecoder().decode(Directory.self, from: response.data) else { return [] }
                page = decoded
                pages = pages.filter { $0.value.expires > .now }
                pages[offsetToLoad] = (ContinuousClock.now.advanced(by: .seconds(30)), page)
            }
            if let entry = page.models.first(where: { $0.id == id }) {
                lastPage[id] = offsetToLoad
                guard entry.username.lowercased() == username.lowercased(), entry.status == "public",
                      entry.isSfwTeaserInStream != true, let stream = entry.stream else { return [] }
                if let width = stream.width, let height = stream.height, min(width, height) > 0 {
                    requiredEdge[address] = max(requiredEdge[address] ?? 0, min(width, height))
                }
                let links = stream.urls ?? [:]
                let numbered = links.keys.compactMap { key -> (Int, String)? in
                    guard let size = ProfileSnapshot.qualityHeight(key), let link = links[key] else { return nil }
                    return (size, link)
                }.sorted { $0.0 > $1.0 }
                let minimum = requiredEdge[address] ?? 0
                let best = numbered.prefix { $0.0 == numbered.first?.0 && $0.0 >= minimum }.map { $0.1 }
                return ProfileSnapshot.mediaAddresses(best + [links["original"], stream.url].compactMap { $0 })
            }
            if let total = page.total { end = min(end, total) }
            else if page.models.count < 400 { end = min(end, next) }
        }
        lastPage[id] = next < end ? next : 0
        return []
    }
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
#if STREAM_FIXTURES
        let (file, response) = try StreamFixtures.download(request)
#else
        let (file, response) = try await session.download(for: request, delegate: DownloadLimit(limit))
#endif
        defer { try? FileManager.default.removeItem(at: file) }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, let finalURL = http.url,
              finalURL.scheme == "https", finalURL.host != nil, finalURL.user == nil, finalURL.password == nil else {
            throw StreamIssue("来源未返回有效的 HTTPS 响应")
        }
        switch http.statusCode {
        case 200: break
        case 401, 403: throw StreamIssue("来源拒绝访问（\(http.statusCode)），请检查授权和链接有效期")
        case 404, 410: throw StreamIssue("找不到该来源（\(http.statusCode)），请检查链接", missingResource: true)
        case 429: throw StreamIssue("来源限制了请求频率，请稍后再试", transient: true)
        default: throw StreamIssue("来源响应异常（HTTP \(http.statusCode)）", transient: (500...599).contains(http.statusCode))
        }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= limit else { throw StreamIssue("资源为空或超过单片大小限制") }
        return (try Data(contentsOf: file, options: .mappedIfSafe), finalURL)
    }

    private var highest: [URL: (Int, Int, Double)] = [:]
    private var requiredEdge: [URL: Int] = [:]
    func minimumEdge(for address: URL) -> Int32 { Int32(clamping: requiredEdge[address] ?? 0) }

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

    private func verifiedProfile(_ address: URL) async throws -> ProfileSnapshot? {
        guard let (profile, _) = try await publicProfile(address) else { return nil }
        guard let username = profile.username, !username.isEmpty,
              username.lowercased() == address.lastPathComponent.lowercased() else {
            let reason = "无法核对目标主播，已停止"
            throw StreamIssue(reason, roomStatus: .failed(reason))
        }
        return profile
    }

    func verificationSource(for room: URL) async throws -> URL {
        guard let profile = try await verifiedProfile(room) else { throw StreamIssue("已离线") }
        let candidates = ProfileSnapshot.mediaAddresses(profile.playlists, relativeTo: room)
        guard let source = candidates.first else { throw StreamIssue("公开资料没有可用列表，请提供本场授权输入") }
        guard candidates.count == 1, source.fragment == nil else { throw StreamIssue("无法唯一匹配，请指定授权主列表") }
        return source
    }

    func verificationStatus(_ address: URL) async -> ChannelStatus {
        do { return try await verifiedProfile(address) == nil ? .offline : .live }
        catch { return StreamIssue.inspection(error).roomStatus ?? .pending }
    }

    func verificationVariant(_ address: URL) async throws -> HLSVariant {
        func playlist(_ url: URL) async throws -> Playlist {
            let response = try await load(URLRequest(url: url), limit: 2_000_000)
            let result = try Playlist(response.data, base: response.url)
            if result.advertOnly { throw StreamIssue("宣传片，已停止") }
            guard !result.ended else { throw StreamIssue("已结束或为点播，已停止") }
            return result
        }
        do {
            let master = try await playlist(address)
            guard !master.hasMedia, master.variants.allSatisfy({ $0.width > 0 && $0.height > 0 }),
                  let top = HLSVariant.select(master.variants) else { throw StreamIssue("无法确认最高档，需要带分辨率的授权主列表") }
            let media = try await playlist(top.url)
            guard media.hasMedia, media.variants.isEmpty else { throw StreamIssue("最高档无可用直播分片") }
            return top
        } catch let issue as UnsupportedPlaylist { throw StreamIssue(issue.rawValue) }
    }

    private struct Quality: Sendable {
        let width: Int, height: Int, fps: Double, bitrate: Int64
        var knownPromo = false
        var edge: Int { min(width, height) }
        var rank: (Int, Double, Int64) { (width * height, fps, bitrate) }

        static func read(_ url: URL) -> Quality {
#if STREAM_FIXTURES
            let low = url.lastPathComponent == "low.m3u8"
            if url.lastPathComponent == "promo.m3u8" {
                return Quality(width: 640, height: 480, fps: 30, bitrate: 1000000, knownPromo: true)
            }
            if url.lastPathComponent == "medium.m3u8" {
                return Quality(width: 1280, height: 720, fps: 30, bitrate: 3000000)
            }
            return Quality(width: low ? 856 : 1920, height: low ? 480 : 1080, fps: 30, bitrate: 6000000)
#else
            let info = capture_quality(url.absoluteString)
            return Quality(width: Int(info.width), height: Int(info.height), fps: info.fps, bitrate: info.bitrate, knownPromo: info.known_promo != 0)
#endif
        }
    }

    private func bestSource(_ urls: [URL], channel: URL, advertised: HLSVariant?, replacing target: HLSVariant? = nil) async throws -> URL {
        var measured: [URL: Quality] = [:]
        try await withThrowingTaskGroup(of: (URL, Quality).self) { group in
            for (index, url) in urls.enumerated() {
                try Task.checkCancellation()
                if index >= 2, let (address, quality) = try await group.next() { measured[address] = quality }
                group.addTask { (url, Quality.read(url)) }
            }
            for try await (address, quality) in group { measured[address] = quality }
        }
        try Task.checkCancellation()
        if !measured.isEmpty && measured.values.allSatisfy({ $0.knownPromo }) {
            throw StreamIssue.advertOnly("已匹配已知循环宣传片")
        }
        let minimum = max(1, requiredEdge[channel] ?? 0, min(advertised?.width ?? 0, advertised?.height ?? 0))
        let valid = urls.compactMap { url -> (URL, Quality)? in
            guard let quality = measured[url], !quality.knownPromo, quality.edge >= minimum else { return nil }
            if let target {
                guard target.width > 0, target.height > 0,
                      quality.edge >= min(target.width, target.height),
                      max(quality.width, quality.height) >= max(target.width, target.height),
                      target.acceptsBackup(fps: quality.fps, bitrate: quality.bitrate) else { return nil }
            }
            return (url, quality)
        }
        guard let best = valid.max(by: { $0.1.rank < $1.1.rank }) else {
            throw StreamIssue("未检测到符合要求的直播源，未降档", profileLive: true, transient: true)
        }
        if let advertised { highest[channel] = advertised.reconnectRank }
        requiredEdge[channel] = best.1.edge
        return best.0
    }

    func inspect(_ channel: Channel) async throws -> URL? {
        guard !channel.missingAddress else { throw StreamIssue("请更新授权地址") }
        if channel.direct { return channel.url }
        var addresses = [channel.url]
        if channel.profile {
            guard let (profile, source) = try await publicProfile(channel.url) else {
                highest[channel.url] = nil
                requiredEdge[channel.url] = nil
                return nil
            }
            func field(_ pattern: String, in text: String) -> String? {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                      let range = Range(match.range(at: 1), in: text) else { return nil }
                return String(text[range])
            }
            var links = profile.playlists
            if let rawTemplate = field(#""hlsStreamUrlTemplate"\s*:\s*"([^"]+)""#, in: source),
               let host = field(#""hlsStreamHost"\s*:\s*"([a-z0-9.-]+)""#, in: source),
               let stream = profile.streamName, stream.range(of: #"^[a-zA-Z0-9_-]+$"#, options: .regularExpression) != nil {
                let template = rawTemplate
                    .replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\u002F", with: "/")
                    .replacingOccurrences(of: "\\u0026", with: "&").replacingOccurrences(of: "&amp;", with: "&")
                links.append(template.replacingOccurrences(of: "{cdnHost}", with: host).replacingOccurrences(of: "{streamName}", with: stream).replacingOccurrences(of: "{suffix}", with: "_auto"))
            }
            addresses = ProfileSnapshot.mediaAddresses(links, relativeTo: channel.url)
            do {
                let candidates = try await directoryURLs(profile, address: channel.url)
                addresses = candidates + addresses.filter { !candidates.contains($0) }
            } catch {
                try Task.checkCancellation()
                guard !addresses.isEmpty else { throw error }
            }
            guard !addresses.isEmpty else { throw StreamIssue.pendingMedia }
        }
        var variants: [HLSVariant] = []
        var single: (URL, Playlist)?
        var sources: [URL] = []
        var failure: Error?
        var unsupported: UnsupportedPlaylist?
        for address in addresses {
            try Task.checkCancellation()
            do {
                let response = try await load(URLRequest(url: address), limit: 2_000_000)
                let playlist = try Playlist(response.data, base: response.url)
                if let best = HLSVariant.select(playlist.variants) {
                    variants.append(contentsOf: playlist.variants.filter { $0.matchesQuality(of: best) })
                } else if playlist.advertOnly {
                    failure = StreamIssue.advertOnly("单段点播，无画质列表")
                } else {
                    if playlist.hasMedia && !playlist.ended && !sources.contains(response.url) {
                        sources.append(response.url)
                    }
                    if single == nil || single?.1.ended == true || single?.1.hasMedia == false {
                        single = (response.url, playlist)
                    }
                }
            } catch let reason as UnsupportedPlaylist {
                unsupported = unsupported ?? reason
            } catch let issue as StreamIssue where issue.missingResource {
                failure = issue
            } catch let error as URLError where error.code == .timedOut {
                failure = error
            }
        }
        let profile = channel.profile
        do {
            let media: URL
            let playlist: Playlist
            var live: (URL, Playlist)?
            var unavailable: HLSVariant?
            var advertised: HLSVariant?
            var checked = Set<URL>()
            for selected in variants.sorted(by: { $0.rank > $1.rank }) {
                guard checked.insert(selected.url).inserted else { continue }
                if let previous = advertised?.reconnectRank ?? highest[channel.url], selected.reconnectRank < previous, !sources.isEmpty { continue }
                if let unavailable, !selected.matchesQuality(of: unavailable) { break }
                let response: (data: Data, url: URL)
                do {
                    response = try await load(URLRequest(url: selected.url), limit: 2_000_000)
                } catch let issue as StreamIssue where issue.missingResource {
                    unavailable = unavailable ?? selected
                    failure = issue
                    continue
                } catch let error as URLError where error.code == .timedOut {
                    try Task.checkCancellation()
                    unavailable = unavailable ?? selected
                    failure = error
                    continue
                }
                let candidate: Playlist
                do {
                    candidate = try Playlist(response.data, base: response.url)
                } catch let reason as UnsupportedPlaylist {
                    unavailable = unavailable ?? selected
                    unsupported = unsupported ?? reason
                    continue
                }
                if candidate.advertOnly {
                    failure = StreamIssue.advertOnly("最高画质仅有广告，未降档")
                    continue
                }
                if !candidate.hasMedia || candidate.ended {
                    if live == nil { live = (response.url, candidate) }
                    continue
                }
                if let previous = highest[channel.url], selected.reconnectRank < previous {
                    throw StreamIssue("最高画质暂不可用，未降档", transient: true)
                }
                let edge = min(selected.width, selected.height)
                if let expected = requiredEdge[channel.url], edge > 0, edge < expected {
                    if !sources.isEmpty { continue }
                    throw StreamIssue("直播源仅提供 \(edge)p，等待 \(expected)p，未降档", profileLive: true, transient: true)
                }
                advertised = advertised ?? selected
                if !sources.contains(response.url) { sources.append(response.url) }
                live = (response.url, candidate)
            }
            if let unavailable, advertised == nil && !sources.isEmpty {
                return try await bestSource(sources, channel: channel.url, advertised: nil, replacing: unavailable)
            }
            if !sources.isEmpty {
                return try await bestSource(sources, channel: channel.url, advertised: advertised)
            }
            if let unsupported {
                throw StreamIssue(unsupported.rawValue)
            } else if let live {
                (media, playlist) = live
            } else if let single, highest[channel.url] == nil, unavailable == nil {
                (media, playlist) = single
            } else if let failure {
                throw failure
            } else {
                throw StreamIssue("最高画质暂不可用，未降档", transient: true)
            }
            if playlist.ended && !profile {
                highest[channel.url] = nil
                requiredEdge[channel.url] = nil
            }
            if profile && !playlist.ended && !playlist.hasMedia {
                throw StreamIssue.pendingMedia
            }
            if playlist.ended {
                if profile { throw StreamIssue.pendingMedia }
                return nil
            }
            guard playlist.hasMedia else { throw StreamIssue("播放列表暂时没有可用分片", transient: true) }
            return media
        } catch let error as URLError where error.code == .timedOut {
            throw error
        } catch {
            let issue = StreamIssue.inspection(error)
            if issue.roomStatus == .advertOnly && !profile {
                throw StreamIssue("授权链接仅返回广告，请检查直播地址", transient: true)
            }
            if profile && issue.roomStatus != nil { throw issue }
            throw StreamIssue(issue.message, profileLive: profile, transient: issue.transient, missingResource: issue.missingResource)
        }
    }
}
