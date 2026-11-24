import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// 免费在线翻译：不填任何接口也能出中文。
///
/// 为什么要有这一层：自填的大模型接口读得懂上下文，翻得最好；
/// 但绝大多数人不会去申请密钥，光靠本机词库「整句命中」,
/// 屏幕上基本一句都不出——那就成了「什么都没有」。
/// 这里接公开的无密钥端点，整段发、按行回，再交给统一的术语清洗
/// 把性器/脏话掰直白：不如大模型顺，但至少每一句都有字。
///
/// 这一版换掉了三条通道，因为「有英文、没中文」的直接原因就是它们全死了：
/// · 有道 `fanyi.youdao.com/translate` 那个 JSON 接口已经下线，
///   现在打过去只会 302 到它家首页、回来一坨 HTML；
/// · 谷歌之前用的是 `client=gtx`，那是老网页翻译器的标识，
///   早被按客户端限流，打过去不是 429 就是一张 Sorry 拦截页；
/// · MyMemory 免费额度天天被跑光，回一句「YOU USED ALL AVAILABLE
///   FREE TRANSLATIONS FOR TODAY」。
/// 三条一起挂，翻译永远拿不到中文，而内核那条英文字幕轨照旧在画面上，
/// 于是就成了用户看到的「只有英文」。
///
/// 现在的顺序：
/// 一、腾讯（`transmart.qq.com`，免密钥，POST 一组句子、按数组回来，
///     天然一行对一行，国内网络直连也能通，脏话照直译）；
/// 二、谷歌 `client=dict-chrome-ex`（Chrome 划词词典那个客户端，三个域名互为备份）；
/// 三、MyMemory（额度小，只留作最后一句一句的兜底）。
/// 前两条任一能用就有中文，不至于再出现「整片一句都没有」。
final class FreeMT: @unchecked Sendable {
    static let shared = FreeMT()

    struct Result {
        /// 和输入逐行对齐。没翻出来的那行放原文，上层会自己判掉。
        let lines: [String]
        let engine: String
    }

    private let lock = NSLock()
    private var downUntil: [String: Date] = [:]
    private var failStreak: [String: Int] = [:]
    private var lastNote = ""
    private var lastOK = ""
    private var lastWhy = ""

    /// 面板/胶囊上照实说：现在走的哪条、或者为什么全都不通
    var note: String {
        lock.lock(); defer { lock.unlock() }
        return lastNote
    }

    var runningChannel: String {
        lock.lock(); defer { lock.unlock() }
        return lastOK
    }

    private func available(_ name: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let t = downUntil[name], t > Date() { return false }
        return true
    }

    private func markOK(_ name: String) {
        lock.lock()
        failStreak[name] = 0
        downUntil[name] = nil
        lastOK = name
        lastNote = ""
        lastWhy = ""
        lock.unlock()
    }

    private func markFail(_ name: String, _ why: String) {
        lock.lock()
        let n = (failStreak[name] ?? 0) + 1
        failStreak[name] = n
        if n >= 3 { downUntil[name] = Date().addingTimeInterval(120) }
        lastWhy = why
        lastNote = "\(name)不通（\(why)）"
        lock.unlock()
    }

    // MARK: - 端点

    /// 同一个谷歌接口的三个入口。名字分开记，免得一个域名的网络问题
    /// 把另外两条也一起判死。
    private static let googleHosts: [(name: String, base: String)] = [
        ("谷歌A", "https://clients5.google.com/translate_a/t"),
        ("谷歌B", "https://translate.googleapis.com/translate_a/t"),
        ("谷歌C", "https://translate.google.com/translate_a/t")
    ]

    private static let tencentURL = "https://transmart.qq.com/api/imt"

    private static let ua = "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1"

    // MARK: - 对外

    func translate(_ lines: [String], lang: String) async -> Result? {
        let src = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !src.isEmpty else { return nil }
        let sl = lang.hasPrefix("ja") ? "ja" : "en"

        // 一、整段一次发：行对行回，上下文连着，最快出字。
        // 腾讯按数组回，行不会串；谷歌按换行回，偶尔并句，所以它在后面。
        if let out = await tencentBulk(src, sl: sl), out.count == src.count {
            return Result(lines: out, engine: "在线·腾讯")
        }
        if let out = await googleBulk(src, sl: sl), out.count == src.count {
            return Result(lines: out, engine: "在线·谷歌")
        }

        // 二、整段不成（短句被并成一段、或者块太长被截）→ 逐行问。
        // 一次四行并发，不把接口打出限流。
        var out = [String?](repeating: nil, count: src.count)
        var i = 0
        while i < src.count {
            let slice = Array(i..<min(i + 4, src.count))
            await withTaskGroup(of: (Int, String?).self) { group in
                for j in slice {
                    let t = src[j]
                    group.addTask { () async -> (Int, String?) in
                        let v = await self.oneLine(t, sl: sl)
                        return (j, v)
                    }
                }
                for await (j, v) in group {
                    if let v, !v.isEmpty { out[j] = v }
                }
            }
            i += 4
        }
        guard out.contains(where: { $0 != nil }) else {
            noteAllDown()
            return nil
        }
        // 缺的那几行放原文，交给上层逐行判掉；能出几句就先出几句，
        // 别因为少数几行没成把整块退回去——退回就是屏幕上继续空白。
        let filled = out.enumerated().map { pair -> String in
            pair.element ?? src[pair.offset]
        }
        let ch = runningChannel
        return Result(lines: filled, engine: ch.isEmpty ? "在线" : "在线·\(ch)")
    }

    /// 三条通道一条都没成：把这句摆到面板上，
    /// 免得只写「MyMemory 不通」——那看着像只有最后一条挂了。
    private func noteAllDown() {
        lock.lock()
        lastNote = lastWhy.isEmpty ? "免费在线都不通" : "免费在线都不通（\(lastWhy)）"
        lock.unlock()
    }

    private func oneLine(_ text: String, sl: String) async -> String? {
        if let a = await tencentBulk([text], sl: sl),
           let t = a.first, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return t
        }
        if let t = await googleSingle(text, sl: sl) { return t }
        if available("MyMemory"), let t = await myMemory(text, sl: sl) {
            markOK("MyMemory")
            return t
        }
        return nil
    }

    // MARK: - 腾讯（免密钥，一组句子一次发完，按数组回）

    private func tencentBulk(_ lines: [String], sl: String) async -> [String]? {
        guard !lines.isEmpty, available("腾讯") else { return nil }
        let lang = sl == "ja" ? "ja" : "en"
        let body: [String: Any] = [
            "header": [
                "fn": "auto_translation",
                "client_key": "browser-chrome-110.0.0"
            ],
            "type": "plain",
            "model_category": "normal",
            "text_domain": "",
            "source": [
                "lang": lang,
                "text_list": lines
            ],
            "target": ["lang": "zh"]
        ]
        guard let url = URL(string: Self.tencentURL),
              let payload = try? JSONSerialization.data(withJSONObject: body) else {
            markFail("腾讯", "请求拼不出来")
            return nil
        }
        guard let data = await post(url, payload) else {
            markFail("腾讯", "连不上")
            return nil
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let root = obj as? [String: Any],
              let head = root["header"] as? [String: Any] else {
            markFail("腾讯", "返回不是 JSON")
            return nil
        }
        if let code = head["ret_code"] as? String, code != "succ" {
            markFail("腾讯", "返回 \(code)")
            return nil
        }
        guard let arr = root["auto_translation"] as? [String] else {
            markFail("腾讯", "没给译文")
            return nil
        }
        // 行数必须严丝合缝：少一行整块就错位，宁可退回逐行
        guard arr.count == lines.count else {
            markFail("腾讯", "行数对不上")
            return nil
        }
        markOK("腾讯")
        return arr
    }

    // MARK: - 谷歌（免密钥，dict-chrome-ex）

    /// 一整块：把所有行用换行连起来发一次，回来按换行切开。
    /// 行数对不上就不硬套，交给上层逐行——字幕最怕整段错位。
    private func googleBulk(_ lines: [String], sl: String) async -> [String]? {
        guard !lines.isEmpty else { return nil }
        let q = lines.joined(separator: "\n")
        guard !q.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        // 二十行英文编码后 URL 能到三四千字符，再长有些网关会直接掐掉：
        // 先自己切两半，宁可两次请求，也不要整块失败。
        if q.count > 1500, lines.count > 1 {
            let mid = lines.count / 2
            guard let a = await googleBulk(Array(lines[..<mid]), sl: sl),
                  let b = await googleBulk(Array(lines[mid...]), sl: sl) else { return nil }
            return a + b
        }

        for host in Self.googleHosts {
            guard available(host.name) else { continue }
            guard let raw = await googleCall(host.name, host.base, q, sl: sl) else { continue }
            if let parts = Self.align(raw, count: lines.count) {
                markOK(host.name)
                return parts
            }
            // 拿到字但对不齐行数（谷歌把两句并成一段），换下一个域名试，
            // 都不行就让上层逐行重问
        }
        return nil
    }

    private func googleSingle(_ text: String, sl: String) async -> String? {
        for host in Self.googleHosts {
            guard available(host.name) else { continue }
            guard let raw = await googleCall(host.name, host.base, text, sl: sl) else { continue }
            let one = raw.replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !one.isEmpty {
                markOK(host.name)
                return one
            }
        }
        return nil
    }

    private func googleCall(_ name: String, _ base: String, _ q: String, sl: String) async -> String? {
        var comps = URLComponents(string: base)
        comps?.queryItems = [
            URLQueryItem(name: "client", value: "dict-chrome-ex"),
            URLQueryItem(name: "sl", value: sl),
            URLQueryItem(name: "tl", value: "zh-CN"),
            URLQueryItem(name: "q", value: q)
        ]
        guard let url = comps?.url else {
            markFail(name, "地址拼不出来")
            return nil
        }
        guard let data = await get(url) else {
            markFail(name, "连不上")
            return nil
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) else {
            markFail(name, "返回不是 JSON")
            return nil
        }
        // 两种形状都接：
        //   ["译文"]                                —— translate_a/t 的样子
        //   [[["译文","原文",null,null,10]],...]    —— translate_a/single 的样子
        guard let arr = obj as? [Any] else {
            markFail(name, "返回格式不对")
            return nil
        }
        if let s = arr.first as? String { return s }
        if let segs = arr.first as? [Any] {
            var joined = ""
            for seg in segs {
                if let a = seg as? [Any], a.count > 0, let t = a[0] as? String { joined += t }
            }
            return joined.isEmpty ? nil : joined
        }
        markFail(name, "返回格式不对")
        return nil
    }

    /// 回包按行对齐。单行时把谷歌自己折的行拼回去（它爱在句号后断行）。
    private static func align(_ raw: String, count n: Int) -> [String]? {
        let t = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        if n == 1 {
            let one = t.replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return one.isEmpty ? nil : [one]
        }
        var parts = t.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if parts.count == n { return parts }
        parts = parts.filter { !$0.isEmpty }
        if parts.count == n { return parts }
        return nil
    }

    // MARK: - MyMemory（免密钥，单条上限小，只用于逐行兜底）

    private func myMemory(_ text: String, sl: String) async -> String? {
        let pair = sl == "ja" ? "ja|zh-CN" : "en|zh-CN"
        var comps = URLComponents(string: "https://api.mymemory.translated.net/get")
        comps?.queryItems = [
            URLQueryItem(name: "q", value: String(text.prefix(480))),
            URLQueryItem(name: "langpair", value: pair)
        ]
        guard let url = comps?.url else { return nil }
        guard let data = await get(url) else {
            markFail("MyMemory", "连不上")
            return nil
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data),
              let root = obj as? [String: Any],
              let d = root["responseData"] as? [String: Any],
              let t = d["translatedText"] as? String, !t.isEmpty else {
            markFail("MyMemory", "没给结果")
            return nil
        }
        // 它自家偶尔把额度用完的话当译文塞回来，这种一眼能看出来
        let low = t.lowercased()
        if low.contains("my memory") || low.contains("quota")
            || low.contains("invalid") || low.contains("available free translations") {
            return nil
        }
        return t
    }

    // MARK: - 联网

    private func get(_ url: URL) async -> Data? {
        var req = URLRequest(url: url)
        // 边播边译等不起：一条通道六秒没回来就换下一条
        req.timeoutInterval = 6
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else { return nil }
            return d
        } catch {
            return nil
        }
    }

    private func post(_ url: URL, _ body: Data) async -> Data? {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.timeoutInterval = 6
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        req.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        // 它家网页端就是这么发的，带上比裸奔稳
        req.setValue("https://transmart.qq.com/", forHTTPHeaderField: "Origin")
        req.setValue("https://transmart.qq.com/", forHTTPHeaderField: "Referer")
        do {
            let (d, resp) = try await URLSession.shared.data(for: req)
            guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else { return nil }
            return d
        } catch {
            return nil
        }
    }
}
