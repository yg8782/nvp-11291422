import Foundation
import AVFoundation

/// 片子自己有没有中文（内嵌）字幕轨。
///
/// 两条路各用各的：
/// · 内核播的片——mpv 自己就能报 track-list，那边直接读，比这里准（mkv 也认）；
/// · 115 浏览器播的片——画面在网页里，本机只拿得到直链，就用系统播放框架问一次轨道表：
///   mp4 / HLS 能问到，mkv 这类系统不认的容器问不到。
///
/// 结论只有三种：明确有中文轨 / 明确没有 / 问不到（examined = false）。
/// 只有「明确有」时才拦着不让挂外挂字幕；问不到一律按老规矩办，不瞎猜。
enum EmbeddedSubProbe {

    struct Verdict {
        /// 明确有中文内嵌字幕轨
        var chinese = false
        /// 真的问到了这份素材的轨道表（false = 打不开 / 超时 / 容器不支持）
        var examined = false
    }

    /// 名字里直接写着中字的：115 里的中字译本几乎都带这些标记
    static func titleSaysChineseSub(_ text: String) -> Bool {
        let s = text.lowercased()
        let keys = ["中字", "中文字幕", "中文", "简中", "繁中", "简体", "繁体",
                    "chs", "cht", "chinese", "cn-sub", "sub-chs", "-zh", ".zh.", "_zh_"]
        return keys.contains { s.contains($0) }
    }

    /// 轨道表里的语言 / 标题像不像中文
    static func looksChinese(lang: String?, title: String?) -> Bool {
        let l = (lang ?? "").lowercased().trimmingCharacters(in: .whitespaces)
        let zh = ["zh", "chi", "zho", "cmn", "chs", "cht", "chinese"]
        if !l.isEmpty,
           zh.contains(where: { l == $0 || l.hasPrefix($0 + "-") || l.hasPrefix($0 + "_") }) {
            return true
        }
        let t = (title ?? "").lowercased()
        if t.isEmpty { return false }
        let keys = ["中文", "中字", "简中", "繁中", "简体", "繁体", "chinese", "mandarin", "chs", "cht"]
        return keys.contains { t.contains($0) }
    }

    /// 问一次这份素材有没有内嵌中文字幕轨。
    /// 超时 / 打不开都返回 examined = false（当「不知道」处理，不拦自动字幕）。
    static func probe(url: URL, headers: [String: String]? = nil, timeout: Double = 8) async -> Verdict {
        await withTaskGroup(of: Verdict?.self) { group in
            group.addTask { await readTracks(url: url, headers: headers) }
            group.addTask {
                let ns = UInt64(max(0.5, timeout) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                return nil
            }
            var out = Verdict()
            if let first = await group.next(), let v = first {
                out = v
            }
            group.cancelAll()
            return out
        }
    }

    private static func readTracks(url: URL, headers: [String: String]?) async -> Verdict {
        var opts: [String: Any] = [:]
        if let headers, !headers.isEmpty {
            opts["AVURLAssetHTTPHeaderFieldsKey"] = headers
        }
        let asset = AVURLAsset(url: url, options: opts.isEmpty ? nil : opts)
        var out = Verdict()

        let tracks: [AVAssetTrack]
        if #available(iOS 16.0, *) {
            guard let t = try? await asset.load(.tracks) else { return out }
            tracks = t
        } else {
            tracks = asset.tracks
        }
        out.examined = true

        for t in tracks {
            // 这里必须用同步属性：AVAssetTrack 的异步属性那套在部分 SDK/工程设置下
            // 会报 “AVAsyncProperty<AVAssetTrack, AVMediaType?> has no member 'mediaType'”。
            // mediaType / languageCode / extendedLanguageTag 三个属性在 iOS 4 就有，
            // 只是在 iOS 16 起标了 deprecated（只是警告，不影响编过），稳妥优先。
            let mediaType: AVMediaType = t.mediaType
            let lang: String? = t.languageCode
            let ext: String? = t.extendedLanguageTag
            guard mediaType == .subtitle || mediaType == .text else { continue }
            if looksChinese(lang: lang, title: nil) || looksChinese(lang: ext, title: nil) {
                out.chinese = true
                return out
            }
        }
        return out
    }
}
