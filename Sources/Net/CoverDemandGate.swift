import Foundation

/// 快滚闸门。
///
/// 问题：手指一快，LazyVGrid 会在一秒内造出几十个格子，每个格子都去要图。
/// 老 iPad（A10X / 4GB）上这一下是三份开销叠在一起——解码、贴图上传、网络并发，
/// 表现就是「越滑越顿，滑过去一片黑，停下半天才一张张冒出来」。
///
/// 为什么不监听滚动视图：iOS 16 没有滚动相位 API，硬做要在每一帧走 preference，
/// 那个代价比收益还大（等于为了省解码，先花掉同样的 CPU）。
/// 这里改成看「取图请求的密度」：格子只有被懒加载创建出来才会要图，
/// 所以短时间内冒出一大把 = 手指正在快滚。判据便宜到可以忽略。
///
/// 行为：判定在快滚时，新的取图先挂起；停下 0.45 秒后放行，卡片接着补图。
/// 图画不会丢——卡片自己的重试逻辑会重新要一次。
final class CoverDemandGate {

    static let shared = CoverDemandGate()

    private let lock = NSLock()
    /// 最近这 window 秒里来要图的次数
    private var stamps: [Double] = []
    /// 最后一次来要图的时间
    private var lastDemand: Double = 0
    /// 这一趟被推迟的卡片数（诊断用，不是装饰）
    private(set) var deferred: Int = 0
    /// 冷启动的头几十张不参与判定：刚打开 App 那一屏本来就要立刻出图，
    /// 那不是「快滚」，别为了防抖反而让首屏多等半秒。
    private var warm: Int = 0
    private let warmLimit = 30

    /// 判定窗口
    private let window: Double = 0.7
    /// 窗口内超过这么多次 = 在快滚
    private let burst: Int = 10
    /// 停手多久算「不滚了」
    private let quiet: Double = 0.45

    private func now() -> Double { Date().timeIntervalSince1970 }

    /// 一张卡片来要图时调一次
    func noteDemand() {
        let t = now()
        lock.lock()
        if warm < warmLimit {
            warm += 1
            lastDemand = t
            lock.unlock()
            return
        }
        lastDemand = t
        stamps.append(t)
        if let cut = stamps.firstIndex(where: { t - $0 <= window }) {
            if cut > 0 { stamps.removeFirst(cut) }
        } else {
            stamps.removeAll()
        }
        lock.unlock()
    }

    /// 现在是不是在快滚
    var bursting: Bool {
        let t = now()
        lock.lock()
        defer { lock.unlock() }
        guard t - lastDemand < quiet else { return false }
        // 顺手把窗口外的清掉，别让它一直长
        if let cut = stamps.firstIndex(where: { t - $0 <= window }) {
            if cut > 0 { stamps.removeFirst(cut) }
        } else {
            stamps.removeAll()
            return false
        }
        return stamps.count >= burst
    }

    /// 快滚时就等着；停下再取图。
    /// 最多等 6 秒——真遇上一直滚个不停的情况，也别把卡片永久挂死。
    func waitForCalm() async {
        guard bursting else { return }
        lock.lock()
        deferred += 1
        lock.unlock()
        var rounds = 0
        while bursting, rounds < 30 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled { return }
            rounds += 1
        }
    }
}
