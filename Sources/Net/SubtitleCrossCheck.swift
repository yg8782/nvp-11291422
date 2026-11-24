import Foundation

/// 字幕的双重把关：一条字幕挂到画面上之前，先过两关。
///
/// 第一关「严格自检」：这条字幕本身像不像这部片的中文字幕。
///   中文占比、句数、时长对不上、时间轴乱序、整段重复、乱码——一律判死，
///   不挂。宁可这一部没字幕，也不能挂一条看着像中文、其实是别的片的。
///
/// 第二关「双源核对」：两个互相独立的站（中文字幕站 + JAV 字幕库）
///   都给了同一部片的字幕，就比时间轴和文本：
///   时间轴对得上（同一版剪辑）、文本对得上（同源译制）→ 判「一致」，
///   直接以最高权重挂上，不再让机翻来抢。
///   只有一个站有 → 回到第一关，过了就挂，注明「单源」。
enum SubtitleCrossCheck {

    // MARK: - 自检

    struct Audit {
        var ok: Bool
        var score: Int          // 0...100
        var reasons: [String]   // 没过的原因（诊断面板直接读）
        var note: String
    }

    /// 严格自检。`duration` 未知传 0；`code` 为空表示欧美片。
    static func audit(_ srt: String, duration: Double, code: String, name: String) -> Audit {
        let cues = parse(srt)
        var fail: [String] = []
        var score = 100

        guard cues.count >= 20 else {
            return Audit(ok: false, score: 0, reasons: ["只有 \(cues.count) 条字幕，不完整"],
                         note: "不完整")
        }
        if cues.count < 40 {
            fail.append("句数偏少（\(cues.count)）")
            score -= 25
        }

        // 中文占比：把每句都拆开，中文占不到一半基本是挂错片或者英文字幕
        var hanCount = 0
        var totalCues = 0
        var longCount = 0
        var garble = 0
        var texts: [String] = []
        for c in cues {
            let t = c.text
            if t.isEmpty { continue }
            totalCues += 1
            let h = hanCharacters(t)
            if h >= 4 { hanCount += 1 }
            if t.count > 220 { longCount += 1 }
            if t.contains("\u{FFFD}") || t.contains("锟斤拷") { garble += 1 }
            texts.append(t)
        }
        guard totalCues >= 20 else {
            return Audit(ok: false, score: 0, reasons: ["有效句子太少"], note: "无效")
        }
        let hanRatio = Double(hanCount) / Double(totalCues)
        if hanRatio < 0.45 {
            fail.append("中文只占 \(Int(hanRatio * 100))%，像外文字幕")
            score -= 45
        } else if hanRatio < 0.6 {
            fail.append("中文占比偏低（\(Int(hanRatio * 100))%）")
            score -= 15
        }
        if longCount > 0 {
            fail.append("有 \(longCount) 句过长，像把整段塞进一句")
            score -= 10
        }
        if garble > 0 {
            fail.append("有乱码（\(garble) 句）")
            score -= 30
        }

        let r = range(cues)
        // 时长核对：这条字幕覆盖的时长要跟片子对得上，对不上就是别的片 / 别的剪辑
        if duration > 90 {
            let tail = abs(r.end - duration) / duration
            if tail > 0.12 {
                fail.append("末句 \(clock(r.end)) 跟片长 \(clock(duration)) 差太多")
                score -= 45
            } else if tail > 0.06 {
                score -= 15
            }
            if r.start > max(150, duration * 0.12) {
                fail.append("首句 \(clock(r.start)) 才出来，对不上开头")
                score -= 20
            }
        } else if r.end < 240 {
            fail.append("整条只覆盖到 \(clock(r.end))")
            score -= 30
        }

        // 时间轴必须单调
        var back = 0
        for i in 1..<cues.count where cues[i].start + 0.01 < cues[i - 1].start { back += 1 }
        let backRatio = Double(back) / Double(cues.count)
        if backRatio > 0.05 {
            fail.append("时间轴有 \(back) 处倒着走")
            score -= 35
        } else if back > 0 {
            score -= 8
        }

        // 重复：同一句反复出现，是那种「一句一屏」的坏字幕
        let uniq = Set(texts)
        let dupRatio = texts.isEmpty ? 0 : 1 - Double(uniq.count) / Double(texts.count)
        if dupRatio > 0.35 {
            fail.append("重复句占 \(Int(dupRatio * 100))%")
            score -= 30
        } else if dupRatio > 0.2 {
            score -= 10
        }

        // 番号核对（日本区）：文件名/条目里有番号，字幕里至少得沾点关系，
        // 蹭不出番号就不强求——很多中文字幕不写番号
        _ = code
        _ = name

        score = max(0, min(100, score))
        let ok = fail.isEmpty && score >= 60
        return Audit(ok: ok, score: score, reasons: fail,
                     note: ok ? "自检通过（\(score) 分）" : "自检没过：" + fail.prefix(2).joined(separator: "、"))
    }

    // MARK: - 双源核对

    struct Verdict {
        var agree: Bool
        var score: Double        // 0...1
        var note: String
    }

    /// 两条字幕是不是同一部片、同一个译制。
    /// 只比三样：时间轴是否吻合（同一剪辑）、句数是否接近、文本是否同源。
    static func agree(_ a: String, _ b: String, duration: Double) -> Verdict {
        let ca = parse(a), cb = parse(b)
        guard ca.count >= 20, cb.count >= 20 else {
            return Verdict(agree: false, score: 0, note: "有一边句数太少，没法比")
        }
        let ra = range(ca), rb = range(cb)
        let span = max(60, max(ra.end, rb.end))
        let endDiff = abs(ra.end - rb.end) / span
        let startDiff = abs(ra.start - rb.start) / span
        let timeScore = max(0, 1 - (endDiff * 6 + startDiff * 2))

        let nRatio = Double(min(ca.count, cb.count)) / Double(max(ca.count, cb.count))
        let countScore = max(0, 1 - abs(1 - nRatio) * 3)

        // 文本相似：a 里均匀抽 60 条，按开始时间在 b 里找最近的一条，比字面
        var sims: [Double] = []
        let step = max(1, ca.count / 60)
        var i = 0
        while i < ca.count {
            let cue = ca[i]
            if let near = nearest(cb, cue.start, window: 2.2) {
                sims.append(similarity(cue.text, near.text))
            }
            i += step
        }
        let matchRatio = Double(sims.count) / Double(max(1, (ca.count + step - 1) / step))
        let avgSim = sims.isEmpty ? 0 : sims.reduce(0, +) / Double(sims.count)
        let textScore = avgSim * min(1, matchRatio * 1.4)

        var total = timeScore * 0.45 + countScore * 0.15 + textScore * 0.40
        // 片长已知时再压一道：两条都得跟片子对得上才是真一致
        if duration > 90 {
            let da = abs(ra.end - duration) / duration
            let db = abs(rb.end - duration) / duration
            if da > 0.1 || db > 0.1 { total *= 0.5 }
        }
        let agree = total >= 0.52 && timeScore >= 0.55

        let pct = Int(total * 100)
        let t = Int(timeScore * 100)
        let s = Int(avgSim * 100)
        let note = agree
            ? "两站一致（时间轴 \(t)% · 文本相似 \(s)%）"
            : "两站对不上（时间轴 \(t)% · 文本相似 \(s)% · 合 \(pct)%）"
        return Verdict(agree: agree, score: total, note: note)
    }

    // MARK: - 解析

    struct Cue {
        var start: Double
        var end: Double
        var text: String
    }

    static func parse(_ srt: String) -> [Cue] {
        let raw = srt.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var out: [Cue] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if let (s, e) = timeRange(line) {
                var text = ""
                var j = i + 1
                while j < lines.count {
                    let l = lines[j].trimmingCharacters(in: .whitespaces)
                    if l.isEmpty || lines[j].contains("-->") { break }
                    text += (text.isEmpty ? "" : " ") + lines[j]
                    j += 1
                }
                out.append(Cue(start: s, end: e, text: clean(text)))
                i = max(j, i + 1)
            } else {
                i += 1
            }
        }
        return out
    }

    static func timeRange(_ line: String) -> (Double, Double)? {
        guard line.contains("-->") else { return nil }
        let parts = line.components(separatedBy: "-->")
        guard parts.count == 2 else { return nil }
        guard let a = clockValue(parts[0]), let b = clockValue(parts[1]) else { return nil }
        return (a, b)
    }

    /// "00:01:02,500" / "0:01:02.5" / "62.5" 都能认
    static func clockValue(_ s: String) -> Double? {
        var t = s.trimmingCharacters(in: .whitespaces)
        if let cut = t.firstIndex(where: { $0 == " " }) { t = String(t[t.startIndex..<cut]) }
        t = t.replacingOccurrences(of: ",", with: ".")
        let bits = t.split(separator: ":")
        guard !bits.isEmpty else { return nil }
        func num(_ x: Substring) -> Double? { Double(x) }
        switch bits.count {
        case 3:
            guard let h = num(bits[0]), let m = num(bits[1]), let sec = num(bits[2]) else { return nil }
            return h * 3600 + m * 60 + sec
        case 2:
            guard let m = num(bits[0]), let sec = num(bits[1]) else { return nil }
            return m * 60 + sec
        case 1:
            return num(bits[0])
        default:
            return nil
        }
    }

    static func clean(_ s: String) -> String {
        var t = s
        // 去 HTML / ASS 标签
        while let a = t.firstIndex(of: "<"), let b = t[a...].firstIndex(of: ">") {
            t.removeSubrange(a...b)
        }
        while let a = t.firstIndex(of: "{"), let b = t[a...].firstIndex(of: "}") {
            t.removeSubrange(a...b)
        }
        return t.replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func hanCharacters(_ s: String) -> Int {
        var n = 0
        for u in s.unicodeScalars {
            if (0x4E00...0x9FFF).contains(u.value) || (0x3400...0x4DBF).contains(u.value) { n += 1 }
        }
        return n
    }

    static func range(_ cues: [Cue]) -> (start: Double, end: Double) {
        guard !cues.isEmpty else { return (0, 0) }
        var start = Double.greatestFiniteMagnitude
        var end = 0.0
        for c in cues {
            if c.start < start { start = c.start }
            if c.end > end { end = c.end }
        }
        if start == .greatestFiniteMagnitude { start = 0 }
        return (start, end)
    }

    private static func nearest(_ cues: [Cue], _ t: Double, window: Double) -> Cue? {
        // cues 是有序的，二分找最近
        var lo = 0, hi = cues.count - 1
        var best: Cue?
        var bestD = Double.greatestFiniteMagnitude
        while lo <= hi {
            let mid = (lo + hi) / 2
            let d = abs(cues[mid].start - t)
            if d < bestD { bestD = d; best = cues[mid] }
            if cues[mid].start < t { lo = mid + 1 } else { hi = mid - 1 }
        }
        guard let b = best, bestD <= window else { return nil }
        return b
    }

    /// 字面相似度：去标点空白后取二元组，做 Jaccard。
    /// 不同译制的人名地名会变，二元组比整句比更稳。
    static func similarity(_ a: String, _ b: String) -> Double {
        let x = gram(a), y = gram(b)
        if x.isEmpty || y.isEmpty { return 0 }
        let inter = x.intersection(y).count
        let uni = x.union(y).count
        guard uni > 0 else { return 0 }
        return Double(inter) / Double(uni)
    }

    private static func gram(_ s: String) -> Set<String> {
        let keep = s.unicodeScalars.filter { u in
            let v = u.value
            if v < 0x20 { return false }
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) { return true }
            if (0x30...0x39).contains(v) { return true }
            if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) { return true }
            return false
        }
        let text = String(String.UnicodeScalarView(keep)).lowercased()
        let chars = Array(text)
        guard chars.count >= 2 else { return Set(chars.map(String.init)) }
        var out = Set<String>()
        for i in 0..<(chars.count - 1) {
            out.insert(String(chars[i...(i + 1)]))
        }
        return out
    }

    private static func clock(_ t: Double) -> String {
        let s = max(0, Int(t))
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}
