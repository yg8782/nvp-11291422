import SwiftUI

/// 静默登录的内嵌页宿主。
///
/// 挂一个几乎看不见的内嵌浏览器：115 官方登录页在里头自己切表单、自己填表、
/// 自己提交，界面上你不该看到任何东西；登录态一换回来就自己收掉。
/// 只有 115 要人工验证的时候才需要你出手——那时候由「115 网盘」那一页告诉你。
struct Cloud115AutoLoginHost: View {

    @ObservedObject private var auto = Cloud115AutoLogin.shared

    var body: some View {
        Group {
            if auto.running {
                LoginAutoWebView(account: auto.account,
                                 password: auto.password,
                                 reloadKey: auto.token,
                                 paused: auto.pauseRendering,
                                 onStatus: { s in auto.noteStatus(s) },
                                 onLogin: { cookie in auto.succeeded(cookie: cookie) },
                                 onNeedUser: { auto.noteNeedUser() })
                    .frame(width: 360, height: 460)
                    .opacity(0.004)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: 1, height: 1)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
