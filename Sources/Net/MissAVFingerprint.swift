import Foundation

/// missav 这边的设备指纹。
///
/// 目的不是骗谁，而是别让站点觉得「这一堆请求全是同一个固定脚本发的」：
/// 每次启动抽一套同类型的 iPad Safari 身份（版本、语言、时区各不相同但都合理），
/// 一次启动内保持不变——同一秒里换身份比不换更容易被认出来。
///
/// 播放内核的 UA 单独一份：mpv 用逗号切请求头，UA 里绝不能带逗号。
enum MissAVFingerprint {

    struct Profile {
        let ua: String
        let mpvUA: String
        let lang: String
        let acceptLanguage: String
        let timeZone: String
        let screen: String
    }

    private static let profiles: [Profile] = [
        Profile(
            ua: "Mozilla/5.0 (iPad; CPU OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1",
            mpvUA: "Mozilla/5.0 (iPad; CPU OS 16_6 like Mac OS X) AppleWebKit/605.1.15 Version/16.6 Mobile/15E148 Safari/604.1",
            lang: "zh-CN",
            acceptLanguage: "zh-CN,zh-Hans;q=0.9,en;q=0.8",
            timeZone: "Asia/Shanghai",
            screen: "1024x1366x2"
        ),
        Profile(
            ua: "Mozilla/5.0 (iPad; CPU OS 17_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.1 Mobile/15E148 Safari/604.1",
            mpvUA: "Mozilla/5.0 (iPad; CPU OS 17_1 like Mac OS X) AppleWebKit/605.1.15 Version/17.1 Mobile/15E148 Safari/604.1",
            lang: "zh-CN",
            acceptLanguage: "zh-CN,zh-Hans;q=0.9",
            timeZone: "Asia/Shanghai",
            screen: "834x1194x2"
        ),
        Profile(
            ua: "Mozilla/5.0 (iPad; CPU OS 16_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1",
            mpvUA: "Mozilla/5.0 (iPad; CPU OS 16_7 like Mac OS X) AppleWebKit/605.1.15 Version/16.6 Mobile/15E148 Safari/604.1",
            lang: "zh-TW",
            acceptLanguage: "zh-TW,zh-Hant;q=0.9,en;q=0.7",
            timeZone: "Asia/Taipei",
            screen: "1024x1366x2"
        ),
        Profile(
            ua: "Mozilla/5.0 (iPad; CPU OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1",
            mpvUA: "Mozilla/5.0 (iPad; CPU OS 17_4 like Mac OS X) AppleWebKit/605.1.15 Version/17.4 Mobile/15E148 Safari/604.1",
            lang: "ja-JP",
            acceptLanguage: "ja-JP,ja;q=0.9,en;q=0.6",
            timeZone: "Asia/Tokyo",
            screen: "820x1180x2"
        ),
        Profile(
            ua: "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.5 Mobile/15E148 Safari/604.1",
            mpvUA: "Mozilla/5.0 (iPad; CPU OS 16_5 like Mac OS X) AppleWebKit/605.1.15 Version/16.5 Mobile/15E148 Safari/604.1",
            lang: "zh-CN",
            acceptLanguage: "zh-CN,zh;q=0.9,en-US;q=0.7",
            timeZone: "Asia/Hong_Kong",
            screen: "1024x1366x2"
        )
    ]

    private static var cached: Profile = profiles[0]

    static var current: Profile {
        if !seeded {
            seeded = true
            if let saved = UserDefaults.standard.string(forKey: "nv.msv.fp.ua"),
               let hit = profiles.first(where: { $0.ua == saved }) {
                cached = hit
            } else {
                cached = profiles.randomElement() ?? profiles[0]
                UserDefaults.standard.set(cached.ua, forKey: "nv.msv.fp.ua")
            }
        }
        return cached
    }

    private static var seeded = false

    /// 想换一套身份时调它（一般别频繁换）
    static func rotate() {
        cached = profiles.randomElement() ?? profiles[0]
        seeded = true
        UserDefaults.standard.set(cached.ua, forKey: "nv.msv.fp.ua")
    }

    static var ua: String { current.ua }
    static var mpvUA: String { current.mpvUA }
    static var acceptLanguage: String { current.acceptLanguage }

    /// 给 WKWebView 注入的小脚本：语言、平台、屏幕尺寸一路对上
    static var injectionSource: String {
        let lang = current.lang
        let parts = current.screen.split(separator: "x").map(String.init)
        let w = parts.count > 0 ? parts[0] : "1024"
        let h = parts.count > 1 ? parts[1] : "1366"
        let scale = parts.count > 2 ? parts[2] : "2"
        return """
        (function(){
          try {
            Object.defineProperty(navigator, 'language', { get: function(){ return '\(lang)'; } });
            Object.defineProperty(navigator, 'languages', { get: function(){ return ['\(lang)', 'en']; } });
            Object.defineProperty(navigator, 'platform', { get: function(){ return 'iPad'; } });
            Object.defineProperty(navigator, 'maxTouchPoints', { get: function(){ return 5; } });
            try {
              Object.defineProperty(screen, 'width', { get: function(){ return \(w); } });
              Object.defineProperty(screen, 'height', { get: function(){ return \(h); } });
              Object.defineProperty(window, 'devicePixelRatio', { get: function(){ return \(scale); } });
            } catch (e) {}
          } catch (e) {}
        })();
        """
    }
}
