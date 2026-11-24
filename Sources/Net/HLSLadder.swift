import Foundation

/// HLS 清单的解析：主清单（子清单列表）和媒体清单（分片列表）。
///
/// 为什么要单独干这件事：以前取分片用的是「第一行以 http 开头、带 .m3u8 的当子清单，
/// 第一行不带 .m3u8 的当分片」这种猜法。可 115 的清单里这两样都可能是**相对路径**
/// （`/api/xx/index.m3u8?sign=`、`index.m3u8?sign=`、`//cdn...`）：
/// 相对路径的子清单一被跳过，主清单里又找不到分片行，
/// 一条明明能播的流就被判成「分片取不到」，播放页只剩一张报错卡。
enum HLSLadder {

    struct Variant {
        var url: URL
        var bandwidth: Int
    }

    static func isPlaylist(_ text: String) -> Bool {
        text.contains("#EXTM3U")
    }

    /// 是不是主清单（里面列的是子清单，不是分片）
    static func isMaster(_ text: String) -> Bool {
        text.contains("#EXT-X-STREAM-INF") || text.contains("#EXT-X-MEDIA:")
    }

    /// 主清单里的子清单，带上码率（拿不定时挑最高的那档）
    static func variants(in text: String, base: URL) -> [Variant] {
        var out: [Variant] = []
        var pendingBW = 0
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF") {
                pendingBW = Int(attribute("BANDWIDTH", in: line) ?? "") ?? 0
                continue
            }
            if line.hasPrefix("#") { continue }
            guard let u = resolve(line, base: base) else { continue }
            out.append(Variant(url: u, bandwidth: pendingBW))
            pendingBW = 0
        }
        return out
    }

    /// 媒体清单里的分片（fMP4 的 init 段 #EXT-X-MAP 也算一个，它取不到照样黑屏）
    static func segments(in text: String, base: URL) -> [URL] {
        var out: [URL] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("#EXT-X-MAP") {
                if let uri = attribute("URI", in: line), let u = resolve(uri, base: base) {
                    out.append(u)
                }
                continue
            }
            if line.hasPrefix("#") { continue }
            if let u = resolve(line, base: base) { out.append(u) }
        }
        return out
    }

    /// 清单里的地址可能是绝对地址、/开头的站内路径、相对路径、//协议相对，一律按清单自身地址拼绝对
    static func resolve(_ s: String, base: URL) -> URL? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.hasPrefix("#") else { return nil }
        if t.hasPrefix("//") {
            let scheme = base.scheme ?? "https"
            return URL(string: "\(scheme):\(t)")
        }
        guard let u = URL(string: t, relativeTo: base)?.absoluteURL else { return nil }
        guard let scheme = u.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return u
    }

    /// 抠 #EXT-X-...:KEY=VALUE 里的某个属性值
    static func attribute(_ name: String, in line: String) -> String? {
        for part in line.components(separatedBy: ",") {
            let t = part.trimmingCharacters(in: .whitespaces)
            guard let eq = t.firstIndex(of: "=") else { continue }
            // 第一段带着标签前缀（#EXT-X-MAP:URI=...），只取最后一个冒号后面那段
            var key = String(t[t.startIndex..<eq])
            if let colon = key.lastIndex(of: ":") {
                key = String(key[key.index(after: colon)...])
            }
            guard key.trimmingCharacters(in: .whitespaces).uppercased() == name.uppercased() else { continue }
            var val = String(t[t.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            val = val.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return val.isEmpty ? nil : val
        }
        return nil
    }
}
