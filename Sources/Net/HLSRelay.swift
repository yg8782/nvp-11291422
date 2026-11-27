import Foundation
import Network

/// 115 的 HLS 为什么老在分片上 403 —— 一句话：**播放内核带不了它要的那个身份**。
///
/// 115 的播放清单是按「要清单的那个人」签的：同一份 cookie、同一个 UA，
/// 清单和分片对得上才给数据。播放内核（libmpv）的 `http-header-fields`
/// 是用**逗号切分**的，没有转义机制，UA 里那个 `(KHTML, like Gecko)` 一带上来
/// 就被切成「半截 UA + 一段垃圾头」——清单还能过，分片一律 403。
/// 表现就是：清单 HTTP 200、第一个 .ts 就 403，诊断写着「这条流本身取不到」，
/// 其实流是好的，是请求身份在半路被切坏了。日本区走的是站上直链，不碰 115，
/// 所以只有欧美区（全靠 115 网盘）整片整片地播不出来。
///
/// 这一层干的事很朴素：App 自己起一个本地小 HTTP 服务（只听 127.0.0.1），
/// 播放内核只跟它说话；它拿着**原封不动的 UA / Cookie / Referer** 去 115
/// 取清单、取子清单、取 AES 密钥、取每一个分片，再原样递回去。
/// 内核发出去的是什么 UA 都不再重要，因为 115 那头看到的始终是同一个人。
final class HLSRelay: @unchecked Sendable {
    static let shared = HLSRelay()

    private let lock = NSLock()
    private var port: UInt16 = 0
    private var booting = false
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "nv.hlsrelay", qos: .userInitiated)

    /// 中转自己把片子搞挂了（比如上游连中转这份身份都不认）：整轮任务不再用它，
    /// 让客户端退回直连那条今天已经存在的路，绝不比现在更糟
    private var disabledAt: Date?

    private let cacheLock = NSLock()
    private var playlistCache: [String: (text: String, at: Date)] = [:]
    private var cachePort: UInt16 = 0

    /// 上游这条路最近一次到底怎么样：内核报「没画面」时，
    /// 光看它自己的状态分不清是「还在等首包」还是「真断了」。
    /// ok=false + 没有成功过 = 还在等，这时候重载只会把连接又砍一遍。
    private var upOKAt: Date?
    private var upFailText: String = ""
    private var upFailAt: Date?

    private func markUpstreamOK() {
        lock.lock()
        upOKAt = Date()
        upFailText = ""
        upFailAt = nil
        lock.unlock()
    }

    private func markUpstreamFail(_ note: String) {
        lock.lock()
        upFailText = note
        upFailAt = Date()
        lock.unlock()
    }

    /// 新的一次播放：把上一部留下的结果清掉
    func resetUpstreamState() {
        lock.lock()
        upOKAt = nil
        upFailText = ""
        upFailAt = nil
        lock.unlock()
    }

    /// 上游至今一个字节都没交出来（或最近一次是失败）→ 内核那条「没画面」是正常的等待，
    /// 不是解码/滤镜的问题，**绝不能重载**（重载等于把已经握上的连接再砍掉重来）。
    var upstreamStillWaiting: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let ok = upOKAt else { return true }
        if let f = upFailAt, f > ok { return true }
        return false
    }

    /// 诊断面板用：上游这条路的一句话现状
    var upstreamLine: String {
        lock.lock()
        defer { lock.unlock() }
        if let ok = upOKAt {
            let ago = Int(Date().timeIntervalSince(ok))
            if let f = upFailAt, f > ok, !upFailText.isEmpty {
                return "最近一次没取到：\(upFailText)（\(max(ago, 0)) 秒前取到过数据）"
            }
            return "已取到数据 · \(max(ago, 0)) 秒前"
        }
        if !upFailText.isEmpty {
            return "一个字节都没取到：\(upFailText)"
        }
        return "还没开始取"
    }

    /// 正在转发的大文件。强持有到它自己收尾，否则会被当场释放、连接跟着断。
    private let fwdLock = NSLock()
    private var forwarders: [Forwarder] = []

    private func hold(_ f: Forwarder) {
        fwdLock.lock(); forwarders.append(f); fwdLock.unlock()
    }

    private func release(_ f: Forwarder) {
        fwdLock.lock()
        forwarders.removeAll { $0 === f }
        fwdLock.unlock()
    }

    /// 拉上游专用的会话：不存 cookie、不认缓存。
    /// 登录态一律从 Cloud115 现取，115 每趟回包都会续期，用旧的马上就被判过期。
    private let upstream: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        // 单条请求 30 秒、一条资源最多 3 分钟。
        // 以前是 20 / 45：国内到 Cloudflare 的首包经常十几秒才回来，
        // 195KB 的大清单走慢线路能拖到 40 秒以上，一超时就当「取不到」，
        // 表现就是清单永远失败、画面永远 0x0。
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 180
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        LocalOnlyGate.install(into: cfg)
        return URLSession(configuration: cfg)
    }()

    // MARK: - 对外

    func disable() {
        lock.lock()
        disabledAt = Date()
        lock.unlock()
    }

    /// 这条停用标记现在**只用于诊断显示**，不再拦取流：
    /// 115 的清单交给内核直连是必死的（内核带不上签清单那份身份），
    /// 再差的中转也比直连强，所以 relayed() 里不再看它。
    /// 顺带把冷却从十分钟砍到二十秒——以前一部片被拒，后面十分钟开什么都直连黑屏。
    private let coolDown: TimeInterval = 20

    var isDisabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let at = disabledAt else { return false }
        if Date().timeIntervalSince(at) > coolDown {
            disabledAt = nil
            return false
        }
        return true
    }

    /// 新的一次播放：把「上一部片留下的停用」清掉。
    /// 115 的清单只有中转这一条活路（内核带不上它要的 UA/Cookie），
    /// 上一部 403 就把后面每一部都按住，等于整批片黑屏。
    func reset() {
        lock.lock()
        disabledAt = nil
        lock.unlock()
    }

    /// 诊断面板用：中转到底起没起来、有没有被按住。以前这块完全看不到，
    /// 只能从「取流：直连 115」这一行反推，太费劲。
    var statusLine: String {
        lock.lock()
        let p = port
        let d = disabledAt
        lock.unlock()
        if p == 0 { return "没起来（内核只能直连）" }
        if let d, Date().timeIntervalSince(d) <= coolDown {
            let left = Int(coolDown - Date().timeIntervalSince(d))
            return "127.0.0.1:\(p) · 刚被按住，\(max(left, 1)) 秒后自动恢复"
        }
        return "已启用 127.0.0.1:\(p)"
    }

    // MARK: - 自检（诊断面板用）

    /// 最近一次自检的结果，播放页诊断直接读它
    private var lastCheckText = "还没跑"
    var lastCheck: String {
        lock.lock(); defer { lock.unlock() }
        return lastCheckText
    }

    private func storeCheck(_ s: String) {
        lock.lock(); lastCheckText = s; lock.unlock()
    }

    /// 从内核手上那条本地地址开始，把「清单 → 子清单 → 首段」真走一遍。
    ///
    /// 内核报 Empty segment 的时候，光看它的日志分不清是三件事里的哪一件：
    /// 中转根本没通、子清单地址改错了、还是 115 真的不给分片。
    /// 这一趟走通就说明前半段全对，剩下的问题只可能在 115 那头；
    /// 走不通就直接指出断在第几步。
    func runSelfCheck(local: URL) async -> String {
        let r = await selfCheck(local: local)
        storeCheck(r)
        return r
    }

    private func selfCheck(local: URL) async -> String {
        guard local.host == "127.0.0.1" else { return "没走中转：内核拿到的是直连地址" }
        if local.path == "/f" {
            let (s0, d0) = await fetch(local, range: true)
            guard s0 == 200, !d0.isEmpty else { return "原档直连取不到（HTTP \(s0)）" }
            return "原档 OK \(max(d0.count / 1024, 1))KB"
        }
        let (s1, d1) = await fetch(local)
        guard s1 == 200 else { return "清单取不到（HTTP \(s1)）—— 中转没回包" }
        let t1 = String(decoding: d1, as: UTF8.self)
        guard t1.contains("#EXTM3U") else { return "清单回了 \(d1.count) 字节，不是 m3u8" }
        guard let child = firstURI(in: t1) else { return "清单 OK，但里面没有分片地址" }
        if HLSRelay.wantsRelayFile(child) {
            let (s3, d3) = await fetch(child, range: true)
            guard s3 == 200, !d3.isEmpty else { return "清单 OK · 首段失败 HTTP \(s3)" }
            return "清单 OK · 首段 OK \(max(d3.count / 1024, 1))KB"
        }
        let (s2, d2) = await fetch(child)
        guard s2 == 200 else { return "清单 OK · 子清单 HTTP \(s2)" }
        let t2 = String(decoding: d2, as: UTF8.self)
        guard let seg = firstURI(in: t2) else { return "清单 OK · 子清单里没分片" }
        let (s3, d3) = await fetch(seg, range: true)
        guard s3 == 200, !d3.isEmpty else { return "清单 OK · 子清单 OK · 首段失败 HTTP \(s3)" }
        return "清单 OK · 子清单 OK · 首段 OK \(max(d3.count / 1024, 1))KB"
    }

    private func firstURI(in text: String) -> URL? {
        for raw in text.split(separator: "\n") {
            let s = raw.trimmingCharacters(in: .whitespaces)
            if s.isEmpty || s.hasPrefix("#") { continue }
            return URL(string: s)
        }
        return nil
    }

    private func fetch(_ url: URL, range: Bool = false) async -> (Int, Data) {
        var req = URLRequest(url: url)
        if range { req.setValue("bytes=0-1023", forHTTPHeaderField: "Range") }
        do {
            let (d, r) = try await upstream.data(for: req)
            return ((r as? HTTPURLResponse)?.statusCode ?? -1, d)
        } catch {
            return (-1, Data())
        }
    }

    /// 换了一条新签名的流：旧清单里的分片地址全部作废，缓存必须一起清
    func clearPlaylistCache() {
        cacheLock.lock()
        playlistCache.removeAll()
        cacheLock.unlock()
    }

    /// 这条地址要不要走中转：115 的清单**和**原档直链都要。
    ///
    /// 以前只接 `.m3u8`，结果漏掉了最常见的一类：115 给欧美 4K 原档的直链是
    /// `https://cdnfhnfile.115.com/....mp4?t=..&s=..` 这种 mp4（签名按签名时的 UA 算）。
    /// 播放内核带不了那个 UA（逗号被切），分片/整片照样 403——
    /// 只修 HLS 等于只修了一半，4K 原档那批仍然全黑。
    static func wantsRelay(_ url: URL) -> Bool {
        let s = url.absoluteString.lowercased()
        guard let host = url.host?.lowercased() else { return false }
        guard host.hasSuffix("115.com") || host.contains("115.") else { return false }
        // 接口域名（webapi / proapi）不是媒体，别往中转里塞
        if host.hasPrefix("webapi") || host.hasPrefix("proapi") || host.hasPrefix("qrcodeapi") { return false }
        if s.contains(".m3u8") { return true }
        // 原档直链：mp4 / mkv / ts 分片 / fMP4 片段
        for ext in [".mp4", ".mkv", ".ts", ".m4s", ".mov", ".flv"] where s.contains(ext) { return true }
        return false
    }

    /// 外站源（片源站 / 全网站那些 CDN）要不要也走中转。
    ///
    /// 现场是这样：这一条流在 App 自己的网络栈里活得好好的——清单 HTTP 206、
    /// 子清单 716 段、首段也能取（探针那几行「流是通的」就是这么来的）。
    /// 可内核一开就崩：
    ///   `ffmpeg: tls: Error decoding the received TLS packet.`
    ///   `ffmpeg: Will reconnect at 27 in 0 second(s), error=Input/output error.`
    ///   `ffmpeg/demuxer: hls: Empty segment [...]`
    /// 画面永远 0x0、进度 0.0／0.0。这不是解码的问题，也不是片源死了，
    /// 是内核那条 TLS 栈（GnuTLS）跟这些 CDN 谈不拢——握手就断，一个字节都没进来。
    ///
    /// 所以外站源也走这一层：内核只跟本机说 http，清单、子清单、密钥、分片
    /// 全部由系统网络栈戴着这条链原来的 UA / 来源页去取，再原样递回去。
    static func relayable(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        // 本机已经是中转地址了，别绕第二圈
        if host == "127.0.0.1" || host == "localhost" { return false }
        // 115 有自己的取流路（Cloud115.relayed），这里不插手，免得把它那套身份冲掉
        if host.hasSuffix("115.com") || host.contains("115.") { return false }
        if host.hasPrefix("webapi") || host.hasPrefix("proapi") || host.hasPrefix("qrcodeapi") { return false }
        let s = url.absoluteString.lowercased()
        if s.contains(".m3u8") { return true }
        for ext in [".m3u8", ".mp4", ".mkv", ".ts", ".m4s", ".mov", ".flv"] where s.contains(ext) { return true }
        return false
    }

    /// 交给内核的外站地址：内核只见本机 http，取流由系统网络栈代劳。
    /// 端口起不来就返回 nil，调用方照旧退回直连（不比现在更糟）。
    func kernelURL(for url: URL, headers custom: [String: String]? = nil) async -> URL? {
        guard HLSRelay.relayable(url) else { return nil }
        guard let p = await ensurePort() else { return nil }
        let path = HLSRelay.wantsRelayFile(url) ? "/f" : "/hls"
        var s = "http://127.0.0.1:\(p)\(path)?u=\(HLSRelay.encode(url.absoluteString))"
        // 这条链原来带的 UA / 来源页（没有就用浏览器那套）跟着一起带上，
        // 不然中转自己成了「另一个人」，CDN 反手就是一个 403
        if let custom, !custom.isEmpty,
           let data = try? JSONSerialization.data(withJSONObject: custom),
           let text = String(data: data, encoding: .utf8) {
            s += "&k=\(HLSRelay.encode(text))"
        }
        noteUpstream(url)
        return URL(string: s)
    }

    /// 最近一次交给内核的外站上游（诊断面板要用它说清「取流走的是谁」）
    private var lastUpstreamValue: URL?
    var lastUpstreamURL: URL? {
        lock.lock(); defer { lock.unlock() }
        return lastUpstreamValue
    }

    private func noteUpstream(_ url: URL) {
        lock.lock(); lastUpstreamValue = url; lock.unlock()
    }

    /// 上游这一趟用什么身份去取
    private func upstreamHeaderSet(for up: URL, custom: [String: String]?) -> [String: String] {
        let host = up.host?.lowercased() ?? ""
        if host.hasSuffix("115.com") || host.contains("115.") { return Cloud115.shared.relayHeaders }
        var out: [String: String] = [
            "User-Agent": RealtimeSource.ua,
            "Accept": "*/*",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8"
        ]
        if let scheme = up.scheme, !host.isEmpty { out["Referer"] = "\(scheme)://\(host)/" }
        for (k, v) in custom ?? [:] where !v.isEmpty { out[k] = v }
        return out
    }

    private static func decodeHeaders(_ raw: String?) -> [String: String]? {
        guard let raw, let text = decodeText(raw),
              let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return nil }
        return obj
    }

    private static func decodeText(_ s: String) -> String? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        guard let d = Data(base64Encoded: t) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    /// 给播放内核用的本地清单地址。起不来就返回 nil，调用方退回直连。
    func playlistURL(upstream url: URL) async -> URL? {
        guard let p = await ensurePort() else { return nil }
        let path = HLSRelay.wantsRelayFile(url) ? "/f" : "/hls"
        return URL(string: "http://127.0.0.1:\(p)\(path)?u=\(HLSRelay.encode(url.absoluteString))")
    }

    /// 原档（mp4/mkv 这种整文件）跟清单走两条完全不同的路：
    /// 清单要读到内存里改地址；原档几个 G，只能边拉边递。
    static func wantsRelayFile(_ url: URL) -> Bool {
        let s = url.absoluteString.lowercased()
        if s.contains(".m3u8") { return false }
        for ext in [".mp4", ".mkv", ".ts", ".m4s", ".mov", ".flv"] where s.contains(ext) { return true }
        return false
    }

    func playlistURL(pickcode: String) async -> URL? {
        guard let up = Cloud115.hlsURL(pickcode: pickcode) else { return nil }
        return await playlistURL(upstream: up)
    }

    /// 起播前先把清单真取一遍。
    ///
    /// 慢线路上（国内 → Cloudflare，首包十几秒是常态），内核拿到本地地址后会自己
    /// 干等；等不到就报 0x0，8 秒一到又被「没画面」的自救重载一次，永远出不来。
    /// 这里先把 DNS / TCP / TLS 全部热好并确认清单真能取到，再把本地地址交给内核。
    /// 取不到也不拦播——照旧交给内核，让它自己去重试，诊断里留一句真话。
    func warmUpstream(_ url: URL, headers custom: [String: String]? = nil,
                      attempts: Int = 2, budget: TimeInterval = 35) async -> String {
        var req = URLRequest(url: url)
        for (k, v) in upstreamHeaderSet(for: url, custom: custom) { req.setValue(v, forHTTPHeaderField: k) }
        req.timeoutInterval = 25
        var note = "没试"
        let startedAt = Date()
        for attempt in 0..<max(attempts, 1) {
            let t0 = Date()
            do {
                let (data, resp) = try await upstream.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                if code == 200 || code == 206, !data.isEmpty {
                    markUpstreamOK()
                    return "预热 OK \(max(data.count / 1024, 1))KB · \(ms)ms"
                }
                note = "预热 HTTP \(code) · \(ms)ms"
                markUpstreamFail(note)
                // 4xx 是上游的态度，重试也一样，直接收
                if code > 0, code < 500 { return note }
            } catch {
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                note = "预热失败：\(StreamProbe.describeNetworkError(error as NSError)) · \(ms)ms"
                markUpstreamFail(note)
            }
            if attempt + 1 < attempts {
                // 已经耗掉的时间超过预算就不再来一趟：起播不能让用户干等一分多钟
                if Date().timeIntervalSince(startedAt) > budget { break }
                try? await Task.sleep(nanoseconds: 800_000_000)
                if Date().timeIntervalSince(startedAt) > budget { break }
            }
        }
        return note
    }

    // MARK: - 夜匣专线（NVPlayLine 在这层的落地）

    /// 专线要用到的端口：起播前预热一次，播放页里就能同步拿到地址
    var readyPort: UInt16? { currentPort() }

    func warmUp() {
        if currentPort() != nil { return }
        Task { _ = await ensurePort() }
    }

    /// 专线会话里某一层清单的条目（pathKey 见 lineKey）
    private static func lineKey(_ index: Int, _ path: [Int]) -> String {
        if path.isEmpty { return "\(index)#r" }
        return "\(index)#" + path.map(String.init).joined(separator: ".")
    }

    private let lineLock = NSLock()
    private var lineLayers: [String: [String]] = [:]   // "sid|索引#路径" → 内部地址列表

    private func lineStore(_ sid: String, _ index: Int, _ path: [Int], _ items: [String]) {
        lineLock.lock()
        lineLayers["\(sid)|" + HLSRelay.lineKey(index, path)] = items
        if lineLayers.count > 400 { lineLayers.removeAll() }
        lineLock.unlock()
    }

    private func lineLoad(_ sid: String, _ index: Int, _ path: [Int]) -> [String]? {
        lineLock.lock(); defer { lineLock.unlock() }
        return lineLayers["\(sid)|" + HLSRelay.lineKey(index, path)]
    }

    /// 候选顺序重排了（探路 / 换源）：这个会话按「序号」存的所有清单全部作废。
    /// 不清的话 index 2 还指着上一条上游的第 2 条，换过源就会取错片子。
    private func lineForget(_ sid: String) {
        lineLock.lock()
        lineLayers = lineLayers.filter { !$0.key.hasPrefix(sid + "|") }
        lineLock.unlock()
    }

    // MARK: - 起服务

    private func currentPort() -> UInt16? {
        lock.lock()
        defer { lock.unlock() }
        return port == 0 ? nil : port
    }

    private func ensurePort() async -> UInt16? {
        if let p = currentPort() { return p }
        boot()
        // 监听器起得很快，但拿到端口是异步的：最多等 2 秒，超了就退回直连
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if let p = currentPort() { return p }
        }
        return nil
    }

    private func boot() {
        lock.lock()
        if listener != nil || booting {
            lock.unlock()
            return
        }
        booting = true
        lock.unlock()
        startListener(tryIndex: 0)
    }

    /// 端口尽量固定：播放内核会在拖动进度条时**回头重新打开最初那条清单地址**，
    /// 端口一变，它手里那条就是死链，日志里就是那句 Failed to open http://127.0.0.1:xxxx/hls?u=...
    /// 所以先试几个固定端口，占不上才退回随机端口。
    private func startListener(tryIndex: Int) {
        let fixed: [UInt16] = [18170, 18171, 18172, 18173]
        var want: NWEndpoint.Port = .any
        if tryIndex < fixed.count, let p = NWEndpoint.Port(rawValue: fixed[tryIndex]) { want = p }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.acceptLocalOnly = true          // 只让本机连进来
            let l = try NWListener(using: params, on: want)
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.lock.lock()
                    self.port = l.port?.rawValue ?? 0
                    self.booting = false
                    self.lock.unlock()
                case .failed, .cancelled:
                    self.lock.lock()
                    self.port = 0
                    self.listener = nil
                    self.lock.unlock()
                    // 端口被占 / 被系统收回：换下一个端口重新起，别让整条中转就此死掉。
                    // 固定端口都试过就上随机端口，再不行才老实放弃（最多 5 次，不无限重来）
                    if tryIndex < 4 {
                        self.startListener(tryIndex: tryIndex + 1)
                    } else {
                        self.lock.lock(); self.booting = false; self.lock.unlock()
                    }
                default:
                    break
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            lock.lock()
            listener = l
            lock.unlock()
            l.start(queue: queue)
        } catch {
            if tryIndex < 4 {
                startListener(tryIndex: tryIndex + 1)
                return
            }
            lock.lock()
            booting = false
            listener = nil
            lock.unlock()
        }
    }

    // MARK: - HTTP 收

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        read(conn, buffer: Data())
    }

    private func read(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, done, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let d = data, !d.isEmpty { buf.append(d) }
            if let end = HLSRelay.headEnd(buf) {
                let head = String(decoding: buf[buf.startIndex..<end], as: UTF8.self)
                self.route(head: head, conn: conn)
                return
            }
            if error != nil || done || buf.count > 64 * 1024 {
                conn.cancel()
                return
            }
            self.read(conn, buffer: buf)
        }
    }

    /// 请求头结束的位置（\r\n\r\n 的开头）
    private static func headEnd(_ data: Data) -> Data.Index? {
        guard let r = data.range(of: Data([13, 10, 13, 10])) else { return nil }
        return r.lowerBound
    }

    private func route(head: String, conn: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        guard let first = lines.first else { conn.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { conn.cancel(); return }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !name.isEmpty { headers[name] = value }
        }

        guard method == "GET" || method == "HEAD" else {
            reply(conn, status: 405, type: "text/plain", body: Data(), headOnly: false, range: nil)
            return
        }
        guard let comps = URLComponents(string: "http://127.0.0.1" + target) else {
            conn.cancel()
            return
        }
        let path = comps.path
        if path.hasPrefix("/vl/") {
            routeLine(path: path, headers: headers, conn: conn,
                      headOnly: method == "HEAD", range: headers["range"])
            return
        }
        let raw = (comps.queryItems ?? []).first(where: { $0.name == "u" })?.value
        guard let raw, let up = HLSRelay.decode(raw) else {
            reply(conn, status: 404, type: "text/plain", body: Data(), headOnly: false, range: nil)
            return
        }
        // 外站源那条链原来的 UA / 来源页跟着地址一起带进来（115 那条不带，用它自己的）
        let kRaw = (comps.queryItems ?? []).first(where: { $0.name == "k" })?.value
        let custom = HLSRelay.decodeHeaders(kRaw)
        let range = headers["range"]
        let headOnly = method == "HEAD"
        let localPort = HLSRelay.port(of: conn) ?? currentPort() ?? 0
        // 分片和原档走同一条流式路：边拉边递、Range 原样透传。
        // 以前分片是先整个读进内存再回，4K 一段十几兆，内核预取三四段就是
        // 好几十秒的串行等待，表现就是「卡一下、停一下、还掉帧」。
        if path == "/f" || path == "/p" {
            let fwd = Forwarder(conn: conn, headers: upstreamHeaderSet(for: up, custom: custom),
                                range: range, headOnly: headOnly)
            hold(fwd)
            fwd.start(upstream: up) { [weak self, weak fwd] in
                guard let self, let fwd else { return }
                self.release(fwd)
            }
            return
        }
        Task { [weak self] in
            await self?.serve(upstream: up, conn: conn, range: range, headOnly: headOnly,
                              path: path, port: localPort, custom: custom, kRaw: kRaw)
        }
    }

    /// 这条连接是连到本机哪个端口进来的：清单里回填的地址必须用它，
    /// 不能事后去问「现在是几号端口」（那时候可能正在重启，问出来是 0）
    private static func port(of conn: NWConnection) -> UInt16? {
        // NWConnection 本身没有 localEndpoint（那是 NWListener / NWPath 上的东西）。
        // 走当前路径拿本端地址；连接刚建立、路径还没定时是 nil，调用方会退到 currentPort()。
        if let ep = conn.currentPath?.localEndpoint,
           case let .hostPort(_, p) = ep {
            return p.rawValue
        }
        return nil
    }

    // MARK: - 夜匣专线：内核只跟这里说话

    private func routeLine(path: String, headers: [String: String], conn: NWConnection,
                           headOnly: Bool, range: String?) {
        let parts = path.split(separator: "/").map(String.init)   // ["vl", "s0001", ...]
        guard parts.count >= 3, parts[0] == "vl" else {
            reply(conn, status: 404, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
            return
        }
        let sid = parts[1]
        let tail = Array(parts.dropFirst(2))
        let port = HLSRelay.port(of: conn) ?? currentPort() ?? 0
        guard NVPlayLine.shared.session(id: sid) != nil else {
            reply(conn, status: 404, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
            return
        }
        if tail == ["m.m3u8"] {
            Task { [weak self] in
                await self?.serveLineMaster(sid: sid, conn: conn, port: port,
                                            headOnly: headOnly)
            }
            return
        }
        if tail == ["f"] {
            Task { [weak self] in
                await self?.serveLineFile(sid: sid, conn: conn, headOnly: headOnly, range: range)
            }
            return
        }
        guard let kind = tail.first, kind == "h" || kind == "p" else {
            reply(conn, status: 404, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
            return
        }
        let nums = tail.dropFirst().compactMap { Int($0) }
        guard !nums.isEmpty, nums.count == tail.count - 1 else {
            reply(conn, status: 404, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
            return
        }
        Task { [weak self] in
            await self?.serveLineItem(sid: sid, path: nums, headers: headers, conn: conn,
                                      port: port, headOnly: headOnly, range: range)
        }
    }

    /// 主清单。第一次来先探路：几条上游各取一次清单，能出数据、回得快的排前面锁定。
    /// 探路这一步就是「一次选对」的来源 —— 选对了后面根本不用切。
    private func serveLineMaster(sid: String, conn: NWConnection, port: UInt16,
                                 headOnly: Bool) async {
        guard let sess0 = NVPlayLine.shared.session(id: sid) else {
            reply(conn, status: 404, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
            return
        }
        if !sess0.probed { await probeLine(sid: sid) }
        let total = NVPlayLine.shared.session(id: sid)?.candidates.count ?? 1
        for attempt in 0..<max(total, 1) {
            guard let s = NVPlayLine.shared.session(id: sid),
                  let c = s.active else { break }
            let idx = s.activeIndex
            if let got = await fetchLinePlaylist(candidate: c) {
                lineStore(sid, idx, [], got.items)
                markUpstreamOK()
                let out = rewriteLine(text: got.text, base: c.url, port: port, sid: sid, path: [])
                reply(conn, status: 200, type: "application/vnd.apple.mpegurl",
                      body: Data(out.utf8), headOnly: headOnly, range: nil)
                return
            }
            NVPlayLine.shared.markDead(id: sid, index: idx)
            guard attempt + 1 < total,
                  NVPlayLine.shared.nextAlive(id: sid, after: idx) != nil else { break }
        }
        reply(conn, status: 502, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
        NVPlayLine.shared.markSessionFailed(id: sid)
        // 整条专线没接住：告诉播放页立刻把地址换回原路。
        // 只靠 5 分钟冷却不够 —— 内核手里那张 127.0.0.1 的清单一直是 502，
        // 它不会再回头问一次，屏幕上就一直黑着。
        NotificationCenter.default.post(name: NVPlayLine.failedNote, object: nil,
                                        userInfo: ["sid": sid])
    }

    /// 探路：几条候选上游各拉一次清单，按「能不能出数据 + 快慢」排队。
    /// 只探前四条 —— 再多也没意义，真正的差别都在前两三条里。
    private func probeLine(sid: String) async {
        guard let sess = NVPlayLine.shared.session(id: sid) else { return }
        // 内核会并发来好几条清单请求。只让第一条去探，后面的就地等着——
        // 两路同时探会各自按「旧下标」重排候选，第二遍重排就把顺序张冠李戴了，
        // 死源被排到第一位，接下来整条专线取不到清单，屏幕上就是黑屏。
        if sess.probing {
            for _ in 0..<40 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard let s = NVPlayLine.shared.session(id: sid) else { return }
                if !s.probing { return }
            }
            return
        }
        sess.probing = true
        defer { NVPlayLine.shared.session(id: sid)?.probing = false }

        let cands = sess.candidates
        if cands.count <= 1 {
            NVPlayLine.shared.applyProbe(id: sid, order: [0], note: "单源 · 没得选")
            return
        }
        let probeCount = min(cands.count, 4)
        let hits = await withTaskGroup(of: (Int, Int)?.self) { group -> [(Int, Int)] in
            for i in 0..<probeCount {
                let c = cands[i]
                group.addTask { [weak self] in
                    guard let self else { return nil }
                    let t0 = Date()
                    guard await self.fetchLinePlaylist(candidate: c) != nil else { return nil }
                    return Optional((i, Int(Date().timeIntervalSince(t0) * 1000)))
                }
            }
            var out: [(Int, Int)] = []
            for await h in group { if let h { out.append(h) } }
            return out
        }
        let order = hits.sorted { $0.1 < $1.1 }.map { $0.0 }
        if order.isEmpty {
            // 探过就不再探，免得每次开播都白等一轮
            if let s = NVPlayLine.shared.session(id: sid) {
                s.probed = true
                s.probeNote = "探路 \(probeCount) 条都没出清单"
            }
            return
        }
        let best = hits.min { $0.1 < $1.1 }?.1 ?? 0
        let note = "已选最快的那条 · \(best)ms（\(cands[order[0]].label)）"
        NVPlayLine.shared.applyProbe(id: sid, order: order, note: note)
        // 候选顺序变了：按序号存的旧清单全部对不上，清掉重来
        lineForget(sid)
    }

    /// 分片 / 子清单 / 密钥：先按当前上游取；取不到就**在同一位置**换下一条上游再取，
    /// 交给内核的地址始终不变 —— 这就是「换源不黑屏」的关键。
    private func serveLineItem(sid: String, path: [Int], headers: [String: String],
                               conn: NWConnection, port: UInt16,
                               headOnly: Bool, range: String?) async {
        guard let sess0 = NVPlayLine.shared.session(id: sid) else {
            reply(conn, status: 404, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
            return
        }
        let total = sess0.candidates.count
        var lastCode = 0
        /// 第一次取到的那份清单有多少条：换上游时对一下，差太多说明两条源不是同一份剪辑，
        /// 换过去画面会跳到别处，宁可弃掉这条也不要乱跳
        var baseline: Int? = nil
        for attempt in 0..<max(total, 1) {
            guard let s = NVPlayLine.shared.session(id: sid),
                  let c = s.active else { break }
            let idx = s.activeIndex
            guard let urlString = await lineEntryURL(sid: sid, index: idx, path: path),
                  let upURL = URL(string: urlString) else {
                // 这条上游这一层取不出来：换下一条，位置不变
                lastCode = 502
                if attempt + 1 < total,
                   NVPlayLine.shared.failover(id: sid, from: idx, why: "这一层取不到") != nil { continue }
                break
            }
            let (code, data, mime, _) = await lineFetch(upURL, headers: c.headers, range: range)
            if code == 200 || code == 206 {
                markUpstreamOK()
                // 分片这一段先对一下切片数：换过上游就靠它防止「播到别处去」
                if code == 206 || data.count > 2048 {
                    let parent = Array(path.dropLast())
                    if let list = lineLoad(sid, idx, parent) {
                        if let b = baseline {
                            if abs(b - list.count) > max(3, b / 20) {
                                NVPlayLine.shared.markDead(id: sid, index: idx)
                                lastCode = 502
                                if attempt + 1 < total,
                                   NVPlayLine.shared.failover(id: sid, from: idx,
                                                              why: "切片数对不上") != nil { continue }
                                break
                            }
                        } else {
                            baseline = list.count
                        }
                    }
                }
                if data.range(of: Data("#EXTM3U".utf8)) != nil, data.count < 900_000 {
                    let text = String(decoding: data, as: UTF8.self)
                    lineStore(sid, idx, path, HLSRelay.lineItems(text: text, base: upURL))
                    let out = rewriteLine(text: text, base: upURL, port: port, sid: sid, path: path)
                    reply(conn, status: 200, type: "application/vnd.apple.mpegurl",
                          body: Data(out.utf8), headOnly: headOnly, range: nil)
                } else {
                    reply(conn, status: 200, type: mime.isEmpty ? "application/octet-stream" : mime,
                          body: data, headOnly: headOnly, range: range)
                }
                return
            }
            lastCode = code
            // 4xx 多半是签名过期 / 被拦，留在这条上游上再试也一样；直接换
            guard attempt + 1 < total else { break }
            guard NVPlayLine.shared.failover(id: sid, from: idx,
                                             why: code < 0 ? "连不上" : "HTTP \(code)") != nil else { break }
        }
        reply(conn, status: lastCode > 0 ? lastCode : 502, type: "text/plain",
              body: Data(), headOnly: headOnly, range: nil)
    }

    /// 原档 mp4：先挑一条真能出数据的，再交给流式转发（Range 原样透传，拖进度不受影响）
    private func serveLineFile(sid: String, conn: NWConnection,
                               headOnly: Bool, range: String?) async {
        guard let sess = NVPlayLine.shared.session(id: sid) else {
            reply(conn, status: 404, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
            return
        }
        var pick: NVPlayLine.Candidate?
        for _ in 0..<max(sess.candidates.count, 1) {
            guard let s = NVPlayLine.shared.session(id: sid), let c = s.active else { break }
            let idx = s.activeIndex
            let (code, _, _, _) = await lineFetch(c.url, headers: c.headers, range: "bytes=0-2047")
            if code == 200 || code == 206 {
                pick = c
                break
            }
            NVPlayLine.shared.markDead(id: sid, index: idx)
            if NVPlayLine.shared.nextAlive(id: sid, after: idx) == nil { break }
        }
        guard let up = pick else {
            reply(conn, status: 502, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
            return
        }
        let fwd = Forwarder(conn: conn, headers: upstreamHeaderSet(for: up.url, custom: up.headers),
                            range: range, headOnly: headOnly)
        hold(fwd)
        fwd.start(upstream: up.url) { [weak self, weak fwd] in
            guard let self, let fwd else { return }
            self.release(fwd)
        }
    }

    /// 按「第几条上游的第几层第几条」把内部地址取出来
    private func lineEntryURL(sid: String, index: Int, path: [Int]) async -> String? {
        guard let last = path.last else { return nil }
        let parent = Array(path.dropLast())
        if let list = lineLoad(sid, index, parent), last < list.count { return list[last] }
        guard let base = await lineLayerBase(sid: sid, index: index, path: parent) else { return nil }
        let headers = NVPlayLine.shared.session(id: sid)?.candidates[index].headers
        let (code, data, _, _) = await lineFetch(base, headers: headers)
        guard code == 200 || code == 206 else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("#EXTM3U") else { return nil }
        let items = HLSRelay.lineItems(text: text, base: base)
        lineStore(sid, index, parent, items)
        guard last < items.count else { return nil }
        return items[last]
    }

    private func lineLayerBase(sid: String, index: Int, path: [Int]) async -> URL? {
        if path.isEmpty { return NVPlayLine.shared.session(id: sid)?.candidates[index].url }
        guard let s = await lineEntryURL(sid: sid, index: index, path: path) else { return nil }
        return URL(string: s)
    }

    private func fetchLinePlaylist(candidate c: NVPlayLine.Candidate)
        async -> (text: String, items: [String])? {
        let (code, data, _, _) = await lineFetch(c.url, headers: c.headers)
        guard code == 200 || code == 206, !data.isEmpty else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard text.contains("#EXTM3U") else { return nil }
        return (text, HLSRelay.lineItems(text: text, base: c.url))
    }

    private func lineFetch(_ url: URL, headers custom: [String: String]?,
                           range: String? = nil) async -> (Int, Data, String, String) {
        var req = URLRequest(url: url)
        for (k, v) in upstreamHeaderSet(for: url, custom: custom) {
            req.setValue(v, forHTTPHeaderField: k)
        }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        req.timeoutInterval = 20
        do {
            let (d, r) = try await upstream.data(for: req)
            let http = r as? HTTPURLResponse
            return (http?.statusCode ?? -1, d, http?.mimeType ?? "",
                    http?.value(forHTTPHeaderField: "Content-Range") ?? "")
        } catch {
            return (-1, Data(), "", "")
        }
    }

    /// 清单里所有「要取的东西」按出现顺序排成一张表（子清单 / 分片 / 密钥 / init 段）。
    /// 序号必须和 rewriteLine 编出来的号完全一致，两边对不上就会取错段。
    static func lineItems(text: String, base: URL) -> [String] {
        var out: [String] = []
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-KEY") || line.hasPrefix("#EXT-X-MAP") || line.hasPrefix("#EXT-X-MEDIA") {
                if let u = uriValue(line, base: base) { out.append(u.absoluteString) }
                continue
            }
            if line.hasPrefix("#") { continue }
            if let abs = HLSLadder.resolve(line, base: base) { out.append(abs.absoluteString) }
        }
        return out
    }

    private static func uriValue(_ line: String, base: URL) -> URL? {
        guard let key = line.range(of: "URI=\"") else { return nil }
        let after = line[key.upperBound...]
        guard let close = after.firstIndex(of: "\"") else { return nil }
        return HLSLadder.resolve(String(after[..<close]), base: base)
    }

    /// 把清单里每条地址换成专线自己的地址：/vl/<会话>/<h|p>/<路径...>
    /// 路径是「第几层清单的第几条」，层数不定（115 有子清单，外站一般是平的）。
    private func rewriteLine(text: String, base: URL, port: UInt16,
                             sid: String, path: [Int]) -> String {
        var out: [String] = []
        out.reserveCapacity(160)
        var idx = 0
        var hasEnd = false
        var isMaster = false
        var segments = 0
        let prefix = "http://127.0.0.1:\(port)/vl/\(sid)"

        func local(_ sub: Int, _ isPlaylist: Bool) -> String {
            let tail = (path + [sub]).map(String.init).joined(separator: "/")
            return "\(prefix)/\(isPlaylist ? "h" : "p")/\(tail)"
        }

        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF") { isMaster = true }
            if line.hasPrefix("#EXT-X-ENDLIST") { hasEnd = true }
            if line.hasPrefix("#EXT-X-KEY") || line.hasPrefix("#EXT-X-MAP") || line.hasPrefix("#EXT-X-MEDIA") {
                guard let key = line.range(of: "URI=\""),
                      let close = line[key.upperBound...].firstIndex(of: "\"") else {
                    out.append(line)
                    continue
                }
                let target = local(idx, true)
                out.append(line.replacingCharacters(in: key.upperBound..<close, with: target))
                idx += 1
                continue
            }
            if line.hasPrefix("#") { out.append(line); continue }
            guard let abs = HLSLadder.resolve(line, base: base) else { out.append(line); continue }
            let isPlaylist = abs.absoluteString.lowercased().contains(".m3u8")
            out.append(local(idx, isPlaylist))
            idx += 1
            segments += 1
        }
        // 115 / 外站清单常常不给收尾标记：内核会当成直播流，直播流不许拖进度。
        // 这里按点播补齐，拖进度条才有意义。
        if !isMaster, segments > 0, !hasEnd {
            if !text.contains("#EXT-X-PLAYLIST-TYPE") {
                out.insert("#EXT-X-PLAYLIST-TYPE:VOD", at: min(1, out.count))
            }
            out.append("#EXT-X-ENDLIST")
        }
        return out.joined(separator: "\n")
    }

    // MARK: - 取上游、回给内核

    private func serve(upstream up: URL, conn: NWConnection,
                       range: String?, headOnly: Bool, path: String, port: UInt16,
                       custom: [String: String]? = nil, kRaw: String? = nil) async {
        // 内核开播时会连着问两三遍同一份清单，8 秒内直接给它上次那份
        if path == "/hls", range == nil, let hit = cachedPlaylist(up, port: port) {
            reply(conn, status: 200, type: "application/vnd.apple.mpegurl",
                  body: Data(hit.utf8), headOnly: headOnly, range: nil)
            return
        }

        var req = URLRequest(url: up)
        for (k, v) in upstreamHeaderSet(for: up, custom: custom) { req.setValue(v, forHTTPHeaderField: k) }
        req.timeoutInterval = 30

        var status = 0
        var body = Data()
        var mime = ""
        var lastFail = ""
        // 慢线路上第一次握手经常踩空：同一个地址连试三次（间隔 0.8s / 1.6s）。
        // 以前一次失败就直接给内核回 502，内核收到空回包就报「Empty segment」，
        // 然后 8 秒没画面又被自救重载，等于一直在原地打转。
        for attempt in 0..<3 {
            do {
                let (data, resp) = try await upstream.data(for: req)
                body = data
                if let http = resp as? HTTPURLResponse {
                    status = http.statusCode
                    mime = http.mimeType ?? ""
                }
                if status == 200 || status == 206 {
                    markUpstreamOK()
                    break
                }
                lastFail = "HTTP \(status)"
                // 4xx 是上游自己的态度（签名过期、被拦），重试也是一样，别白等
                if status < 500 { break }
            } catch {
                let ns = error as NSError
                lastFail = StreamProbe.describeNetworkError(ns)
            }
            markUpstreamFail(lastFail)
            if attempt < 2 {
                try? await Task.sleep(nanoseconds: UInt64(attempt + 1) * 800_000_000)
            }
        }

        if status == 0 {
            reply(conn, status: 502, type: "text/plain", body: Data(), headOnly: headOnly, range: nil)
            return
        }

        guard status == 200 || status == 206 else {
            // 上游自己拒了：把它的状态码原样递回去，别在这儿编一个 200，
            // 内核收到 200 + 空包只会更糊涂
            reply(conn, status: status == 0 ? 502 : status, type: "text/plain",
                  body: Data(), headOnly: headOnly, range: nil)
            return
        }

        let isPlaylist = body.count < 900_000 && body.range(of: Data("#EXTM3U".utf8)) != nil
        if isPlaylist {
            let text = String(decoding: body, as: UTF8.self)
            let rewritten = rewrite(text, base: up, port: port, extra: kRaw)
            if path == "/hls" { storePlaylist(up, rewritten, port: port) }
            reply(conn, status: 200, type: "application/vnd.apple.mpegurl",
                  body: Data(rewritten.utf8), headOnly: headOnly, range: nil)
            return
        }

        reply(conn, status: 200, type: mime.isEmpty ? "application/octet-stream" : mime,
              body: body, headOnly: headOnly, range: range)
    }

    /// 清单里每一条地址都改成回本机来取：
    /// 子清单、分片、AES 密钥、fMP4 的 init 段，一个都不能漏（漏一个就是黑屏）
    private func rewrite(_ text: String, base: URL, port: UInt16, extra: String? = nil) -> String {
        var out: [String] = []
        out.reserveCapacity(160)
        var hasEnd = false
        var isMaster = false
        var mediaSegments = 0
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF") { isMaster = true }
            if line.hasPrefix("#EXT-X-ENDLIST") { hasEnd = true }
            if line.hasPrefix("#EXT-X-KEY") || line.hasPrefix("#EXT-X-MAP") || line.hasPrefix("#EXT-X-MEDIA") {
                out.append(rewriteURI(line, base: base, port: port, extra: extra))
                continue
            }
            if line.hasPrefix("#") { out.append(line); continue }
            guard let abs = HLSLadder.resolve(line, base: base) else { out.append(line); continue }
            mediaSegments += 1
            out.append(relayPath(abs, port: port, extra: extra))
        }
        // 115 的转码清单有时候不给收尾标记：内核就当成「直播流」，
        // 直播流是不许拖进度的（拖了就从头/直接失败）。这里按点播补齐，
        // 拖进度条才有意义。
        if !isMaster, mediaSegments > 0, !hasEnd {
            if !text.contains("#EXT-X-PLAYLIST-TYPE") {
                out.insert("#EXT-X-PLAYLIST-TYPE:VOD", at: 1)
            }
            out.append("#EXT-X-ENDLIST")
        }
        return out.joined(separator: "\n")
    }

    private func rewriteURI(_ line: String, base: URL, port: UInt16, extra: String? = nil) -> String {
        guard let key = line.range(of: "URI=\"") else { return line }
        let after = line[key.upperBound...]
        guard let close = after.firstIndex(of: "\"") else { return line }
        let raw = String(after[..<close])
        guard let abs = HLSLadder.resolve(raw, base: base) else { return line }
        return line.replacingCharacters(in: key.lowerBound..<close,
                                        with: "URI=\"\(relayPath(abs, port: port, extra: extra))\"")
    }

    /// 子清单 / 密钥 / init 段必须走 /hls（要改写里面的地址），
    /// 真分片走 /p（流式透传）。分不清就按分片处理——分片走错顶多慢一点，
    /// 子清单走错就是整个黑屏。
    private func relayPath(_ url: URL, port: UInt16, extra: String? = nil) -> String {
        let s = url.absoluteString.lowercased()
        let path = s.contains(".m3u8") ? "hls" : "p"
        var out = "http://127.0.0.1:\(port)/\(path)?u=\(HLSRelay.encode(url.absoluteString))"
        // 外站源那份身份要一路带到分片：少带一次，CDN 就当换人了
        if let extra, !extra.isEmpty { out += "&k=\(extra)" }
        return out
    }

    // MARK: - 回包

    private func reply(_ conn: NWConnection, status: Int, type: String,
                       body: Data, headOnly: Bool, range: String?) {
        var code = status
        var payload = body
        var contentRange = ""

        if status == 200, !body.isEmpty, let range, let cut = HLSRelay.slice(body, range: range) {
            payload = cut.data
            contentRange = cut.header
            code = 206
        }

        var head = "HTTP/1.1 \(code) \(statusText(code))\r\n"
        head += "Content-Type: \(type)\r\n"
        head += "Content-Length: \(payload.count)\r\n"
        head += "Accept-Ranges: bytes\r\n"
        head += "Cache-Control: no-store\r\n"
        head += "Connection: close\r\n"
        if !contentRange.isEmpty { head += "Content-Range: \(contentRange)\r\n" }
        head += "\r\n"

        var out = Data(head.utf8)
        if !headOnly { out.append(payload) }
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func statusText(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 502: return "Bad Gateway"
        default:  return "Upstream \(code)"
        }
    }

    /// mpv 偶尔会带 Range（尤其 fMP4 那类），照切就行
    private static func slice(_ body: Data, range: String) -> (data: Data, header: String)? {
        let t = range.lowercased().replacingOccurrences(of: "bytes=", with: "")
        let parts = t.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let total = body.count
        guard total > 0 else { return nil }
        let first = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let second = String(parts[1]).trimmingCharacters(in: .whitespaces)

        var start = 0
        var end = total - 1
        if first.isEmpty {                       // bytes=-N：最后 N 个字节
            guard let n = Int(second), n > 0 else { return nil }
            start = max(0, total - n)
        } else {
            guard let s = Int(first) else { return nil }
            start = s
            if let e = Int(second) { end = min(e, total - 1) }
        }
        guard start >= 0, start < total, end >= start else { return nil }
        return (body.subdata(in: start..<(end + 1)), "bytes \(start)-\(end)/\(total)")
    }

    // MARK: - 地址编解码

    /// 清单里的地址要当查询参数带回来：base64url，不带 = 、不带 + /
    static func encode(_ s: String) -> String {
        Data(s.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// 反过来：把一条中转地址还原成 115 原来那条。
    /// 兜底记忆要把「下次直接切过去」的地址存盘，存中转地址是不行的——
    /// 本地端口每次启动都不一样，下次读回来就是个死端口。
    static func upstreamOf(_ url: URL) -> URL? {
        guard url.host == "127.0.0.1" else { return nil }
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let raw = items.first(where: { $0.name == "u" })?.value else { return nil }
        return decode(raw)
    }

    static func decode(_ s: String) -> URL? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while t.count % 4 != 0 { t += "=" }
        guard let d = Data(base64Encoded: t),
              let text = String(data: d, encoding: .utf8) else { return nil }
        return URL(string: text)
    }

    // MARK: - 小缓存

    private func cachedPlaylist(_ url: URL, port: UInt16) -> String? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        // 端口换过：缓存里那些地址全是死端口，直接作废
        if cachePort != port { playlistCache.removeAll(); return nil }
        guard let hit = playlistCache[url.absoluteString] else { return nil }
        if Date().timeIntervalSince(hit.at) > 8 { return nil }
        return hit.text
    }

    private func storePlaylist(_ url: URL, _ text: String, port: UInt16) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if cachePort != port { playlistCache.removeAll(); cachePort = port }
        if playlistCache.count > 24 { playlistCache.removeAll() }
        playlistCache[url.absoluteString] = (text, Date())
    }
}

// MARK: - 大文件流式转发

/// 115 的原档直链（欧美 4K 那些 `cdnfhnfile.115.com/....mp4`）动辄几个 G。
/// 以前这条路根本没进中转；就算进了，用「先 data(for:) 读完再回」也会把内存撑爆、
/// 而且一定要等整个文件下完才出第一帧 —— 表现就是一直转圈。
///
/// 这一层用 URLSession 的流式回调：上游来一块、立刻往播放内核递一块，
/// `Range` 原样透传（拖进度条就是靠它），到达上限就暂停上游等内核消费完。
/// 内核那头看到的 Content-Length / Content-Range 都是 115 真实的，seek 不受影响。
final class Forwarder: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let conn: NWConnection
    private let headers: [String: String]
    private let range: String?
    private let headOnly: Bool

    /// 所有可变状态都在这把锁里：URLSession 的 delegate 队列、发送完成回调、
    /// 取消路径来自三个不同的线程，不加锁会出现「已经关了还在发」。
    private let lock = NSLock()
    private var session: URLSession!
    private var task: URLSessionDataTask?
    /// 已递出去、内核还没消费完的块数：满了就暂停上游，别把内存灌爆
    private var inflight = 0
    private var paused = false
    private var sentHead = false
    private var closed = false
    private var onClose: (() -> Void)?

    init(conn: NWConnection, headers: [String: String], range: String?, headOnly: Bool) {
        self.conn = conn
        self.headers = headers
        self.range = range
        self.headOnly = headOnly
        super.init()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 3600   // 一部 4K 原档播一小时很正常
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        LocalOnlyGate.install(into: cfg)
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 1
        session = URLSession(configuration: cfg, delegate: self, delegateQueue: q)
    }

    func start(upstream: URL, onClose: @escaping () -> Void) {
        lock.lock()
        self.onClose = onClose
        lock.unlock()

        var req = URLRequest(url: upstream)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        // 内核探测时会先发 HEAD：只问一声大小和类型，别借机把整部片拉下来
        if headOnly { req.httpMethod = "HEAD" }
        let t = session.dataTask(with: req)
        lock.lock(); task = t; lock.unlock()

        // 内核那头断了（切片 / 退出播放），上游别继续白拉
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.abort()
            default:
                break
            }
        }
        t.resume()
    }

    private func abort() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        let t = task
        let done = onClose
        onClose = nil
        lock.unlock()
        t?.cancel()
        session.invalidateAndCancel()
        conn.cancel()
        done?()
    }

    private func finished() {
        lock.lock()
        if closed { lock.unlock(); return }
        closed = true
        let done = onClose
        onClose = nil
        lock.unlock()
        session.finishTasksAndInvalidate()
        conn.send(content: nil, contentContext: .finalMessage, isComplete: true,
                  completion: .contentProcessed { [weak self] _ in
            self?.conn.cancel()
            done?()
        })
    }

    private func head(status: Int, mime: String, length: Int64, contentRange: String?) -> Data {
        var h = "HTTP/1.1 \(status) \(status == 206 ? "Partial Content" : "OK")\r\n"
        h += "Content-Type: \(mime)\r\n"
        if length >= 0 { h += "Content-Length: \(length)\r\n" }
        if let contentRange { h += "Content-Range: \(contentRange)\r\n" }
        h += "Accept-Ranges: bytes\r\n"
        h += "Cache-Control: no-store\r\n"
        h += "Connection: close\r\n\r\n"
        return Data(h.utf8)
    }

    /// 上游自己拒了：把它真实的状态码递回去，别编一个 200 让内核更糊涂
    private func replyError(_ code: Int) {
        lock.lock()
        if sentHead || closed { lock.unlock(); return }
        sentHead = true
        lock.unlock()
        var h = "HTTP/1.1 \(code) Upstream\r\n"
        h += "Content-Type: text/plain\r\nContent-Length: 0\r\n"
        h += "Connection: close\r\n\r\n"
        conn.send(content: Data(h.utf8), completion: .contentProcessed { [weak self] _ in
            self?.abort()
        })
    }

    // MARK: URLSession 回调（delegateQueue 串行）

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206 else {
            completionHandler(.cancel)
            replyError((response as? HTTPURLResponse)?.statusCode ?? 502)
            return
        }

        lock.lock()
        if closed { lock.unlock(); completionHandler(.cancel); return }
        sentHead = true
        lock.unlock()

        let mime = http.mimeType ?? "application/octet-stream"
        let packet = head(status: http.statusCode, mime: mime,
                          length: http.expectedContentLength,
                          contentRange: http.value(forHTTPHeaderField: "Content-Range"))
        if headOnly {
            completionHandler(.cancel)
            // 头先真的发出去再关连接，直接 cancel 会让内核一个字节都收不到
            conn.send(content: packet, completion: .contentProcessed { [weak self] _ in
                self?.abort()
            })
            return
        }
        conn.send(content: packet, completion: .contentProcessed { _ in })
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !closed, sentHead else { lock.unlock(); return }
        inflight += 1
        let needPause = !paused && inflight >= 28
        if needPause { paused = true }
        lock.unlock()

        conn.send(content: data, completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.lock.lock()
            self.inflight -= 1
            let resume = self.paused && self.inflight <= 6
            if resume { self.paused = false }
            let t = self.task
            self.lock.unlock()
            if resume { t?.resume() }
        })

        if needPause { dataTask.suspend() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let hadHead = sentHead
        lock.unlock()
        if !hadHead {
            replyError((error as NSError?)?.code == NSURLErrorCancelled ? 499 : 502)
            session.invalidateAndCancel()
            return
        }
        finished()
    }
}
