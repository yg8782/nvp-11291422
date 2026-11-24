import Foundation

/// 「点一下，就等于登录成功」的那一下。
///
/// 为什么做成手点：这条号开着短信验证，账号密码后面还压着一道短信码，机器收不到短信。
/// 放在启动阶段自动跑，只会让人对着「正在登录…」干等两三分钟，最后还是失败。
/// 改成手点一次，整条路就是三步梯子：
///
/// 1. 本机那份登录态还认不认（认了就直接成功，什么都不用做）
/// 2. 包里带的那份预置登录态（不扫码、不输密码，最常用的一条）
/// 3. 包里那组账号密码（短信验证挡着时会失败，留作最后兜底）
///
/// 成功以后登录态一直存在本机，每次跟 115 通信都会顺手续期，
/// 不用每次打开都点——哪天它失效了，再点这一下就回来了。
@MainActor
enum Cloud115LoginOnce {

    enum Stage: String {
        case idle     = "未登录"
        case checking = "核对本机登录态…"
        case adopting = "装上包里那份登录态…"
        case password = "用这台设备存的账号密码登…"
        case ok       = "已登录"
        case failed   = "没登上"
    }

    struct Result {
        var ok: Bool
        var message: String
        /// 还在后台跑密码那条路（UI 靠它决定要不要转圈）
        var pending: Bool = false
    }

    static func run(onStage: ((Stage) -> Void)? = nil) async -> Result {
        // 1｜本机那份还认不认
        if Cloud115.shared.hasSession {
            onStage?(.checking)
            if let r = await Cloud115.shared.keepAlive(force: true), r.verdict == .ok {
                onStage?(.ok)
                return Result(ok: true, message: "已登录 · 本机登录态还有效")
            }
        }

        // 2｜包里带的那份预置登录态：这一步成了，就是「不扫码、不输密码」直接登录
        onStage?(.adopting)
        if await Cloud115PresetSession.shared.adopt(force: true) {
            await Cloud115.shared.keepAlive(force: true)
            onStage?(.ok)
            return Result(ok: true, message: "已登录 · 随包登录态（不用扫码）")
        }

        // 3｜包里那组账号密码（短信验证挡着的号，这一条多半过不去，留作兜底）
        if Cloud115Account.shared.hasSaved {
            onStage?(.password)
            Cloud115AutoLogin.shared.forceOnce(reason: "手动点了一下")
            return Result(ok: false,
                          message: "正在用这台设备存的账号密码登，跑完会把结果显示在这里",
                          pending: true)
        }

        onStage?(.failed)
        return Result(ok: false, message: "115 没认上：点「重新登录」扫一次码，之后长期有效")
    }
}
