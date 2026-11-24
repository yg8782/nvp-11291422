import Foundation

/// 一份中文字幕到底撑不撑得起整部片。
///
/// 以前「本地已有 · 直接挂」只看文件名命中就给 100 分，从来不看里面有多少句、到哪一秒。
/// 结果三种情况全部被当成"这部电影有字幕"：
/// · 精译只看了半部就退出，存下来的半份存档（前十几分钟有，后面一句没有）；
/// · 字幕只覆盖片头（预告、片花那种）；
/// · 文件在、时间轴坏了，一句都解析不出来。
/// 挂上这三种以后，自动听译那条链会被"已经有中文字幕"永久挡住，
/// 屏幕上就从某一分钟开始一路空到片尾——这就是「丢字幕」最硬的一个来源。
///
/// 现在先体检再用：够用就直接挂；只是半份就把话说明白，播到断口自动交给听译接着出。
struct SubtitleHealth {
    enum Verdict {
        /// 撑得住整部片
        case good
        /// 只翻到中途（半份存档最常见）
        case partial
        /// 中间有很长一段完全没有字幕
        case holed
        /// 一句都解析不出来
        case empty
    }

    let cues: Int
    let first: Double
    let last: Double
    /// 最长的一次断层（秒）；没有明显断层就是 0
    let gap: Double
    /// 断层从哪一秒开始
    let gapAt: Double
    /// 最后一句 / 片长。片长不知道时按 1 算
    let coverage: Double
    let duration: Double
    /// 每句的起止，用来回答「此刻画面上该不该有字」
    let spans: [ClosedRange<Double>]
    let verdict: Verdict

    /// 撑不到片尾：半份，或者中间空了一大段。
    /// 这种字幕可以挂——前面那段确实能用——但不能拿它当"这部已经有字幕了"
    /// 去拦住后面的听译。
    var shortOfWhole: Bool { verdict == .partial || verdict == .holed }

    /// 一句话人话摘要，面板和闪一下的提示都用它
    var summary: String {
        switch verdict {
        case .empty:
            return "本地那条字幕是空的（一句都没解析出来）"
        case .partial:
            var s = "本地字幕只有 \(cues) 句 · 到 \(Self.clock(last)) 就没了"
            if duration > 120 { s += "（全长 \(Self.clock(duration))）" }
            return s
        case .holed:
            return "本地字幕 \(cues) 句 · \(Self.clock(gapAt)) 起空了 \(Int((gap / 60).rounded())) 分钟"
        case .good:
            return "本地字幕 \(cues) 句 · 到 \(Self.clock(last))"
        }
    }

    // MARK: - 判定

    /// 同一份文件同一条片长只解析一次：开播那段本来就在抢主线程，
    /// 一份两千句的 srt 已经被解析一遍（判断挂不挂）就够，不要再解析第二遍。
    private static var cache: [String: SubtitleHealth] = [:]
    private static let cacheLock = NSLock()

    static func check(path: String, duration: Double) -> SubtitleHealth {
        let stamp = ((try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(path)#\(Int(stamp))#\(Int(duration))"
        cacheLock.lock()
        if let hit = cache[key] { cacheLock.unlock(); return hit }
        cacheLock.unlock()

        let text = (try? String(contentsOfFile: path, encoding: .utf8))
            ?? (try? String(contentsOfFile: path))
            ?? ""
        let h = check(text: text, duration: duration)
        cacheLock.lock()
        if cache.count > 40 { cache.removeAll() }
        cache[key] = h
        cacheLock.unlock()
        return h
    }

    static func check(text: String, duration: Double) -> SubtitleHealth {
        let cues = SubtitleSearch.parseCues(text)
        guard !cues.isEmpty else {
            return SubtitleHealth(cues: 0, first: 0, last: 0, gap: 0, gapAt: 0,
                                  coverage: 0, duration: max(0, duration), spans: [], verdict: .empty)
        }
        let first = cues.first?.start ?? 0
        let spans = cues.map { $0.start...max($0.start, $0.end) }
        let last = cues.map { $0.end }.max() ?? 0

        // 相邻两句之间最长的一段空白。片尾到结束那一大段不算——那本来就没台词。
        var gap = 0.0
        var gapAt = 0.0
        var prev = cues[0]
        for c in cues.dropFirst() {
            let d = c.start - prev.end
            if d > gap {
                gap = d
                gapAt = prev.end
            }
            prev = c
        }

        let dur = duration > 1 ? duration : 0
        let coverage = dur > 0 ? min(1.0, last / dur) : 1.0

        // 判顺序：空 → 半份 → 中间断层 → 能用
        if dur > 120, last < dur * 0.75 {
            return SubtitleHealth(cues: cues.count, first: first, last: last, gap: gap, gapAt: gapAt,
                                  coverage: coverage, duration: dur, spans: spans, verdict: .partial)
        }
        // 片长不知道（115 直链起播那一刻常常报不出来）时，只靠"到底有几句"兜一下：
        // 一场正经片子怎么也有几百句，二十来句那种基本是半份或片头字幕
        if dur <= 1, cues.count < 12, last < 300 {
            return SubtitleHealth(cues: cues.count, first: first, last: last, gap: gap, gapAt: gapAt,
                                  coverage: coverage, duration: dur, spans: spans, verdict: .partial)
        }
        // 断层：两分半以上完全没字，而且不在片头也不在片尾
        if gap >= 150, gapAt > 60, (dur <= 0 || gapAt < dur - 60) {
            return SubtitleHealth(cues: cues.count, first: first, last: last, gap: gap, gapAt: gapAt,
                                  coverage: coverage, duration: dur, spans: spans, verdict: .holed)
        }
        return SubtitleHealth(cues: cues.count, first: first, last: last, gap: gap, gapAt: gapAt,
                              coverage: coverage, duration: dur, spans: spans, verdict: .good)
    }

    /// 这一秒画面上到底有没有字（面板「此刻有字/无字」就靠它）。
    /// 二分查，面板高刷的时候也不心疼。
    func hasText(at t: Double) -> Bool {
        guard !spans.isEmpty, t >= 0 else { return false }
        var lo = 0
        var hi = spans.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let s = spans[mid]
            if t < s.lowerBound { hi = mid - 1 }
            else if t > s.upperBound { lo = mid + 1 }
            else { return true }
        }
        return false
    }

    static func clock(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "00:00" }
        let total = Int(s.rounded())
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
