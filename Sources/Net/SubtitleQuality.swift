import Foundation

/// 一条在线字幕挂到画面前，先分清它到底是「错误」还是「无用」。
///
/// 以前只有一个「过 / 不过」，用户看到的永远是「没字幕」——不知道是挂错了、
/// 还是这条本来就没价值。这两件事其实完全不同：
///
///   · **错误**：字幕本身可能是好字幕，但跟这部片对不上。
///     时间轴整体偏移、只覆盖前半部、首句十几分钟后才出、句子倒着走、
///     整段塞进一句、编码坏掉——挂上去就是错位，比没字幕还糟。
///   · **无用**：跟片子对得上，但文本本身没价值。
///     只有几十句碎渣、中文只有一半（日文没译完）、整片重复同一句、
///     满屏水印广告、一句只有一两个字。
///
/// 两类都要拦，但拦的理由分开记，诊断面板上要能看出是哪一类：
/// 「错误」说明换个源可能还有救，「无用」说明这个源给的东西不行。
enum SubtitleQuality {

    enum Kind {
        /// 能挂
        case usable
        /// 跟这部片对不上（时间轴 / 覆盖 / 编码）
        case wrong
        /// 文本本身不值得看（碎 / 混语言 / 重复 / 广告）
        case useless
    }

    struct Report {
        var kind: Kind
        var score: Int
        /// 判定理由，按严重程度排，诊断面板直接读
        var reasons: [String]
        var cues: Int
        var first: Double
        var last: Double
        /// 有汉字的句子占比
        var hanRatio: Double
        /// 重复句占比
        var dupRatio: Double
        /// 水印 / 广告行占比
        var adRatio: Double
        /// 假名字数 / (汉字 + 假名)
        var kanaRatio: Double

        var ok: Bool { kind == .usable }

        var label: String {
            switch kind {
            case .usable: return "可用"
            case .wrong: return "错误"
            case .useless: return "无用"
            }
        }

        /// 一句话人话，状态行和日志都用它
        var note: String {
            switch kind {
            case .usable:
                return "可用（\(cues) 句 · \(SubtitleHealth.clock(last)) · \(score) 分）"
            case .wrong:
                return "判为错误字幕：" + reasons.prefix(2).joined(separator: "、")
            case .useless:
                return "判为无用字幕：" + reasons.prefix(2).joined(separator: "、")
            }
        }
    }

    // MARK: - 判定

    /// - Parameters:
    ///   - text: 解出来的 SRT/ASS 文本
    ///   - duration: 视频真实片长（秒），0 = 不知道
    ///   - code: 番号，空 = 欧美片
    ///   - name: 字幕条目名（诊断用）
    static func check(_ text: String, duration: Double, code: String = "", name: String = "") -> Report {
        let cues = SubtitleCrossCheck.parse(text)
        var wrong: [String] = []
        var useless: [String] = []
        var score = 100

        guard cues.count >= 3 else {
            return Report(kind: .useless, score: 0,
                          reasons: ["只有 \(cues.count) 句，解析不出内容"], cues: cues.count,
                          first: 0, last: 0, hanRatio: 0, dupRatio: 0, adRatio: 0, kanaRatio: 0)
        }

        // ── 逐句统计 ─────────────────────────────────────────────
        var han = 0
        var kana = 0
        var hanCues = 0
        var adCues = 0
        var garble = 0
        var tooLong = 0
        var bytes = 0
        var texts: [String] = []

        for c in cues {
            let t = c.text
            guard !t.isEmpty else { continue }
            texts.append(t)
            var h = 0
            var k = 0
            for ch in t {
                guard let sc = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { continue }
                let v = sc.value
                if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                    h += 1
                } else if (0x3040...0x30FF).contains(v) {
                    k += 1
                }
                if v == 0xFFFD { garble += 1 }
            }
            han += h
            kana += k
            if h >= 3 { hanCues += 1 }
            if t.count > 220 { tooLong += 1 }
            if t.contains("锟斤拷") { garble += 1 }
            if isAdLine(t, han: h) { adCues += 1 }
            bytes += t.utf8.count
        }

        let n = max(1, texts.count)
        let hanRatio = Double(hanCues) / Double(n)
        let dupRatio = 1 - Double(Set(texts).count) / Double(n)
        let adRatio = Double(adCues) / Double(n)
        let kanaRatio = (han + kana) > 0 ? Double(kana) / Double(han + kana) : 0
        let first = cues.first?.start ?? 0
        let last = cues.map { $0.end }.max() ?? 0

        // ── 一类：错误（跟这部片对不上）──────────────────────────
        if garble > 0 {
            wrong.append("编码坏了（\(garble) 处乱码）")
            score -= 40
        }
        if tooLong > 0 {
            wrong.append("有 \(tooLong) 句超过 220 字，像整段塞进一句")
            score -= 25
        }

        // 时间轴：必须单调、不能大面积重叠
        var back = 0
        var overlap = 0
        for i in 1..<cues.count {
            if cues[i].start + 0.05 < cues[i - 1].start { back += 1 }
            if cues[i].start < cues[i - 1].end - 0.5 { overlap += 1 }
        }
        let backRatio = Double(back) / Double(cues.count)
        let overlapRatio = Double(overlap) / Double(cues.count)
        if backRatio > 0.05 {
            wrong.append("时间轴有 \(back) 处倒着走")
            score -= 35
        } else if back > 0 {
            score -= 8
        }
        if overlapRatio > 0.25 {
            wrong.append("有 \(Int(overlapRatio * 100))% 的句子时间重叠")
            score -= 25
        } else if overlapRatio > 0.12 {
            score -= 10
        }

        // 片长核对（最硬的依据）：覆盖不到一半、拖出片尾、首句太晚，都是别的片 / 别的剪辑
        if duration > 90 {
            let gapTail = (last - duration) / duration
            if gapTail > 0.12 {
                wrong.append("末句 \(clock(last)) 超出片长 \(clock(duration))")
                score -= 40
            }
            if last < duration * 0.55 {
                wrong.append("只覆盖到 \(clock(last))，片子全长 \(clock(duration))")
                score -= 45
            }
            if first > max(150, duration * 0.12) {
                wrong.append("首句 \(clock(first)) 才出来，对不上开头")
                score -= 25
            }
        } else if last < 240 {
            wrong.append("整条只到 \(clock(last))")
            score -= 30
        }

        // ── 二类：无用（文本本身没价值）──────────────────────────
        if cues.count < 40 {
            useless.append("句数太少（\(cues.count) 句）")
            score -= 25
        }
        if hanRatio < 0.45 {
            useless.append("中文只占 \(Int(hanRatio * 100))%，像外文字幕")
            score -= 40
        } else if hanRatio < 0.6 {
            useless.append("中文占比偏低（\(Int(hanRatio * 100))%）")
            score -= 12
        }
        if kanaRatio > 0.35 {
            useless.append("日文没译完（假名占 \(Int(kanaRatio * 100))%）")
            score -= 35
        } else if kanaRatio > 0.15 {
            score -= 10
        }
        if dupRatio > 0.35 {
            useless.append("重复句占 \(Int(dupRatio * 100))%")
            score -= 30
        } else if dupRatio > 0.2 {
            score -= 10
        }
        if Set(texts).count < 8 {
            useless.append("去掉重复只剩 \(Set(texts).count) 句")
            score -= 30
        }
        if adRatio > 0.2 {
            useless.append("水印 / 广告行占 \(Int(adRatio * 100))%")
            score -= 30
        } else if adRatio > 0.1 {
            score -= 10
        }
        if bytes > 0, bytes / n < 2 {
            useless.append("每句平均不到 2 个字")
            score -= 25
        }

        score = max(0, min(100, score))
        let report: Report
        if !wrong.isEmpty {
            report = Report(kind: .wrong, score: score, reasons: wrong + useless,
                            cues: cues.count, first: first, last: last,
                            hanRatio: hanRatio, dupRatio: dupRatio,
                            adRatio: adRatio, kanaRatio: kanaRatio)
        } else if !useless.isEmpty || score < 60 {
            report = Report(kind: .useless, score: score,
                            reasons: useless.isEmpty ? ["综合分只有 \(score)"] : useless,
                            cues: cues.count, first: first, last: last,
                            hanRatio: hanRatio, dupRatio: dupRatio,
                            adRatio: adRatio, kanaRatio: kanaRatio)
        } else {
            report = Report(kind: .usable, score: score, reasons: [],
                            cues: cues.count, first: first, last: last,
                            hanRatio: hanRatio, dupRatio: dupRatio,
                            adRatio: adRatio, kanaRatio: kanaRatio)
        }
        _ = code
        _ = name
        return report
    }

    /// 水印 / 广告行：**整行几乎没实质台词**，又带着站点、群、下载之类的标记。
    /// 台词里出现「下载」这种词很正常，所以必须两个条件同时成立才算。
    private static func isAdLine(_ t: String, han: Int) -> Bool {
        guard han < 6 else { return false }
        let low = t.lowercased()
        let marks = ["www.", "http://", "https://", ".com", ".net", ".org", ".la",
                     "加群", "qq群", "微信", "telegram", "t.me/", "98t", "sehuatang",
                     "javzimu", "首发", "盗帖", "更多精彩", "字幕组", "原创翻译", "转载请注明",
                     "广告", "下载地址", "扫码", "关注公众号"]
        for m in marks where low.contains(m) { return true }
        return false
    }

    static func clock(_ s: Double) -> String { SubtitleHealth.clock(s) }
}
