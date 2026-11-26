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

    private var stalls: [(ms: Double, at: Double)] { NVStallWatcher.shared.stalls }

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
        guard !running else { return }
        running = true
        tourDone = false
        let began = Date()
        startWatch()

        // 每个区进去之后等一下，让界面把这一屏真的画出来（卡顿就是这么抓到的）
        let cats: [VaultCategory] = [.magnet, .jasna, .ltx, .missav,
                                     .kakaSub, .eutvb, .eutvbPack,
                                     .xxxclub, .melissa, .jessi, .sophia,
                                     .ltxLadaPack, .local, .cloud115]
        var zones: [[String: Any]] = []
        var lines: [String] = []

        for (i, cat) in cats.enumerated() {
            if i > 0 { try? await Task.sleep(nanoseconds: 500_000_000) }
            let t0 = CFAbsoluteTimeGetCurrent()
            store.category = cat
            let list = store.visibleList
            let buildMS = (CFAbsoluteTimeGetCurrent() - t0) * 1000

            // 计数面板那一下（「切换」列表里每个区后面那个数字）也量一次
            let c0 = CFAbsoluteTimeGetCurrent()
            let total = store.count(for: cat)
            let countMS = (CFAbsoluteTimeGetCurrent() - c0) * 1000

            var withURL = 0
            var nilURL = 0
            for it in list.prefix(60) {
                if store.coverURL(for: it) != nil { withURL += 1 } else { nilURL += 1 }
            }

            zones.append(["id": cat.rawValue,
                          "title": cat.title,
                          "items": list.count,
                          "known": total,
                          "buildMs": Int(buildMS.rounded()),
                          "countMs": Int(countMS.rounded()),
                          "coverURL": withURL,
                          "coverNil": nilURL])
            lines.append("\(cat.title)：\(list.count) 条 · 列表 \(Int(buildMS.rounded()))ms · 计数 \(Int(countMS.rounded()))ms · 封面地址 \(withURL)/\(withURL + nilURL)")
        }

        try? await Task.sleep(nanoseconds: 400_000_000)
        stopWatch()

        // 汇总
        let img = ImageDiag.shared.summary
        let kinds = img.kinds.prefix(4).map { "\($0.0)×\($0.1)" }.joined(separator: " / ")
        let slow = stalls.sorted { $0.ms > $1.ms }.prefix(5)
        let stallText = slow.isEmpty ? "没有超过 300ms 的卡顿"
            : slow.map { String(format: "%.0fms@%.1fs", $0.ms, $0.at) }.joined(separator: "、")

        var out = ""
        out += "夜匣自检 · \(Self.versionText)\n"
        out += "机型：\(UIDevice.current.model) · 内存 \(NVDevice.ram / 1_073_741_824)GB\(NVDevice.compact ? "（compact 档）" : "")\n"
        out += "触发：\(reason) · \(Self.dateText(began)) · 用了 \(Int(Date().timeIntervalSince(began))) 秒\n"
        out += "\n【主线程卡顿】\(stalls.count) 次 > 300ms\n  \(stallText)\n"
        out += "\n【各专区】\n" + lines.map { "  " + $0 }.joined(separator: "\n") + "\n"
        out += "\n【取图】成功 \(img.hits) · 失败 \(img.misses)\(kinds.isEmpty ? "" : " · \(kinds)")\n"
        out += "  最近一次失败：\(img.lastFail.isEmpty ? "无" : img.lastFail)\n"
        out += "\n【115 截帧】\(CloudFrameQueue.shared.statsLine)\n"
        out += "\n【片库】总 \(store.items.count) 条 · 收藏 \(store.favorites.count) · 看过 \(store.history.count)\n"

        let report: [String: Any] = [
            "version": Self.versionText,
            "device": UIDevice.current.model,
            "ramGB": Int(NVDevice.ram / 1_073_741_824),
            "compact": NVDevice.compact,
            "reason": reason,
            "startedAt": ISO8601DateFormatter().string(from: began),
            "seconds": Int(Date().timeIntervalSince(began)),
            "items": store.items.count,
            "stalls": stalls.map { ["ms": Int($0.ms.rounded()), "at": (($0.at * 10).rounded() / 10)] as [String: Any] },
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
}


/// 主线程卡顿探针。
///
/// 一个 100ms 的定时器挂在主 runloop 的 common 模式上（滚动时也走）。
/// 它本来就该 100ms 一次，晚到多少就是主线程被占住多久 —— 超过 300ms 记一笔。
/// 单独一个类、不挂 MainActor：定时器闭包里只碰自己的字段，不碰任何 UI 状态。
final class NVStallWatcher {
    static let shared = NVStallWatcher()

    private(set) var stalls: [(ms: Double, at: Double)] = []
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
                self.stalls.append((late, now - self.startedAt))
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
