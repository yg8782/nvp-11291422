import Foundation

/// 夜匣专线 —— 所有专区的片，最终只喂给播放内核**一条**地址。
///
/// 为什么要这一层：
/// 以前每个专区各走各的路：115 直链一条、missav 站上一条、免登录站一条、欧美站一条，
/// 播不出来的时候按「115 → missav → 全网」一级一级往上切。每切一次，
/// 喂给内核的地址就变了，播放页得把内核整个重建一遍 —— 屏幕上就是黑一下、
/// 转一圈、再从头缓冲，前面看到哪儿也丢了。用户看到的是「反复切换」。
///
/// 这一层把「换源」从播放页搬到专线里面：
/// · 开播只给内核一条本机地址（127.0.0.1:端口/vl/<会话>/m.m3u8），内核全程认这一个；
/// · 同一个会话里挂着这部片的全部候选上游（115 / missav / 免登录站…），
///   relay 取清单时先探路，把能出数据的排前面，锁定一条；
/// · 取分片失败时**在同一个分片号上换下一条上游再取**，地址不变、内核不知道，
///   画面最多顿一下，不会黑屏、不会重建、不会丢进度。
///
/// 它不凭空变出片源：上游全断的时候照样没画面。但它保证「换」这件事
/// 不再传到屏幕上。
final class NVPlayLine {
    static let shared = NVPlayLine()

    // MARK: - 类型

    enum Kind: String {
        case hls    // m3u8 一族（清单 + 分片）
        case file   // 原档 mp4/mkv 一条流
    }

    struct Candidate {
        var url: URL
        var headers: [String: String]?
        var label: String
        var kind: Kind

        var host: String { url.host?.lowercased() ?? "" }
    }

    final class Session {
        let id: String
        let title: String
        var candidates: [Candidate]
        /// 当前在用的上游序号
        var activeIndex: Int = 0
        /// 换过几次上游（诊断用，也给「别切太频繁」用）
        var hops: Int = 0
        /// 分片级换源次数
        var swaps: Int = 0
        /// 探路做过没有
        var probed: Bool = false
        /// 正在探（内核会并发来好几条清单请求，只让第一条去探，别几路同时重排候选）
        var probing: Bool = false
        /// 探路结论（诊断面板原样显示）
        var probeNote: String = "还没探"
        /// 每条上游的清单条目（子清单 / 分片 / 密钥都在里面），按序号取
        var playlists: [Int: [String]] = [:]
        /// 已判定彻底死掉的上游（4xx / 连不上）
        var dead: Set<Int> = []
        /// 整条专线这次没接住（所有上游都取不到清单）：自动退回原路，别连累正常播放
        var failedAt: Date?
        var createdAt = Date()
        var lastTouched = Date()

        init(id: String, title: String, candidates: [Candidate]) {
            self.id = id
            self.title = title
            self.candidates = candidates
        }

        var active: Candidate? {
            guard activeIndex >= 0, activeIndex < candidates.count else { return nil }
            return candidates[activeIndex]
        }

        var activeLabel: String { active?.label ?? "没源" }

        func kindOfActive() -> Kind { active?.kind ?? .hls }

        /// 一条活着的候选都没有了
        var exhausted: Bool {
            candidates.indices.allSatisfy { dead.contains($0) }
        }
    }

    // MARK: - 开关

    private static let enabledKey = "nv.playline.enabled.v3"

    /// 整条专线没接住（所有上游都取不到清单）。播放页收到就把地址换回原路，
    /// 别让内核攥着一条死地址一直黑。
    static let failedNote = Notification.Name("nv.playline.failed")

    /// 默认**关**。
    ///
    /// 4.343 那一版默认开，结果真机上一片黑：整条专线没接住时内核只认
    /// 127.0.0.1 这一条死地址，播放页又不会自己重算，就成了「所有片都没画面」。
    /// 现在改成默认走原来那套（各走各的，能看），想在设置里试再打开。
    ///
    /// 4.348/398：键名从 v2 换成 v3。v2 时代用户只要点开过一次这个开关，值就一直落盘；
    /// 之后再怎么升级，他都还是「专线开着」——表现就是升级装完、所有片照样全黑，
    /// 用户只会说「你根本没修」。换键等于让所有人先回到默认关（安全那条路），
    /// 真想要专线的人再自己打开。
    static var enabled: Bool {
        get {
            let d = UserDefaults.standard
            if d.object(forKey: enabledKey) == nil { return false }
            return d.bool(forKey: enabledKey)
        }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    // MARK: - 状态

    private let lock = NSLock()
    private var sessions: [String: Session] = [:]
    private var byPrimary: [String: String] = [:]   // 原地址 → 会话
    private var seq: Int = 0
    private var lastStatus: String = ""

    /// 诊断面板：专线现在怎么样
    var statusLine: String {
        lock.lock()
        defer { lock.unlock() }
        guard let s = liveSessionLocked() else {
            return Self.enabled ? "开着 · 还没接过片" : "已关闭（各路各走各的）"
        }
        var bits = ["上游 \(s.activeIndex + 1)/\(s.candidates.count) \(s.activeLabel)"]
        if s.probed { bits.append(s.probeNote) }
        if s.hops > 0 { bits.append("换源 \(s.hops) 次") }
        if s.swaps > 0 { bits.append("分片顶替 \(s.swaps) 次") }
        return bits.joined(separator: " · ")
    }

    /// 这一部片在专线上的完整状态（诊断面板展开用）
    var detailLines: [String] {
        lock.lock()
        let s = liveSessionLocked()
        let list = s?.candidates.enumerated().map { i, c -> String in
            let mark = i == s!.activeIndex ? "▶" : " "
            let dead = s!.dead.contains(i) ? "（已弃）" : ""
            return "\(mark) \(c.label)\(dead) · \(c.url.host ?? "")"
        } ?? []
        lock.unlock()
        return list
    }

    private func liveSessionLocked() -> Session? {
        sessions.values.max(by: { $0.lastTouched < $1.lastTouched })
    }

    // MARK: - 对外：拿一条专线地址

    /// 起播前把「这条片的所有候选上游」交给专线，换回一条本机固定地址。
    ///
    /// 同步返回，不 await：调用点在播放页的 resolvedURL（每次 body 求值都会调到），
    /// 一 await 整个界面就卡住了。端口没起来（极少见，起播前已经预热）就返回 nil，
    /// 调用方照旧用原地址，下一帧端口好了再接进来。
    ///
    /// - Parameters:
    ///   - primary: 现在决定要用的那条地址（原源）
    ///   - alternates: 同一部片的其它候选（missav / 免登录站 / 115 直链…），按优先级排
    func entry(primary: URL, alternates: [Candidate], title: String) -> URL? {
        guard Self.enabled else { return nil }
        guard primary.scheme == "http" || primary.scheme == "https" else { return nil }
        guard let port = HLSRelay.shared.readyPort else { return nil }

        // 115 的地址进到播放页时已经被中转包过一层（127.0.0.1/hls?u=…）：
        // 专线要的是它里面那条真上游，身份（UA / Cookie）专线自己会带。
        var baseURL: URL? = primary
        if primary.host == "127.0.0.1" || primary.host == "localhost" {
            baseURL = HLSRelay.upstreamOf(primary)
        }
        guard let realPrimary = baseURL else { return nil }

        let kind: Kind = realPrimary.absoluteString.lowercased().contains(".m3u8") ? .hls : .file
        var pool: [Candidate] = []
        var seen = Set<String>()
        func push(_ c: Candidate) {
            guard c.kind == kind else { return }              // 清单和原档不能混在一条会话里
            var url = c.url
            if url.host == "127.0.0.1" || url.host == "localhost" {
                guard let up = HLSRelay.upstreamOf(url) else { return }
                url = up
            }
            let k = url.absoluteString
            guard !seen.contains(k) else { return }
            seen.insert(k)
            pool.append(Candidate(url: url, headers: c.headers, label: c.label, kind: kind))
        }
        push(Candidate(url: realPrimary, headers: nil, label: Self.label(for: realPrimary), kind: kind))
        for a in alternates { push(a) }
        guard !pool.isEmpty else { return nil }

        let key = primary.absoluteString
        lock.lock()
        if let sid = byPrimary[key], let s = sessions[sid] {
            // 这条专线刚才整条没接住：冷却期内直接走原路，别让同一部片反复黑
            if let f = s.failedAt, Date().timeIntervalSince(f) < 300 {
                lock.unlock()
                return nil
            }
            s.lastTouched = Date()
            // 后来又拿到了新候选：补进去，不用重开会话（最多 8 条，免得越滚越多）
            for c in pool where !s.candidates.contains(where: { $0.url == c.url }) {
                if s.candidates.count >= 8 { break }
                s.candidates.append(c)
            }
            lock.unlock()
            return URL(string: "http://127.0.0.1:\(port)/vl/\(sid)/" + (kind == .hls ? "m.m3u8" : "f"))
        }
        seq += 1
        let sid = String(format: "s%04d", seq)
        let s = Session(id: sid, title: title, candidates: pool)
        sessions[sid] = s
        byPrimary[key] = sid
        // 只留最近 6 个会话：每一部片一个，播过的旧会话留着只会占内存
        if sessions.count > 6 {
            let olds = sessions.values.sorted { $0.lastTouched < $1.lastTouched }
                .prefix(sessions.count - 6)
            for o in olds {
                sessions.removeValue(forKey: o.id)
                byPrimary = byPrimary.filter { $0.value != o.id }
            }
        }
        lock.unlock()

        return URL(string: "http://127.0.0.1:\(port)/vl/\(sid)/" + (kind == .hls ? "m.m3u8" : "f"))
    }

    /// 这部片的专线会话是哪一个（诊断面板 / 播放页判断用）
    func sessionID(for url: URL) -> String? {
        guard url.host == "127.0.0.1" else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, parts[0] == "vl" else { return nil }
        return parts[1]
    }

    static func isLineURL(_ url: URL) -> Bool {
        guard url.host == "127.0.0.1" else { return false }
        return url.path.hasPrefix("/vl/")
    }

    // MARK: - 给 relay 用的内部接口

    func session(id: String) -> Session? {
        lock.lock(); defer { lock.unlock() }
        guard let s = sessions[id] else { return nil }
        s.lastTouched = Date()
        return s
    }

    /// 当前上游（relay 取清单时用）
    func currentCandidate(id: String) -> Candidate? {
        lock.lock(); defer { lock.unlock() }
        return sessions[id]?.active
    }

    /// 探路结论落账：把能出数据的上游排到前面，锁定第一条
    func applyProbe(id: String, order: [Int], note: String) {
        lock.lock(); defer { lock.unlock() }
        guard let s = sessions[id], !order.isEmpty else { return }
        // 原本就是「活」的顺序优先，其余保持原相对次序
        let ranked = order + s.candidates.indices.filter { !order.contains($0) }
        var rebuilt: [Candidate] = []
        rebuilt.reserveCapacity(s.candidates.count)
        for i in ranked where i >= 0 && i < s.candidates.count { rebuilt.append(s.candidates[i]) }
        guard rebuilt.count == s.candidates.count else { return }
        s.candidates = rebuilt
        s.activeIndex = 0
        s.probed = true
        s.probeNote = note
        s.playlists.removeAll()          // 序号变了，旧清单作废
    }

    func cachePlaylist(id: String, index: Int, items: [String]) {
        lock.lock(); defer { lock.unlock() }
        sessions[id]?.playlists[index] = items
    }

    func cachedPlaylist(id: String, index: Int) -> [String]? {
        lock.lock(); defer { lock.unlock() }
        return sessions[id]?.playlists[index]
    }

    /// 这条上游这段时间内不要再试了
    func markDead(id: String, index: Int) {
        lock.lock(); defer { lock.unlock() }
        sessions[id]?.dead.insert(index)
    }

    func isDead(id: String, index: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return sessions[id]?.dead.contains(index) ?? true
    }

    /// 分片取不到：换下一条上游，返回新的序号（都在同一部片的候选里轮）
    func failover(id: String, from index: Int, why: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard let s = sessions[id] else { return nil }
        guard s.candidates.count > 1 else { return nil }
        // 从当前条往后找，最多绕一圈
        for step in 1...s.candidates.count {
            let i = (index + step) % s.candidates.count
            if s.dead.contains(i) { continue }
            if i == index { continue }
            s.activeIndex = i
            s.hops += 1
            s.swaps += 1
            s.lastTouched = Date()
            lastStatus = "\(s.title) 分片取不到（\(why)）→ 换 \(s.candidates[i].label)"
            return i
        }
        return nil
    }

    /// 整条专线这次没接住（所有上游都取不到清单）：记一笔，冷却期内退回原路
    func markSessionFailed(id: String) {
        lock.lock(); defer { lock.unlock() }
        guard let s = sessions[id] else { return }
        s.failedAt = Date()
        lastStatus = "\(s.title) 专线没接住 · 已退回原路（5 分钟内不再试）"
    }

    /// 换一条上游（原档 mp4 用：整条流断了只能换一条重开）
    func nextAlive(id: String, after index: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard let s = sessions[id], s.candidates.count > 1 else { return nil }
        for step in 1...s.candidates.count {
            let i = (index + step) % s.candidates.count
            if s.dead.contains(i) || i == index { continue }
            s.activeIndex = i
            s.hops += 1
            return i
        }
        return nil
    }

    /// 开播清场：上一部片的会话还挂着的话，不用它了
    func reset() {
        lock.lock(); defer { lock.unlock() }
        sessions.removeAll()
        byPrimary.removeAll()
        lastStatus = ""
    }

    // MARK: - 小工具

    static func label(for url: URL) -> String {
        let h = url.host?.lowercased() ?? ""
        if h.contains("115") { return "115" }
        if h.contains("missav") { return "missav" }
        if h.contains("sehua") { return "色花堂" }
        if h.contains("t66y") { return "技术站" }
        return h.isEmpty ? "直链" : h
    }
}
