import Foundation
import Network
import AVFoundation
import Combine
import UIKit

/// 115 保管端。
///
/// 一个账号在 115 那边只留一份「正在使用的登录票」：iPad 扫了码，安卓再扫，
/// iPad 那份就作废，反过来也一样。以前两个端各自登录，就只能轮流被挤下线。
///
/// 这一层把 iPad 变成「登录票的保管设备」：票只在这儿刷新，别的设备不问 115 要票，
/// 只向 iPad 要。局域网里一条 HTTP 请求，几 KB，片子本身照旧从 115 的 CDN 直连，
/// 不经过 iPad。
///
/// 三件事：
/// 1. 局域网小服务（固定端口 11515，Bonjour 名 `_nv115._tcp`），只认带口令的请求；
/// 2. 后台常驻（用「后台音频」这条系统允许的路子放一段无声循环，屏幕可以关）；
/// 3. 给界面看的实况：地址、口令、连过几次、最近一次谁来的。
final class Cloud115Bridge: ObservableObject, @unchecked Sendable {

    static let shared = Cloud115Bridge()

    /// 固定端口：客户端只要记住一次地址，重启 App 也不用重新配。
    /// 真被占了就顺延一个（11516 / 11517），界面上显示的就是实际在用的那个。
    private static let wantedPorts: [UInt16] = [11515, 11516, 11517]

    private let prefOn = "nv.115.bridge.on"
    private let prefToken = "nv.115.bridge.token"
    private let prefScreen = "nv.115.bridge.screen"

    private let queue = DispatchQueue(label: "nv.115.bridge", qos: .utility)
    private let lock = NSLock()

    /// 正在监听
    @Published private(set) var running = false
    /// 实际端口（0 = 没起来）
    @Published private(set) var port: UInt16 = 0
    /// 起来 / 停掉的原因，给界面看
    @Published private(set) var note = ""
    /// 一共服务过多少次
    @Published private(set) var served = 0
    /// 最近一次是谁来的 / 什么时候
    @Published private(set) var lastClient = ""
    @Published private(set) var lastAt: Date?

    private var listener: NWListener?
    private var booting = false
    private var idleBackup: UIBackgroundTaskIdentifier = .invalid

    private init() {}

    // MARK: - 开关与口令

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: prefOn) }
        set {
            UserDefaults.standard.set(newValue, forKey: prefOn)
            if newValue { start() } else { stop() }
        }
    }

    /// 屏幕常亮（想让它当纯后台机器就关掉）
    var screenAlwaysOn: Bool {
        get { UserDefaults.standard.bool(forKey: prefScreen) }
        set {
            UserDefaults.standard.set(newValue, forKey: prefScreen)
            Task { @MainActor in self.applyIdleTimer() }
        }
    }

    /// 配对口令。第一次打开时生成，之后一直用它；可以手动换。
    var token: String {
        if let s = UserDefaults.standard.string(forKey: prefToken), s.count == 6 { return s }
        let made = Cloud115Bridge.makeToken()
        UserDefaults.standard.set(made, forKey: prefToken)
        return made
    }

    func rollToken() -> String {
        let made = Cloud115Bridge.makeToken()
        UserDefaults.standard.set(made, forKey: prefToken)
        return made
    }

    private static func makeToken() -> String {
        // 去掉容易看错的 0/O/1/I，手抄到安卓上不至于认错
        let pool = Array("23456789ABCDEFGHJKLMNPQRSTUVWXYZ")
        var out = ""
        for _ in 0..<6 {
            out.append(pool[Int.random(in: 0..<pool.count)])
        }
        return out
    }

    // MARK: - 地址

    /// 这台机器在局域网里的地址，形如 192.168.1.20:11515
    var address: String {
        let ip = Cloud115Bridge.localIPv4() ?? "—"
        if port == 0 { return "\(ip):11515" }
        return "\(ip):\(port)"
    }

    var bonjourName: String { "_nv115._tcp" }

    /// 拿本机在 Wi-Fi 上的地址。
    ///
    /// 这里要的是「别人能连进来的那个地址」，所以只认 en0/en1 这类物理网卡，
    /// loopback 和蜂窝一律跳过。
    static func localIPv4() -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }
        var found: String?
        var p = first
        while true {
            let flags = Int32(p.pointee.ifa_flags)
            let up = (flags & IFF_UP) != 0
            let loop = (flags & IFF_LOOPBACK) != 0
            if up, !loop, let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: p.pointee.ifa_name)
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let len = socklen_t(sa.pointee.sa_len)
                if getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    // 家庭局域网基本都是 192.168 / 10 / 172.16-31 这几段
                    let private4 = ip.hasPrefix("192.168.") || ip.hasPrefix("10.")
                        || (ip.hasPrefix("172.") && Cloud115Bridge.isPrivate172(ip))
                    if private4, !ip.isEmpty {
                        // en0 优先，其次随便哪个
                        if name == "en0" { return ip }
                        if found == nil { found = ip }
                    }
                }
            }
            guard let next = p.pointee.ifa_next else { break }
            p = next
        }
        return found
    }

    private static func isPrivate172(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".")
        guard parts.count > 1, let second = Int(parts[1]) else { return false }
        return second >= 16 && second <= 31
    }

    // MARK: - 起停

    func start() {
        queue.async { [weak self] in self?.boot(tryIndex: 0) }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            self.booting = false
            DispatchQueue.main.async {
                self.running = false
                self.port = 0
                self.note = "已关闭"
            }
            BridgeKeepAlive.shared.stop()
            Task { @MainActor in self.applyIdleTimer() }
        }
    }

    /// App 启动 / 回前台时调一次：开关是开的就确保还活着（被系统收掉过会自己起来）
    func ensureRunning() {
        guard enabled else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if self.listener != nil { return }
            self.boot(tryIndex: 0)
        }
    }

    private func boot(tryIndex: Int) {
        if listener != nil || booting { return }
        booting = true

        let wanted: NWEndpoint.Port = tryIndex < Cloud115Bridge.wantedPorts.count
            ? (NWEndpoint.Port(rawValue: Cloud115Bridge.wantedPorts[tryIndex]) ?? .any)
            : .any

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: wanted)
            // 局域网自动发现：安卓那边扫这个服务名就能找到 iPad，不用手输 IP
            l.service = NWListener.Service(name: "夜匣115保管端", type: "_nv115._tcp")

            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let real = l.port?.rawValue ?? wanted.rawValue
                    self.booting = false
                    self.applyKeepAlive()
                    DispatchQueue.main.async {
                        self.running = true
                        self.port = real
                        self.note = "在跑 · 局域网可连"
                    }
                case .failed(let e):
                    self.listener = nil
                    self.booting = false
                    if tryIndex < Cloud115Bridge.wantedPorts.count {
                        self.boot(tryIndex: tryIndex + 1)
                    } else {
                        DispatchQueue.main.async {
                            self.running = false
                            self.port = 0
                            self.note = "起不来：\(e.localizedDescription)"
                        }
                    }
                case .cancelled:
                    self.booting = false
                    DispatchQueue.main.async { self.running = false }
                default:
                    break
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            lock.lock(); listener = l; lock.unlock()
            l.start(queue: queue)
        } catch {
            if tryIndex < Cloud115Bridge.wantedPorts.count {
                boot(tryIndex: tryIndex + 1)
                return
            }
            booting = false
            DispatchQueue.main.async {
                self.running = false
                self.note = "端口被占 / 起不来"
            }
        }
    }

    /// 后台常驻：靠「后台音频」这一条系统允许的路子，放一段无声循环。
    /// 不这么做，iPad 锁屏三十秒后进程就被挂起，局域网里谁也连不上。
    private func applyKeepAlive() {
        let ok = BridgeKeepAlive.shared.start()
        if !ok {
            DispatchQueue.main.async { self.note = "在跑 · 后台保活没起来（锁屏可能断）" }
        }
        Task { @MainActor in self.applyIdleTimer() }
    }

    @MainActor
    private func applyIdleTimer() {
        let on = enabled && screenAlwaysOn && running
        UIApplication.shared.isIdleTimerDisabled = on
    }

    // MARK: - HTTP 收

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        read(conn, buffer: Data())
    }

    private func read(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let d = data, !d.isEmpty { buf.append(d) }
            if let r = buf.range(of: Data([13, 10, 13, 10])) {
                let head = String(decoding: buf[buf.startIndex..<r.lowerBound], as: UTF8.self)
                self.handle(head: head, conn: conn)
                return
            }
            if error != nil || done || buf.count > 32 * 1024 {
                conn.cancel()
                return
            }
            self.read(conn, buffer: buf)
        }
    }

    private func handle(head: String, conn: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { conn.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { headers[k] = v }
        }

        guard method == "GET" || method == "HEAD" else {
            send(conn, code: 405, json: ["ok": false, "why": "只认 GET"], headOnly: false)
            return
        }
        guard let comps = URLComponents(string: "http://lan" + target) else {
            conn.cancel()
            return
        }
        var q: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            if let v = item.value { q[item.name] = v }
        }
        let path = comps.path

        // 谁来的，记一笔（界面上能看到「谁在用」）
        let who = Cloud115Bridge.peerHost(conn)

        // /ping 不要口令：安卓要靠它判断「这台是不是保管端、票还在不在」
        if path == "/ping" || path == "/" {
            markServed(who)
            let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
            send(conn, code: 200, json: [
                "ok": true,
                "app": "nightvault",
                "role": "115-keeper",
                "v": ver,
                "login": Cloud115.shared.isLoggedIn,
                "uptime": Int(Date().timeIntervalSince1970)
            ], headOnly: method == "HEAD")
            return
        }

        // 其余都要口令：局域网里别的设备捡到地址也拿不走票
        let given = q["t"] ?? headers["x-nv-token"] ?? ""
        guard Cloud115Bridge.tokenMatches(given) else {
            markServed(who)
            send(conn, code: 401, json: ["ok": false, "why": "口令不对，看 iPad 设置里那串"], headOnly: false)
            return
        }

        switch path {
        case "/session":
            markServed(who)
            let cookie = Cloud115.shared.savedCookie ?? ""
            let ua = Cloud115Session.shared.storedUA ?? Cloud115.shared.loginUA
            var out: [String: Any] = [
                "ok": !cookie.isEmpty,
                "ua": ua,
                "at": Int(Date().timeIntervalSince1970)
            ]
            if cookie.isEmpty {
                out["why"] = "iPad 这边 115 也没登录，先在 iPad 上登录一次"
            } else {
                out["cookie"] = cookie
                out["uid"] = Cloud115Bridge.uid(in: cookie)
            }
            send(conn, code: 200, json: out, headOnly: method == "HEAD")
            return

        case "/play":
            let pick = q["pickcode"] ?? ""
            guard !pick.isEmpty else {
                send(conn, code: 400, json: ["ok": false, "why": "缺 pickcode"], headOnly: false)
                return
            }
            markServed(who)
            let cookie = Cloud115.shared.savedCookie ?? ""
            let ua = Cloud115Session.shared.storedUA ?? Cloud115.shared.loginUA
            Task {
                do {
                    let u = try await Cloud115.shared.directPlayURL(pickcode: pick)
                    self.send(conn, code: 200, json: [
                        "ok": true,
                        "url": u.absoluteString,
                        "ua": ua,
                        "cookie": cookie,
                        "referer": "https://115.com/"
                    ], headOnly: method == "HEAD")
                } catch {
                    self.send(conn, code: 200, json: [
                        "ok": false,
                        "why": "\(error.localizedDescription)"
                    ], headOnly: method == "HEAD")
                }
            }
            return

        case "/bye":
            // 客户端主动报告「我不用了」，只为让界面上的计数有意义
            markServed(who)
            send(conn, code: 200, json: ["ok": true], headOnly: method == "HEAD")
            return

        default:
            send(conn, code: 404, json: ["ok": false, "why": "没有这个接口"], headOnly: false)
        }
    }

    private static func peerHost(_ conn: NWConnection) -> String {
        switch conn.endpoint {
        case let .hostPort(host, port):
            return "\(host):\(port)"
        default:
            break
        }
        if let e = conn.currentPath?.remoteEndpoint, case let .hostPort(host, port) = e {
            return "\(host):\(port)"
        }
        return "局域网设备"
    }

    /// 从登录票里挑出 UID（只给界面 / 客户端看是哪一路账号，不做别的）
    private static func uid(in cookie: String) -> String {
        for part in cookie.split(separator: ";") {
            let t = part.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("UID=") else { continue }
            return String(t.dropFirst(4))
        }
        return ""
    }

    private static func tokenMatches(_ given: String) -> Bool {
        let want = Array(Cloud115Bridge.shared.token)
        let got = Array(given.uppercased())
        guard want.count == got.count else { return false }
        var diff = 0
        for i in 0..<want.count {
            if want[i] != got[i] { diff += 1 }
        }
        return diff == 0
    }

    private func markServed(_ who: String) {
        DispatchQueue.main.async {
            self.served += 1
            self.lastClient = who
            self.lastAt = Date()
        }
    }

    private func send(_ conn: NWConnection, code: Int, json: [String: Any], headOnly: Bool) {
        var body = Data()
        if !json.isEmpty { body = (try? JSONSerialization.data(withJSONObject: json, options: [])) ?? Data() }
        var head = "HTTP/1.1 \(code) \(Cloud115Bridge.statusText(code))\r\n"
        head += "Content-Type: application/json; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "\r\n"
        var out = Data(head.utf8)
        if !headOnly { out.append(body) }
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private static func statusText(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        default:  return "OK"
        }
    }
}

/// 后台保活：一段无声循环。
///
/// iPadOS 对后台比安卓严得多：锁屏后三十秒进程就被挂起，监听跟着断。
/// 声明了「后台音频」的 App，只要真的在放声音，系统就不挂它。
/// 这里放的是货真价实的静音（全零采样、音量 0），用户听不见任何东西，
/// 但进程能一直活着，局域网那头随时能连上。
final class BridgeKeepAlive: @unchecked Sendable {

    static let shared = BridgeKeepAlive()

    private var player: AVAudioPlayer?
    private let lock = NSLock()

    private init() {}

    @discardableResult
    func start() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let p = player, p.isPlaying { return true }

        guard let url = silenceFile() else { return false }
        do {
            let s = AVAudioSession.sharedInstance()
            // 不要 .mixWithOthers：混合模式下系统认可的「正在播音频」权重更低，
            // 长时间后台容易被当成没在放东西。
            try s.setCategory(.playback, mode: .default, options: [])
            try s.setActive(true)

            let p = try AVAudioPlayer(contentsOf: url)
            p.numberOfLoops = -1
            p.volume = 0
            p.prepareToPlay()
            guard p.play() else { return false }
            player = p
            return true
        } catch {
            return false
        }
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    /// 造一段两秒的静音 WAV（8kHz / 单声道 / 16bit），只在第一次写盘
    private func silenceFile() -> URL? {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let url = dir.appendingPathComponent("nv-115-bridge-silence.wav")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? Int, size > 1000 {
            return url
        }
        let rate = 8000
        let seconds = 2
        let samples = rate * seconds
        let dataBytes = samples * 2
        var d = Data()
        func le32(_ v: Int) {
            var x = UInt32(v).littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        func le16(_ v: Int) {
            var x = UInt16(v).littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        d.append(contentsOf: Array("RIFF".utf8))
        le32(36 + dataBytes)
        d.append(contentsOf: Array("WAVEfmt ".utf8))
        le32(16)
        le16(1)          // PCM
        le16(1)          // 单声道
        le32(rate)
        le32(rate * 2)   // 每秒字节数
        le16(2)          // 块对齐
        le16(16)         // 位深
        d.append(contentsOf: Array("data".utf8))
        le32(dataBytes)
        d.append(Data(count: dataBytes))
        do {
            try d.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}
