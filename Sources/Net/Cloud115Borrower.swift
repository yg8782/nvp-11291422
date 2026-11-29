import Foundation
import Network
import UIKit

/// 115 借票（客户端那一半）。
///
/// `Cloud115Bridge` 解决的是「票只在一台 iPad 上刷新」；这里解决的是
/// 「这台 iPad 不登录、不扫码，照样能用」——两台放在同一个 Wi-Fi 下，
/// 本机向保管端要一次登录票，塞进本机保险箱，之后所有请求都用这张票。
///
/// 为什么必须这么做：115 一个账号同时只认一份「正在用的票」。
/// 第二台设备自己扫一次码，第一台那份立刻作废（安卓那边就是这么被顶下线的）。
/// 所以这台**不许自己登录**，票只从保管端借；凉了再借一张。
///
/// 三件事：配置（地址 / 口令）、要票、同一个 Wi-Fi 里自动找保管端。
final class Cloud115Borrower: ObservableObject, @unchecked Sendable {

    static let shared = Cloud115Borrower()

    struct Peer: Identifiable, Equatable {
        let id: String
        let name: String
        let host: String
        let port: Int
    }

    private let prefOn    = "nv.115.borrow.on"
    private let prefHost  = "nv.115.borrow.host"
    private let prefPort  = "nv.115.borrow.port"
    private let prefToken = "nv.115.borrow.token"
    private let prefName  = "nv.115.borrow.name"
    private let prefAt    = "nv.115.borrow.at"
    private let prefWhy   = "nv.115.borrow.why"
    private let prefCache = "nv.115.borrow.cache"
    private let prefUA    = "nv.115.borrow.ua"

    /// 票够新就不再问一遍（跟安卓那边同一个节奏）
    private let freshSeconds: TimeInterval = 45
    /// 多久跟保管端对一次（保管端会跟着用票往后续期，这边要跟上）
    private let tickSeconds: TimeInterval = 600

    private let ud = UserDefaults.standard

    @Published private(set) var ok = false
    @Published private(set) var busy = false
    @Published private(set) var discovering = false
    @Published private(set) var lastWhy = ""
    @Published private(set) var lastAt: Date?
    @Published private(set) var peers: [Peer] = []
    @Published private(set) var note = ""

    private var browser: NWBrowser?
    private var ticking = false

    private init() {
        let t = ud.double(forKey: prefAt)
        if t > 0 { lastAt = Date(timeIntervalSince1970: t) }
        lastWhy = ud.string(forKey: prefWhy) ?? ""
        ok = isOn && Cloud115.shared.isLoggedIn
    }

    // MARK: - 配置

    var isOn: Bool { ud.bool(forKey: prefOn) }

    var host: String {
        (ud.string(forKey: prefHost) ?? "").trimmingCharacters(in: .whitespaces)
    }

    var port: Int {
        let p = ud.integer(forKey: prefPort)
        return (p > 0 && p < 65536) ? p : 11515
    }

    var token: String {
        (ud.string(forKey: prefToken) ?? "").trimmingCharacters(in: .whitespaces).uppercased()
    }

    var peerName: String { ud.string(forKey: prefName) ?? "" }

    var configured: Bool { !host.isEmpty && !token.isEmpty }

    func setOn(_ v: Bool) {
        ud.set(v, forKey: prefOn)
        publish { self.ok = v && Cloud115.shared.isLoggedIn }
        if v {
            note = ""
            boot()
        } else {
            stopDiscover()
            note = "借票关掉了。本机手上这张票还留着，照旧能用；只是不再跟那台 iPad 对新的。"
        }
    }

    func save(host h: String, port p: Int, token t: String, name: String = "") {
        ud.set(h.trimmingCharacters(in: .whitespaces), forKey: prefHost)
        ud.set(max(1, min(65535, p)), forKey: prefPort)
        ud.set(t.trimmingCharacters(in: .whitespaces).uppercased(), forKey: prefToken)
        if !name.isEmpty { ud.set(name, forKey: prefName) }
        // 换了目标，上次同步的时间作废，下一次强制真去要
        ud.removeObject(forKey: prefAt)
        lastAt = nil
    }

    func adopt(_ peer: Peer) {
        save(host: peer.host, port: peer.port, token: token, name: peer.name)
        note = "已选「\(peer.name)」· \(peer.host):\(peer.port)，再填那台 iPad 上显示的六位口令"
    }

    // MARK: - 冷启动 / 开关打开

    /// 先把上次借到的那张票塞回本机（界面立刻是登录态），再后台跟保管端对一次。
    func boot() {
        guard isOn else { return }
        if let cached = ud.string(forKey: prefCache), !cached.isEmpty,
           !Cloud115.shared.isLoggedIn {
            Cloud115.shared.saveCookie(cached, ua: ud.string(forKey: prefUA), origin: "bridge")
            Cloud115AutoLogin.shared.markLoginRestored("票来自 iPad（上次借的那张）")
            publish { self.ok = true }
        }
        if configured {
            syncSoon(force: true)
            startTicking()
        }
    }

    func syncSoon(force: Bool = false) {
        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.sync(force: force)
        }
    }

    /// 向保管端要一次票。拿到就写进本机保险箱。
    /// - Parameter force: 不管刚问过没，真去问一次（票被 115 判凉、回到前台时用）
    @discardableResult
    func sync(force: Bool = false) async -> Bool {
        guard isOn, configured else { return false }

        if !force, let at = lastAt, Date().timeIntervalSince(at) < freshSeconds,
           Cloud115.shared.isLoggedIn {
            return true
        }

        publish { self.busy = true }

        defer { publish { self.busy = false } }

        let h = host
        let p = port
        let t = token
        guard let url = URL(string: "http://\(h):\(p)/session?t=\(t)") else {
            finish(good: false, why: "地址填得不对")
            return false
        }

        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        // 这种一次性的取票请求不要走缓存
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.setValue("close", forHTTPHeaderField: "Connection")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 {
                finish(good: false, why: "口令不对，看那台 iPad 设置里显示的那六位")
                return false
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                finish(good: false, why: "回包看不懂（对面可能不是夜匣保管端）")
                return false
            }
            if let app = obj["app"] as? String, app != "nightvault" {
                finish(good: false, why: "对面不是夜匣保管端")
                return false
            }
            guard (obj["ok"] as? Bool) == true else {
                finish(good: false, why: (obj["why"] as? String) ?? "那台 iPad 上 115 没登录")
                return false
            }
            guard let cookie = obj["cookie"] as? String, !cookie.isEmpty else {
                finish(good: false, why: "那台 iPad 回了空票")
                return false
            }
            let ua = (obj["ua"] as? String) ?? ""
            adoptTicket(cookie: cookie, ua: ua)
            finish(good: true, why: "")
            return true
        } catch {
            finish(good: false, why: Cloud115Borrower.human(error))
            return false
        }
    }

    /// 把要来的票写进本机。跟手上那份一模一样就不重写（重写会清播放缓存）。
    private func adoptTicket(cookie: String, ua: String) {
        ud.set(cookie, forKey: prefCache)
        if !ua.isEmpty { ud.set(ua, forKey: prefUA) }

        if let cur = Cloud115.shared.savedCookie, cur == cookie {
            Cloud115AutoLogin.shared.markLoginRestored("票来自 iPad")
            return
        }
        Cloud115.shared.saveCookie(cookie, ua: ua.isEmpty ? nil : ua, origin: "bridge")
        Cloud115AutoLogin.shared.markLoginRestored("票来自 iPad")
    }

    // MARK: - 定时对票

    private func startTicking() {
        guard !ticking else { return }
        ticking = true
        Task.detached(priority: .background) { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: UInt64(10 * 60 * 1_000_000_000))
                guard let self else { return }
                guard self.isOn else { return }
                guard self.configured else { continue }
                _ = await self.sync(force: true)
            }
        }
        _ = tickSeconds
    }

    // MARK: - 测连通

    /// 手动测一下，回一句人话。
    func probe(host h: String, port p: Int, token t: String) async -> String {
        let hh = h.trimmingCharacters(in: .whitespaces)
        guard !hh.isEmpty else { return "先填那台 iPad 设置里显示的地址" }
        guard let u = URL(string: "http://\(hh):\(p)/ping") else { return "地址填得不对" }

        var req = URLRequest(url: u)
        req.timeoutInterval = 4
        let t0 = Date()
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (o["ok"] as? Bool) == true else {
                return "连上了，但它说不行（\(ms)ms）"
            }
            if (o["login"] as? Bool) != true {
                return "连上了（\(ms)ms），但那台 iPad 上 115 没登录，先去它上面登录"
            }

            let tk = t.trimmingCharacters(in: .whitespaces).uppercased()
            guard let u2 = URL(string: "http://\(hh):\(p)/session?t=\(tk)") else {
                return "地址填得不对"
            }
            var r2 = URLRequest(url: u2)
            r2.timeoutInterval = 5
            let (d2, resp2) = try await URLSession.shared.data(for: r2)
            if (resp2 as? HTTPURLResponse)?.statusCode == 401 { return "连上了，但口令不对" }
            guard let o2 = try JSONSerialization.jsonObject(with: d2) as? [String: Any],
                  (o2["ok"] as? Bool) == true else {
                return "连上了，票没拿到（那台 iPad 上 115 可能没登录）"
            }
            return "通了 · \(ms)ms · 票已拿到"
        } catch {
            return "连不上：\(Cloud115Borrower.human(error))"
        }
    }

    // MARK: - 同一个 Wi-Fi 里找保管端

    func discover() {
        guard !discovering else { return }
        publish {
            self.discovering = true
            self.peers = []
            self.note = "正在同一个 Wi-Fi 里找保管端…"
        }

        let params = NWParameters.tcp
        let b = NWBrowser(for: .bonjour(type: "_nv115._tcp", domain: nil), using: params)
        browser = b

        b.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let e) = state {
                self.publish {
                    self.note = "找不了：\(e.localizedDescription)"
                    self.discovering = false
                }
            }
        }

        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            for r in results { self.resolve(r) }
        }

        b.start(queue: DispatchQueue(label: "nv.115.borrow.discover"))

        // 8 秒还没找到就收摊，别让界面一直转
        Task.detached { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self else { return }
            self.stopDiscover()
            self.publish {
                self.discovering = false
                if self.peers.isEmpty {
                    self.note = "没找到。两台是不是同一个 Wi-Fi？那台 iPad 上的保管端开着吗？"
                }
            }
        }
    }

    func stopDiscover() {
        browser?.cancel()
        browser = nil
        publish { self.discovering = false }
    }

    /// Bonjour 只给服务名，不给 IP 和端口——连一下，从路径上把这两样读出来。
    private func resolve(_ result: NWBrowser.Result) {
        guard case let .service(name, _, _, _) = result.endpoint else { return }

        let conn = NWConnection(to: result.endpoint, using: .tcp)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let path = conn.currentPath,
                      case let .hostPort(hostEndPoint, portEndPoint) = path.remoteEndpoint else {
                    conn.cancel()
                    return
                }
                let h: String
                switch hostEndPoint {
                case .ipv4(let a):
                    h = "\(a)"
                case .ipv6(let a):
                    h = "\(a)".split(separator: "%").first.map(String.init) ?? "\(a)"
                case .name(let n, _):
                    h = n
                @unknown default:
                    conn.cancel()
                    return
                }
                let peer = Peer(id: "\(h):\(portEndPoint.rawValue)",
                                name: name,
                                host: h,
                                port: Int(portEndPoint.rawValue))
                conn.cancel()
                self.publish {
                    if !self.peers.contains(where: { $0.id == peer.id }) {
                        self.peers.append(peer)
                    }
                    self.note = "找到了 \(self.peers.count) 台，点一台填进去"
                }
            case .failed, .cancelled:
                conn.cancel()
            default:
                break
            }
        }
        conn.start(queue: DispatchQueue(label: "nv.115.borrow.resolve"))

        // 3 秒连不上就放弃这一条
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { conn.cancel() }
    }

    // MARK: - 状态文案

    var statusText: String {
        if !isOn { return "借票没开" }
        if busy { return "正在向 iPad 要票…" }
        if ok {
            let n = peerName.isEmpty ? "iPad" : peerName
            if let at = lastAt { return "票来自 \(n) · \(Cloud115Borrower.timeText(at))" }
            return "票来自 \(n)"
        }
        if !configured { return "还没填地址和口令" }
        return lastWhy.isEmpty ? "还没连上过" : lastWhy
    }

    private static func timeText(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        if s < 60 { return "刚同步" }
        if s < 3600 { return "\(s / 60) 分钟前同步" }
        return "\(s / 3600) 小时前同步"
    }

    private static func human(_ e: Error) -> String {
        let ns = e as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return "超时（那台 iPad 可能锁屏被挂起了，把它上面的夜匣打开）"
            case NSURLErrorCannotConnectToHost:
                return "连不上（地址对不对？两台在同一个 Wi-Fi 吗？）"
            case NSURLErrorCannotFindHost:
                return "地址解析不了"
            case NSURLErrorNotConnectedToInternet:
                return "本机没连 Wi-Fi"
            default:
                break
            }
        }
        return ns.localizedDescription
    }

    // MARK: - 收尾

    private func finish(good: Bool, why: String) {
        let now = Date()
        ud.set(now.timeIntervalSince1970, forKey: prefAt)
        ud.set(why, forKey: prefWhy)
        publish {
            self.ok = good
            self.lastAt = now
            self.lastWhy = why
        }
    }

    private func publish(_ body: @escaping () -> Void) {
        if Thread.isMainThread {
            body()
        } else {
            DispatchQueue.main.async(execute: body)
        }
    }
}
