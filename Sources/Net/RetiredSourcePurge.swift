import Foundation
import WebKit

/// 片源站（JavDB）整个下线之后的一次性清理。
///
/// 那个源在这个 App 里留过这些东西：整个账号池和每个号的 cookie、当前在用的会话、
/// 失败退避的计数、每天拉片单的水位、还有一份写死在包里的账号。
/// 源和代码删掉之后，这些数据不会自己走——它们还在偏好设置的键值里、还在
/// WebKit 的 cookie 仓库里。所以这里做一件事：**每次冷启动扫一遍，见到就抹**。
///
/// 设计上刻意做成幂等的：没有可清的就是空转一次，耗时在毫秒级（键不到二十个），
/// 也不会碰到 115 / missav / 字幕站的任何数据——匹配规则全部限定在那个源的名字上。
enum RetiredSourcePurge {

    /// 旧版遗留的键前缀。整个前缀底下的都归它，包括池里每个号的 cookie 键。
    private static let keyPrefixes = [
        "nv.jdb.",     // 账号池 / 会话 / 防护计数
        "nv.feed.",    // 每天那份片单缓存和水位
        "nv.javdb."    // 更早的写法，留在老设备上的
    ]

    /// 键里带这些词的也一起清（防的是当年随手起的键名）
    private static let keyWords = ["javdb", "jdb"]

    /// 账号防护快照与事件日志：里面按站名分了档，要把那一档摘掉而不是全清
    private static let statesKey = "nv.shield.states"
    private static let eventsKey = "nv.shield.events"
    private static let retiredSiteTags = ["javdb", "jdb"]

    // MARK: - 入口

    /// 冷启动时调一次。
    ///
    /// 4.339/389：**WebKit 那一半绝对不能在后台线程碰。**
    ///
    /// 387 为了不卡主线程，把整个 run() 丢进了 `DispatchQueue.global()`。
    /// 结果它在后台线程里第一次调 `WKWebsiteDataStore.allWebsiteDataTypes()`，
    /// 触发 WebKit2 的 `runInitializationCode`（`__call_once` + 主线程断言）——
    /// 直接 SIGTRAP，进程当场没。用户的感受就是「点开、界面刚出来、回桌面」。
    ///
    /// 386/387/388 那几次真机闪退的栈里写得很清楚：
    ///   _sigtramp → runInitializationCode → __call_once → InitializeWebKit2
    ///   → +[WKWebsiteDataStore defaultDataStore] → RetiredSourcePurge.run
    ///
    /// 现在拆成两段：UserDefaults 那点活后台随便跑；cookie + WebKit 一律回到主线程，
    /// 而且延后 6 秒、整台设备只跑一次（清完就没必要再来）。
    static func run() {
        let d = UserDefaults.standard
        var removed = 0

        for key in d.dictionaryRepresentation().keys where isRetiredKey(key) {
            d.removeObject(forKey: key)
            removed += 1
        }

        removed += stripShieldStates()
        removed += stripShieldEvents()

        if removed > 0 { d.synchronize() }

        // 下面这一半必须在主线程，而且不能跟启动抢
        let onceKey = "nv.retired.purge.v2"
        guard !d.bool(forKey: onceKey) else { return }
        d.set(true, forKey: onceKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            cleanCookiesAndWebKit()
        }
    }

    /// 主线程执行：公共 cookie 仓 + WebKit 那份（站内会话 / localStorage / 索引库）。
    private static func cleanCookiesAndWebKit() {
        var removed = 0
        for c in HTTPCookieStorage.shared.cookies ?? [] where isRetiredHost(c.domain) {
            HTTPCookieStorage.shared.deleteCookie(c)
            removed += 1
        }
        purgeWebKit()
        if removed > 0 { NVTrace.note("retired-purge · 清了 \(removed) 条旧站 cookie") }
    }

    // MARK: - 判定

    private static func isRetiredKey(_ key: String) -> Bool {
        let k = key.lowercased()
        if keyPrefixes.contains(where: { k.hasPrefix($0) }) { return true }
        return keyWords.contains { k.contains($0) }
    }

    private static func isRetiredHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return keyWords.contains { h.contains($0) }
    }

    private static func isRetiredTag(_ tag: String) -> Bool {
        let t = tag.lowercased()
        return retiredSiteTags.contains { t == $0 || t.contains($0) }
    }

    // MARK: - 账号防护里的两档

    /// 快照是 [站名: 状态] 的 JSON，只摘掉那一档，115 和 missav 的状态照旧。
    private static func stripShieldStates() -> Int {
        let d = UserDefaults.standard
        guard let data = d.data(forKey: statesKey),
              var map = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return 0 }
        let hits = map.keys.filter { isRetiredTag($0) }
        guard !hits.isEmpty else { return 0 }
        for k in hits { map.removeValue(forKey: k) }
        if let out = try? JSONSerialization.data(withJSONObject: map) {
            d.set(out, forKey: statesKey)
        }
        return hits.count
    }

    /// 事件日志同理：把「哪个号、为什么被挡」这类留痕里属于它的那几条剔掉。
    private static func stripShieldEvents() -> Int {
        let d = UserDefaults.standard
        guard let data = d.data(forKey: eventsKey),
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return 0 }
        let kept = list.filter { item in
            guard let site = item["site"] as? String else { return true }
            return !isRetiredTag(site)
        }
        guard kept.count != list.count else { return 0 }
        if let out = try? JSONSerialization.data(withJSONObject: kept) {
            d.set(out, forKey: eventsKey)
        }
        return list.count - kept.count
    }

    // MARK: - WebKit

    private static func purgeWebKit() {
        // 自保：不管谁调、在哪个线程调，这一句之前必须先回到主线程。
        // 后台线程第一次拉 WebKit2 = SIGTRAP（386-388 那几次闪退都是它）。
        guard Thread.isMainThread else {
            DispatchQueue.main.async { purgeWebKit() }
            return
        }
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        for store in [WKWebsiteDataStore.default(), WKWebsiteDataStore.nonPersistent()] {
            store.fetchDataRecords(ofTypes: types) { records in
                let hits = records.filter { isRetiredHost($0.displayName) }
                guard !hits.isEmpty else { return }
                store.removeData(ofTypes: types, for: hits) {}
            }
        }
    }
}
