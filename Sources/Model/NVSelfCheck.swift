import Foundation
import UIKit

/// 自检。
///
/// 这一层不是测「功能对不对」——那得真机上手。它测的是**能量化、能对比**的那几件事：
///
///   · 启动之后主线程有没有长时间卡住（超过 300ms 的都记一笔，带发生时间）
///   · 逐个切专区要多久、每个区到底有多少条
///   · 卡片到底能不能拿到封面地址（拿不到的占多少）
///   · 取图成功 / 失败各多少次、失败原因排前面的是哪几类
///   · 115 截帧队列排到哪儿了
///
/// 结果会写进 Documents/nv-selfcheck.json。
/// 云端那台 iPad 模拟器跑完会把这份文件取出来，所以「先在模拟器上跑一遍再发」这句话
/// 是有据可查的，不是嘴上说说。
@MainActor
final class NVSelfCheck: ObservableObject {

    static let shared = NVSelfCheck()

    @Published private(set) var running = false
    @Published private(set) var text = "还没跑过自检。"
    @Published private(set) var lastRun: Date?

    private var tourDone = false

    private init() {}

    private var stalls: [(ms: Double, at: Double, zone: String)] { NVStallWatcher.shared.stalls }

    /// 真机带 `-nvSelfCheck` 才跑；模拟器里默认就跑（那条流水线本来就是用来验的）。
    static var autoOnLaunch: Bool {
        if ProcessInfo.processInfo.arguments.contains("-nvSelfCheck") { return true }
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    // MARK: - 主线程卡顿

    func startWatch() { NVStallWatcher.shared.start() }

    func stopWatch() { NVStallWatcher.shared.stop() }

    // MARK: - 跑一遍

    /// 依次切过每个专区，量「切过去要多久」，顺手统计每个区有多少条、多少张卡有封面地址。
    func runTour(store: AppStore, reason: String = "手动") async {
        // tourDone：启动那两处（App 层 / 主屏）都会调，跑完一次就不重复跑。
        guard !running, !tourDone else { return }
        NSLog("NVSELFCHECK runTour start (%@)", reason)
        running = true
        tourDone = false

        let began = Date()
        var prep: [(String, Int)] = []
        var zones: [[String: Any]] = []
        var lines: [String] = []
        var sampleLines: [String] = []

        // 黑匣子先起来：之后主线程不管被什么占住，它都照旧每 5 秒把「当前阶段」写进
        // Documents/nv-selfcheck-progress.json。上一轮连挂两次，就是报告只在最后写，
        // 一卡就一份都拿不到，云端只看到「应用没跑自检」。
        NVSelfCheckProbe.shared.start()
        NVSelfCheckProbe.shared.setPhase("开始")

        // 一开跑就先落一份（哪怕还是空的）：云端至少能确认「自检真的起来了」。
        Self.writePartial(version: Self.versionText, began: began,
                          zones: zones, lines: lines, stalls: [],
                          items: store.items.count, prep: prep)

        // 模拟器里没有 115 登录，片库是空的——空跑量不出任何东西。
        // 先把包里那份真实 115 片单灌进去（1460 多条真文件名），再灌一组索菲娅的样本，
        // 这样「切区耗时 / 卡片上显示的番号 / 去重后剩几条」都是有内容的数字。
        //
        // ⚠️ 灌数据必须放在 `startWatch()` **之前**：那几下是准备，不是用户装上去以后的感觉。
        #if targetEnvironment(simulator)
        var t0 = CFAbsoluteTimeGetCurrent()
        NVSelfCheckProbe.shared.setPhase("准备：灌样本")
        store.nvInjectSampleLibrary()
        let seedMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        prep.append(("灌样本", Int(seedMS.rounded())))
        NVSelfCheckProbe.shared.setItems(store.items.count)
        NVTrace.mark("selfcheck-prep", "灌样本 \(Int(seedMS.rounded()))ms · \(store.items.count) 条")

        // 片墙：**只读 CI 塞进 Caches 的那份真索引，不走网络。**
        // 以前这里联网拉 1.6MB / 四千多条，解析 + 重建卡片全压在这条链上；
        // 主线程一旦被占住，外面套的超时也救不回来（定时任务同样轮不上），
        // 结果就是报告永远写不出来。这条是 372 连挂两轮的直接原因。
        NVSelfCheckProbe.shared.setPhase("准备：并片墙（本地索引）")
        t0 = CFAbsoluteTimeGetCurrent()
        let fed = await XxxClub.shared.nvIngestCachedFeed()
        let feedMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        prep.append(("片墙索引", Int(feedMS.rounded())))
        NVTrace.mark("selfcheck-prep", "片墙索引 \(fed) 条 · \(Int(feedMS.rounded()))ms")

        // 并进片墙会触发一次主库重建（0.45 秒去抖），等它落完再按最终片单预热一遍
        NVSelfCheckProbe.shared.setPhase("准备：等主库重建")
        try? await Task.sleep(nanoseconds: 1_500_000_000)

        NVSelfCheckProbe.shared.setPhase("准备：预热")
        t0 = CFAbsoluteTimeGetCurrent()
        let finalSnap = store.items
        DispatchQueue.global(qos: .userInitiated).async { VideoItem.warmFacts(finalSnap) }
        var waited = 0
        while !VideoItem.warmFinished, waited < 48 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            waited += 1
        }
        try? await Task.sleep(nanoseconds: 500_000_000)
        let warmMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000
        prep.append(("预热", Int(warmMS.rounded())))
        NVTrace.mark("selfcheck-prep", "预热 \(Int(warmMS.rounded()))ms · 等 \(waited * 250)ms")
        #endif

        NVSelfCheckProbe.shared.setPhase("开量")
        startWatch()

        // 每个区进去之后等一下，让界面把这一屏真的画出来（卡顿就是这么抓到的）
        let cats: [VaultCategory] = [.magnet, .jasna, .ltx, .missav,
                                     .kakaSub, .eutvb, .eutvbPack,
                                     .xxxclub, .melissa, .jessi, .sophia,
                                     .ltxLadaPack, .local, .cloud115]

        for (i, cat) in cats.enumerated() {
            NVSelfCheckProbe.shared.setPhase("切区 \(cat.title)（\(i + 1)/\(cats.count)）")
            if i > 0 { try? await Task.sleep(nanoseconds: 500_000_000) }
            // 片单可能在这期间被别的加载任务刷掉（模拟器里又没有网），每轮补灌一次
            #if targetEnvironment(simulator)
            store.nvInjectSampleLibrary()
            #endif
            NVPerf.reset()
            // 卡顿探针记下来的这一刻在哪个区：报告里「2845ms@4.6s」这种
            // 光看秒数根本不知道是谁按住的，带上区名才有用。
            NVStallWatcher.shared.currentZone = cat.title
            let t0 = CFAbsoluteTimeGetCurrent()
            store.category = cat
            var list = store.visibleList
            let buildMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000

            // 几个专区是**独立页面**（磁力库 / XXXClub 片墙 / 索菲娅），
            // 不在主片单里筛 —— 上一轮报告把它们记成 0 条，等于没测。
            // 这里按各自真正用的那份数据去数。
            switch cat {
            case .sophia:
                // 主片单有可能在这一刻正被后台重建冲成空的（模拟器里三条来源都是空的）。
                // 这一格只认 115 那份，直接读库，不跟着主片单一起归零。
                let base = store.items.isEmpty ? CloudLibrary.shared.videoItems : store.items
                list = SophiaVault.pickCached(from: base)
            case .magnet:
                list = []
            case .xxxclub:
                list = []
            default:
                break
            }

            // 计数面板那一下（「切换」列表里每个区后面那个数字）也量一次
            let c0 = CFAbsoluteTimeGetCurrent()
            let total = store.count(for: cat)
            let countMS = (CFAbsoluteTimeGetCurrent() - c0) * 1000

            // 专页那几格：条目数直接从各自的数据源取，别拿主片单的 0 冒充
            var pageNote = ""
            switch cat {
            case .magnet:
                pageNote = "资料 \(MagnetLibrary.shared.items.count) 帖"
            case .xxxclub:
                let club = XxxClub.shared
                // 卡片数单独报：索引有 3563 条不等于墙上有 3563 张卡
                // （8 系列只收 4K、同片多版本要收成一张），用户报的「新片没进卡片」
                // 就是卡在这一环 —— 光看索引条数看不出。
                let today = VixenGroupCatalog.usTodayString()
                // 只比 date 这个纯字段，不去碰 studio（那个要问官网总账，
                // 三千多张卡在主线程上问一遍，自检本身就会卡出一次新的卡顿）
                let todayCards = club.cards.filter { $0.date == today }.count
                pageNote = "片墙 \(club.records.count) 条 → 卡片 \(club.cards.count) 张 · 官网新片排 \(club.officialNewScenes.count) 场（美国时间今天 \(club.officialTodayCount) 场，其中进卡 \(todayCards) 张）"
            case .sophia:
                // 候选 / 去重后一起报：单看去重后的数字，分不出「库里就没有」
                // 和「去重把片子并错了」这两种情况（用户报的就是后者）。
                let base = store.items.isEmpty ? CloudLibrary.shared.videoItems : store.items
                let cand = base.filter { SophiaVault.isSophia($0) && $0.source == "115" }
                // 分三层数一遍：哪一层是 0 就说明断在哪 —
                // 「库里压根没有她的片」和「有片但认不出她」是两种完全不同的病。
                let byTitle = base.filter { SophiaVault.isSophia($0) }.count
                let byTag = base.filter { $0.tags.contains("Sophia Locke") }.count
                let from115 = base.filter { $0.source == "115" }.count
                let mainItems = store.items.count
                pageNote = "候选 \(cand.count) → 去重后 \(list.count) 部（认得出她 \(byTitle) · 目录标 \(byTag) · 115 来源 \(from115) / 库 \(base.count)·主片单 \(mainItems)）"
                if cand.count != list.count {
                    var groups: [String: Int] = [:]
                    for it in cand { groups[SophiaVault.dedupKey(it), default: 0] += 1 }
                    let top = groups.sorted { $0.value > $1.value }.prefix(4)
                        .map { "\($0.value)×\($0.key.prefix(28))" }.joined(separator: " / ")
                    sampleLines.append("Sophia 去重键（条数×键）：\(top)")
                }
            case .ltxLadaPack:
                pageNote = "合集 \(list.count) 条"
            case .eutvbPack:
                pageNote = "合集 \(list.count) 条"
            default:
                break
            }

            var withURL = 0
            var nilURL = 0
            for it in list.prefix(60) {
                if store.coverURL(for: it) != nil { withURL += 1 } else { nilURL += 1 }
            }

            // 卡片上到底显示的是哪串字：有番号就是番号，没有就退回片名。
            // 「番号错了」这种事光看数字判断不了，得看它跟片名的对应关系。
            var samples: [String] = []
            var noCode = 0
            for it in list.prefix(40) {
                if it.code.isEmpty { noCode += 1 }
            }
            for it in list.prefix(10) {
                samples.append((it.code.isEmpty ? "（无番号）" : it.code) + " | " + it.title)
            }

            zones.append(["id": cat.rawValue,
                          "title": cat.title,
                          "items": list.count,
                          "known": total,
                          "buildMs": Int(buildMS.rounded()),
                          "countMs": Int(countMS.rounded()),
                          "coverURL": withURL,
                          "coverNil": nilURL,
                          "noCode": noCode,
                          "perf": NVPerf.line,
                          "pageNote": pageNote,
                          "sample": samples])
            lines.append("\(cat.title)：\(list.count) 条\(pageNote.isEmpty ? "" : "（\(pageNote)）") · 列表 \(Int(buildMS.rounded()))ms · 计数 \(Int(countMS.rounded()))ms · 封面地址 \(withURL)/\(withURL + nilURL)\(NVPerf.line.isEmpty ? "" : " · " + NVPerf.line)")
            // 每跑完一个区就落一次盘：后面哪怕卡住 / 挂掉，至少前半截数据是能拿走的。
            // 上一版是全跑完才写，一卡就是「一份报告都没有」，什么都查不了。
            Self.writePartial(version: Self.versionText, began: began,
                              zones: zones, lines: lines, stalls: stalls,
                              items: store.items.count, prep: prep)
            if !samples.isEmpty {
                sampleLines.append("\(cat.title)（前 \(min(5, samples.count)) 张卡显示的番号）")
                for one in samples.prefix(5) { sampleLines.append("    " + one) }
            }
        }

        try? await Task.sleep(nanoseconds: 400_000_000)
        stopWatch()

        // 汇总
        let img = ImageDiag.shared.summary
        let kinds = img.kinds.prefix(4).map { "\($0.0)×\($0.1)" }.joined(separator: " / ")
        let slow = stalls.sorted { $0.ms > $1.ms }.prefix(5)
        let stallText = slow.isEmpty ? "没有超过 300ms 的卡顿"
            : slow.map { String(format: "%.0fms@%.1fs", $0.ms, $0.at) + ($0.zone.isEmpty ? "" : "（\($0.zone)）") }.joined(separator: "、")

        var out = ""
        out += "夜匣自检 · \(Self.versionText)\n"
        out += "机型：\(UIDevice.current.model) · 内存 \(NVDevice.ram / 1_073_741_824)GB\(NVDevice.compact ? "（compact 档）" : "")\n"
        out += "触发：\(reason) · \(Self.dateText(began)) · 用了 \(Int(Date().timeIntervalSince(began))) 秒\n"
        if !prep.isEmpty {
            out += "\n【准备阶段】" + prep.map { "\($0.0) \($0.1)ms" }.joined(separator: " · ") + "\n"
        }
        out += "\n【主线程卡顿】\(stalls.count) 次 > 300ms\n  \(stallText)\n"
        out += "\n【各专区】\n" + lines.map { "  " + $0 }.joined(separator: "\n") + "\n"
        out += "\n【取图】成功 \(img.hits) · 失败 \(img.misses)\(kinds.isEmpty ? "" : " · \(kinds)")\n"
        out += "  最近一次失败：\(img.lastFail.isEmpty ? "无" : img.lastFail)\n"
        out += "\n【115 截帧】\(CloudFrameQueue.shared.statsLine)\n"
        if CloudFrameQueue.shared.lastFailNote.isEmpty == false {
            // 有一条真失败：拿它把整条路重探一遍（只探一条，十几秒内出结论）。
            // 光看「失败 25」谁也不知道该修哪一层。
            let probe = await CloudFrameQueue.shared.probeLastFailure()
            out += "  复探一张：\(probe)\n"
        }
        if !sampleLines.isEmpty {
            out += "\n【卡片上显示的字】\n" + sampleLines.joined(separator: "\n") + "\n"
        }
        out += "\n【片库】总 \(store.items.count) 条 · 收藏 \(store.favorites.count) · 看过 \(store.history.count)\n"
        // 留痕尾巴：卡顿到底花在哪一步，光看「几次 >300ms」看不出来。
        // 这里挑出带毫秒数 / 导入 / 建片单 / 预热的那几行，用户点「复制结果」就能发回来。
        if let tail = Self.traceTail(), !tail.isEmpty {
            out += "\n【留痕（关键步）】\n" + tail + "\n"
        }

        let report: [String: Any] = [
            "version": Self.versionText,
            "device": UIDevice.current.model,
            "ramGB": Int(NVDevice.ram / 1_073_741_824),
            "compact": NVDevice.compact,
            "reason": reason,
            "startedAt": ISO8601DateFormatter().string(from: began),
            "seconds": Int(Date().timeIntervalSince(began)),
            "items": store.items.count,
            "prep": prep.map { ["step": $0.0, "ms": $0.1] },
            "stalls": stalls.map { ["ms": Int($0.ms.rounded()), "at": (($0.at * 10).rounded() / 10), "zone": $0.zone] as [String: Any] },
            "zones": zones,
            "images": ["hits": img.hits,
                       "misses": img.misses,
                       "lastFail": img.lastFail,
                       "kinds": Dictionary(uniqueKeysWithValues: img.kinds.map { ($0.0, $0.1) })],
            "frames": CloudFrameQueue.shared.statsLine,
            "text": out
        ]
        Self.writeJSON(report)
        text = out
        lastRun = Date()
        running = false
        tourDone = true
        NVSelfCheckProbe.shared.stop()
        NSLog("NVSELFCHECK done · %d 秒 · 卡顿 %d 次", Int(Date().timeIntervalSince(began)), stalls.count)
        NVTrace.mark("selfcheck", "跑了 \(Int(Date().timeIntervalSince(began))) 秒 · 卡顿 \(stalls.count) 次")
    }

    // MARK: - 落盘

    static var reportFile: URL? {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        return dir.appendingPathComponent("nv-selfcheck.json")
    }

    private static func writeJSON(_ obj: [String: Any]) {
        guard let url = reportFile,
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted]) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    /// 给一个 await 套上上限：到点就放行，别让自检卡在某一个网络请求上。
    ///
    /// 只用于自检里那些「有最好、没有也能继续」的准备工作（片墙索引之类）。
    static func withTimeout(seconds: Double, _ work: @escaping () async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await work() }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// 跑到一半就先写一份：让「卡住了」也能留下证据。
    private static func writePartial(version: String, began: Date,
                                     zones: [[String: Any]], lines: [String],
                                     stalls: [(ms: Double, at: Double, zone: String)],
                                     items: Int, prep: [(String, Int)]) {
        let slow = stalls.sorted { $0.ms > $1.ms }.prefix(5)
        let stallText = slow.isEmpty ? "暂无超过 300ms 的卡顿"
            : slow.map { String(format: "%.0fms@%.1fs", $0.ms, $0.at) + ($0.zone.isEmpty ? "" : "（\($0.zone)）") }.joined(separator: "、")
        var out = ""
        out += "夜匣自检 · \(version)（进行中）\n"
        out += "触发 · \(dateText(began)) · 已跑 \(Int(Date().timeIntervalSince(began))) 秒\n"
        if !prep.isEmpty {
            out += "\n【准备阶段】" + prep.map { "\($0.0) \($0.1)ms" }.joined(separator: " · ") + "\n"
        }
        out += "\n【主线程卡顿】\(stalls.count) 次 > 300ms\n  \(stallText)\n"
        out += "\n【各专区】\n" + lines.map { "  " + $0 }.joined(separator: "\n") + "\n"
        out += "\n【片库】总 \(items) 条\n"
        out += "\n（这份是跑到一半先落盘的：后面那个区卡住了 / 挂了，数据只到这里）\n"
        let report: [String: Any] = [
            "version": version,
            "partial": true,
            "startedAt": ISO8601DateFormatter().string(from: began),
            "seconds": Int(Date().timeIntervalSince(began)),
            "items": items,
            "prep": prep.map { ["step": $0.0, "ms": $0.1] },
            "stalls": stalls.map { ["ms": Int($0.ms.rounded()), "at": (($0.at * 10).rounded() / 10), "zone": $0.zone] as [String: Any] },
            "zones": zones,
            "text": out
        ]
        writeJSON(report)
    }

    static var versionText: String {
        let info = Bundle.main.infoDictionary
        let v = info?["CFBundleShortVersionString"] as? String ?? "?"
        let b = info?["CFBundleVersion"] as? String ?? "?"
        return "\(v)(\(b))"
    }

    private static func dateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f.string(from: d)
    }

    /// 留痕里「跟卡顿有关」的最后几十行：建片单、预热、导入、卡顿打点都带 ms。
    private static func traceTail(limit: Int = 24) -> String? {
        guard let url = NVTrace.fileURL,
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let keys = ["ms", "import", "rebuild", "warm", "stall", "launch", "feed", "seed"]
        let picked = text.split(separator: "\n")
            .map(String.init)
            .filter { line in keys.contains { line.lowercased().contains($0) } }
        guard !picked.isEmpty else { return nil }
        return picked.suffix(limit).map { "  " + $0 }.joined(separator: "\n")
    }
}


/// 主线程卡顿探针。
///
/// 一个 100ms 的定时器挂在主 runloop 的 common 模式上（滚动时也走）。
/// 它本来就该 100ms 一次，晚到多少就是主线程被占住多久 —— 超过 300ms 记一笔。
/// 单独一个类、不挂 MainActor：定时器闭包里只碰自己的字段，不碰任何 UI 状态。
final class NVStallWatcher {
    static let shared = NVStallWatcher()

    private(set) var stalls: [(ms: Double, at: Double, zone: String)] = []
    /// 自检正在量哪个区：卡顿记下来时带上它，报告里才分得清是谁按住的
    var currentZone: String = ""
    private var timer: Timer?
    private var lastTick: CFAbsoluteTime = 0
    private var startedAt: CFAbsoluteTime = 0

    func start() {
        timer?.invalidate()
        stalls.removeAll()
        startedAt = CFAbsoluteTimeGetCurrent()
        lastTick = startedAt
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            let late = (now - self.lastTick - 0.1) * 1000
            if late > 300 {
                self.stalls.append((late, now - self.startedAt, self.currentZone))
            }
            self.lastTick = now
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}


#if targetEnvironment(simulator)
extension AppStore {
    /// 只给模拟器自检用：把包里那份真实 115 片单灌进 115 库，再走**真实**那条
    /// 「扫盘 → 打标 → 归类 → 去重」的路建成主片单。
    ///
    /// 上一轮这里是直接拼 `[VideoItem]`、标签手写，等于绕过了全部真逻辑：
    /// 专区数、封面命中、番号全都不代表用户装上的样子。现在改成写 115 节点。
    func nvInjectSampleLibrary() {
        // 两个都可能被别处冲掉：模拟器里没有 115 登录，后台有一次重建把 sources
        // 收成空，就会把片单落成 0 条（371 报告里「总 0」就是这么来的）。
        // 这里按「源」和「结果」各查一遍，缺哪个补哪个。
        if CloudLibrary.shared.nodes.isEmpty { CloudLibrary.shared.nvSeedFromBundle() }
        guard items.isEmpty else { return }
        items = CloudLibrary.shared.videoItems
        NVTrace.mark("selfcheck-sample", "灌了 \(items.count) 条")

        // 真机上这份「认厂牌 / 判 4K / 算去重键」的重活是在 mergeAll（后台）预热的，
        // 自检这里也照同一个节奏在后台跑一遍，否则量出来的切区耗时会把
        // 后台本来该干的活算到主线程头上，越量越难看。
        let snapshot = items
        DispatchQueue.global(qos: .userInitiated).async { VideoItem.warmFacts(snapshot) }
    }
}
#endif


/// 分段计时：只给自检看，平时一行都不打印。
/// 富余的地方在于它能把「切一个区 1.5 秒」拆成「筛 200ms / 排序 300ms / 去重 900ms」，
/// 不用再猜是哪一步贵。
enum NVPerf {
    private static let lock = NSLock()
    private static var acc: [String: Double] = [:]
    private static var cnt: [String: Int] = [:]

    static func add(_ k: String, _ ms: Double) {
        lock.lock()
        acc[k, default: 0] += ms
        cnt[k, default: 0] += 1
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        acc.removeAll()
        cnt.removeAll()
        lock.unlock()
    }

    static var line: String {
        lock.lock()
        defer { lock.unlock() }
        let top = acc.sorted { $0.value > $1.value }.prefix(6)
        if top.isEmpty { return "" }
        return top.map { "\($0.key) \(Int($0.value.rounded()))ms×\(cnt[$0.key] ?? 0)" }
                  .joined(separator: " · ")
    }
}
