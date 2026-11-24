import Foundation
import Network

/// 开播前的探针：拿播放器将来要用的同一套请求头，先去问片源站要清单的第一段、再要第一个分片。
/// 黑屏但没报错，九成是「清单拿到了、分片被挡」，这东西一跑就能看出来，不用猜。
enum StreamProbe {

    struct Outcome {
        var lines: [String] = []
        /// true = 清单是 HLS 且首个分片能取到；false = 明确有问题；nil = 没测出结论
        var reachable: Bool? = nil
        /// 首个分片 URL 里 t= 参数距今多久（秒）。分片签名的年龄，超过有效期就会被 403
        var signatureAge: TimeInterval? = nil
        /// 首个分片的 HTTP 码，403 基本就是签名过期
        var segmentCode: Int = 0
        /// 这台设备到这条流的域名在传输层就断了（TLS 握手失败 / 连接被掐 / 解析不了）。
        /// 这种失败跟签名、登录、片源有没有货都无关：换签名没用，只能换域名或换源
        var transportBlocked = false
        /// 连着两次都超时。超时不等于握手断——慢线路上首包十几秒很常见，
        /// 以前把超时也写成「握手阶段就断了」，结论是错的，用户照着去换网络白折腾
        var timedOut = false
        /// 回包里挖出来的那句话（比如 115 说的「请验证你…」），已经解好转义
        var detail: String = ""
        /// 这句话的意思是「这个号要验证一下」
        var needsVerify = false
    }

    /// 分片地址里的 t= 是服务器签发时间（Unix 秒）。拿它和现在一比，
    /// 就知道这份清单是新换的还是从缓存里翻出来的旧货
    static func signatureAge(_ urlString: String) -> TimeInterval? {
        guard let u = URL(string: urlString),
              let items = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        var newest: Double?
        for it in items {
            let name = it.name.lowercased()
            guard name == "t" || name == "ts" || name == "time" else { continue }
            guard let v = it.value, let sec = Double(v), sec > 1_500_000_000 else { continue }
            if newest == nil || sec > newest! { newest = sec }
        }
        guard let s = newest else { return nil }
        return max(0, Date().timeIntervalSince1970 - s)
    }

    /// 把秒数说成人话
    static func ageText(_ seconds: TimeInterval) -> String {
        let m = Int(seconds / 60)
        if m < 60 { return "\(max(m, 0)) 分钟前" }
        let h = m / 60
        if h < 24 { return "\(h) 小时 \(m % 60) 分钟前" }
        return "\(h / 24) 天前"
    }

    /// 是不是「这台设备到那台服务器根本连不上」这类失败。
    /// 撞上它的时候，重新签名、重新登录、换片源页统统没用，只有换域名或换源。
    static func isTransportFailure(_ e: NSError) -> Bool {
        guard e.domain == NSURLErrorDomain else { return false }
        switch e.code {
        case NSURLErrorSecureConnectionFailed,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorCannotFindHost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorTimedOut,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff:
            return true
        default:
            return false
        }
    }

    static func run(url: URL, headers: [String: String],
                    timeout: TimeInterval = 12, isRetry: Bool = false) async -> Outcome {
        var out = Outcome()

        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=0-8191", forHTTPHeaderField: "Range")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? -1
            let type = http?.value(forHTTPHeaderField: "Content-Type") ?? "—"
            out.lines.append("清单：HTTP \(code) · \(shortType(type))")

            let text = String(data: data.prefix(6000), encoding: .utf8) ?? ""
            if text.contains("#EXTM3U") {
                // 主清单 → 子清单（可能是相对路径 / 站内路径 / 协议相对）一路走到底再拿分片。
                // 老写法只认「http 开头 + 带 .m3u8」的子清单，撞上相对路径就把整条流判死。
                var base = url
                var listText = text
                for _ in 0..<2 {
                    guard HLSLadder.isMaster(listText) else { break }
                    let variants = HLSLadder.variants(in: listText, base: base)
                    guard let best = variants.max(by: { $0.bandwidth < $1.bandwidth }) else { break }
                    guard let sub = try? await fetchText(best.url, headers: headers, timeout: timeout) else {
                        out.lines.append("子清单：取不到（这层不下结论，交给播放器）")
                        out.reachable = nil
                        return out
                    }
                    out.lines.append("子清单：\(best.url.host ?? "?")")
                    base = best.url
                    listText = sub
                }
                let segs = HLSLadder.segments(in: listText, base: base)
                out.lines.append("清单格式：HLS 正常 · 分片 \(segs.count) 段")
                guard let firstSeg = segs.first else {
                    out.lines.append("清单里没有分片（115 那边可能还在转码）")
                    out.reachable = false
                    return out
                }
                out.lines.append("分片域名：\(firstSeg.host ?? "?")")
                let age = signatureAge(firstSeg.absoluteString)
                out.signatureAge = age
                if let age { out.lines.append("分片签名：签于 \(ageText(age))") }

                // 探前 3 段：只盯第一段容易被那一台 CDN 的脾气冤枉整条流
                var reached: Bool? = nil
                var sawUnknown = false
                var lastCode = 0
                for seg in segs.prefix(3) {
                    let (line, ok, c) = await probeSegment(seg, headers: headers, timeout: timeout)
                    lastCode = c
                    out.lines.append(line)
                    if ok { reached = true; break }
                    if c == 0 { sawUnknown = true }
                }
                out.segmentCode = lastCode
                if reached == nil { reached = sawUnknown ? nil : false }
                out.reachable = reached
                if reached == false, lastCode == 403 {
                    if let age, age > 1800 {
                        out.lines.append("→ 签名已经过期。不关网络、也不是登录的事：正在自动换一条新签发的，换不到就直接去 115 / missav 找这部")
                    } else {
                        out.lines.append("→ 分片被拒（403）。签名是新的还这样，多半是这个分片域名对你这条线路不认")
                    }
                }
            } else if text.lowercased().contains("<html") {
                out.lines.append("清单格式：拿到的是网页，不是视频流（被挡了 / 要重新登录）")
                out.reachable = false
            } else if text.isEmpty {
                out.lines.append("清单格式：空的（地址没内容）")
                out.reachable = false
            } else {
                // 115 拒绝时回的是 `{"state":false,"error":"\u8bf7\u9a8c\u8bc1\u4f60…"}`。
                // 以前这串原样贴到屏幕上：一屏转义码，人看不懂，
                // 而且「是不是在说要验证」这一步也判不出来。
                let say = StreamProbe.sayInPayload(text)
                if !say.isEmpty {
                    out.lines.append("115 没给流，它说：「\(say)」")
                    if say.contains("验证") || say.contains("异常") || say.contains("激活") {
                        out.lines.append("→ 是这个号要验证一次，不是片子坏了、也不是网络的事")
                    }
                    out.detail = say
                    out.needsVerify = Cloud115.isVerifyTalk(say)
                } else {
                    let head = text.prefix(50).replacingOccurrences(of: "\n", with: " ")
                    out.lines.append("清单格式：不是 HLS · \(head)")
                }
                out.reachable = false
            }
        } catch {
            let ns = error as NSError
            if ns.code == NSURLErrorTimedOut {
                out.timedOut = true
                // 慢线路上首包十几秒是常态：一次超时不当结论，给多 15 秒再来一轮
                if !isRetry, timeout >= 12 {
                    var second = await run(url: url, headers: headers,
                                           timeout: timeout + 15, isRetry: true)
                    second.timedOut = true
                    return second
                }
            }
            out.lines.append("清单请求失败：\(describe(ns))")
            out.reachable = false
            let host = url.host ?? "这个域名"
            if out.timedOut {
                out.lines.append("→ 两次都超时：这台设备到 \(host) 的首包一直没回来。可能只是这条线路慢，也可能这家 CDN 对你这条线路不友好——点下面「网络自检」，看卡在 DNS、TCP 还是握手")
            } else if isTransportFailure(ns) {
                out.transportBlocked = true
                out.lines.append("→ 这台设备到 \(host) 在传输层就断了（握手/连接被掐，不是签名过期也不是登录的事）：换签名没用，得换域名或走 115")
            }
        }

        return out
    }

    /// 从一段不是清单的回包里，把 115 想说的话挖出来（含 \uXXXX 转义解码）。
    static func sayInPayload(_ text: String) -> String {
        guard let d = text.data(using: .utf8) else { return "" }
        let a = Cloud115.errorText(d)
        if !a.isEmpty { return Cloud115.plain(a) }
        return Cloud115.errorTextFromGarbage(text)
    }

    /// 从清单文本里挑出分片行（去掉注释行）
    static func segments(in text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    }

    /// 子清单取一次纯文本
    private static func fetchText(_ url: URL, headers: [String: String],
                                  timeout: TimeInterval = 10) async throws -> String {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        let (data, _) = try await URLSession.shared.data(for: req)
        return String(data: data, encoding: .utf8) ?? ""
    }

    private static func probeSegment(_ url: URL, headers: [String: String],
                                     timeout: TimeInterval = 12) async -> (String, Bool, Int) {
        var lastCode = 0
        var sawNetworkError: NSError?
        // 两趟：第一趟照播放器那套头；被拒就撤掉 Cookie / 浏览器的那些标记再来一趟。
        // CDN 见到 115 的 cookie 反而拒的情况是有的，只试一趟容易冤枉整条流。
        for round in 0..<2 {
            var req = URLRequest(url: url)
            req.timeoutInterval = timeout
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            if round == 0 {
                for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            } else {
                if let ua = headers.first(where: { $0.key.lowercased() == "user-agent" })?.value {
                    req.setValue(ua, forHTTPHeaderField: "User-Agent")
                }
                if let ref = headers.first(where: { $0.key.lowercased() == "referer" })?.value {
                    req.setValue(ref, forHTTPHeaderField: "Referer")
                }
                req.setValue("*/*", forHTTPHeaderField: "Accept")
            }
            req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let http = resp as? HTTPURLResponse
                let code = http?.statusCode ?? -1
                lastCode = code
                switch code {
                case 200, 206:
                    if !data.isEmpty { return ("分片能取（这条流本身没被挡）", true, code) }
                case 416:
                    // 不做范围请求，但文件在那儿：播放器整段拉就行
                    return ("分片能取（服务器不认范围请求，播放器整段拉）", true, code)
                case 401, 403, 404, 410:
                    continue
                default:
                    continue
                }
            } catch {
                let ns = error as NSError
                sawNetworkError = ns
                lastCode = 0
            }
        }
        if let ns = sawNetworkError, lastCode == 0 {
            return ("首个分片请求失败：\(describe(ns))（这层不下结论，交给播放器）", false, 0)
        }
        let tip: String
        switch lastCode {
        case 403: tip = "首个分片：HTTP 403 · 被拒"
        case 404: tip = "首个分片：HTTP 404 · 地址过期了"
        default: tip = "首个分片：HTTP \(lastCode) · 取不到"
        }
        return (tip, false, lastCode)
    }

    private static func shortType(_ t: String) -> String {
        let low = t.lowercased()
        if low.contains("mpegurl") { return "HLS 清单" }
        if low.contains("html") { return "网页" }
        if low.contains("mp2t") { return "TS 分片" }
        if low.contains("octet-stream") { return "二进制" }
        return t.isEmpty ? "—" : String(t.prefix(32))
    }

    /// 给中转那边用：网络错误的同一个人话说法
    static func describeNetworkError(_ e: NSError) -> String { describe(e) }

    // MARK: - 网络自检
    //
    // 「所有片都没画面」这件事，卡在哪一层光看内核日志分不出来：
    // 域名解析不了、443 连不上、握手被掐、还是只是慢——四种原因处理方式完全不同。
    // 这一段把站点主机分三段量一遍，用户复制诊断就能让人一眼看清卡在哪。

    static func networkCheck(hosts: [String], path: String = "/") async -> [String] {
        var lines: [String] = []
        // await 不能写在字符串插值里，先算出来
        let net = await pathSummary()
        lines.append("设备网络：\(net)")
        for host in hosts where !host.isEmpty {
            lines.append("· \(host)")
            let addrs = dnsLookup(host)
            if addrs.isEmpty {
                lines.append("  DNS：解析不了（域名这一层就断了）")
                continue
            }
            let v4 = addrs.filter { !$0.contains(":") }.count
            let v6 = addrs.count - v4
            let sample = addrs.prefix(2).joined(separator: " / ")
            lines.append("  DNS：IPv4 \(v4) · IPv6 \(v6)（\(sample)）")
            let tcp = await tcpCheck(host: host, port: 443, timeout: 8)
            lines.append(tcp.ok ? "  TCP 443：通 · \(tcp.ms)ms"
                          : "  TCP 443：不通 · \(tcp.ms)ms（端口都没握上，跟证书、签名无关）")
            if !tcp.ok { continue }
            guard let u = URL(string: "https://\(host)\(path)") else { continue }
            var req = URLRequest(url: u)
            req.timeoutInterval = 20
            req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            req.setValue("bytes=0-2047", forHTTPHeaderField: "Range")
            let t0 = Date()
            do {
                let (d, r) = try await URLSession.shared.data(for: req)
                let code = (r as? HTTPURLResponse)?.statusCode ?? -1
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                lines.append("  TLS+HTTP：HTTP \(code) · \(ms)ms · \(d.count) 字节")
            } catch {
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                lines.append("  TLS+HTTP：\(describeNetworkError(error as NSError)) · \(ms)ms")
            }
        }
        return lines
    }

    private static func pathSummary() async -> String {
        await withCheckedContinuation { (cont: CheckedContinuation<String, Never>) in
            let mon = NWPathMonitor()
            let lock = NSLock()
            var done = false
            mon.pathUpdateHandler = { p in
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                mon.cancel()
                var parts: [String] = []
                if p.usesInterfaceType(.wifi) { parts.append("Wi-Fi") }
                if p.usesInterfaceType(.cellular) { parts.append("蜂窝") }
                if p.usesInterfaceType(.wiredEthernet) { parts.append("有线") }
                if p.status != .satisfied { parts.append("当前没连上互联网") }
                if parts.isEmpty { parts.append("不明") }
                let kinds = p.availableInterfaces.map { "\($0.type)" }.joined(separator: ",")
                cont.resume(returning: parts.joined(separator: "+") + (kinds.isEmpty ? "" : "（\(kinds)）"))
            }
            mon.start(queue: DispatchQueue(label: "nv.pathcheck"))
        }
    }

    private static func dnsLookup(_ host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(first) }
        var out: [String] = []
        var cur: UnsafeMutablePointer<addrinfo>? = first
        while let node = cur {
            if let sa = node.pointee.ai_addr {
                var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, node.pointee.ai_addrlen, &buf, socklen_t(buf.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: buf)
                    if !ip.isEmpty, !out.contains(ip) { out.append(ip) }
                }
            }
            cur = node.pointee.ai_next
        }
        return out
    }

    private static func tcpCheck(host: String, port: UInt16, timeout: TimeInterval) async -> (ok: Bool, ms: Int) {
        await withCheckedContinuation { (cont: CheckedContinuation<(ok: Bool, ms: Int), Never>) in
            let started = Date()
            guard let p = NWEndpoint.Port(rawValue: port) else {
                cont.resume(returning: (false, 0)); return
            }
            let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
            let lock = NSLock()
            var done = false
            func finish(_ ok: Bool) {
                lock.lock()
                if done { lock.unlock(); return }
                done = true
                lock.unlock()
                conn.cancel()
                cont.resume(returning: (ok, Int(Date().timeIntervalSince(started) * 1000)))
            }
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready: finish(true)
                case .failed, .waiting: finish(false)
                default: break
                }
            }
            conn.start(queue: DispatchQueue(label: "nv.tcpcheck"))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(false) }
        }
    }

    private static func describe(_ e: NSError) -> String {
        if e.domain == NSURLErrorDomain {
            switch e.code {
            case NSURLErrorTimedOut: return "超时（连不上）"
            case NSURLErrorCannotFindHost: return "域名解析不了"
            case NSURLErrorCannotConnectToHost: return "连不上这台服务器"
            case NSURLErrorNetworkConnectionLost: return "连接被掐断"
            case NSURLErrorNotConnectedToInternet: return "这台设备现在没网"
            case NSURLErrorSecureConnectionFailed: return "HTTPS 握手失败"
            case NSURLErrorAppTransportSecurityRequiresSecureConnection: return "被系统的安全策略挡了（需要 HTTPS）"
            default: return "网络错误 \(e.code)"
            }
        }
        return "错误 \(e.code)"
    }

    /// 把 mpv 的 "User-Agent: x,Referer: y,Cookie: z" 拆成字典（mpv 用逗号切头，所以值里不能有逗号）
    static func headers(fromMpvField field: String?) -> [String: String] {
        guard let field, !field.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for part in field.components(separatedBy: ",") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            guard let idx = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[trimmed.startIndex..<idx]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, !value.isEmpty else { continue }
            out[key] = value
        }
        return out
    }
}
