import Foundation

struct StreamIssue: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Playlist {
    var variants: [(height: Int, url: URL)] = []
    var hasMedia = false
    var ended = false

    init(_ data: Data, base: URL) throws {
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first == "#EXTM3U" else { throw StreamIssue("需要 HLS 播放列表，不支持主播网页") }
        func link(_ value: String) throws -> URL {
            guard let url = URL(string: value, relativeTo: base)?.absoluteURL,
                  url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else {
                throw StreamIssue("仅支持 HTTPS 媒体地址")
            }
            return url
        }
        var duration: Double?
        var height: Int?
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                let resolution = line.components(separatedBy: "RESOLUTION=").dropFirst().first?.split(separator: ",").first
                height = Int(resolution?.split(separator: "x").last ?? "0") ?? 0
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
                if let size = height {
                    variants.append((size, try link(line)))
                    height = nil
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
    init(wifiOnly: Bool) {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = !wifiOnly
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 35
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        session = URLSession(configuration: config)
    }
    deinit { session.invalidateAndCancel() }

    func load(_ address: URL, limit: Int = 32_000_000) async throws -> Data {
        let (file, response) = try await session.download(from: address, delegate: DownloadLimit(limit))
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https" else { throw StreamIssue("来源不可用，请检查授权及链接有效期") }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= limit else { throw StreamIssue("资源为空或超过单片大小限制") }
        return try Data(contentsOf: file, options: .mappedIfSafe)
    }

    func resolve(_ url: URL, quality: Int) async throws -> (URL, Playlist) {
        let first = try Playlist(try await load(url, limit: 2_000_000), base: url)
        guard !first.variants.isEmpty else { return (url, first) }
        let sorted = first.variants.sorted { $0.height > $1.height }
        let selected = sorted.first { quality == 0 || $0.height <= quality } ?? sorted[sorted.count - 1]
        return (selected.url, try Playlist(try await load(selected.url, limit: 2_000_000), base: selected.url))
    }

    func inspect(_ channel: Channel, quality: Int) async throws -> URL? {
        guard !channel.missingAddress else { throw StreamIssue("请更新授权地址") }
        if channel.direct { return channel.url }
        var address = channel.url
        if channel.profile {
            let data = try await load(address, limit: 6_000_000)
            let page = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\u002F", with: "/")
                .replacingOccurrences(of: "\\u0026", with: "&").replacingOccurrences(of: "&amp;", with: "&")
            func field(_ pattern: String, in text: String) -> String? {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                      let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
                      let range = Range(match.range(at: 1), in: text) else { return nil }
                return String(text[range])
            }
            guard let marker = page.range(of: "\"viewCamBase\""),
                  let model = field(#""model"\s*:\s*\{([^{}]{1,12000})"#, in: String(page[marker.upperBound...].prefix(22000))),
                  let state = field(#""status"\s*:\s*"([^"]+)""#, in: model)?.lowercased() else {
                throw StreamIssue("无法确认主页状态，请提供可用的授权直链")
            }
            if ["offline", "ended"].contains(state) { return nil }
            guard ["live", "public", "online"].contains(state) else { throw StreamIssue("当前状态不支持录制") }
            let scope = String(page[marker.upperBound...].prefix(32000))
            var link = field(#""(?:hlsPlaylist|hlsUrl|playlistUrl)"\s*:\s*"(https://[^"{}]+\.m3u8[^"]*)""#, in: scope)
            if link == nil, let template = field(#""hlsStreamUrlTemplate"\s*:\s*"([^"]+)""#, in: page),
               let host = field(#""hlsStreamHost"\s*:\s*"([a-z0-9.-]+)""#, in: page),
               let stream = field(#""streamName"\s*:\s*"([a-z0-9_-]+)""#, in: scope) {
                link = template.replacingOccurrences(of: "{cdnHost}", with: host).replacingOccurrences(of: "{streamName}", with: stream).replacingOccurrences(of: "{suffix}", with: "_auto")
            }
            guard let link, let media = URL(string: link), media.scheme == "https", media.host != nil else {
                throw StreamIssue("主页未提供可直接录制的公开 HLS")
            }
            address = media
        }
        let (media, playlist) = try await resolve(address, quality: quality)
        if playlist.ended { return nil }
        guard playlist.hasMedia else { throw StreamIssue("等待媒体分片") }
        return media
    }
}
