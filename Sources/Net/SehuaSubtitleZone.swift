import Foundation
import WebKit

/// 色花堂「自译字幕区 / 自提字幕区」的核对层。
///
/// 为什么要有这一层：
///   中文字幕站（javzimu）给的字幕，是按番号搜出来的——站上的搜索是模糊的，
///   同一部片可能有十几个版本，也有挂着这个番号、正文却是别部片的条目。
///   以前客户端只能靠「番号对上 + 时长对得上」自己判断，遇到剪辑接近的两部片
///   仍然会挂错。色花堂那两个字幕区是真人译制 / 真人提取的字幕，
///   帖子里写着番号、附件名、行数——拿它当第三方凭证，等于多一双眼睛替你把关。
///
/// 三档门禁（设置里可切）：
///   · **凭证一致**（默认）：自译区 / 自提区里存在同番号的中文字幕帖 → 才挂。
///   · **文本一致**：必须真的把色花堂那一份字幕正文取下来，与本条逐句比过、
///     时间轴和文本都一致 → 才挂。（附件下载需要色花堂登录态，
///     没登录时拿不到正文，这一档就会一直不挂——所以默认不是它。）
///   · **不核对**：只走本机质检。
///
/// 取不到的边界写在这里，省得以后又猜：
///   · 色花堂开了 Cloudflare，机房 IP 一律 403，只能在 App 的网页内核里翻；
///   · 列表页、帖子标题、附件名、附件大小和行数说明**不用登录就能看到**；
///   · 附件正文（真正的 srt / zip）**要登录**才给，未登录返回的是 Discuz 提示页。
enum SehuaSubtitleZone {

    // MARK: - 设置

    private static let onKey = "nv.shtsub.on"
    private static let selfKey = "nv.shtsub.self"
    private static let grabKey = "nv.shtsub.grab"
    private static let shareKey = "nv.shtsub.share"
    private static let pagesKey = "nv.shtsub.pages"
    private static let modeKey = "nv.shtsub.mode"

    /// 门禁档位
    enum Mode: Int {
        /// 色花堂有同番号字幕帖就算过（默认）
        case attest = 0
        /// 必须拿到色花堂那份正文并比对一致（要登录态）
        case text = 1
        /// 不核对，只走本机质检
        case off = 2

        var title: String {
            switch self {
            case .attest: return "与色花堂一致才挂（凭证）"
            case .text: return "与色花堂逐句一致才挂（文本）"
            case .off: return "不核对色花堂"
            }
        }

        var hint: String {
            switch self {
            case .attest:
                return "自译区 / 自提区里有这个番号的中文字幕帖，才允许挂，默认这一档。"
            case .text:
                return "必须把色花堂那份字幕本体取下来逐句比过才挂。附件要登录才给，没登录等于一直不挂。"
            case .off:
                return "只过本机质检（错误 / 无用），不跟色花堂比。挂得最多，也最容易碰上站上错条目。"
            }
        }
    }

    static var enabled: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: onKey) == nil { return true }
            return d.bool(forKey: onKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: onKey)
            UserDefaults.standard.synchronize()
        }
    }

    /// 自译字幕区（默认 forum-146）
    static var selfBoard: String {
        get { board(selfKey, "forum-146-1.html") }
        set { UserDefaults.standard.set(cleanBoard(newValue), forKey: selfKey) }
    }

    /// 自提字幕区（默认 forum-145）
    static var grabBoard: String {
        get { board(grabKey, "forum-145-1.html") }
        set { UserDefaults.standard.set(cleanBoard(newValue), forKey: grabKey) }
    }

    /// 字幕分享区（默认 forum-121）。只在上面两个区都没命中时当补充凭证。
    static var shareBoard: String {
        get { board(shareKey, "forum-121-1.html") }
        set { UserDefaults.standard.set(cleanBoard(newValue), forKey: shareKey) }
    }

    /// 每区翻几页（默认 4）。翻得越多越慢，命中越全。
    static var pages: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: pagesKey)
            return v > 0 ? min(12, v) : 4
        }
        set { UserDefaults.standard.set(max(1, min(12, newValue)), forKey: pagesKey) }
    }

    static var mode: Mode {
        get { Mode(rawValue: UserDefaults.standard.integer(forKey: modeKey)) ?? .attest }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: modeKey) }
    }

    private static func board(_ key: String, _ fallback: String) -> String {
        let v = (UserDefaults.standard.string(forKey: key) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty ? fallback : v
    }

    private static func cleanBoard(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    // MARK: - 结论

    struct ZoneHit {
        /// 自译 / 自提 / 分享
        var zone: String
        var title: String
        var url: String
        /// 帖子里的附件名（GDTM-190.zip 这种），列表页看不到，进帖才知道
        var attachment: String = ""
        /// 帖子里写的行数 / 文件大小说明
        var detail: String = ""
        /// 拿到的字幕正文（要登录才拿得到，多数时候是空）
        var text: String = ""
    }

    struct Attestation {
        var code: String = ""
        var hits: [ZoneHit] = []
        /// 真正取到的字幕正文（text 档才用得上）
        var text: String = ""
        var textFrom: String = ""
        /// 一共翻了多少条帖子
        var scanned: Int = 0
        var note: String = ""

        /// 自译区或自提区命中（这两个区是真人译制 / 真人提取，凭证最硬）
        var mainHit: ZoneHit? {
            hits.first { $0.zone == "自译" || $0.zone == "自提" }
        }
        /// 只有分享区命中也算，但要标出来
        var shareOnly: Bool {
            !hits.isEmpty && mainHit == nil
        }
        var zonesHit: [String] {
            var out: [String] = []
            for h in hits where !out.contains(h.zone) { out.append(h.zone) }
            return out
        }
        var line: String {
            if hits.isEmpty { return "色花堂字幕区没找到同番号帖" }
            let z = zonesHit.joined(separator: " / ")
            var s = "色花堂 \(z) 区有同番号字幕"
            if let h = mainHit, !h.attachment.isEmpty { s += "（\(h.attachment)）" }
            if !text.isEmpty { s += " · 已取到正文" }
            return s
        }
    }

    /// 最近一次结论，诊断面板 / 状态行直接读
    @MainActor private(set) static var lastNote = ""

    // MARK: - 缓存（同一部片连续开播不要重复翻站）

    @MainActor private static var cache: [String: (at: Date, att: Attestation)] = [:]
    @MainActor private static var boardCache: [String: (at: Date, rows: [(title: String, url: String)])] = [:]
    @MainActor private static var failStreak = 0
    @MainActor private static var cooldownUntil: Date?

    // MARK: - 对外入口：门禁

    /// 这一档到底要不要为它花时间（不核对 / 没开就直接跳过，省掉十几秒）
    static var wantsCheck: Bool { enabled && mode != .off }

    /// 一条中文字幕站给的候选，能不能挂（自己翻一遍站）
    /// - Returns: ok = 放行；note = 一行结论（进 Match.note / 诊断面板）
    @MainActor
    static func gate(text: String, code: String, name: String, duration: Double,
                     budget: Double = 18) async -> (ok: Bool, note: String) {
        let m = mode
        guard enabled, m != .off else {
            return (true, m == .off ? "色花堂核对已关" : "色花堂核对没开")
        }
        guard !code.isEmpty || !name.isEmpty else {
            return (true, "没有番号也没有片名，跳过色花堂核对")
        }
        let att = await attest(code: code, name: name, needText: m == .text, budget: budget)
        return verdict(att, text: text, duration: duration)
    }

    /// 拿已有的核对结论判放行。播放链路会先把 attest 预热跑起来，
    /// 到这里只做纯判断，不再花时间。
    static func verdict(_ att: Attestation, text: String, duration: Double) -> (ok: Bool, note: String) {
        switch mode {
        case .off:
            return (true, "色花堂核对已关")
        case .text:
            // 要真文本：取不到 = 不放行
            guard !att.text.isEmpty else {
                return (false, "色花堂正文没取到（附件要登录），按「文本一致」这档先不挂")
            }
            let v = SubtitleCrossCheck.agree(text, att.text, duration: duration)
            return (v.agree,
                    v.agree ? "与色花堂《\(att.textFrom)》逐句一致 · \(v.note)"
                            : "与色花堂《\(att.textFrom)》对不上 · \(v.note)")
        case .attest:
            if let hit = att.mainHit {
                var note = "色花堂\(hit.zone)区有同番号字幕"
                if !hit.attachment.isEmpty { note += "（\(hit.attachment)）" }
                if !att.text.isEmpty { note += " · 正文已取到" }
                return (true, note)
            }
            if att.shareOnly, let hit = att.hits.first {
                return (true, "色花堂分享区有同番号字幕（\(hit.title.prefix(18))）")
            }
            // 一条都没有：按用户要求「必须一致才可加载」，这一条先不挂
            let why = att.scanned == 0
                ? "色花堂字幕区没翻到（\(att.note.isEmpty ? "可能被挡 / 没加载完" : att.note)）"
                : "色花堂自译 / 自提区都没有这个番号的字幕帖（翻了 \(att.scanned) 条）"
            return (false, why)
        }
    }

    // MARK: - 核对

    @MainActor
    static func attest(code rawCode: String, name: String,
                       needText: Bool = false, budget: Double = 18) async -> Attestation {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = code.isEmpty ? "name:\(name.prefix(24))" : "code:\(JavCode.matchKey(code))"

        // 缓存：20 分钟内的结论直接用，别每部片都去翻一遍站
        if let c = cache[key], Date().timeIntervalSince(c.at) < 20 * 60 {
            if !needText || !c.att.text.isEmpty { return c.att }
        }
        if let until = cooldownUntil, Date() < until {
            var a = Attestation(code: code)
            a.note = "连着几次没翻到，先歇 10 分钟"
            lastNote = "色花堂：\(a.note)"
            return a
        }
        guard enabled else {
            var a = Attestation(code: code)
            a.note = "这条路没开"
            return a
        }

        let crawler = SehuaSubtitleCrawler()
        let boards: [(zone: String, board: String)] = [
            ("自译", selfBoard), ("自提", grabBoard), ("分享", shareBoard)
        ]
        var att = await crawler.scan(boards: boards, pages: pages, code: code,
                                     name: name, needText: needText, budget: budget)
        att.code = code

        if att.hits.isEmpty {
            failStreak += 1
            if failStreak >= 3 {
                cooldownUntil = Date().addingTimeInterval(10 * 60)
                failStreak = 0
            }
        } else {
            failStreak = 0
            cooldownUntil = nil
        }
        cache[key] = (Date(), att)
        if cache.count > 30 { cache.removeAll() }
        lastNote = att.line + (att.note.isEmpty ? "" : "（\(att.note)）")
        return att
    }

    /// 设置页「测一下」：拿一个真实番号翻一遍，把结论说人话
    @MainActor
    static func probe(code: String) async -> String {
        cache.removeAll()
        cooldownUntil = nil
        failStreak = 0
        let att = await attest(code: code, name: code, needText: mode == .text, budget: 40)
        if att.hits.isEmpty {
            return "没翻到。翻了 \(att.scanned) 条帖子。\(att.note.isEmpty ? "自译 / 自提区里没有这个番号" : att.note)"
        }
        let lines = att.hits.prefix(3).map { h -> String in
            var s = "\(h.zone)区《\(h.title.prefix(26))》"
            if !h.attachment.isEmpty { s += " · \(h.attachment)" }
            if !h.detail.isEmpty { s += " · \(h.detail)" }
            return s
        }
        return "翻了 \(att.scanned) 条，命中 \(att.hits.count) 条：\n" + lines.joined(separator: "\n")
    }

    /// 版块页缓存：内存 20 分钟 + 磁盘 30 分钟。
    /// 为什么要落盘：iPad 上 App 常被杀，纯内存缓存等于每次开播都重翻一遍站，
    /// 一部片白等十几秒。落一次盘，重启后照样秒回。
    @MainActor
    fileprivate static func cachedBoard(_ url: String) -> [(title: String, url: String)]? {
        if let c = boardCache[url], Date().timeIntervalSince(c.at) < 20 * 60 { return c.rows }
        let file = boardCacheFile(url)
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ts = obj["t"] as? Double,
              Date().timeIntervalSince1970 - ts < 30 * 60,
              let arr = obj["rows"] as? [[String]], !arr.isEmpty else { return nil }
        let rows: [(title: String, url: String)] = arr.compactMap {
            $0.count == 2 ? ($0[0], $0[1]) : nil
        }
        guard !rows.isEmpty else { return nil }
        boardCache[url] = (Date(), rows)
        return rows
    }

    @MainActor
    fileprivate static func storeBoard(_ url: String, _ rows: [(title: String, url: String)]) {
        guard !rows.isEmpty else { return }
        boardCache[url] = (Date(), rows)
        if boardCache.count > 60 { boardCache.removeAll() }
        let obj: [String: Any] = [
            "t": Date().timeIntervalSince1970,
            "rows": rows.map { [$0.title, $0.url] }
        ]
        if let data = try? JSONSerialization.data(withJSONObject: obj) {
            try? data.write(to: boardCacheFile(url))
        }
    }

    private static func boardCacheFile(_ url: String) -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nv-shtsub", isDirectory: true)
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        var key = "x"
        if let r = url.range(of: #"forum-(\d+)-(\d+)"#, options: .regularExpression) {
            key = String(url[r])
                .replacingOccurrences(of: "forum-", with: "")
                .replacingOccurrences(of: "-", with: "_")
        } else {
            key = "h" + String(abs(url.hashValue))
        }
        return base.appendingPathComponent(key + ".json")
    }

    // MARK: - 标题匹配

    /// 帖子标题是不是这部片的字幕帖。`code` 空 → 按片名实词比。
    static func matches(title: String, code: String, name: String) -> Bool {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 3 else { return false }
        // 公告 / 版规 / 申诉这类不是字幕帖
        let junk = ["版规", "公告", "申诉", "邀请码", "招聘", "访问本站", "举报", "征用",
                    "奖励方案", "投诉", "纠错", "补档", "发帖格式", "总版规", "领奖", "招募"]
        for j in junk where t.contains(j) { return false }

        if !code.isEmpty {
            let want = JavCode.matchKey(code)
            // 1) 标题里能抠出番号（最稳的一条：ADN-00147 / adn00147hhb / SSIS00715 都认）
            let got = JavCode.matchKey(JavCode.extract(from: t))
            if !got.isEmpty, got == want { return true }
            // 2) 抠不出来时退回裸串比对：按原写法（保留前导零）比一遍，
            //    标题里写 SSIS001 / ssis-001 / SSIS_001 都能对上
            let bareFull = JavCode.normalize(code).filter { $0.isLetter || $0.isNumber }
            let flatTitle = t.uppercased().filter { $0.isLetter || $0.isNumber }
            if bareFull.count >= 4, flatTitle.contains(bareFull) { return true }
            return false
        }

        // 欧美片：片名实词至少两个命中，且标题里最好带字幕字样
        let words = name.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init).filter { $0.count >= 4 }
        guard words.count >= 2 else { return false }
        let low = t.lowercased()
        let hit = words.filter { low.contains($0) }.count
        return hit >= 2
    }
}

// MARK: - 抓取层（WebKit，主线程）

/// 只翻版块列表 + 必要时进一条帖子看附件，不点视频、不加载播放器。
@MainActor
final class SehuaSubtitleCrawler {

    private var web: WKWebView?
    private var deadline = Date()
    private(set) var note = ""

    private static let ua = "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1"

    /// 翻这几个版块，按番号 / 片名挑出同片字幕帖。
    func scan(boards: [(zone: String, board: String)], pages: Int,
              code: String, name: String, needText: Bool,
              budget: Double) async -> SehuaSubtitleZone.Attestation {
        deadline = Date().addingTimeInterval(max(8, budget))
        defer { close() }

        var att = SehuaSubtitleZone.Attestation(code: code)
        let base = SehuaSite.host
        guard let root = URL(string: base) else {
            note = "站点地址不对"
            att.note = note
            return att
        }
        _ = root

        // 先把站打开一次：过年龄确认 + Cloudflare，后面翻页才快
        if !(await openHome()) {
            note = "站打不开（可能被挡 / 网络不通）"
            att.note = note
            return att
        }

        // 抓取顺序：自译 → 自提 → 分享。先每区第一页（最新那批），命中就停；
        // 没命中再按同一优先级往后翻。色花堂字幕区一页 37 条，翻 4 页 ≈ 近几天新帖，
        // 老片大概率翻不到——这是这个核对层天生覆盖不到的边，设置里能调页数。
        var found: [SehuaSubtitleZone.ZoneHit] = []
        let order = boards.sorted { a, b in
            func rank(_ z: String) -> Int { z == "自译" ? 0 : (z == "自提" ? 1 : 2) }
            return rank(a.zone) < rank(b.zone)
        }

        func sweep(_ page: Int) async {
            for b in order {
                guard Date() < deadline else { return }
                let rows = await rows(board: b.board, page: page)
                att.scanned += rows.count
                for r in rows where SehuaSubtitleZone.matches(title: r.title, code: code, name: name) {
                    found.append(SehuaSubtitleZone.ZoneHit(zone: b.zone, title: r.title, url: r.url))
                }
            }
        }

        await sweep(1)
        var page = 2
        while found.isEmpty, page <= max(1, pages), Date() < deadline {
            await sweep(page)
            page += 1
        }

        att.hits = found
        if found.isEmpty {
            att.note = note
            return att
        }

        // 三、进第一条帖子：拿附件名 + 行数说明；needText 时试一次下载正文
        guard let first = found.first else { return att }
        let detail = await threadDetail(first.url, wantText: needText)
        if !detail.attachment.isEmpty || !detail.detail.isEmpty {
            var h = first
            h.attachment = detail.attachment
            h.detail = detail.detail
            h.text = detail.text
            att.hits[0] = h
            if !detail.text.isEmpty {
                att.text = detail.text
                att.textFrom = first.title
            }
        }
        return att
    }

    // MARK: 列表

    private func rows(board: String, page: Int) async -> [(title: String, url: String)] {
        let base = SehuaSite.host
        let full = board.lowercased().hasPrefix("http") ? board : base + "/" + board
        let url = SehuaSite.pageURL(full, page)
        if let cached = SehuaSubtitleZone.cachedBoard(url) { return cached }
        guard let u = URL(string: url), await load(u, timeout: step(13)) else { return [] }
        let list = await threadsOnPage()
        if !list.isEmpty { SehuaSubtitleZone.storeBoard(url, list) }
        return list
    }

    private func threadsOnPage() async -> [(title: String, url: String)] {
        let js = """
        (function(){
          var out=[],seen={};
          var as=document.querySelectorAll('a[href*="thread-"], a[href*="mod=viewthread"]');
          for(var i=0;i<as.length;i++){
            var a=as[i];
            var t=(a.textContent||'').replace(/\\s+/g,' ').trim();
            if(t.length<5)continue;
            var u=a.href||'';if(!u)continue;
            var m=u.match(/thread-(\\d+)-/);var id=m?m[1]:((u.match(/tid=(\\d+)/)||[])[1]);
            if(!id||seen[id])continue;seen[id]=1;
            out.push({t:t,u:u});
          }
          return JSON.stringify(out.slice(0,220));
        })()
        """
        guard let json = await jsString(js), let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        var out: [(String, String)] = []
        for it in arr {
            let t = (it["t"] as? String) ?? ""
            let u = (it["u"] as? String) ?? ""
            if !t.isEmpty, !u.isEmpty { out.append((t, u)) }
        }
        return out
    }

    // MARK: 帖子详情

    private struct Detail {
        var attachment = ""
        var detail = ""
        var text = ""
    }

    private func threadDetail(_ url: String, wantText: Bool) async -> Detail {
        var d = Detail()
        guard let u = URL(string: url), await load(u, timeout: step(14)) else { return d }
        // 附件名 + 大小 / 行数说明
        let js = """
        (function(){
          var att='',detail='';
          var as=document.querySelectorAll('a[href*="mod=attachment"]');
          for(var i=0;i<as.length;i++){
            var t=(as[i].textContent||'').trim();
            if(t&&t.length<80){ att=t; break; }
          }
          var body=(document.body?document.body.innerText:'')||'';
          var m=body.match(/(\\d[\\d,\\.]*\\s*(?:Bytes|KB|MB))/i);
          var r=body.match(/(?:只有|共|合计)?\\s*(\\d+)\\s*行/);
          if(m) detail=m[1];
          if(r) detail=(detail?detail+' · ':'')+(' '+r[1]+' 行').trim();
          return JSON.stringify({a:att,d:detail});
        })()
        """
        if let json = await jsString(js), let data = json.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            d.attachment = (obj["a"] as? String) ?? ""
            d.detail = (obj["d"] as? String) ?? ""
        }
        guard wantText else { return d }

        // 试一次下载：未登录时站上返回的是「提示信息」页，这里能直接看出来
        let fetch = """
        async function(){
          var as=document.querySelectorAll('a[href*="mod=attachment"]');
          if(!as.length) return JSON.stringify({k:'none'});
          var u=as[0].href;
          try{
            var r=await fetch(u,{credentials:'include'});
            var ct=(r.headers.get('content-type')||'').toLowerCase();
            if(ct.indexOf('text/html')>=0){
              var t=await r.text();
              var need=/(请先登录|登录后|权限|您需要登录)/.test(t);
              return JSON.stringify({k:'login',why:need?'要登录':'提示页'});
            }
            var buf=await r.arrayBuffer();
            if(buf.byteLength>4*1024*1024) return JSON.stringify({k:'big'});
            var bytes=new Uint8Array(buf);
            var s=''; var chunk=0x8000;
            for(var i=0;i<bytes.length;i+=chunk){
              s+=String.fromCharCode.apply(null,bytes.subarray(i,i+chunk));
            }
            return JSON.stringify({k:'ok',b:btoa(s)});
          }catch(e){ return JSON.stringify({k:'err'}); }
        }
        """
        guard let res = await jsAsync(fetch, timeout: step(12)),
              let data = res.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            d.detail = (d.detail.isEmpty ? "" : d.detail + " · ") + "正文没点到"
            return d
        }
        switch (obj["k"] as? String) ?? "" {
        case "ok":
            if let b64 = obj["b"] as? String, let raw = Data(base64Encoded: b64),
               let srt = SubtitleParsing.subtitleText(from: raw) {
                // 解出来还得是字幕：认不出时间轴就当没拿到
                if SubtitleCrossCheck.parse(srt).count >= 5 {
                    d.text = srt
                } else {
                    d.detail += (d.detail.isEmpty ? "" : " · ") + "附件解不出字幕"
                }
            }
        case "login":
            d.detail += (d.detail.isEmpty ? "" : " · ") + "附件要登录才能下"
        case "none":
            break
        case "big":
            d.detail += (d.detail.isEmpty ? "" : " · ") + "附件太大"
        default:
            break
        }
        return d
    }

    // MARK: WebKit

    /// 打开站首页：过 18 岁确认页 + Cloudflare 挑战。
    private func openHome() async -> Bool {
        guard let root = URL(string: SehuaSite.host) else { return false }
        guard await load(root, timeout: step(14)) else { return false }
        // 年龄确认页：点「满18岁，请点此进入」
        let js = """
        (function(){
          var a=document.querySelector('a.enter-btn');
          if(a){ a.click(); return '1'; }
          var as=document.querySelectorAll('a[href]');
          for(var i=0;i<as.length;i++){
            var t=(as[i].textContent||'');
            if(t.indexOf('满18岁')>=0||t.indexOf('请点此进入')>=0){ as[i].click(); return '1'; }
          }
          return '';
        })()
        """
        if (await jsString(js, timeout: 6) ?? "").contains("1") {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            _ = await load(root, timeout: step(12))
        }
        return true
    }

    private func ensureWeb() -> WKWebView {
        if let web { return web }
        let cfg = WKWebViewConfiguration()
        // 持久化数据仓：站上攒下的 cookie / 人机校验状态这里带一份
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        let w = WKWebView(frame: CGRect(x: 0, y: 0, width: 414, height: 900), configuration: cfg)
        w.customUserAgent = Self.ua
        w.isHidden = true
        web = w
        return w
    }

    private func load(_ url: URL, timeout: Double) async -> Bool {
        let w = ensureWeb()
        if w.isLoading { w.stopLoading() }
        w.load(URLRequest(url: url, timeoutInterval: timeout))
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            try? await Task.sleep(nanoseconds: 400_000_000)
            if Task.isCancelled { return false }
            guard let s = await jsString(Self.pageStateJS, timeout: 5) else { continue }
            let f = s.components(separatedBy: "\u{1}")
            guard f.count >= 3, f[0].lowercased() == "complete" else { continue }
            // about:blank（容器刚建出来就是它）不算：它本来就是 complete，
            // 以前只看 readyState，于是空白页被当成「加载完成」，读出来全是空的。
            let href = f[1]
            let title = f[2]
            guard href.lowercased().hasPrefix("http") else { continue }
            // 同站、或者这一页已经有标题：都说明真渲染到东西了
            let sameHost = SiteChallenge.base(URL(string: href)?.host ?? "")
                == SiteChallenge.base(url.host ?? "")
            guard sameHost || !title.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            // Cloudflare 中转页等它自己过
            if title.contains("Just a moment") || title.contains("请稍候") || title.contains("Attention Required") {
                continue
            }
            return true
        }
        return false
    }

    /// 这一页此刻：加载到哪一步、实际停在哪个地址、标题是什么（U+0001 分隔）
    private static let pageStateJS = """
    (function(){
      var h='';try{h=String(location.href||'')}catch(e){}
      var t='';try{t=String(document.title||'')}catch(e){}
      return String(document.readyState||'') + '\\u0001' + h + '\\u0001' + t;
    })()
    """

    private func jsString(_ js: String, timeout: Double = 18) async -> String? {
        let w = ensureWeb()
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            var done = false
            let lock = NSLock()
            func finish(_ v: String?) {
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                cont.resume(returning: v)
            }
            w.evaluateJavaScript(js) { value, _ in finish(value as? String) }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    private func jsAsync(_ body: String, timeout: Double = 20) async -> String? {
        let w = ensureWeb()
        return await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            var done = false
            let lock = NSLock()
            func finish(_ v: String?) {
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                cont.resume(returning: v)
            }
            w.callAsyncJavaScript(body, arguments: [:], in: nil, in: .page) { result in
                switch result {
                case .success(let v): finish(v as? String)
                case .failure: finish(nil)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish(nil) }
        }
    }

    private func step(_ want: Double) -> Double {
        min(want, max(4, deadline.timeIntervalSinceNow))
    }

    private func close() {
        web?.stopLoading()
        web?.configuration.userContentController.removeAllUserScripts()
        web = nil
    }
}
