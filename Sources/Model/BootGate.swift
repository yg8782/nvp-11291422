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
    /// 壳这一层画出来了（第一次画面更新）
    private var released = false
    /// 真界面挂上了（RootView.onAppear）—— 真正放行重活的那一刻
    private var uiUp = false
    private var uiUpAt: Date?
    /// 重活放行过了（放行只放一次）
    private var flushed = false
    private var deferred: [() -> Void] = []
    /// 4.339/389：安全模式期间把队列**扣住**，不放行。
    ///
    /// 388 的毛病：安全模式下各处直接 return，队列里一件都没有 —— 结果用户点
    /// 「进正常界面」之后，主界面挂上了，片单却永远不会加载（因为压根没人排过队）。
    /// 现在改成「照常排队、只是不放」，用户点一下进正常界面，队列原样放出去。
    private var holding = false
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
    /// 4.339/389：上一次「强制安全首屏」是哪个构建号
    private let forcedKey = "nv.boot.forcedBuild.v1"

    private init() {
        let d = UserDefaults.standard
        let attempts = d.integer(forKey: attemptKey)
        let cleaned = d.bool(forKey: cleanKey)
        var sm = (attempts >= 1 && !cleaned)

        // 4.339/389：**每个新版本第一次打开，强制先给安全首屏。**
        //
        // 383→388 连着几版都是「装上就打不开」，你每装一次其实是在赌。
        // 这一版把这个赌局去掉：新版本第一次打开一定是一个极简页面
        // （只画字，一个单例都不建），上面直接写着上一轮停在哪、日志去哪拿；
        // 要进正常界面自己点那颗按钮。
        // 就算正常界面还是崩，下次打开还是回到这个页面 —— 永远进得来、永远拿得到现场。
        let cur = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? ""
        let forced = d.string(forKey: forcedKey) ?? ""
        // 云端模拟器自检每次都是全新容器，如果这里也强制，自检会永远停在安全首屏 ——
        // 那就一个区都切不到、和「没测」没区别。所以只让真机走这条路，
        // 模拟器照旧直接测正常界面（真机那条路由我这边装机验证）。
        #if targetEnvironment(simulator)
        let forceSafeBoot = false
        #else
        let forceSafeBoot = true
        #endif
        if forceSafeBoot, !cur.isEmpty, cur != forced {
            d.set(cur, forKey: forcedKey)
            sm = true
        }

        safeMode = sm
        // 4.339/389：安全模式这一轮把重活队列扣住（不是不排，是不放）
        holding = sm
        d.set(attempts + 1, forKey: attemptKey)
        d.set(false, forKey: cleanKey)
    }

    /// App 正常退到后台 / 正常收尾：这一轮算活下来了，下次按正常启动。
    ///
    /// 4.337/387：**必须真界面挂上、而且活了 3 秒以上才算。**
    /// 386 之前这个判断只看「退到后台」这一笔：真机卡在启动壳上时，用户按一下 Home
    /// 就被判成「这轮很好」，熔断计数清成 0 —— 于是每装一版都从正常模式起、
    /// 每次都卡住，安全模式永远进不去，日志也永远导不出来。
    func markClean() {
        lock.lock()
        let up = uiUp
        let at = uiUpAt
        lock.unlock()
        let lived = at.map { Date().timeIntervalSince($0) } ?? 0
        guard up, lived >= 3 else {
            NVTrace.mark("boot-clean-skipped",
                         up ? "界面起来才 \(Int(lived))s，不算活下来" : "真界面从没挂上过")
            return
        }
        let d = UserDefaults.standard
        d.set(true, forKey: cleanKey)
        d.set(true, forKey: okKey)
        d.set(0, forKey: attemptKey)
    }

    /// 「重活放行了吗」。
    ///
    /// 4.337/387：判据从「首帧画出来了」改成「**真界面挂上了**」。
    /// 386 真机上卡在启动壳上一动不动，根子就在这里：首帧只是那层壳，
    /// 壳一出现就把片墙那条重活放了出去（主库一万多条建索引），
    /// 它和「壳 → 真界面」那一次挂载抢主线程，抢输了就永远停在「正在打开…」。
    var isReleased: Bool {
        lock.lock(); defer { lock.unlock() }
        return flushed
    }

    /// 壳这一层画出来了（BootShellView.onAppear / 根部 task 调）。
    ///
    /// **不在这里放行重活。** 只记一笔时间、写个留痕，真正的放行点在 markUIUp()；
    /// 另外挂一条 6 秒兜底：真界面那一帧万一没等到，也不能让数据永远不加载。
    func release() {
        lock.lock()
        if released { lock.unlock(); return }
        released = true
        lock.unlock()

        let d = UserDefaults.standard
        d.set(true, forKey: okKey)
        // 这里**不能**清 attemptKey：首帧到了不等于「这轮活下来了」，
        // 用户这几轮全是首帧之后才崩的。计数只在 markClean() 里清。
        let ms = Int(Date().timeIntervalSince(startedAt) * 1000)
        NVTrace.mark("boot-first-frame",
                     "\(safeMode ? "安全模式" : "正常") · 起来 \(ms)ms · 占 \(NVTrace.footprintMB())M")

        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            self?.flushIfNeeded(reason: "6 秒兜底（界面没报出现）")
        }
    }

    /// 真界面挂上了（RootView.onAppear）。**这是放行重活的唯一正常入口。**
    func markUIUp() {
        lock.lock()
        if uiUp { lock.unlock(); return }
        uiUp = true
        uiUpAt = Date()
        let spent = Int(Date().timeIntervalSince(startedAt) * 1000)
        lock.unlock()
        NVTrace.mark("boot-ui-up", "真界面挂上 · 起来 \(spent)ms")
        // 4.338/388：挂上之后先让这一帧真提交出去（0.9 秒），再放重活。
        // 386 是「挂上就放」，等于跟卡片墙首帧挤同一帧；真机上主线程一被按住，
        // 连外壳都换不过来，看上去就是永久停在启动画面。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [weak self] in
            self?.flushIfNeeded(reason: "界面已挂上 +0.9s")
        }
    }

    /// 把排队的重活放出去。每件之间隔 80ms，不挤在同一个主线程时间片里。
    private func flushIfNeeded(reason: String) {
        lock.lock()
        if flushed { lock.unlock(); return }
        // 4.339/389：安全模式扣着不放。队列原样留着，用户点「进正常界面」时一起放。
        if holding { lock.unlock(); return }
        guard released else { lock.unlock(); return }
        flushed = true
        if uiUpAt == nil { uiUpAt = Date() }
        let list = deferred
        deferred.removeAll()
        lock.unlock()

        NVTrace.mark("boot-gate-flush", "\(reason) · \(list.count) 件")
        // 第一件再等 0.4 秒：真界面刚挂上，先让它至少提交出一帧、把「正在打开…」换掉，
        // 再往上压 14416 条合并那种整库批活。以前是零延迟，等于挂载和批活挤在同一帧。
        for (i, f) in list.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5 + Double(i) * 0.2) { f() }
        }
    }

    /// 重活排队：等真界面挂上再跑。
    ///
    /// 已经放行了的，也**排到主队列下一拍**再执行 —— 不在调用者栈里直接回调，
    /// 免得某个单例在自己的 init 里调它、又回调到自己身上（`shared` 还没赋值）。
    func afterFirstFrame(_ f: @escaping () -> Void) {
        lock.lock()
        if !flushed {
            deferred.append(f)
            lock.unlock()
            return
        }
        lock.unlock()
        DispatchQueue.main.async { f() }
    }

    /// 用户点「尝试正常启动」：把熔断计数清掉，下次按正常启动
    func leaveSafeMode() {
        lock.lock()
        safeMode = false
        holding = false          // 4.339/389：扣住的队列准备放
        lock.unlock()
        let d = UserDefaults.standard
        d.set(0, forKey: attemptKey)
        // 用户明确要求恢复正常启动：下次别再一进来就安全模式
        d.set(true, forKey: cleanKey)
        d.set(false, forKey: okKey)
        // 4.339/389：安全模式期间各处「照常排队、只是不放」，所以队列里是有东西的。
        // 用户点了进正常界面，这里给真界面一点时间挂上（它挂上时会自己再放一次），
        // 2 秒还没放出去就兜底放 —— 总比永远不放强。
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            self?.flushIfNeeded(reason: "用户点了进正常界面 · 兜底")
        }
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
