import Foundation
import SwiftUI

/// 启动闸门（4.335.0 / 384）
///
/// 真机上「打开就闪退」的真面目：不是某一处越界，而是**首帧那一下**被塞了太多活
/// —— 片墙三千多条建卡、主库一千多条逐条对官网、官图换代、封面解码、115 登录态读盘……
/// iOS 给首个场景更新的预算是 10 秒，超了就直接把进程收掉：用户看到的就是
/// 「点开闪一下就回桌面」，而且往往连崩溃报告都只写「场景更新超时」。
///
/// 所以从这里开始立一条硬规矩：**首帧之前，除了画界面什么都不许干。**
/// 所有子系统（片墙 / 主库合并 / 官网总账 / 115 登录 / 封面）都排进 `afterFirstFrame`，
/// 等第一帧真画出来了再依次放行。
///
/// 另外自带一个熔断：上一轮没走到首帧（也就是上次死在启动路上），
/// 这一轮按安全模式起 —— 只画界面和锁屏，一个数据源都不碰，
/// 让用户至少能进设置、把诊断日志导出来。点提示条上那颗按钮再恢复。
final class BootGate {
    static let shared = BootGate()

    private let lock = NSLock()
    private var released = false
    private var deferred: [() -> Void] = []
    private let startedAt = Date()

    /// 安全模式：上一轮连着两次没走到首帧
    private(set) var safeMode = false

    private let attemptKey = "nv.boot.attempt.v1"
    private let okKey = "nv.boot.reachedFrame.v1"
    /// 上一轮有没有**好好收尾**（正常退到后台 / 正常结束）。
    ///
    /// 4.336/386：这是熔断的新判据，替换掉「有没有走到首帧」。
    /// 为什么必须换：用户 383/384 这几轮都是「界面出来了、片单也落地了、然后才崩」——
    /// 首帧早就到了，旧判据就认为这轮是好的，于是熔断永远不触发，
    /// 崩一轮、装一轮、再崩一轮，永远进不了安全模式，也永远导不出日志。
    /// 现在只要上一轮没正常收尾（崩溃 / 被看门狗收掉 / 被杀都算），
    /// 这一轮直接安全模式：先保证 App 进得来，能进设置导日志。
    private let cleanKey = "nv.boot.cleaned.v1"

    private init() {
        let d = UserDefaults.standard
        let attempts = d.integer(forKey: attemptKey)
        let cleaned = d.bool(forKey: cleanKey)
        safeMode = (attempts >= 1 && !cleaned)
        d.set(attempts + 1, forKey: attemptKey)
        d.set(false, forKey: cleanKey)
    }

    /// App 正常退到后台 / 正常收尾：这一轮算活下来了，下次按正常启动。
    func markClean() {
        let d = UserDefaults.standard
        d.set(true, forKey: cleanKey)
        d.set(true, forKey: okKey)
        d.set(0, forKey: attemptKey)
    }

    var isReleased: Bool {
        lock.lock(); defer { lock.unlock() }
        return released
    }

    /// 首帧画出来了（界面层的 onAppear 调）。只放行一次。
    func release() {
        lock.lock()
        if released { lock.unlock(); return }
        released = true
        let list = deferred
        deferred.removeAll()
        lock.unlock()

        let d = UserDefaults.standard
        d.set(true, forKey: okKey)
        // 4.336/386：这里**不能**清 attemptKey。
        // 首帧到了不等于「这轮活下来了」—— 用户这几轮全是首帧之后才崩的。
        // 计数只在 markClean()（正常退到后台 / 正常收尾）里清。
        let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
        NVTrace.mark("boot-first-frame",
                     "\(safeMode ? "安全模式" : "正常") · 起来 \(ms)ms · 占 \(NVTrace.footprintMB())M")
        for f in list { f() }
    }

    /// 首帧之后再跑。
    ///
    /// 已经放行了的，也**排到主队列下一拍**再执行 —— 不在调用者栈里直接回调，
    /// 免得某个单例在自己的 init 里调它、又回调到自己身上（`shared` 还没赋值）。
    func afterFirstFrame(_ f: @escaping () -> Void) {
        lock.lock()
        if !released {
            deferred.append(f)
            lock.unlock()
            return
        }
        lock.unlock()
        DispatchQueue.main.async { f() }
    }

    /// 用户点「尝试正常启动」：把熔断计数清掉，下次按正常启动
    func leaveSafeMode() {
        safeMode = false
        let d = UserDefaults.standard
        d.set(0, forKey: attemptKey)
        // 用户明确要求恢复正常启动：下次别再一进来就安全模式
        d.set(true, forKey: cleanKey)
        d.set(false, forKey: okKey)
    }
}

/// 安全启动时顶栏那条提示：告诉用户这轮为什么这么素，以及怎么恢复
struct SafeBootBanner: View {
    @State private var hidden = false

    var body: some View {
        if !hidden {
            VStack(spacing: 7) {
                Text("安全启动 · 上次没走到界面")
                    .font(.system(size: 13, weight: .bold))
                Text("这一轮只画界面，片单和片墙一律没加载。\n点下面恢复正常；顺手把「设置 → 启动诊断」里的日志发我。")
                    .font(.system(size: 11))
                    .multilineTextAlignment(.center)
                    .opacity(0.85)
                Button {
                    BootGate.shared.leaveSafeMode()
                    hidden = true
                    ToastHub.shared.show("下次打开就按正常启动")
                } label: {
                    Text("恢复正常启动")
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color.black.opacity(0.18)))
                }
            }
            .foregroundColor(.black)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 16).fill(Theme.gold))
            .padding(.horizontal, 24)
        }
    }
}
