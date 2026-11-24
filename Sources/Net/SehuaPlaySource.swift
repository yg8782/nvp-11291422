import Foundation
import WebKit

/// 色花堂「同片中字版」取流。
///
/// 为什么要有这一层：欧美片商自己没出中文字幕，网上流传的中字版本基本都在
/// 这类论坛里（真人译制、内嵌或外挂）。片单里那批 115 原档是没字幕的，
/// 光靠机翻永远差一口气。所以点开欧美片时顺手去色花堂找一遍同一部，
/// 只要帖子里有能直接播的地址（mp4 / m3u8），就换成它播——
/// 中字是现成的，不用等翻译。
///
/// 拿不到就一声不响留着原来的 115 直链，绝不因为这一层把能播的片搞黑。
enum SehuaPlaySource {

    static let enabledKey = "nv.shtplay.on"

    /// 默认开。关掉就完全不走这条路，点开即 115 直链。
    static var enabled: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: enabledKey) == nil { return true }
            return d.bool(forKey: enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            UserDefaults.standard.synchronize()
        }
    }

    /// 比对上了就自己切过去（默认开）。关掉就只在播放页上给一颗按钮。
    static let autoKey = "nv.shtplay.auto"

    static var autoSwitch: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: autoKey) == nil { return true }
            return d.bool(forKey: autoKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: autoKey)
            UserDefaults.standard.synchronize()
        }
    }

    /// 站点地址和版块（站换域名了就在设置里改，不用重新出包）
    static var host: String { SehuaSite.host }
    static var board: String { SehuaSite.board }

    /// 这一部在色花堂的结论。给诊断面板看，省得每次都靠猜。
    struct Outcome {
        /// 拿到能直接播的地址就是它；拿不到就是 nil
        var link: Link?
        /// 一句人话说明：拿到了什么 / 为什么没拿到
        var note: String
    }

    struct Link {
        var url: URL
        /// mp4 / hls
        var kind: String
        /// 出处帖
        var page: String
        /// 帖子标题（一般就带「中字」）
        var title: String
        /// 磁力 / 115 分享这类只给了资源线索、播不了的
        var leads: [String]
    }

    /// 最近一次的结论，诊断面板直接读
    @MainActor private(set) static var lastNote = ""

    /// 连着扑空几次就先歇一阵：只在没登录 / 被 Cloudflare 卡死的时候，
    /// 每部片都白等二十几秒毫无意义。成功了就把账清掉。
    @MainActor private static var failStreak = 0
    @MainActor private static var cooldownUntil: Date?

    /// 打开一篇帖子：能直接播的直链、只给了磁力 / 网盘的线索、封面一起带回来
    @MainActor
    static func detail(page: String, budget: Double = 24) async
        -> (link: Link?, leads: [String], note: String) {
        let p = page.trimmingCharacters(in: .whitespacesAndNewlines)
        guard p.lowercased().hasPrefix("http") else {
            return (nil, [], "帖子地址不对")
        }
        let crawler = SehuaPlayCrawler(host: host, board: board)
        let r = await crawler.fetch(thread: p, budget: budget)
        if let link = r.link {
            return (link, [], "直链已取到")
        }
        let why = crawler.reason.isEmpty ? "帖子里没有能直接播的直链" : crawler.reason
        return (nil, r.leads, why)
    }

    /// 内容比对的结论：给播放页直接用
    struct ContentResult {
        /// 比对出来的那一部（可能没拿到直链）
        var best: SehuaContentMatch.Candidate?
        /// 帖子里能直接播的地址
        var link: Link?
        /// 帖子只给了磁力 / 网盘时，把这些线索带回去（用户能拿去 115 离线）
        var leads: [String] = []
        /// 一句人话：对上了哪几项 / 卡在哪一步
        var note: String
        /// 一共比了多少条帖子
        var scanned: Int = 0
        /// 被门槛拦下来的前几条（诊断面板看）
        var blocked: [String] = []
    }

    /// 欧美片「内容主动比对」：拿本片的厂牌 / 日期 / 演员 / 片名去比站里的帖子，
    /// 只认同一部、而且带中字的；对上了就把帖子里的直链拿出来切过去播。
    ///
    /// 跟老的 `resolve(name:)` 的区别：那条只按片名搜、按关键词排序，
    /// 同厂牌的另一场戏也很容易排第一；这条是逐项对，对不上就一个字都不动。
    @MainActor
    static func matchContent(fp: SehuaContentMatch.Fingerprint,
                             budget budgetWant: Double = 34) async -> ContentResult {
        let budget = budgetWant
        guard enabled else {
            lastNote = "色花堂：这条路没开"
            return ContentResult(note: lastNote)
        }
        // 有文件名就能去比（文件名是中文、拆不出厂牌日期的那种也照样搜）
        guard fp.searchable else {
            lastNote = "色花堂：文件名里认不出厂牌 / 日期 / 演员，没法比对，不乱切"
            return ContentResult(note: lastNote)
        }
        if let until = cooldownUntil, Date() < until {
            lastNote = "色花堂：连着几次没比对成功，先歇一会儿"
            return ContentResult(note: lastNote)
        }

        // 一、拿片名切出来的关键词去站里搜 / 翻版块，标题全收回来在本机逐项比。
        // 不在这里判「像不像」——判在全本地的 rank 里做，进错帖子等于白跑一趟。
        let crawler = SehuaPlayCrawler(host: host, board: board)
        let threads: [(title: String, url: String)] = await crawler.collect(
            queries: SehuaContentMatch.queries(for: fp), boardPages: 5, budget: budget)
        let whyNot = threads.isEmpty ? crawler.reason : ""
        let ranked = SehuaContentMatch.rank(threads, fp: fp)
        let best = ranked.first(where: { $0.usable })

        let scanned = threads.count
        let blocked = ranked.filter { !$0.block.isEmpty }.prefix(4).map {
            "《\($0.title.prefix(28))》\($0.block)"
        }

        guard let best else {
            let top = ranked.first
            let why: String
            if let top, !top.block.isEmpty {
                why = "没找到同一部的中字版（最接近那条：\(top.block)）"
            } else if scanned == 0 {
                why = "没翻到帖子（\(whyNot.isEmpty ? "可能登录态过期 / 被挡" : whyNot)）"
            } else {
                why = "比了 \(scanned) 条，没有同一部的中字版"
            }
            // 一条都没翻到 = 站打不开 / 没登录，别每部片都白等半分钟
            if scanned == 0 {
                failStreak += 1
                if failStreak >= 2 {
                    cooldownUntil = Date().addingTimeInterval(30 * 60)
                    failStreak = 0
                }
            } else {
                failStreak = 0
            }
            lastNote = "色花堂：\(why)"
            return ContentResult(note: lastNote, scanned: scanned, blocked: Array(blocked))
        }

        // 三、进这一篇取直链
        let detail = await detail(page: best.url, budget: 24)
        var out = ContentResult(best: best, link: detail.link, leads: detail.leads,
                                note: "", scanned: scanned, blocked: Array(blocked))
        if detail.link != nil {
            failStreak = 0
            cooldownUntil = nil
            out.note = "色花堂：比对上了（\(best.line)）· \(best.title.prefix(24))"
        } else {
            out.note = "色花堂：比对上了（\(best.line)），但\(detail.note)"
        }
        lastNote = out.note
        return out
    }

    /// 帖子地址里的 tid：thread-12345-1-1.html / mod=viewthread&tid=12345
    static func tidOfThread(_ page: String) -> String? {
        if let r = page.range(of: #"thread-(\d+)"#, options: .regularExpression) {
            let seg = String(page[r])
            if let n = seg.split(separator: "-").last { return String(n) }
        }
        if let r = page.range(of: #"tid=(\d+)"#, options: .regularExpression) {
            let seg = String(page[r])
            if let n = seg.split(separator: "=").last { return String(n) }
        }
        return nil
    }

    // MARK: - 片名切词

    /// 文件名里这些词对站内搜索是纯噪音，越搜越偏
    private static let noise: Set<String> = [
        "xxx", "mp4", "mkv", "avi", "wmv", "mov", "ts", "m4v",
        "2160p", "1080p", "720p", "480p", "4k", "8k", "uhd", "hd", "sd", "fhd",
        "hdr", "hdr10", "dv", "dolby", "vision", "atmos", "sdr",
        "x264", "x265", "h264", "h265", "hevc", "avc", "aac", "ac3", "dts", "10bit", "8bit",
        "web", "webrip", "webdl", "web-dl", "bluray", "bdrip", "remux", "hdtv",
        "uncensored", "censored", "leak", "leaked", "repack", "proper", "internal",
        "60fps", "30fps", "hq", "new", "full", "complete", "part", "cd1", "cd2",
        "黑料", "无码", "有码", "流出", "字幕", "中字", "中文字幕", "合集", "完整版"
    ]

    static func words(of raw: String) -> [String] {
        var s = raw
        if let dot = s.lastIndex(of: "."), s.distance(from: s.startIndex, to: dot) > 3 {
            let ext = s[s.index(after: dot)...].lowercased()
            if ["mp4", "mkv", "avi", "wmv", "mov", "ts", "m4v"].contains(ext) {
                s = String(s[..<dot])
            }
        }
        let parts = s.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 3 && !noise.contains($0) && Int($0) == nil }
        // 去重但保留顺序
        var out: [String] = []
        for p in parts where !out.contains(p) { out.append(p) }
        return Array(out.prefix(8))
    }

    /// 站内搜索用的几个组合：先整串，再退到「去掉厂牌的前三词」。
    /// 厂牌在站内搜索里是毒药——一搜 "blacked" 全是它家别的片，目标被埋掉。
    static func queries(for raw: String) -> [String] {
        let w = words(of: raw)
        guard !w.isEmpty else { return [] }
        var out: [String] = []
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespaces)
            guard t.count >= 4, !out.contains(t) else { return }
            out.append(t)
        }
        if w.count >= 4 {
            add(w.dropFirst().prefix(4).joined(separator: " "))
        }
        if w.count >= 3 {
            add(w.prefix(3).joined(separator: " "))
        }
        add(w.prefix(4).joined(separator: " "))
        if w.count >= 5 { add(w.dropFirst().prefix(5).joined(separator: " ")) }
        return Array(out.prefix(3))
    }
}

// MARK: - 抓取层（WebKit，跑在主线程）

/// 色花堂是开了 Cloudflare 的站，机房 IP 一律吃 403，只能用真实浏览器的身份去翻——
/// 这也是为什么这一层必须待在 App 里，而不是丢给服务端。
@MainActor
final class SehuaPlayCrawler {

    private let host: String
    private let board: String
    private var web: WKWebView?
    private var deadline = Date()
    /// 没找到的时候给一句人话原因
    private(set) var reason = ""

    init(host: String, board: String) {
        self.host = host
        self.board = board
    }

    /// 外用那一个（播放器起播时挂 UA / Referer 要用同一套身份）
    static var mobileUA: String { ua }
    private static let ua = "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1"

    /// 只把「标题 + 链接」收回来，不打开任何帖子。
    /// 内容比对在本机做完再决定进哪一篇——不然一篇篇点进去，又慢又容易被跳验证。
    func collect(queries: [String], boardPages: Int, budget: Double) async -> [(title: String, url: String)] {
        deadline = Date().addingTimeInterval(max(10, budget))
        defer { close() }

        var out: [(title: String, url: String)] = []
        var seen = Set<String>()
        func absorb(_ list: [(title: String, url: String)]) {
            for t in list {
                let key = SehuaPlaySource.tidOfThread(t.url) ?? t.url
                if key.isEmpty { continue }
                if seen.insert(key).inserted { out.append(t) }
            }
        }

        var searched = false
        var hitLoginWall = false
        // 先走站内搜索（这站的搜索只给登录用户用，没登录会被弹到登录页）
        for q in queries.prefix(3) {
            guard Date() < deadline else { break }
            for u in searchURLs(q) {
                guard Date() < deadline, let url = URL(string: u) else { break }
                guard await load(url, timeout: step(14)) else { continue }
                if await isLoginPage() { hitLoginWall = true; break }
                searched = true
                let list = await threadsOnPage()
                if !list.isEmpty { absorb(list); break }
            }
            if hitLoginWall || out.count >= 40 { break }
        }

        // 搜索常常只给登录用户用（Discuz）→ 退到版块列表逐页翻。
        // 内容比对是拿标题在本地比的，翻页不亏：一页就是几十条候选。
        if out.count < 10, let b = await boardURL() {
            for p in 1...max(1, boardPages) {
                guard Date() < deadline, let url = URL(string: SehuaSite.pageURL(b, p)) else { break }
                guard await load(url, timeout: step(14)) else { continue }
                absorb(await threadsOnPage())
                if out.count >= 80 { break }
            }
        }

        if out.isEmpty {
            if hitLoginWall {
                reason = "搜索只给登录用户用，被弹到登录页了"
            } else if searched {
                reason = "站内没搜到帖子（可能登录态过期或没收录）"
            } else {
                reason = "打不开色花堂（可能被挡）"
            }
        }
        return out
    }

    // MARK: 按帖子取流

    /// 打开一个帖子页，把能直接播的地址挖出来。顺带把帖子里的封面图带回去，
    /// 列表页没缩略图的那种靠它补封面。
    func fetch(thread url: String, budget: Double)
        async -> (link: SehuaPlaySource.Link?, cover: String, leads: [String]) {
        deadline = Date().addingTimeInterval(max(8, budget))
        defer { close() }
        guard let u = URL(string: url), await load(u, timeout: step(16)) else {
            reason = "帖子打不开（可能没登录 / 被挡）"
            return (nil, "", [])
        }
        let page = await pageMedia()
        if let best = pickPlayable(page) {
            let t = page.title.isEmpty ? url : page.title
            return (SehuaPlaySource.Link(url: best.url, kind: best.kind,
                                         page: url, title: t, leads: []), page.cover, page.leads)
        }
        if page.leads.contains(where: { $0.hasPrefix("magnet:") }) {
            reason = "帖子只有磁力，要在 115 里离线好才能播"
        } else if !page.leads.isEmpty {
            reason = "帖子只给了网盘分享，没有能直接播的直链"
        } else if await isLoginPage() {
            reason = "这站要登录才看得到下载部分（只读得到标题）"
        } else if !page.frames.isEmpty {
            reason = "帖子是内嵌播放器，没给干净直链"
        } else {
            reason = "帖子里没找到视频地址"
        }
        return (nil, page.cover, page.leads)
    }

    // MARK: 地址

    private func searchURLs(_ q: String) -> [String] {
        let enc = q.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? q
        return [
            "\(host)/search.php?mod=forum&srchtxt=\(enc)&searchsubmit=yes",
            "\(host)/search.php?mod=forum&srchtxt=\(enc)"
        ]
    }

    /// 手填了版块就用它；没填就去首页认一块「欧美」版。
    private func boardURL() async -> String? {
        if !board.isEmpty {
            if board.lowercased().hasPrefix("http") { return board }
            return host + "/" + board
        }
        guard let root = URL(string: host), await load(root, timeout: step(14)) else { return nil }
        let js = """
        (function(){
          var out=[];var as=document.querySelectorAll('a[href]');
          for(var i=0;i<as.length;i++){
            var a=as[i];var t=(a.textContent||'').replace(/\\s+/g,'').trim();
            if(!t||t.length<2||t.length>26)continue;
            var u=a.href||'';if(!/forum-\\d+-\\d+\\.html|mod=forumdisplay/.test(u))continue;
            if(t.indexOf('欧美')<0)continue;
            out.push({t:t,u:u});
          }
          return JSON.stringify(out.slice(0,40));
        })()
        """
        let list = decodeList(await jsString(js))
        // 先找「欧美 + 中字」这种专门的版，再退到「欧美」总版
        if let p = list.first(where: { $0.title.contains("中字") || $0.title.contains("字幕") }) {
            return p.url
        }
        return list.first?.url
    }

    // MARK: 页面解析

    private func threadsOnPage() async -> [(title: String, url: String)] {
        let js = """
        (function(){
          var out=[];var seen={};
          var as=document.querySelectorAll('a[href*="thread-"], a[href*="mod=viewthread"]');
          for(var i=0;i<as.length;i++){
            var a=as[i];var t=(a.textContent||'').replace(/\\s+/g,' ').trim();
            if(t.length<6)continue;
            var u=a.href||'';if(!u)continue;
            var m=u.match(/thread-(\\d+)-/);var id=m?m[1]:((u.match(/tid=(\\d+)/)||[])[1]);
            if(!id||seen[id])continue;seen[id]=1;
            out.push({t:t,u:u});
          }
          return JSON.stringify(out.slice(0,200));
        })()
        """
        let json = await jsString(js)
        return decodeList(json)
    }

    private struct PageMedia {
        var title = ""
        /// 帖子里的封面图（海报原图 / 附件首图），列表页没缩略图时用它补
        var cover = ""
        var media: [String] = []
        var frames: [String] = []
        var leads: [String] = []
    }

    /// 一页帖子里所有可能播的地址：直链、播放器 iframe、磁力/网盘
    private func pageMedia() async -> PageMedia {
        let js = """
        (function(){
          var media=[],frames=[],leads=[];
          function add(a,u){
            if(!u)return;
            u=String(u).replace(/&amp;/g,'&').trim();
            if(u.length<12)return;
            if(u.indexOf('javascript:')===0)return;
            if(a.indexOf(u)<0)a.push(u);
          }
          var html=document.documentElement.innerHTML||'';
          var re=/(https?:\\/\\/[^\\s"'<>()\\\\]+\\.(?:mp4|m3u8)(?:\\?[^\\s"'<>\\\\]*)?)/ig;
          var m,n=0;
          while((m=re.exec(html))&&n++<600){ add(media,m[1]); }
          var vs=document.querySelectorAll('video[src],video source[src]');
          for(var i=0;i<vs.length;i++){ add(media,vs[i].src||vs[i].getAttribute('src')); }
          var fs=document.querySelectorAll('iframe[src],embed[src],object[data]');
          for(var j=0;j<fs.length;j++){
            var f=fs[j];
            add(frames,f.src||f.getAttribute('src')||f.getAttribute('data'));
          }
          var x;
          var rm=/magnet:\\?xt=urn:btih:[A-Za-z0-9]+/g;
          while((x=rm.exec(html))){ add(leads,x[0]); }
          var r1=/(?:https?:\\/\\/)?(?:115|anxia)\\.com\\/s\\/[A-Za-z0-9_-]+/g;
          while((x=r1.exec(html))){ add(leads,x[0]); }
          var r2=/ed2k:\\/\\/[A-Za-z0-9|%.]+/g;
          while((x=r2.exec(html))){ add(leads,x[0]); }
          var cover='';
          var og=document.querySelector('meta[property="og:image"],meta[name="og:image"]');
          if(og){ var c=og.getAttribute('content')||''; if(c&&c.indexOf('static/image')<0) cover=c; }
          if(!cover){
            var ig=document.querySelectorAll('td.t_f img, div.t_fsz img, .postmessage img, .message img');
            for(var q=0;q<ig.length;q++){
              var s0=ig[q].getAttribute('src')||ig[q].getAttribute('file')
                    ||ig[q].getAttribute('data-original')||'';
              if(s0&&s0.indexOf('static/image')<0&&s0.indexOf('smiley')<0
                 &&s0.indexOf('common/')<0){ cover=s0; break; }
            }
          }
          return JSON.stringify({t:document.title||'',c:cover,media:media.slice(0,25),
                                 frames:frames.slice(0,25),leads:leads.slice(0,12)});
        })()
        """
        guard let json = await jsString(js), let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return PageMedia()
        }
        var p = PageMedia()
        p.title = (obj["t"] as? String) ?? ""
        p.cover = (obj["c"] as? String) ?? ""
        p.media = (obj["media"] as? [String]) ?? []
        p.frames = (obj["frames"] as? [String]) ?? []
        p.leads = (obj["leads"] as? [String]) ?? []
        return p
    }

    /// 账号头像、表情、广告图这类 .mp4??没有——这里的坑是「网页里贴的样片 / 广告预告」。
    /// 只收真正像正片直链的：域名不像广告、路径里不含 ad / promo / preview / trailer。
    private static let junkHost = [
        "sehuatang", "googlesyndication", "googleads", "doubleclick", "googletagmanager",
        "google-analytics", "baidu.com", "cnzz", "51.la", "qq.com", "weibo", "youtube",
        "youtu.be", "facebook", "twitter", "x.com", "yandex", "adservice", "adsystem",
        "bilibili", "youku", "iqiyi", "mgtv", "douyin"
    ]

    private func pickPlayable(_ p: PageMedia) -> (url: URL, kind: String)? {
        func junk(_ s: String) -> Bool {
            let l = s.lowercased()
            for j in Self.junkHost where l.contains(j) { return true }
            for bad in ["/ad/", "/ads/", "promo", "preview", "trailer", "sample", "teaser"]
            where l.contains(bad) { return true }
            return false
        }
        // 1) m3u8 优先：同一部片的中字压制版大多是 HLS
        for m in p.media where !junk(m) {
            if m.lowercased().contains(".m3u8"), let u = URL(string: m) { return (u, "hls") }
        }
        for m in p.media where !junk(m) {
            if let u = URL(string: m) { return (u, "mp4") }
        }
        return nil
    }

    // MARK: 排序

    private func rank(_ threads: [(title: String, url: String)], want: [String]) -> [(title: String, url: String)] {
        var scored: [(t: (title: String, url: String), s: Int)] = []
        for t in threads {
            let hay = t.title.lowercased()
            var s = 0
            for w in want where hay.contains(w) { s += 10 }
            guard s > 0 else { continue }
            if hay.contains("中字") || hay.contains("中文字幕") || hay.contains("中文") { s += 30 }
            if hay.contains("字幕") { s += 12 }
            if hay.contains("欧美") { s += 8 }
            if hay.contains("4k") || hay.contains("2160") { s += 6 }
            if hay.contains("无码") || hay.contains("流出") { s += 4 }
            // 「求片 / 求助 / 没有资源」这类帖子进去纯浪费时间
            if hay.contains("求") || hay.contains("求助") || hay.contains("悬赏") { s -= 25 }
            scored.append((t, s))
        }
        return scored.sorted { $0.s > $1.s }.map { $0.t }
    }

    // MARK: WebKit

    private func ensureWeb() -> WKWebView {
        if let web { return web }
        let cfg = WKWebViewConfiguration()
        // 用持久化数据仓：用户在设置里登录过色花堂，这里就带着那份 cookie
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
            // Cloudflare 那道「Just a moment…」得等它自己过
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

    /// 页面是不是被领到登录页了（Discuz 的会员登录页 / 正文里的「请先登录」）
    private func isLoginPage() async -> Bool {
        let js = """
        (function(){
          var h=(location.href||'').toLowerCase();
          if(h.indexOf('mod=logging')>=0||h.indexOf('action=login')>=0)return '1';
          var t=(document.body?document.body.innerText:'')||'';
          if(t.length<3000&&/请先登录|您需要登录|立即登录|登录后才能|登录后可见/.test(t))return '1';
          return '';
        })()
        """
        return (await jsString(js, timeout: 6) ?? "").contains("1")
    }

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

    private func close() {
        web?.stopLoading()
        web?.configuration.userContentController.removeAllUserScripts()
        web = nil
    }

    private func step(_ want: Double) -> Double {
        min(want, max(4, deadline.timeIntervalSinceNow))
    }

    private func decodeList(_ json: String?) -> [(title: String, url: String)] {
        guard let json, let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        var out: [(String, String)] = []
        for it in arr {
            let t = (it["t"] as? String) ?? ""
            let u = (it["u"] as? String) ?? ""
            if !t.isEmpty, !u.isEmpty { out.append((t, u)) }
        }
        return out
    }
}
