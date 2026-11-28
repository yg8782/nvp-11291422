import Foundation
import UIKit
import AVFoundation

/// Sophia Locke 专区（115 版）。
///
/// 口径（用户 2026-11-26）：
/// · 只收 **115 网盘里她本人的片**，走 115 直链播放（不再嵌原站播放器）；
/// · 只要 4K 与 1080P，720P / 480P 这些低画质直接丢；
/// · 同一部片存了好几份的（4K、1080、中字、不同组）**只留画质最高那一份**；
/// · 封面能抓厂商就厂商，抓不到就用**视频自己的画面**（115 那条流里截一帧）。
///
/// 为什么单独一份、不并进主库：她在 115 里的片名是各家上传者自己写的，
/// 主库那边靠番号 + 厂牌归并，这类片既没番号也不属于那八家系列，
/// 塞进去要么被别的区筛掉、要么跟别人的片并成一条。
enum SophiaVault {

    /// 这一条是不是她。
    ///
    /// 115 里的写法五花八门：`Sophia.Locke`、`sophialocke`、`Sophia Locke 4K`、
    /// 还有中文名「索菲娅 / 索菲亚」。三种都认。
    static func isSophia(_ it: VideoItem) -> Bool {
        // 片名 + 真文件名 + 目录/专区标签（115 里不少片是放在「Sophia Locke」目录下的，
        // 文件名本身不带她名字，只看片名会把那些漏掉）
        let raw = it.title + " " + it.fileName + " " + it.label + " " + it.tags.joined(separator: " ")
        let low = raw.lowercased()
        if low.contains("索菲亚") || low.contains("索菲娅") || low.contains("苏菲亚") { return true }
        let n = low.filter { $0.isLetter || $0.isNumber }
        if n.contains("sophialocke") { return true }
        return n.contains("sophia") && n.contains("locke")
    }

    /// 片库里这条是不是她的（扫盘时用来定「先探哪几条的真画质」）。
    ///
    /// 跟前台判断同一套口径：片名 / 目录标签里带她的名字就算。
    static func nameLooksHer(_ n: CloudLibrary.Node) -> Bool {
        let raw = n.title + " " + n.folder
        let low = raw.lowercased()
        if low.contains("索菲亚") || low.contains("索菲娅") || low.contains("苏菲亚") { return true }
        let flat = low.filter { $0.isLetter || $0.isNumber }
        return flat.contains("sophialocke") || (flat.contains("sophia") && flat.contains("locke"))
    }

    /// 画质档：3 = 4K，2 = 1080P，1 = 没写画质，-1 = 低画质（不要）
    ///
    /// 优先看 **115 报回来的真实高度**（`pxH`）：网盘里不少片挂在「4K」目录下、
    /// 片名也写着 4K，实际文件就是 1080 —— 真高度说了算。没有真高度才看片名。
    static func qualityRank(_ it: VideoItem) -> Int {
        if it.pxH >= 2000 { return 3 }
        if it.pxH >= 1000 { return 2 }
        if it.pxH > 0 && it.pxH < 700 { return -1 }
        let t = (it.title + " " + it.fileName + " " + it.res).lowercased()
        if t.contains("2160") || t.contains("4k") || t.contains("uhd") { return 3 }
        if t.contains("1080") || t.contains("fhd") { return 2 }
        if t.contains("720") || t.contains("480") || t.contains("360") || t.contains("576") { return -1 }
        return 1
    }

    static func qualityText(_ rank: Int, _ it: VideoItem) -> String {
        switch rank {
        case 3: return "4K"
        case 2: return "1080P"
        case 1: return it.res.isEmpty ? "画质未标" : it.res
        default: return it.res
        }
    }

    /// 去重用的键：同一部片存了 4K / 1080 / 中字 / 不同压制组 几份，键要一样。
    ///
    /// 有番号就用番号（最硬，`SSIS-001` 和 `ssis001` 归一成一个）。
    /// 她这批片多数没番号，那就把片名洗干净再比：站点水印、画质标、编码标、
    /// 中字/无码标、压制组尾巴全抹掉。以前用的是主库那套 identityKey，
    /// 它连「1080p」「中字」这些词都没清干净 —— 同一部片 4K 一份、1080 中字一份
    /// 就是两个键，专区里并排摆两张卡，用户看的「去重没做好」就是这个。
    static func dedupKey(_ it: VideoItem) -> String {
        let c = it.code.trimmingCharacters(in: .whitespacesAndNewlines)
        if !c.isEmpty {
            let k = JavCode.matchKey(c)
            if k.count >= 4 { return "code:" + k }
        }
        return nameKey(it)
    }

    /// 只按文件名归一，**不掺番号**。
    ///
    /// 欧美片那批本来就没有番号，`code` 是从文件名里猜出来的（`23 11 01` 这种
    /// 日期串有时会被当成番号的一部分），一旦拿它当键，同厂同日的不同片会被并成一部。
    /// 所以欧美区整区去重只认这条：站点水印 / 画质 / 编码 / 中字标 / 压制组尾巴全抹掉，
    /// 剩下片名本体再比。
    static func nameKey(_ it: VideoItem) -> String {
        var t = (it.fileName.isEmpty ? it.title : it.fileName).lowercased()
        // 只留字母数字和中文，其他符号一律当分隔
        var buf = ""
        for ch in t {
            if ch.isLetter || ch.isNumber { buf.append(ch) } else { buf.append(" ") }
        }
        t = buf
        let junk = ["2160p", "1080p", "720p", "480p", "360p", "4k", "uhd", "fhd", "hd",
                    "h264", "h265", "hevc", "x264", "x265", "avc", "aac", "ac3", "10bit", "8bit",
                    "hdr", "中字", "中文字幕", "简中", "繁中", "字幕", "无码", "破解", "流出",
                    "uncensored", "leak", "leaked", "p2p", "xxx", "mp4", "mkv", "mov", "avi",
                    "www", "98t", "la", "com", "net", "hhd800", "bvpp", "iris", "wm", "restored"]
        var words: [String] = []
        for w in t.split(separator: " ").map(String.init) {
            if junk.contains(w) { continue }
            if w.count == 1 && !w.allSatisfy({ $0.isNumber }) { continue }
            words.append(w)
        }
        let n = words.joined()
        if n.count >= 4 { return String(n.prefix(120)) }
        return it.identityKey.isEmpty ? it.id : it.identityKey
    }

    /// 从整份片单里挑出她的片：只留 115 直链的，去重、过滤低画质、4K 排前。
    static func pick(from all: [VideoItem]) -> [VideoItem] {
        var best: [String: (item: VideoItem, rank: Int)] = [:]
        for it in all {
            // 只认 115 里那份：这一格要的是「点开就走 115 直链」，别的源不掺和
            guard it.source == "115", !it.id.isEmpty else { continue }
            guard isSophia(it) else { continue }
            let rank = qualityRank(it)
            if rank < 0 { continue }                 // 720P 以下：直接丢
            let key = dedupKey(it)
            if let old = best[key] {
                // 同一部片：画质高的留下；画质一样就留体积大的（完整版）
                if rank > old.rank || (rank == old.rank && sizeBytes(it) > sizeBytes(old.item)) {
                    best[key] = (it, rank)
                }
            } else {
                best[key] = (it, rank)
            }
        }
        return best.values
            .sorted { a, b in
                if a.rank != b.rank { return a.rank > b.rank }   // 4K 先，其次 1080P
                if a.item.date != b.item.date { return a.item.date > b.item.date }
                return a.item.title < b.item.title
            }
            .map { $0.item }
    }

    static func sizeBytes(_ it: VideoItem) -> Int64 { Int64(it.sizeBytes) }

    /// 带缓存的挑片：界面每画一次都要数字（头上一行统计、分页判断），
    /// 三千多条每次重挑一遍是白烧 —— 片单没变就直接拿上次那份。
    private static var cacheKey = ""
    private static var cacheList: [VideoItem] = []

    static func pickCached(from all: [VideoItem]) -> [VideoItem] {
        let key = "\(all.count)|\(all.first?.id ?? "")|\(all.last?.id ?? "")"
        if key == cacheKey { return cacheList }
        let list = pick(from: all)
        cacheKey = key
        cacheList = list
        return list
    }

    /// 体积写成 12.3 GB / 856 MB
    static func sizeText(_ it: VideoItem) -> String {
        let b = it.sizeBytes
        guard b > 0 else { return "" }
        let gb = Double(b) / 1_073_741_824
        if gb >= 1 { return String(format: "%.2f GB", gb) }
        return String(format: "%.0f MB", Double(b) / 1_048_576)
    }

    // MARK: - 封面：厂商优先，抓不到就用视频自己的画面

    /// 已经截好的那一帧（走的是通用那套：115 里哪一格都能用）。
    static func existingFrame(for pickcode: String) -> String? {
        CloudFrameCover.existing(pickcode)?.path
    }
}
