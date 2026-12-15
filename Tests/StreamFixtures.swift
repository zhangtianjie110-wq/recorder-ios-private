import Foundation

struct Channel {
    let url: URL
    let missingAddress = false
    let direct = false
    var profile: Bool { url.pathExtension != "m3u8" }
}

@main enum StreamFixtures {
    static func download(_ request: URLRequest) throws -> (URL, HTTPURLResponse) {
        let url = request.url!
        let name = url.lastPathComponent
        let body: String
        var status = 200
        switch name {
        case "UniqueInput", "AmbiguousInput", "NoInput":
            let links = name == "NoInput" ? "" : ",\"hlsUrl\":\"/hd.m3u8\""
            let extra = name == "AmbiguousInput" ? ",\"playlistUrl\":\"/native720.m3u8\"" : ""
            body = #"{"viewCamBase":{"model":{"username":"\#(name)","status":"public","isLive":true\#(links)\#(extra)}}}"#
        case "protectedMaster.m3u8":
            body = "#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=AES-128,URI=\"key\"\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\nlive.m3u8"
        case "encrypted.m3u8":
            body = "#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"key\"\n#EXTINF:4,\nlocked.ts"
        case "lockedHD.m3u8":
            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\nencrypted.m3u8"
        case "LockedLow", "LockedBackup":
            let backup = name == "LockedLow" ? "low" : "live"
            body = #"{"viewCamBase":{"model":{"status":"public","hlsUrl":"/lockedHD.m3u8","playlistUrl":"/\#(backup).m3u8"}}}"#
        case "strict.m3u8":
            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=856x480\nlive.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=5000000,RESOLUTION=1920x1080\nad.m3u8"
        case "models":
            if url.query?.contains("offset=0") == true {
                let entry = #"{"id":9,"username":"Other","status":"public"}"#
                body = "{\"total\":403,\"models\":[" + Array(repeating: entry, count: 399).joined(separator: ",") + "]}"
                break
            }
            body = #"{"models":[{"id":2,"username":"Target","status":"public","stream":{"url":"https://example.test/wrong.m3u8"}},{"id":1,"username":"Target","status":"public","stream":{"width":1920,"height":1080,"urls":{"original":"https://example.test/404.m3u8","480p":"https://example.test/wrong.m3u8"},"url":"https://example.test/hd.m3u8"}},{"id":3,"username":"Other","status":"public","stream":{"url":"https://example.test/wrong.m3u8"}}]}"#
        case "native480.m3u8":
            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=856x480\nlow.m3u8"
        case "native720.m3u8":
            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000,RESOLUTION=856x480\nlow.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=3000000,RESOLUTION=1280x720\nmedium.m3u8"
        case "hd.m3u8":
            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\nlive.m3u8"
        case "singleLow.m3u8":
            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\nlow.m3u8"
        case "backup-ad.m3u8", "backup-404.m3u8", "backup-timeout.m3u8":
            let primary = name.dropFirst("backup-".count)
            let hd = "RESOLUTION=1920x1080,FRAME-RATE=30"
            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=7000000,\(hd)\n\(primary)\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,\(hd)\nlive.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=856x480\nwrong.m3u8"
        case "mislabelled.m3u8", "failover.m3u8":
            let first = name == "mislabelled.m3u8" ? "low" : "404"
            let hd = "#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080"
            body = "#EXTM3U\n\(hd)\n\(first).m3u8\n\(hd)\nlive.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=856x480\nwrong.m3u8"
        case "missingHD.m3u8":
            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080\n404.m3u8"
        case "timeoutHD.m3u8":
            body = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,FRAME-RATE=30\ntimeout.m3u8"
        case "BackupHD", "BackupLow":
            let backup = name == "BackupHD" ? "live" : "low"
            body = #"{"viewCamBase":{"model":{"status":"public","isLive":true,"hlsUrl":"https://example.test/timeoutHD.m3u8","playlistUrl":"https://example.test/\#(backup).m3u8"}}}"#
        case "SameRank":
            body = #"{"viewCamBase":{"model":{"status":"public","isLive":true,"hlsUrl":"https://example.test/missingHD.m3u8","playlistUrl":"https://example.test/hd.m3u8"}}}"#
        case "WrongRoom":
            body = #"{"viewCamBase":{"model":{"username":"Other","status":"public","isLive":true}}}"#
        case "Target", "Mismatch":
            let id = name == "Target" ? 1 : 3
            body = #"{"viewCamBase":{"model":{"id":\#(id),"username":"\#(name)","status":"public","isLive":true,"hlsUrl":"https://example.test/strict.m3u8"}}}"#
        case "promoOnly":
            body = #"{"viewCamBase":{"model":{"status":"public","isLive":true,"hlsUrl":"/promo.m3u8"}}}"#
        case "live.m3u8", "low.m3u8", "medium.m3u8", "promo.m3u8": body = "#EXTM3U\n#EXTINF:4,\nlive.ts"
        case "ad.m3u8": body = "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-MOUFLON-ADVERT:1\n#EXTINF:5,\nad.ts\n#EXT-X-ENDLIST"
        case "timeout.m3u8": throw URLError(.timedOut)
        case "404.m3u8", "410.m3u8", "403.m3u8", "429.m3u8":
            status = Int(url.deletingPathExtension().lastPathComponent)!
            body = "unavailable"
        default:
            precondition(url.pathExtension.isEmpty)
            let backup = name == "allAds" ? "ad" : "live"
            let primary = name == "allAds" ? "ad" : name
            body = #"{"viewCamBase":{"model":{"status":"public","isLive":true,"hlsUrl":"https://example.test/\#(primary).m3u8","playlistUrl":"https://example.test/\#(backup).m3u8"}}}"#
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data(body.utf8).write(to: file)
        return (file, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    static func main() async throws {
        let ranged = "#EXTM3U\n#EXT-X-MAP:URI=\"live.mp4\",BYTERANGE=\"800@0\"\n#EXTINF:4,\n#EXT-X-BYTERANGE:2000@800\nlive.mp4"
        let rangedPlaylist = try Playlist(Data(ranged.utf8), base: URL(string: "https://example.test/channel.m3u8")!)
        precondition(rangedPlaylist.hasMedia && !rangedPlaylist.ended)
        let reader = StreamReader(wifiOnly: false)
        for (name, expected, edge) in [("native480", "low.m3u8", 480), ("native720", "medium.m3u8", 720)] {
            let channel = Channel(url: URL(string: "https://example.test/\(name).m3u8")!)
            let chosen = try await reader.inspect(channel)
            let measured = await reader.minimumEdge(for: channel.url)
            precondition(chosen?.lastPathComponent == expected && measured == Int32(edge))
        }
        let single = Channel(url: URL(string: "https://example.test/live")!)
        let singleMedia = try await reader.inspect(single)
        let singleEdge = await reader.minimumEdge(for: single.url)
        precondition(singleMedia?.lastPathComponent == "live.m3u8" && singleEdge == 1080)
        let backup = try await reader.inspect(Channel(url: URL(string: "https://example.test/BackupHD")!))
        precondition(backup?.lastPathComponent == "live.m3u8")
        do {
            _ = try await reader.inspect(Channel(url: URL(string: "https://example.test/BackupLow")!))
            fatalError("Accepted a low-resolution backup after timeout")
        } catch let issue as StreamIssue { precondition(issue.message.contains("未降档")) }
        let singleLow = Channel(url: URL(string: "https://example.test/singleLow.m3u8")!)
        do {
            _ = try await reader.inspect(singleLow)
            fatalError("Accepted 480p labelled as 1080p")
        } catch let issue as StreamIssue {
            precondition(issue.transient && issue.message.contains("未降档"))
        }
        let failedFloor = await reader.minimumEdge(for: singleLow.url)
        precondition(failedFloor == 0)
        do {
            _ = try await reader.inspect(Channel(url: URL(string: "https://example.test/promoOnly")!))
            fatalError("Accepted known promo")
        } catch let issue as StreamIssue { precondition(issue.roomStatus == .advertOnly) }
        let alternate = try await reader.inspect(Channel(url: URL(string: "https://example.test/promo")!))
        precondition(alternate?.lastPathComponent == "live.m3u8")
        for name in ["mislabelled", "failover", "backup-ad", "backup-404", "backup-timeout"] {
            let channel = Channel(url: URL(string: "https://example.test/\(name).m3u8")!)
            let selected = try await reader.inspect(channel)
            precondition(selected?.lastPathComponent == "live.m3u8")
        }
        let multi = Channel(url: URL(string: "https://example.test/low")!)
        let best = try await reader.inspect(multi)
        let edge = await reader.minimumEdge(for: multi.url)
        precondition(best?.lastPathComponent == "live.m3u8" && edge == 1080)
        let directHD = Channel(url: URL(string: "https://example.test/hd.m3u8")!)
        let verified = try await reader.verificationVariant(directHD.url)
        precondition(verified.height == 1080 && verified.url.lastPathComponent == "live.m3u8")
        for name in ["protectedMaster", "lockedHD", "strict", "live"] {
            do {
                _ = try await reader.verificationVariant(URL(string: "https://example.test/\(name).m3u8")!)
                fatalError("Unexpected verification acceptance: \(name)")
            } catch let issue as StreamIssue {
                precondition(!issue.message.contains("example.test"))
                if name == "protectedMaster" || name == "lockedHD" { precondition(issue.message.contains("受保护")) }
            }
        }
        let directMedia = try await reader.inspect(directHD)
        let directEdge = await reader.minimumEdge(for: directHD.url)
        precondition(directMedia?.lastPathComponent == "live.m3u8" && directEdge == 1080)
        let sameRank = try await reader.inspect(Channel(url: URL(string: "https://example.test/SameRank")!))
        precondition(sameRank?.lastPathComponent == "live.m3u8")
        let target = Channel(url: URL(string: "https://zh.stripchat.com/Target")!)
        let verifiedRoom = await reader.verificationStatus(target.url)
        precondition(verifiedRoom == .live)
        let unique = try await reader.verificationSource(for: URL(string: "https://example.test/UniqueInput")!)
        precondition(unique.absoluteString == "https://example.test/hd.m3u8")
        for name in ["AmbiguousInput", "NoInput"] {
            do {
                _ = try await reader.verificationSource(for: URL(string: "https://example.test/\(name)")!)
                fatalError("Unexpected automatic input: \(name)")
            } catch let issue as StreamIssue { precondition(issue.message.contains("授权")) }
        }
        for name in ["WrongRoom", "MissingUsername"] {
            let status = await reader.verificationStatus(URL(string: "https://zh.stripchat.com/\(name)")!)
            guard case .failed = status else { fatalError("Unverified room identity: \(name)") }
        }
        let media = try await reader.inspect(target)
        precondition(media?.lastPathComponent == "live.m3u8")
        let required = await reader.minimumEdge(for: target.url)
        precondition(required == 1080)
        do {
            _ = try await reader.inspect(Channel(url: URL(string: "https://zh.stripchat.com/Mismatch")!))
            fatalError("Accepted a different username")
        } catch let issue as StreamIssue { precondition(issue.roomStatus == .advertOnly) }
        func inspect(_ name: String) async throws -> URL? {
            try await reader.inspect(Channel(url: URL(string: "https://example.test/\(name)")!))
        }
        for name in ["live", "ad", "404", "410", "timeout", "encrypted", "LockedBackup"] {
            let result = try await inspect(name)
            precondition(result?.lastPathComponent == "live.m3u8", name)
        }
        for name in ["allAds", "403", "429", "ad.m3u8", "strict.m3u8", "LockedLow", "lockedHD.m3u8", "encrypted.m3u8"] {
            do {
                _ = try await inspect(name)
                fatalError("Unexpected success: \(name)")
            } catch let issue as StreamIssue {
                switch name {
                case "LockedLow": precondition(issue.message.contains("未降档"))
                case "encrypted.m3u8", "lockedHD.m3u8": precondition(issue.message.contains("受保护"))
                case "allAds": precondition(issue.roomStatus == .advertOnly)
                case "403": precondition(issue.message.contains("403"))
                case "429": precondition(issue.transient && issue.message.contains("频率"))
                default: precondition(issue.message.contains("广告") && !issue.profileLive)
                }
            }
        }
    }
}
