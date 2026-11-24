import Foundation

/// 115 随包登录态 —— 已经从客户端里彻底去掉。
///
/// 为什么去掉：一份「已经过完短信验证的登录态」写在包里，等于把号本身一起发出去了。
/// 谁拿到这个 ipa，解压就能把它取出来当登录态用；客户端上的锁再严也拦不住。
/// 至于「打开就是登录状态」，现在靠的是**本机自己登一次、之后长期续期**：
/// 扫码 / 账号密码 + 短信码过一次，登录态就只存在这台设备的钥匙串和保险箱里，
/// 包里一个字节的凭据也没有。
///
/// 这个类型保留成空壳，只为让老的调用点继续能编过（一律返回「没有可用的随包登录态」），
/// 装上新版后所有分支都会走正常登录流程。
final class Cloud115PresetSession {

    static let shared = Cloud115PresetSession()

    /// 包里不再带登录态，谈不上版本
    static let revision = 0

    let cookie: String? = nil
    let uid: String? = nil

    /// 没有随包登录态，所以永远算「已作废」
    var isDead: Bool { true }

    /// 已经没有任何随包凭据可用了
    var available: Bool { false }

    /// 界面上给人看的那个号（没有就空串）
    var maskedText: String { "" }

    private init() {}

    /// 老调用点：记一次「随包登录态作废」。现在没有随包登录态，什么都不用记。
    func markDead(_ why: String) {}

    /// 老调用点：装上随包登录态并让 115 认一次。包里已经没有了，永远 false。
    @discardableResult
    func adopt(force: Bool = false) async -> Bool { false }
}
