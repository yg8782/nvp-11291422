import Foundation
import SwiftUI
import CryptoKit
import Security
import LocalAuthentication
import UIKit

/// 防泄露 / 安全性防护
///
/// - 进 App 要验证：数字口令（自己设）或 Touch ID / Face ID
/// - 切到后台立刻盖住画面，系统任务切换器里截不到内容
/// - 录屏 / 投屏时自动打码并提示
/// - 后台待太久回来重新验证
/// - 隐私模式：封面图模糊，防止别人扫一眼就看到是什么片
///
/// 口令这一块按「拿设备的人能离线爆破」来设计的：
/// - 不再有出厂默认口令（以前那句就写死在二进制里，谁都知道 = 等于没锁）；
/// - 不再是一轮 SHA-256 + 固定盐（4 位数字一万种，一秒钟就穷尽）；
///   现在是 PBKDF2-HMAC-SHA256、随机盐、12 万轮，单次校验几十上百毫秒，
///   同样的字典表要慢上几个数量级。
final class VaultSecurity: ObservableObject {

    static let shared = VaultSecurity()

    @Published private(set) var unlocked = false
    /// 切后台 / 录屏时盖住整个界面的遮罩
    @Published private(set) var masking = false
    @Published private(set) var recording = false

    @Published var pinEnabled: Bool {
        didSet { store.set(pinEnabled, forKey: K.pinOn) }
    }
    @Published var bioEnabled: Bool {
        didSet { store.set(bioEnabled, forKey: K.bioOn) }
    }
    @Published var privacyBlur: Bool {
        didSet { store.set(privacyBlur, forKey: K.blur) }
    }
    /// 0 = 切后台就锁；否则多少秒后回来才要重新验证
    @Published var autoLockSeconds: Int {
        didSet { store.set(autoLockSeconds, forKey: K.autoLock) }
    }

    /// 口令只输一次：这台设备解锁过一次就记住，之后重开 App、切出去回来都不再问。
    ///
    /// 之前每次进来都要输，是因为「已解锁」这个状态只在内存里，进程一被杀就没了，
    /// 再加上切后台的默认档是「立即」，所以切出去接个电话回来又是一次。
    /// 现在默认开：解锁成功那一刻把「这台设备是自家人」记进磁盘，之后开机直接进。
    /// 想恢复每次都要输，在设置里关掉这个开关，或者点「立即锁定」。
    @Published var rememberUnlock: Bool {
        didSet { store.set(rememberUnlock, forKey: K.remember) }
    }

    /// 这台设备已经被记成「自己人」了没
    var trustedDevice: Bool { store.bool(forKey: K.trusted) }

    private let store = UserDefaults.standard
    private var lastLeave = Date()
    private var observers: [NSObjectProtocol] = []

    /// 口令的迭代轮数。够慢，又能让解锁停在一秒以内。
    private static let pinRounds = 120_000

    private enum K {
        static let pinHash = "nv.sec.pinhash"
        static let pinOn = "nv.sec.pinon"
        static let bioOn = "nv.sec.bioon"
        static let blur = "nv.sec.blur"
        static let autoLock = "nv.sec.autolock"
        /// 这台设备已经解锁过一次，之后不再问口令
        static let trusted = "nv.sec.trusted"
        /// 用户要不要「口令只输一次」
        static let remember = "nv.sec.remember"
    }

    private init() {
        // 默认就锁：装好第一次打开先让人设一个口令，不再有「出厂口令」这条路
        pinEnabled = store.object(forKey: K.pinOn) as? Bool ?? true
        bioEnabled = store.bool(forKey: K.bioOn)
        privacyBlur = store.bool(forKey: K.blur)
        let a = store.integer(forKey: K.autoLock)
        autoLockSeconds = a
        rememberUnlock = store.object(forKey: K.remember) as? Bool ?? true
        // 设过口令 + 打开「只输一次」+ 这台设备已经解锁过一次 → 直接进，不再拦在锁屏
        if pinEnabled {
            let trusted = store.bool(forKey: K.trusted)
            unlocked = hasPIN && rememberUnlock && trusted
        } else {
            unlocked = Defaults.unlocked
        }
        // 自检模式（只有模拟器构建里才可能带这个参数）：直接进主界面，
        // 不然流水线停在「设一个口令」的锁屏上，什么都测不到。
        #if targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("-nvSelfCheck") { unlocked = true }
        #endif
        startMonitoring()
    }

    // MARK: - 口令

    var hasPIN: Bool {
        (store.string(forKey: K.pinHash) ?? "").count > 0
    }

    /// 还没设过口令：锁屏上要显示「设一个」，而不是「请输入」
    var needsPINSetup: Bool { !hasPIN && pinEnabled }

    /// PBKDF2-HMAC-SHA256（RFC 2898）。CryptoKit 没直接给，这里按标准实现。
    private func pbkdf2(_ code: String, salt: Data, rounds: Int, keyLen: Int = 32) -> Data {
        let pw = SymmetricKey(data: Data(code.utf8))
        let r = max(1, rounds)
        var derived = Data()
        var block: UInt32 = 1
        while derived.count < keyLen {
            var msg = salt
            msg.append(contentsOf: [
                UInt8((block >> 24) & 0xFF), UInt8((block >> 16) & 0xFF),
                UInt8((block >> 8) & 0xFF), UInt8(block & 0xFF)
            ])
            var u = Data(HMAC<SHA256>.authenticationCode(for: msg, using: pw))
            var t = u
            if r > 1 {
                for _ in 2...r {
                    u = Data(HMAC<SHA256>.authenticationCode(for: u, using: pw))
                    for i in 0..<t.count { t[i] ^= u[i] }
                }
            }
            derived.append(t)
            block += 1
        }
        return derived.prefix(keyLen)
    }

    /// 生成一条可存的记录：pbkdf2$轮数$盐$结果
    private func makeStored(_ code: String) -> String {
        var salt = Data(repeating: 0, count: 16)
        salt.withUnsafeMutableBytes { buf in
            if let base = buf.baseAddress {
                _ = SecRandomCopyBytes(kSecRandomDefault, 16, base)
            }
        }
        let key = pbkdf2(code, salt: salt, rounds: Self.pinRounds)
        return "pbkdf2$\(Self.pinRounds)$\(salt.base64EncodedString())$\(key.base64EncodedString())"
    }

    /// 老格式：SHA-256(口令 + 固定盐)。只用于把老设备上的口令救过来，验过就自动升级。
    private func legacyHash(_ code: String) -> String {
        let d = SHA256.hash(data: Data((code + "nv.vault.salt").utf8))
        return d.map { String(format: "%02x", $0) }.joined()
    }

    /// 定长比较，不因为「前几位对上」就提前返回
    private func sameBytes(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    private func check(_ code: String, stored: String) -> Bool {
        guard !code.isEmpty, !stored.isEmpty else { return false }
        if stored.hasPrefix("pbkdf2$") {
            let f = stored.components(separatedBy: "$")
            guard f.count == 4,
                  let rounds = Int(f[1]), rounds > 0,
                  let salt = Data(base64Encoded: f[2]),
                  let want = Data(base64Encoded: f[3]) else { return false }
            return sameBytes(pbkdf2(code, salt: salt, rounds: rounds), want)
        }
        // 老格式
        return legacyHash(code) == stored
    }

    /// 设置 / 修改口令
    @discardableResult
    func setPIN(_ code: String) -> Bool {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard c.count >= 4 else { return false }
        store.set(makeStored(c), forKey: K.pinHash)
        // 刚设完口令的人就是机主：顺手记成自己人，下次进来不用再输
        if rememberUnlock { store.set(true, forKey: K.trusted) }
        // 这里不动 @Published 的 pinEnabled：这个方法可能跑在后台线程上算哈希，
        // 由调用方回到主线程再打开开关。
        return true
    }

    func clearPIN() {
        store.removeObject(forKey: K.pinHash)
        store.set(false, forKey: K.trusted)
        pinEnabled = false
        bioEnabled = false
        unlocked = true
    }

    /// 只判断对不对，不在这里改解锁状态（要在主线程改）
    func verify(_ code: String) -> Bool {
        let stored = store.string(forKey: K.pinHash) ?? ""
        // 没设过口令就是没设：不再有默认口令可以进
        guard !stored.isEmpty else { return false }
        guard check(code, stored: stored) else { return false }
        // 老格式过了就顺手升级，之后一次比一次慢不了
        if !stored.hasPrefix("pbkdf2$") {
            store.set(makeStored(code), forKey: K.pinHash)
        }
        return true
    }

    func unlock() {
        unlocked = true
        lastLeave = Date()
        // 解锁成功 = 这台设备是自己人，记进磁盘，下次开 App 不用再输
        if pinEnabled, rememberUnlock { store.set(true, forKey: K.trusted) }
    }

    func lockNow() {
        guard pinEnabled else { return }
        unlocked = false
        // 手动锁一次就是「下次还要验」：把记住的那条清掉
        store.set(false, forKey: K.trusted)
    }

    #if targetEnvironment(simulator)
    /// 自检专用：跳过口令锁屏。
    ///
    /// 为什么必须跳过（2026-11-26 查出来的）：云端模拟器第一次装是全新容器，
    /// 一进门就是「先设一个只有你知道的口令」那个锁屏 —— 自检在这个锁屏**后面**跑，
    /// 卡片一张都没渲染。所以那几份报告里的「封面地址 0/60」「115 截帧 0」，
    /// 不是封面取不到，是界面根本没画出来；主线程卡顿也只量到数据层那部分。
    func selfCheckUnlock() {
        pinEnabled = false
        store.set(false, forKey: K.pinOn)
        store.set(true, forKey: K.trusted)
        unlocked = true
        lastLeave = Date()
    }
    #endif

    // MARK: - 生物识别

    var biometricName: String {
        let ctx = LAContext()
        var err: NSError?
        if ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) {
            switch ctx.biometryType {
            case .faceID: return "Face ID"
            case .touchID: return "Touch ID"
            default: return "生物识别"
            }
        }
        return "生物识别"
    }

    var canUseBiometrics: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
    }

    func unlockWithBiometrics(completion: @escaping (Bool) -> Void) {
        let ctx = LAContext()
        ctx.localizedCancelTitle = "用口令"
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            completion(false)
            return
        }
        ctx.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics,
                           localizedReason: "解锁夜匣") { ok, _ in
            DispatchQueue.main.async { [weak self] in
                if ok { self?.unlock() }
                completion(ok)
            }
        }
    }

    // MARK: - 监听前后台 / 录屏 / 截屏

    private func startMonitoring() {
        let c = NotificationCenter.default

        observers.append(c.addObserver(forName: UIApplication.willResignActiveNotification,
                                       object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.lastLeave = Date()
                self.masking = true          // 任务切换器里看到的是这层遮罩
            }
        })

        observers.append(c.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                       object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.masking = false
                // 后台超过设定秒数就重新要验证。
                // 「口令只输一次」开着、这台设备也已经记过 → 切出去回来不再问。
                let remembered = self.rememberUnlock && self.store.bool(forKey: K.trusted)
                if self.pinEnabled, self.unlocked, !remembered {
                    let gap = Date().timeIntervalSince(self.lastLeave)
                    if self.autoLockSeconds == 0 || gap > Double(self.autoLockSeconds) {
                        self.unlocked = false
                    }
                }
                self.refreshRecording()
            }
        })

        observers.append(c.addObserver(forName: UIScreen.capturedDidChangeNotification,
                                       object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshRecording() }
        })

        observers.append(c.addObserver(forName: UIApplication.userDidTakeScreenshotNotification,
                                       object: nil, queue: .main) { _ in
            // 截屏拦不住，但给个提示，让用户自己警惕
            Task { @MainActor in
                ToastHub.shared.show("已截屏 · 存在相册里，注意别外传")
            }
        })

        refreshRecording()
    }

    private func refreshRecording() {
        DispatchQueue.main.async { [weak self] in
            self?.recording = UIScreen.main.isCaptured
        }
    }
}

/// 全局小提示（截屏提醒、解锁提示这类）
final class ToastHub: ObservableObject {
    static let shared = ToastHub()
    @Published var text: String?
    private var work: DispatchWorkItem?

    func show(_ t: String) {
        text = t
        work?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.text = nil }
        work = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: w)
    }
}
