import Foundation

/// missav 的访问节奏管控。
///
/// missav 整站挂在 Cloudflare 后面，被判定成机器就是直接挑战页或者 403，
/// 所以这里做三件事：
/// 1. 所有页面加载串行排队，中间夹随机间隔——看着像人在慢慢点；
/// 2. 每日配额封顶，不让人一晚上把站点翻个底朝天；
/// 3. 一旦撞上挑战页/拦截，按 1 分半 → 5 分 → 15 分 → 30 分 → 1 小时退避，
///    撞墙次数存本地，重启 App 也不会立刻回头再撞。
actor MissAVGuard {

    static let shared = MissAVGuard()

    enum Kind: String {
        /// 普通页面（首页、登录页、片源页）
        case page
        /// 登录动作，次数更少
        case login
        /// 抓播放地址
        case probe
        /// 无码破解列表的实时更新（轻量、频繁，单独算配额）
        case feed

        var counterKey: String {
            switch self {
            case .page:  return "page"
            case .login: return "login"
            case .probe: return "probe"
            case .feed:  return "feed"
            }
        }

        /// 两次请求之间的随机间隔（秒）
        var interval: ClosedRange<Double> {
            switch self {
            case .page:  return 1.2...2.6
            case .login: return 0.8...1.6
            case .probe: return 0.9...1.8
            case .feed:  return 0.6...1.4
            }
        }

        /// 每天最多几次
        var dailyLimit: Int {
            switch self {
            case .page:  return 240
            case .login: return 8
            case .probe: return 300
            // 3 分钟一轮 ≈ 一天最多 288 次，留点余量
            case .feed:  return 420
            }
        }

        var label: String {
            switch self {
            case .page:  return "页面"
            case .login: return "登录"
            case .probe:  return "抓流"
            case .feed:   return "更新"
            }
        }
    }

    // MARK: - 键

    private static let coolKey = "nv.msv.guard.coolUntil"
    private static let hitKey = "nv.msv.guard.hits"
    private static let hitAtKey = "nv.msv.guard.lastHitAt"
    private static let dayKey = "nv.msv.guard.day"
    private static let countPrefix = "nv.msv.guard.count."
    private static let lastAtKey = "nv.msv.guard.lastAt"

    private static let coolSteps: [Double] = [90, 300, 900, 1800, 3600]

    // MARK: - 排队

    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var busy = false

    private func lock() async {
        if busy {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                waiters.append(c)
            }
        }
        busy = true
    }

    private func unlock() {
        if waiters.isEmpty {
            busy = false
        } else {
            let c = waiters.removeFirst()
            c.resume()
        }
    }

    // MARK: - 对外

    /// 发请求前先来这里领许可：排队、等间隔、看配额和冷却
    func permit(_ kind: Kind) async throws {
        await lock()
        defer { unlock() }

        rollDayIfNeeded()

        if let until = coolUntil(), until > Date() {
            let left = Int(until.timeIntervalSinceNow.rounded(.up))
            throw MissAVGuardError.cooling(left)
        }

        let used = todayCount(kind)
        if used >= kind.dailyLimit {
            throw MissAVGuardError.quota(kind)
        }

        // 和上一次请求之间夹一段随机间隔
        let last = UserDefaults.standard.double(forKey: Self.lastAtKey)
        if last > 0 {
            let elapsed = Date().timeIntervalSince1970 - last
            let want = Double.random(in: kind.interval)
            let need = want - elapsed
            if need > 0 {
                try? await Task.sleep(nanoseconds: UInt64(need * 1_000_000_000))
            }
        }

        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.lastAtKey)
        setTodayCount(kind, used + 1)
    }

    /// 一切正常：撞墙计数慢慢退回去
    func noteOK() {
        let hits = UserDefaults.standard.integer(forKey: Self.hitKey)
        guard hits > 0 else { return }
        let last = UserDefaults.standard.double(forKey: Self.hitAtKey)
        // 半小时没再撞，就把计数降一档
        if last > 0, Date().timeIntervalSince1970 - last > 1800 {
            UserDefaults.standard.set(max(0, hits - 1), forKey: Self.hitKey)
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.hitAtKey)
        }
    }

    /// 撞墙了：人机挑战 / 403 / 429 都算
    func noteBlocked() {
        let hits = UserDefaults.standard.integer(forKey: Self.hitKey) + 1
        UserDefaults.standard.set(hits, forKey: Self.hitKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.hitAtKey)
        let step = Self.coolSteps[min(hits - 1, Self.coolSteps.count - 1)]
        let until = Date().addingTimeInterval(step)
        UserDefaults.standard.set(until.timeIntervalSince1970, forKey: Self.coolKey)
    }

    /// 手动放行（用户在设置里点「马上重试」）
    func clearCooldown() {
        UserDefaults.standard.removeObject(forKey: Self.coolKey)
        UserDefaults.standard.set(0, forKey: Self.hitKey)
    }

    // MARK: - 持久化

    private func coolUntil() -> Date? {
        let t = UserDefaults.standard.double(forKey: Self.coolKey)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    private func rollDayIfNeeded() {
        let today = Self.todayStamp()
        let saved = UserDefaults.standard.string(forKey: Self.dayKey) ?? ""
        if saved != today {
            UserDefaults.standard.set(today, forKey: Self.dayKey)
            for k in [Kind.page, .login, .probe, .feed] {
                UserDefaults.standard.removeObject(forKey: Self.countPrefix + k.counterKey)
            }
        }
    }

    private func todayCount(_ kind: Kind) -> Int {
        UserDefaults.standard.integer(forKey: Self.countPrefix + kind.counterKey)
    }

    private func setTodayCount(_ kind: Kind, _ n: Int) {
        UserDefaults.standard.set(n, forKey: Self.countPrefix + kind.counterKey)
    }

    private static func todayStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    // MARK: - 给界面看的状态（非隔离读取，随时能问）

    static var cooldownRemaining: Int {
        let t = UserDefaults.standard.double(forKey: coolKey)
        guard t > 0 else { return 0 }
        return max(0, Int(Date(timeIntervalSince1970: t).timeIntervalSinceNow.rounded(.up)))
    }

    static var isCoolingDown: Bool { cooldownRemaining > 0 }

    static var todayPageCount: Int {
        UserDefaults.standard.integer(forKey: countPrefix + Kind.page.counterKey)
    }

    static var statusText: String {
        if cooldownRemaining > 0 {
            let m = (cooldownRemaining + 59) / 60
            return "撞到人机校验，歇 \(m) 分钟（还剩 \(cooldownRemaining) 秒）"
        }
        return "正常 · 今天已请求页面 \(todayPageCount)/\(Kind.page.dailyLimit) 次"
    }

    static func resetNow() {
        UserDefaults.standard.removeObject(forKey: coolKey)
        UserDefaults.standard.set(0, forKey: hitKey)
    }
}

enum MissAVGuardError: LocalizedError {
    case cooling(Int)
    case quota(MissAVGuard.Kind)

    var errorDescription: String? {
        switch self {
        case .cooling(let s):
            let m = (s + 59) / 60
            return "missav 这边在歇着，还有 \(m) 分钟（防封保护，别硬冲）"
        case .quota(let k):
            return "今天 missav 的\(k.label)次数用完了，明天再来（防封保护）"
        }
    }
}
