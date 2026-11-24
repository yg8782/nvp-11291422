import Foundation
import Combine

/// 「只留本地」模式。
///
/// 打开之后这个 App 一条联网请求都不发（自动的那些）：
/// 抓片单、搜女优、在线字幕、封面抓图、115 续期、各路探测全停。
/// 本地片、收藏、历史、设置、播放器照常用——飞行模式下也是完整能用的。
///
/// 为什么做成闸门而不是在各个调用点逐个加 if：
/// 客户端里有 30 多处要联网，靠人一个个记得加判断，迟早漏一个——
/// 漏掉的那一个就是「明明开了只留本地，一进主屏还在偷偷拉片单」。
/// 这里在最底下那层（URLSession）拦：谁来都一样，全部当场失败。
///
/// 拦得住的范围：
///   · URLSession.shared 和默认配置的会话 —— 注册进全局表就行
///   · 自己建的会话（封面、图床、中继、115 那几份）—— 建的时候把闸门塞进 protocolClasses
/// 拦不住的范围（也没打算拦）：
///   · 播放内核走自己的网络栈，所以远程片在面板里直接不让起播，不靠闸门兜
///   · WKWebView 里的网页请求（115 登录页那种），只在你自己点开时才发生
enum LocalOnlyGate {

    /// 全局开关。URLProtocol 的 canInit 可能在任意线程被问，
    /// 所以用一把锁护着，不直接读 @Published 那个值。
    private static let lock = NSLock()
    private static var flag = false

    static var enabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return flag
        }
        set {
            lock.lock()
            flag = newValue
            lock.unlock()
        }
    }

    /// 拦下来的请求数（面板上给个实数，不放空话）
    private static var counter = 0
    private static var lastPublish = Date.distantPast

    static var blockedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return counter
    }

    static func noteBlocked() {
        lock.lock()
        counter += 1
        let shouldPublish = Date().timeIntervalSince(lastPublish) > 0.4
        if shouldPublish { lastPublish = Date() }
        lock.unlock()
        guard shouldPublish else { return }
        DispatchQueue.main.async {
            LocalOnlyMode.shared.bumpPublished()
        }
    }

    static func resetCount() {
        lock.lock()
        counter = 0
        lock.unlock()
        DispatchQueue.main.async { LocalOnlyMode.shared.bumpPublished() }
    }

    /// 把闸门塞进一份会话配置。
    /// 自己 new 出来的 ephemeral / default 配置不会自动带全局注册表，必须显式加。
    static func install(into cfg: URLSessionConfiguration) {
        var list = cfg.protocolClasses ?? []
        if list.contains(where: { $0 == LocalOnlyGateProtocol.self }) { return }
        list.insert(LocalOnlyGateProtocol.self, at: 0)
        cfg.protocolClasses = list
    }

    /// App 启动时调一次：让 URLSession.shared 和默认配置的会话也走闸门。
    static func installGlobal() {
        URLProtocol.registerClass(LocalOnlyGateProtocol.self)
    }
}

/// 真正干活的那一层。开关关着的时候 canInit 返回 false，一切照旧，
/// 请求根本不会经过这里，等于零开销。
final class LocalOnlyGateProtocol: URLProtocol {

    override class func canInit(with request: URLRequest) -> Bool {
        LocalOnlyGate.enabled
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        LocalOnlyGate.noteBlocked()
        let err = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorNotConnectedToInternet,
            userInfo: [NSLocalizedDescriptionKey: "只留本地模式：联网请求已停"]
        )
        client?.urlProtocol(self, didFailWithError: err)
    }

    override func stopLoading() {}
}

/// 界面读的那一份状态。
final class LocalOnlyMode: ObservableObject {

    static let shared = LocalOnlyMode()

    private static let prefKey = "nv.localOnly"

    @Published private(set) var enabled: Bool
    /// 这次打开 App 之后拦下多少个请求
    @Published private(set) var blocked: Int = 0

    private init() {
        enabled = UserDefaults.standard.bool(forKey: Self.prefKey)
        LocalOnlyGate.enabled = enabled
        blocked = LocalOnlyGate.blockedCount
        LocalOnlyGate.installGlobal()
    }

    /// 启动时调一下，把存下来的开关状态先灌进闸门（App 里用 init 就够，
    /// 这个方法留着给「冷启动前先建一份」的场合用）。
    static func bootstrap() {
        _ = shared
    }

    func set(_ on: Bool) {
        enabled = on
        LocalOnlyGate.enabled = on
        UserDefaults.standard.set(on, forKey: Self.prefKey)
    }

    func toggle() { set(!enabled) }

    func bumpPublished() {
        blocked = LocalOnlyGate.blockedCount
    }

    func resetCounter() {
        LocalOnlyGate.resetCount()
        blocked = 0
    }
}
