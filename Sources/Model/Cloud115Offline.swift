import Foundation

/// 115 云下载（磁力离线）里的一条任务。
struct Cloud115OfflineTask: Codable, Identifiable {
    var infohash: String
    var name: String
    /// -1 失败 · 0 排队 · 1 下载中 · 2 完成 · 3+ 其它（站方偶尔加状态）
    var status: Int
    var percent: Double
    var size: Int64
    /// 115 回的那个原始 id。
    /// **注意：云下载任务给的多半是文件/目录的 cid（纯数字），不是 pickcode。**
    /// 播放只认 pickcode，所以这一项只当「原料」，别直接塞给取流接口。
    var fileID: String
    /// 任务回包里如果本来就带 pickcode，这里存下来；空的就得从 fileID 解析
    var pickcode: String? = nil
    var note: String
    var updated: Double

    var id: String { infohash }
    var done: Bool { status == 2 && !fileID.isEmpty }
    var failed: Bool { status == -1 }

    var statusText: String {
        if failed { return "失败" }
        if done { return "已完成" }
        if status == 1 { return "下载中 \(Int(percent.rounded()))%" }
        return "排队中"
    }

    var sizeText: String {
        guard size > 0 else { return "" }
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f.string(fromByteCount: size)
    }
}

/// 115 云下载的提交 / 查询。
///
/// **接口家族换过一次，这一点很关键**：
/// 老的 `webapi.115.com/offline/*`、`appservice.115.com/*` 已经被 115 下线，
/// 现在请求过去一律回 404 + 一张 HTML 错误页（以前那版把这张页的 CSS 当报错念出来，就是这么来的）。
/// 还能用的是**网页版离线下载**那一套：`115.com/web/lixian/?ct=lixian&ac=...`，
/// 参数名跟老的一样（urls / wp_path_id / task_lists / task_del）。
///
/// 通道顺序：
/// ① 原生直连（快，带上完整浏览器头）
/// ② 浏览器内核里发同源请求（真指纹、真 TLS，被网关挡的时候这条能过）
/// 每条回什么都记进 `lastTrace`，界面上「复制诊断」能把原文拿出来。
final class Cloud115Offline {

    static let shared = Cloud115Offline()

    /// 最近一次提交 / 查询的通道与回执（诊断用，界面上照实显示）
    private(set) var lastTrace = ""

    /// 最近一次**提交**的回执。查任务列表会覆盖 `lastTrace`，
    /// 诊断时优先看这一份，免得「提交被拒」的证据被后面的列表请求冲掉。
    private(set) var lastSubmitTrace = ""

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 20
        cfg.timeoutIntervalForResource = 40
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        LocalOnlyGate.install(into: cfg)
        return URLSession(configuration: cfg)
    }()

    private static let ua = "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1"

    /// 网页版离线下载的老家，也是唯一还活着的那一套
    private static let base = "https://115.com/web/lixian/"
    private static let referer = "https://115.com/web/lixian/"

    private static func api(_ ac: String, _ extra: [String: String] = [:]) -> URL? {
        var query = "ct=lixian&ac=\(ac)"
        for (k, v) in extra.sorted(by: { $0.key < $1.key }) {
            query += "&\(k)=\(esc(v))"
        }
        return URL(string: base + "?" + query)
    }

    // MARK: - 提交

    /// 一条提交通道：接口、字段名、要交的链接（**未编码原值**）。
    private struct Attempt {
        var label: String
        var ac: String
        var field: String
        var value: String
        /// true = 原样发（只挡空格/引号/%，冒号问号等号全留）
        var light: Bool = false

        func form(cid: String) -> [String: String] {
            [field: value, "wp_path_id": cid, "cid": cid]
        }
        var lightFields: Set<String> { light ? Set([field]) : Set<String>() }
    }

    /// 按「最可能被 115 认」的顺序排提交形态。
    ///
    /// **踩过的坑，记一笔**：115 回 `10004 错误的链接` 时，磁力本身往往没坏，
    /// 坏的是我们原样转发了站上那条 magnet —— 它带超长 `dn`（整条片名，含空格、
    /// 括号、`&amp;`）和一串 `tr`。115 的解析器对这种长串直接判「链接错误」。
    /// 只要 infohash 是好的，压成 `magnet:?xt=urn:btih:<hash>` 它就能建任务
    /// （找种靠 DHT，不需要 dn/tr）。
    ///
    /// 另一层：接口家族有两套（`add_task_url` + `url` 老的单条口，
    /// `add_task_urls` + `urls` 批量口），115 有时只认其中一个，所以都排在计划里。
    private static func submitPlan(raw: String) -> [Attempt] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let info = infoHash(trimmed)
        let bare = info.map { "magnet:?xt=urn:btih:" + $0 }
        var out: [Attempt] = []
        var seen = Set<String>()

        func add(_ label: String, _ ac: String, _ field: String,
                 _ value: String, light: Bool = false) {
            guard !value.isEmpty else { return }
            let key = ac + "|" + field + "|" + value + (light ? "|L" : "|F")
            guard !seen.contains(key) else { return }
            seen.insert(key)
            out.append(Attempt(label: label, ac: ac, field: field, value: value, light: light))
        }

        // ① 最干净的那条：只有 infohash
        if let bare = bare {
            add("极简磁力", "add_task_url", "url", bare)
            add("极简磁力·原样", "add_task_url", "url", bare, light: true)
            add("极简磁力·批量口", "add_task_urls", "urls", bare)
            add("极简磁力·JSON数组", "add_task_urls", "urls", "[\"\(bare)\"]")
        }
        // ② 本来就是 http 种子直链的，原样交
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http"), lower.contains(".torrent") {
            add("种子直链", "add_task_url", "url", trimmed)
        }
        // ③ 站上那条原始磁力（前两条都不行再试，带上 dn/tr 有时反而能找种）
        if lower.hasPrefix("magnet:?"), bare != trimmed {
            add("原始磁力", "add_task_url", "url", trimmed)
            add("原始磁力·批量口", "add_task_urls", "urls", trimmed)
        }
        return out
    }

    /// 这些错换了链接形态也没用，别白点几次把 115 的限流招来
    private static func stopAfter(_ note: String) -> Bool {
        for k in ["登录", "验证", "频繁", "空间", "屏蔽"] where note.contains(k) { return true }
        return false
    }

    /// 把一个磁力链丢进 115 云下载。cid 是保存目录（"0" = 根目录）。
    func submit(magnet: String, cid: String = "0") async -> (ok: Bool, note: String, duplicate: Bool) {
        defer { lastSubmitTrace = lastTrace }
        guard let cookie = Cloud115.shared.savedCookie, !cookie.isEmpty else {
            lastTrace = "还没有 115 登录态"
            return (false, "115 还没登录，先把网盘登录上", false)
        }
        let plan = Self.submitPlan(raw: magnet)
        guard !plan.isEmpty else {
            lastTrace = "这条里找不到 infohash：\(String(magnet.prefix(80)))"
            return (false, "这条链接里找不到 infohash，没法离线下载", false)
        }
        lastTrace = "提交形态：" + plan.map { $0.label }.joined(separator: " → ")

        var notes: [String] = []
        var traces: [String] = []
        var fatal = false

        // ① 原生直连，一条条形态试
        for a in plan {
            guard let link = Self.api(a.ac) else { break }
            guard let r = await post(url: link, form: a.form(cid: cid),
                                     light: a.lightFields, cookie: cookie) else { continue }
            traces.append("\(a.label)：\(r.trace)")
            if r.ok {
                lastTrace = traces.joined(separator: " ／ ")
                return (true, "", false)
            }
            // 115 说「已经有这条了」——任务早就在它那边了，但这不等于盘里已经有这部片：
            // 可能早就下完（任务被清了）、也可能还挂着。交给上层去核，别当失败。
            if r.note.contains("重复") || r.note.contains("已存在") {
                lastTrace = traces.joined(separator: " ／ ")
                return (true, "", true)
            }
            notes.append(r.note)
            if Self.stopAfter(r.note) { fatal = true; break }
        }

        // ② 浏览器内核里发同源请求：网关挡原生请求时这条一般通（拿最干净那条再发一次）
        if !fatal, let first = plan.first, let link = Self.api(first.ac),
           let r = await kernelCall(url: link, form: first.form(cid: cid), cookie: cookie) {
            traces.append("内核·\(first.label)：\(r.trace)")
            if r.ok || r.note.contains("重复") || r.note.contains("已存在") {
                lastTrace = traces.joined(separator: " ／ ")
                return (true, "", r.note.contains("重复") || r.note.contains("已存在"))
            }
            notes.append(r.note)
        }

        lastTrace = traces.isEmpty ? "一次都没发出去" : traces.joined(separator: " ／ ")
        let note = notes.first(where: { !$0.isEmpty }) ?? "云下载没接上"
        return (false, note, false)
    }

    private struct Reply {
        var ok: Bool
        var note: String
        var trace: String
    }

    private func post(url: URL, form: [String: String], light: Set<String> = [],
                      cookie: String) async -> Reply? {
        var items = form
        if let uid = Cloud115Session.userID(from: cookie) {
            items["user_id"] = uid
        }
        let body = items.map { pair -> String in
            if light.contains(pair.key) {
                return "\(pair.key)=\(Self.escLight(pair.value))"
            }
            return "\(pair.key)=\(Self.esc(pair.value))"
        }.joined(separator: "&")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body.data(using: .utf8)
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        Cloud115.applyBrowserHeaders(&req, cookie: cookie, ua: Self.ua)
        // 离线下载这一套认自己页面的来源，别的来源一律回错误页
        req.setValue(Self.referer, forHTTPHeaderField: "Referer")
        req.setValue("https://115.com", forHTTPHeaderField: "Origin")
        req.httpShouldHandleCookies = false

        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let verdict = Self.judge(data: data, code: code)
            return Reply(ok: verdict.ok, note: verdict.note,
                         trace: "直连 HTTP \(code) \(verdict.note)" + Self.rawHint(data))
        } catch {
            let human = Cloud115.humanError(error)
            return Reply(ok: false, note: human, trace: "直连网络错：\(human)")
        }
    }

    /// 内核通道的「原样回执」：状态码 + 正文。
    /// 判过对错的走 `kernelCall`，只想自己解析正文（比如任务列表）的走这个。
    private func kernelRaw(url: URL, form: [String: String]?,
                           cookie: String) async -> Cloud115OfflineKernel.Reply? {
        await Cloud115OfflineKernel.shared.call(url: url, form: form,
                                                cookie: cookie, ua: Self.ua)
    }

    private func kernelCall(url: URL, form: [String: String]?, cookie: String) async -> Reply? {
        guard let r = await kernelRaw(url: url, form: form, cookie: cookie) else {
            return Reply(ok: false, note: "内核没回话", trace: "请求没发出去")
        }
        let verdict = Self.judge(data: Data(r.body.utf8), code: r.code)
        return Reply(ok: verdict.ok, note: verdict.note,
                     trace: "HTTP \(r.code) \(verdict.note)" + Self.rawHint(Data(r.body.utf8)))
    }

    // MARK: - 提交后核实

    /// 115 有时候「嘴上收下了、实际没建任务」（回 state:true，列表里查无此事）。
    /// 落记录之前核一遍，别让界面报个假的「已提交」。
    ///
    /// 三态：
    /// - `found`   列表里确实有 → 真成功
    /// - `missing` 列表拿到了、里面没这条 → 多半被屏蔽或解析不出
    /// - `unknown` 列表一条都没拿到（列表接口本身没通）→ 不敢推翻，按成功走，交给后面轮询接着核
    enum SubmitCheck { case found, missing, unknown }

    func confirmInList(infohash: String) async -> SubmitCheck {
        let hash = infohash.lowercased()
        var sawList = false
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_800_000_000) }
            let list = await tasks(maxPages: 1)
            if list.isEmpty { continue }          // 列表没通，不怪提交
            sawList = true
            if list.contains(where: { $0.infohash.lowercased() == hash }) { return .found }
        }
        return sawList ? .missing : .unknown
    }

    // MARK: - 任务列表

    /// 问一遍 115 的云下载任务。默认只看前两页（新提交的一定在最前面）。
    func tasks(maxPages: Int = 2) async -> [Cloud115OfflineTask] {
        guard let cookie = Cloud115.shared.savedCookie, !cookie.isEmpty else { return [] }
        var all: [Cloud115OfflineTask] = []
        var seen = Set<String>()
        let pages = max(1, min(maxPages, 4))

        for page in 1...pages {
            guard let link = Self.api("task_lists", ["page": "\(page)"]) else { break }
            var req = URLRequest(url: link)
            Cloud115.applyBrowserHeaders(&req, cookie: cookie, ua: Self.ua)
            req.setValue(Self.referer, forHTTPHeaderField: "Referer")
            req.httpShouldHandleCookies = false

            var got: [Cloud115OfflineTask] = []
            if let (data, resp) = try? await session.data(for: req) {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200 { got = Self.parseTasks(data) }
                if got.isEmpty {
                    let verdict = Self.judge(data: data, code: code)
                    lastTrace = "任务列表 HTTP \(code) \(verdict.note)"
                }
            }
            // 直连被挡（风控 / 错误页）→ 换内核再问一遍
            if got.isEmpty, page == 1,
               let r = await kernelRaw(url: link, form: nil, cookie: cookie), r.code == 200 {
                got = Self.parseTasks(Data(r.body.utf8))
                if !got.isEmpty { lastTrace = "任务列表（内核）HTTP 200" }
            }
            if got.isEmpty { break }
            for t in got where !seen.contains(t.infohash) {
                seen.insert(t.infohash)
                all.append(t)
            }
            if got.count < 20 { break }   // 这一页都没满，后面不用问了
            if page < pages { try? await Task.sleep(nanoseconds: 300_000_000) }
        }
        return all
    }

    static func parseTasks(_ data: Data) -> [Cloud115OfflineTask] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }

        // 回包形状换过几次：tasks / data.tasks / data.list / data 数组 都见过
        var rows: [[String: Any]] = []
        if let t = root["tasks"] as? [[String: Any]] {
            rows = t
        } else if let d = root["data"] as? [String: Any] {
            if let t = d["tasks"] as? [[String: Any]] { rows = t }
            else if let t = d["list"] as? [[String: Any]] { rows = t }
            else if let t = d["data"] as? [[String: Any]] { rows = t }
        } else if let d = root["data"] as? [[String: Any]] {
            rows = d
        } else if let l = root["list"] as? [[String: Any]] {
            rows = l
        }

        return rows.compactMap { r -> Cloud115OfflineTask? in
            let hash = str(r["info_hash"]) ?? str(r["infoHash"]) ?? str(r["hash"]) ?? str(r["infohash"])
            guard let raw = hash, !raw.isEmpty else { return nil }

            let status = int(r["status"]) ?? int(r["state"]) ?? 0
            var percent = double(r["percentDone"]) ?? double(r["percent"])
                ?? double(r["percent_done"]) ?? double(r["percentdone"]) ?? 0
            // 有的回包给 0~1 的比例，有的给 0~100，按量级分开
            if percent > 0, percent < 1 { percent *= 100 }
            if status == 2 { percent = 100 }

            let size = int64(r["size"]) ?? int64(r["file_size"]) ?? 0

            // 真 pickcode 和 cid 必须分开放：混成一个字段，
            // 上层就会拿数字 cid 去取流，115 一律回 404「不是视频文件」。
            let rawPick = str(r["pick_code"]) ?? str(r["pickcode"]) ?? str(r["pickCode"])
                ?? str(r["pc"]) ?? ""
            let rawID = str(r["file_id"]) ?? str(r["fileId"]) ?? str(r["fileid"]) ?? str(r["cid"]) ?? ""
            let realPick = Cloud115.looksLikePickcode(rawPick) ? rawPick
                : (Cloud115.looksLikePickcode(rawID) ? rawID : "")
            let id = rawID.isEmpty ? realPick : rawID

            let name = str(r["name"]) ?? str(r["file_name"]) ?? str(r["title"]) ?? ""
            let note = str(r["error_msg"]) ?? str(r["error"]) ?? ""

            return Cloud115OfflineTask(infohash: raw.lowercased(),
                                       name: name,
                                       status: status,
                                       percent: percent,
                                       size: size,
                                       fileID: id,
                                       pickcode: realPick.isEmpty ? nil : realPick,
                                       note: note,
                                       updated: Date().timeIntervalSince1970)
        }
    }

    // MARK: - 删任务

    func remove(infohash: String) async {
        guard let cookie = Cloud115.shared.savedCookie, !cookie.isEmpty else { return }
        guard let link = Self.api("task_del") else { return }
        let hash = infohash.lowercased()
        _ = await post(url: link, form: ["hash": hash, "info_hash": hash, "del_source_file": "0"],
                       cookie: cookie)
    }

    // MARK: - 判回执

    /// 115 成功时回的东西五花八门：`{"state":true}`、`{"errno":0}`、`{"code":0}`、`{"tasks":[...]}`，
    /// 失败时给 `error_msg` / `msg`。这里统一判一遍，顺便把失败原因整理成一句人话。
    ///
    /// **踩过一次的坑，记一笔**：115 拒任务时常常回
    /// `{"state":false,"errno":0,"errcode":10008,"error_msg":"…"}` ——
    /// `state` 明说失败、`errno` 却是 0。上一版先读 errno，见 0 就判「已提交」，
    /// 于是界面上出现「报错：已提交 / 提交时间：没提交上」这种自相矛盾。
    /// 现在两条纪律：① `state` 有值就先认它 ② **失败分支永远不许返回成功文案**。
    static func judge(data: Data, code: Int) -> (ok: Bool, note: String) {
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            // ① state 是 115 最权威的信号，先看它，看完就定，不再回头
            if let st = root["state"] as? Bool {
                return st ? (true, "已提交") : (false, failNote(root))
            }
            if let st = root["state"] as? Int {
                if st == 1 { return (true, "已提交") }
                if st == 0 { return (false, failNote(root)) }
            }
            if let st = root["state"] as? String {
                let t = st.trimmingCharacters(in: .whitespaces).lowercased()
                if t == "true" || t == "1" { return (true, "已提交") }
                if t == "false" || t == "0" { return (false, failNote(root)) }
            }

            // ② 没有 state 才看错误码：全部为 0 才算成功，任一非 0 一律失败
            let codes = allCodes(root)
            if !codes.isEmpty {
                if codes.contains(where: { $0 != 0 }) { return (false, failNote(root)) }
                return (true, "已提交")
            }
            if !firstMessage(root).isEmpty { return (false, failNote(root)) }
            if root["tasks"] != nil || root["data"] != nil { return (true, "已提交") }
            return (false, "站方回了个看不懂的包")
        }

        // 不是 JSON —— 多半是 404 / 403 那种错误页
        let head = String(decoding: data.prefix(120), as: UTF8.self).lowercased()
        if head.contains("<!doctype") || head.contains("<html") {
            // 回的是一张网页：说明这个 ac 参数没被当成接口，别当成功
            return (false, "115 回了一张网页（接口地址不对）")
        }
        let text = plainText(data)
        if code == 200, text.isEmpty { return (true, "已提交") }
        if code == 401 || code == 403 { return (false, "登录态过期了") }
        if code == 404 { return (false, "接口地址失效了（115 又改过）") }
        return (false, text.isEmpty ? "HTTP \(code)" : human(text))
    }

    /// 失败的统一出口：**只管挖「为什么没成」，永远不返回成功文案**。
    /// 115 的报错字段散得到处都是（外层 / data 对象 / data 数组第一条），挨个挖一遍。
    static func failNote(_ root: [String: Any]) -> String {
        let msg = firstMessage(root)
        let code = allCodes(root).first(where: { $0 != 0 }) ?? 0

        if !msg.isEmpty { return human(msg) }
        switch code {
        case 99, 401, 403:
            return "115 登录态过期了，去设置里重新登一次网盘"
        case 911, 990002, 990005:
            return "115 要先把账号验证过一次：用浏览器登 115 网页版，过完验证再回来"
        case 10008:
            return "115 那边已经有这条了（重复任务）"
        default:
            break
        }
        return code != 0 ? "115 没收下（错误码 \(code)）" : "115 没收下这个磁力，但没给原因"
    }

    /// 回包里所有像「错误码」的字段，收集起来统一看
    private static func allCodes(_ root: [String: Any]) -> [Int] {
        let keys = ["errno", "errcode", "errNo", "error_code", "errorCode", "code"]
        var out: [Int] = []
        for k in keys { if let v = int(root[k]) { out.append(v) } }
        if let d = root["data"] as? [String: Any] {
            for k in keys { if let v = int(d[k]) { out.append(v) } }
        } else if let arr = root["data"] as? [Any], let f = arr.first as? [String: Any] {
            for k in keys { if let v = int(f[k]) { out.append(v) } }
        }
        return out
    }

    /// 回包里第一句能读的说明（外层 → data 对象 → data 数组第一条 → data 字符串）
    private static func firstMessage(_ root: [String: Any]) -> String {
        let keys = ["error_msg", "msg", "message", "error", "errorMsg", "info"]
        func pick(_ d: [String: Any]) -> String {
            for k in keys {
                if let s = str(d[k]), !s.isEmpty, s != "0", s != "null" { return s }
            }
            return ""
        }
        let outer = pick(root)
        if !outer.isEmpty { return outer }
        if let d = root["data"] as? [String: Any] {
            let m = pick(d)
            if !m.isEmpty { return m }
        }
        if let arr = root["data"] as? [Any], let f = arr.first as? [String: Any] {
            let m = pick(f)
            if !m.isEmpty { return m }
        }
        if let s = root["data"] as? String, !s.isEmpty, s != "0", s != "null" { return s }
        return ""
    }

    /// 诊断里附上站方原文的关键片段（压成一行），下次出问题不用猜
    static func rawHint(_ data: Data) -> String {
        var s = ""
        if let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            var bits: [String] = []
            for k in ["state", "errno", "errcode", "error_msg", "msg", "message", "error"] {
                if let v = root[k] { bits.append("\(k)=\(v)") }
            }
            if let d = root["data"] {
                let t = "\(d)"
                if t != "<null>" { bits.append("data=\(String(t.prefix(120)))") }
            }
            if !bits.isEmpty { s = bits.joined(separator: " ") }
        }
        if s.isEmpty { s = String(decoding: data.prefix(240), as: UTF8.self) }
        s = s.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return "" }
        return "\n  ↳ 原文：\(String(s.prefix(220)))"
    }

    /// 115 的报错原文太长（带一堆链接和客服提示），压成一句
    static func human(_ raw: String) -> String {
        let s = raw.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespaces)
        if s.contains("请验证账号") { return "115 要先把账号验证过一次（网页版登一下）" }
        if s.contains("登录") || s.contains("登陆") { return "115 登录态过期了" }
        // 10004「错误的链接」：不是没种、也不是被屏蔽，是这条链接的形态它不认
        // （典型就是我们原样转发了带长 dn / 一堆 tr 的磁力）
        if s.contains("错误的链接") || s.contains("链接错误") || s.contains("无效的链接")
            || s.contains("链接格式") {
            return "115 不认这个链接形态（10004 错误的链接）"
        }
        // 下面这几条是离线上最常见的三类拒绝，必须说具体，不能糊成一句「失败」
        if s.contains("屏蔽") || s.contains("违规") || s.contains("敏感") || s.contains("禁止")
            || s.contains("不受支持") { return "115 把这个资源屏蔽了，离线接不了" }
        if s.contains("解析") || s.contains("无效") || s.contains("格式") || s.contains("不是磁力")
            || s.contains("无法下载") { return "115 解析不出这个磁力（多半没种了）" }
        if s.contains("重复") || s.contains("已存在") || s.contains("已经") { return "115 那边已经有这条了（重复任务）" }
        if s.contains("空间") { return "网盘空间不够" }
        if s.contains("频繁") || s.contains("过于") { return "操作太频繁，过一会儿再试" }
        if s.contains("验证") { return "触发风控验证" }
        return String(s.prefix(60))
    }

    /// 把一张 HTML 错误页压成一句人话，**绝不把 CSS 贴给用户看**
    static func plainText(_ data: Data) -> String {
        var s = String(decoding: data, as: UTF8.self)
        guard !s.isEmpty else { return "" }
        // <style>…</style> 可能被截断（没闭合），那样正则会失效，所以先手工切一遍
        while let start = s.range(of: "<style")?.lowerBound {
            if let end = s.range(of: "</style>")?.upperBound {
                s.removeSubrange(start..<end)
            } else {
                s = String(s[s.startIndex..<start])
            }
        }
        while let start = s.range(of: "<script")?.lowerBound {
            if let end = s.range(of: "</script>")?.upperBound {
                s.removeSubrange(start..<end)
            } else {
                s = String(s[s.startIndex..<start])
            }
        }
        if let b = s.range(of: "<body")?.upperBound,
           let e = s.range(of: "</body>")?.lowerBound, b < e {
            s = String(s[b..<e])
        }
        s = s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
        let flat = s.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // 还剩 css 味道的（花括号、冒号分号成堆）说明切漏了，直接不要
        if flat.contains("{"), flat.contains("}") { return "" }
        return String(flat.prefix(60))
    }

    // MARK: - 小工具

    static func esc(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// 「原样」编码：只挡真正会破包/断行的字符，冒号、问号、等号一律留着。
    /// 115 有一路接口是按原始 body 认磁力的，全编码过去它反而不认（就是 10004 的来源之一）。
    static func escLight(_ s: String) -> String {
        var out = ""
        for ch in s.unicodeScalars {
            switch ch.value {
            case 0x20, 0x0A, 0x0D, 0x09: out += "%20"
            case 0x22: out += "%22"
            case 0x27: out += "%27"
            case 0x3C: out += "%3C"
            case 0x3E: out += "%3E"
            case 0x25: out += "%25"
            default: out.unicodeScalars.append(ch)
            }
        }
        return out
    }

    /// 从磁力 / 哈希串里掏出标准 40 位 hex infohash（32 位 base32 也转过来）。
    /// 认不出就返回 nil——那种链接交给调用方判「没法制成磁力」。
    static func infoHash(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        func isHex40(_ t: String) -> Bool {
            t.count == 40 && t.allSatisfy { $0.isHexDigit }
        }
        if let r = s.range(of: "urn:btih:") {
            let tail = String(s[r.upperBound...])
            let token = String(tail.prefix { $0.isLetter || $0.isNumber })
            if isHex40(token) { return token }
            if token.count == 32 { return base32ToHex(token) }
        }
        let only = s.filter { $0.isLetter || $0.isNumber }
        if isHex40(only) { return only }
        if only.count == 32 { return base32ToHex(only) }
        // 兜底：串里随便哪个位置出现 40 位 hex
        var i = s.startIndex
        while i < s.endIndex {
            let end = s.index(i, offsetBy: 40, limitedBy: s.endIndex) ?? s.endIndex
            let chunk = String(s[i..<end])
            if isHex40(chunk) { return chunk }
            i = s.index(after: i)
        }
        return nil
    }

    /// base32（BitTorrent 那种 32 位写法）→ 40 位 hex
    static func base32ToHex(_ raw: String) -> String? {
        let alphabet = "abcdefghijklmnopqrstuvwxyz234567"
        var buffer = 0
        var bits = 0
        var bytes: [UInt8] = []
        for ch in raw.lowercased() {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            let v = alphabet.distance(from: alphabet.startIndex, to: idx)
            buffer = (buffer << 5) | v
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes.append(UInt8((buffer >> bits) & 0xFF))
                buffer &= (1 << bits) - 1
            }
        }
        guard bytes.count >= 20 else { return nil }
        return bytes.prefix(20).map { String(format: "%02x", $0) }.joined()
    }

    static func str(_ any: Any?) -> String? {
        if let s = any as? String { return s }
        if let i = any as? Int { return String(i) }
        if let d = any as? Double { return String(Int(d)) }
        if let b = any as? Bool { return b ? "1" : "0" }
        return nil
    }

    static func int(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        if let b = any as? Bool { return b ? 1 : 0 }
        if let s = any as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func int64(_ any: Any?) -> Int64? {
        if let i = any as? Int64 { return i }
        if let i = any as? Int { return Int64(i) }
        if let d = any as? Double { return Int64(d) }
        if let s = any as? String { return Int64(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func double(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let s = any as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }
}
