import Foundation
import UIKit

/// 115 扫码登录。
///
/// **走电脑端（web）那套接口**：115 下发给电脑浏览器的是长期网页会话，
/// 扫一次能用很久；App 端那份会话反而短，隔阵子就要重新验证。
/// 所以出码、问状态、换票优先全走 web 通道，身份也用桌面浏览器那条 UA——三处必须一致，
/// 一旦出码时是电脑身份、取流时换成 iPad 身份，115 立刻判成另一台设备，把登录态掐掉。
///
/// web 通道万一对不上（115 改过接口、或某个账号不给 web 码），自动退回原来的 App 端通道，
/// 保证「扫码」这个入口任何时候都能用。
final class Cloud115QRLogin {

    static let shared = Cloud115QRLogin()

    /// 一条出码通道：接口前缀 + 出码时用的身份 + 换票时的 app 参数
    struct Channel {
        let tag: String
        let base: String
        let ua: String
        let app: String
    }

    /// 电脑端：长期网页会话，扫一次顶很久
    static let webChannel = Channel(tag: "web",
                                    base: "https://qrcodeapi.115.com/api/1.0/web/1.0",
                                    ua: Cloud115.desktopUA,
                                    app: "web")

    /// App 端：老通道，留着兜底
    static let appChannel = Channel(tag: "ios",
                                    base: "https://qrcodeapi.115.com/api/1.0/ios/1.0",
                                    ua: Cloud115.playerUA,
                                    app: "ios")

    /// 出码按这个顺序试，谁先给码用谁
    static let channels = [webChannel, appChannel]

    /// 兼容老代码：扫码这条线默认的身份（电脑端）
    static let ua = Cloud115.desktopUA

    private let session: URLSession
    /// 扫码这条线自己的 cookie 仓库：不跟网页登录页、旧登录留下的 cookie 混在一起。
    /// 混在一起最典型的后果，就是「扫完拿到的登录态里掺了上一台设备/上一次登录的字段」，
    /// 115 一核就判身份不对，然后人又得重扫。
    private let jar = HTTPCookieStorage()
    private var warmed = false
    /// 换票节流：两次自动换票之间至少隔 4 秒
    private let gate = NSLock()
    private var lastExchange = Date.distantPast

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 12
        cfg.timeoutIntervalForResource = 20
        cfg.httpCookieStorage = jar
        cfg.httpShouldSetCookies = true
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        LocalOnlyGate.install(into: cfg)
        session = URLSession(configuration: cfg)
    }

    /// 一张待扫的码
    struct Ticket {
        let uid: String
        let time: Int
        let sign: String
        let channel: Channel

        /// 这张码换回来的登录态该用哪条身份，存的时候一起记下，之后列目录取流全用它
        var ua: String { channel.ua }

        /// 115 给这条通道下发的现成二维码图
        var imageURL: URL? {
            var c = URLComponents(string: "\(channel.base)/qrcode")
            c?.queryItems = [
                URLQueryItem(name: "uid", value: uid),
                URLQueryItem(name: "time", value: String(time)),
                URLQueryItem(name: "sign", value: sign)
            ]
            return c?.url
        }

        /// 码里的内容。官方图取不回来时用这个自己画一张。
        ///
        /// **必须是 `yun.115.com`**：跟 115 自己那张官方图解码出来的地址一字不差。
        /// 早先这里写成 `115.com/scan/...`，手机 115 App 扫了会当成普通网址打开一页，
        /// 看着像「已登录网页版」，可 115 那边根本没把这张码标成已确认——
        /// 客户端问状态就永远回 90038「请扫描二维码」，页面也就永远不关。
        var payload: String { "https://yun.115.com/scan/dg-\(uid)" }
    }

    enum ScanState {
        case waiting      // 还没人扫
        case scanned      // 扫了，手还没点确认
        case confirmed    // 确认了，登录态已换回来
        case expired      // 码过期了
        case failed       // 网络或接口抽风，接着试就是
    }

    /// 换票过程留下的痕迹，给界面上一行可复制的诊断用。
    /// 只写接口、HTTP 码、拿到的字段名——**不写任何 cookie 值**。
    struct Diag {
        var status = ""
        /// 正在问的这张码的编号前 6 位。画面上显示的码和这里问的码必须是同一张，
        /// 对不上就是「扫的和问的不是一张」，一眼能看出来。
        var ticket = ""
        /// 轮询现场：问到第几次、这张码是 115 给的官方图还是本机画的。
        /// 出问题时光有状态码不够——「码是不是本机画的」「循环还活着没有」这两件事
        /// 一样能决定成败，都摆出来就不用再来回猜。
        var live = ""
        var logged: [String] = []

        var text: String {
            var out: [String] = []
            if !live.isEmpty { out.append(live) }
            if !status.isEmpty {
                out.append(ticket.isEmpty ? "状态: \(status)" : "码 \(ticket) · 状态: \(status)")
            }
            out.append(contentsOf: logged.suffix(4))
            return out.joined(separator: "\n")
        }

        mutating func note(_ line: String) {
            logged.append(line)
            if logged.count > 12 { logged.removeFirst(logged.count - 12) }
        }
    }

    // MARK: - 请求

    private func request(_ url: URL, query: [(String, String)] = [],
                         ua: String? = nil) -> URLRequest? {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if !query.isEmpty {
            comps?.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        }
        guard let final = comps?.url else { return nil }
        var req = URLRequest(url: final)
        req.setValue(ua ?? Cloud115QRLogin.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("https://115.com/", forHTTPHeaderField: "Referer")
        req.setValue("https://115.com", forHTTPHeaderField: "Origin")
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.timeoutInterval = 12
        return req
    }

    /// 先摸一下 115 首页，让 115 那边先发个基础 cookie。没有它，出码接口偶尔会回空包。
    private func warm() async {
        guard !warmed else { return }
        warmed = true
        if let req = request(URL(string: "https://115.com/")!,
                             ua: Cloud115QRLogin.webChannel.ua) {
            _ = try? await session.data(for: req)
        }
    }

    // MARK: - 出码

    /// 优先电脑端出码；电脑端不给，退回 App 端
    func newTicket() async throws -> Ticket {
        await warm()
        var lastError: Error = Cloud115Error.badResponse("115 没给二维码，点「换一张」再试")
        for ch in Cloud115QRLogin.channels {
            do {
                return try await ticket(on: ch)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func ticket(on ch: Channel) async throws -> Ticket {
        guard let req = request(URL(string: "\(ch.base)/token")!,
                                query: [("account", "")], ua: ch.ua) else {
            throw Cloud115Error.badResponse("地址拼错了")
        }
        guard let (data, _) = try? await session.data(for: req) else {
            throw Cloud115Error.badResponse("连不上 115，检查一下网络")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let root = obj as? [String: Any],
              let d = root["data"] as? [String: Any],
              let uid = d["uid"] as? String, !uid.isEmpty,
              let sg = d["sign"] as? String, !sg.isEmpty else {
            throw Cloud115Error.badResponse("115 没给二维码，点「换一张」再试")
        }
        let tm = (d["time"] as? Int) ?? Int((d["time"] as? Double) ?? 0)
        return Ticket(uid: uid, time: tm, sign: sg, channel: ch)
    }

    /// 取官方那张二维码图。取不回来就返回 nil，界面自己画一张补上。
    func qrImage(_ t: Ticket) async -> UIImage? {
        guard let url = t.imageURL, let req = request(url, ua: t.channel.ua) else { return nil }
        guard let (data, _) = try? await session.data(for: req),
              let img = UIImage(data: data), img.size.width > 40 else { return nil }
        return img
    }

    // MARK: - 问状态

    func poll(_ t: Ticket) async -> (state: ScanState, cookie: String?, message: String, diag: Diag) {
        var diag = Diag()
        diag.ticket = String(t.uid.prefix(6))
        let n = String(Int(Date().timeIntervalSince1970 * 1000))
        guard let req = request(URL(string: "\(t.channel.base)/status")!,
                                query: [("uid", t.uid), ("time", String(t.time)),
                                        ("sign", t.sign), ("_", n)],
                                ua: t.channel.ua) else {
            return (.failed, nil, "", diag)
        }
        guard let (data, resp) = try? await session.data(for: req) else {
            diag.status = "状态接口连不上"
            return (.failed, nil, "", diag)
        }
        let http = (resp as? HTTPURLResponse)?.statusCode ?? -1
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let root = obj as? [String: Any] else {
            diag.status = "HTTP \(http) 回包不是 JSON"
            return (.failed, nil, "", diag)
        }
        let msg = (root["message"] as? String) ?? ""
        let code = Cloud115QRLogin.intValue(root["code"])
        let stateNum = Cloud115QRLogin.intValue(root["state"])
        let stateBool = (root["state"] as? Bool) ?? false
        diag.status = "code=\(code) msg=\(msg.isEmpty ? "-" : msg) http=\(http)"

        // 「确认了」不止一种写法：老通道给 state=true，新通道给 state=1
        // （个别版本直接回 code=0 且没有 message）。以前只认 state==1，
        // 手机那头明明已经「已登录」，这边却一直当没确认。
        let confirmed = stateBool || stateNum >= 1 || (code == 0 && msg.isEmpty)

        if confirmed {
            // 确认了，立刻换登录态；换不到就退回「再等等」，下一轮接着换。
            // 换票一轮要发好几个请求，轮询每 1.2 秒一次，不卡间隔会把 115 惹毛，
            // 所以两次换票之间至少隔 4 秒（手动点「我已经确认了」不受这个限制）。
            gate.lock()
            let ready = Date().timeIntervalSince(lastExchange) >= 4
            if ready { lastExchange = Date() }
            gate.unlock()
            if ready, let ck = await exchange(t, diag: &diag), !ck.isEmpty {
                return (.confirmed, ck, "登录成功", diag)
            }
            diag.note("已确认但没换到完整登录态")
            return (.scanned, nil, "已确认，正在取登录态…", diag)
        }
        if msg.contains("过期") || msg.contains("失效") || code == 90039 {
            return (.expired, nil, msg, diag)
        }
        if msg.contains("确认") || msg.contains("已扫描") || code == 90001 || code == 90037 {
            return (.scanned, nil, msg, diag)
        }
        if msg.contains("扫描") || code == 90038 || code == 0 {
            return (.waiting, nil, msg, diag)
        }
        return (.waiting, nil, msg, diag)
    }

    /// 界面上「我已经在手机上确认了」那颗按钮：跳过轮询，立刻拿这张码换一次。
    /// 换到就返回登录态，换不到把诊断一起带回去，别让人对着二维码干等。
    func forceExchange(_ t: Ticket) async -> (cookie: String?, diag: Diag) {
        var diag = Diag()
        diag.ticket = String(t.uid.prefix(6))
        gate.lock(); lastExchange = Date(); gate.unlock()
        let ck = await exchange(t, diag: &diag, rounds: 2)
        return (ck, diag)
    }

    /// 轮询期间隔一阵直接拿这张码换一次登录态，**不看 status 怎么说**。
    ///
    /// 有些账号 115 的 status 接口会一直回「请扫描二维码 / 90038」，可手机那头其实早就确认了——
    /// 这时候唯一靠得住的判据就是「换票换不换得到」。这条通道专门兜那种情况：
    /// 每 `minGap` 秒最多试一次（默认 12 秒），换到就直接登录成功。
    func probe(_ t: Ticket, minGap: TimeInterval = 12) async -> (cookie: String?, diag: Diag)? {
        gate.lock()
        let ready = Date().timeIntervalSince(lastExchange) >= minGap
        if ready { lastExchange = Date() }
        gate.unlock()
        guard ready else { return nil }
        var diag = Diag()
        diag.ticket = String(t.uid.prefix(6))
        let ck = await exchange(t, diag: &diag)
        return (ck, diag)
    }

    /// 115 那边的数字字段有时是 Int、有时是 Bool / Double，统一成 Int 再比。
    private static func intValue(_ any: Any?) -> Int {
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        if let b = any as? Bool { return b ? 1 : 0 }
        if let s = any as? String { return Int(s) ?? 0 }
        return 0
    }

    /// 拿确认过的码换登录态。
    ///
    /// 换票的路径比出码路径更容易随 115 改版变动，所以这里不押一条：
    /// 这条通道自己的地址先试，不通就把同期几个地址也试一遍，谁先给全关键三项就用谁。
    /// 换回来的 cookie 就是 UID/CID/SEID/KID 那一套，网页端那份有效期长得多。
    private func exchange(_ t: Ticket, diag: inout Diag, rounds: Int = 1) async -> String? {
        var paths: [String] = []
        // 这张码是哪条通道出的，就先走哪条；其余几条当兜底。
        for tag in [t.channel.tag, "web", "ios"] {
            let p = "https://passportapi.115.com/app/1.0/\(tag)/1.0/check/sso"
            if !paths.contains(p) { paths.append(p) }
        }
        paths.append("https://passportapi.115.com/app/1.0/1.0/check/sso")

        for round in 0..<max(1, rounds) {
            for path in paths {
                // 换票接口各个版本 GET / POST 都收过，两种都试一遍：
                // 只发 GET 时遇到过 115 回「请重新登录」，换 POST 才把 Set-Cookie 吐出来。
                for method in ["GET", "POST"] {
                    let n = String(Int(Date().timeIntervalSince1970 * 1000))
                    var body = "uid=\(t.uid)&time=\(t.time)&sign=\(t.sign)&app=\(t.channel.app)"
                    body += "&account=\(t.channel.app)&_=\(n)"
                    guard var req = request(URL(string: path)!,
                                            query: method == "GET"
                                                ? [("uid", t.uid), ("time", String(t.time)),
                                                   ("sign", t.sign), ("app", t.channel.app), ("_", n)]
                                                : [],
                                            ua: t.channel.ua) else { continue }
                    if method == "POST" {
                        req.httpMethod = "POST"
                        req.setValue("application/x-www-form-urlencoded; charset=UTF-8",
                                     forHTTPHeaderField: "Content-Type")
                        req.httpBody = body.data(using: .utf8)
                    }
                    let short = String(path.split(separator: "/").suffix(3).joined(separator: "/"))
                    guard let (data, resp) = try? await session.data(for: req),
                          let http = resp as? HTTPURLResponse else {
                        diag.note("\(short) \(method) 连不上")
                        continue
                    }

                    // 三处来源合成一份：这一趟回包的 Set-Cookie 最权威，
                    // 其次是我们这条线自己的 cookie 仓库（302 中转时字段常只在仓库里）。
                    var map = Cloud115QRLogin.grab(Cloud115QRLogin.setCookieHeader(http))
                    for c in (jar.cookies ?? []) where c.domain.contains("115.com") {
                        if map[c.name] == nil, !c.value.isEmpty { map[c.name] = c.value }
                    }
                    let got = ["UID", "CID", "SEID", "KID"].filter { map[$0] != nil }
                    let brief = Cloud115QRLogin.hint(data)
                    diag.note("\(short) \(method) HTTP \(http.statusCode) 字段[\(got.joined(separator: ","))]\(brief.isEmpty ? "" : " \(brief)")")

                    if map["UID"] != nil, map["CID"] != nil, map["SEID"] != nil {
                        return Cloud115Session.join(map)
                    }
                }
            }
            if round < rounds - 1 { try? await Task.sleep(nanoseconds: 900_000_000) }
        }
        return nil
    }

    /// 从响应头里把 Set-Cookie 全捞出来。iOS 会把多条并成一个逗号串，
    /// 而字段值本身不含逗号，所以直接拼起来交给正则抓名字更稳。
    private static func setCookieHeader(_ resp: HTTPURLResponse) -> String {
        var raw = ""
        for (k, v) in resp.allHeaderFields {
            let key = (k as? String) ?? "\(k)"
            if key.lowercased() == "set-cookie" { raw += "\(v);" }
        }
        return raw
    }

    /// 只抓鉴权那四项。以前按「;」切分整串，多条 Set-Cookie 合并后
    /// 第二段开头会带着「, CID=…」，键名变成「, CID」——CID 就这么丢了，
    /// 于是「已确认但永远换不到登录态」。
    static func grab(_ raw: String) -> [String: String] {
        var map: [String: String] = [:]
        guard !raw.isEmpty else { return map }
        let pattern = "(UID|CID|SEID|KID)=([^;,\\s]+)"
        let ns = raw as NSString
        if let re = try? NSRegularExpression(pattern: pattern) {
            for m in re.matches(in: raw, range: NSRange(location: 0, length: ns.length))
            where m.numberOfRanges == 3 {
                let k = ns.substring(with: m.range(at: 1))
                let v = ns.substring(with: m.range(at: 2))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { map[k] = v }
            }
        }
        return map
    }

    /// 回包里那句人话（诊断用），超过 40 个字截断
    private static func hint(_ data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return data.isEmpty ? "空回包" : "非 JSON"
        }
        let msg = (obj["message"] as? String) ?? (obj["error"] as? String) ?? ""
        let code = intValue(obj["code"] ?? obj["errno"])
        if msg.isEmpty { return code == 0 ? "" : "code=\(code)" }
        return String(msg.prefix(40))
    }

}
