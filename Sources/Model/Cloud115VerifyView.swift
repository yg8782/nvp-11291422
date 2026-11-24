import SwiftUI
import WebKit

/// 115 说这个号「账号异常」时开的那一页。
///
/// 115 给的是一个它自己的验证页（`captchaapi.115.com/?ac=security_code…`），
/// 页面上写得明明白白：「你的账号使用异常，为保障账号安全，系统已开启临时保护措施，
/// 重新验证即可正常使用。」
///
/// 以前碰上这一步，人只能退出去、找手机 App、登录、验证，再回来重开一遍；
/// 这台 iPad 上没有 115 App 的时候基本就是死路。现在把那个页面直接开在 App 里，
/// 带上现有登录态，验完就自动重取地址、接着播。
struct Cloud115VerifyView: View {
    var onDone: () -> Void

    /// 115 回给我们的那个验证页。没给地址时用标准这个（同一个页面）。
    static let defaultURL = "https://captchaapi.115.com/?ac=security_code&client=web&type=web&ctype=web"

    @State private var reloadToken = 0
    @State private var checking = false
    @State private var hint = "验完这里会自动接着播；要是页面里让你重新登录，就用手机 115 App 扫一下"

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                // 顶栏：标题 + 关闭
                HStack(spacing: 10) {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.gold)
                    Text("115 · 账号验证")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                    Spacer()
                    Button {
                        onDone()
                    } label: {
                        Text("关闭")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().stroke(Theme.gold.opacity(0.6), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                Text(hint)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)

                VerifyWeb(initial: Cloud115VerifyView.defaultURL, reloadToken: reloadToken)
                    .background(Color.white)

                HStack(spacing: 12) {
                    Button {
                        reloadToken += 1
                    } label: {
                        Text("重新加载")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task { await finish() }
                    } label: {
                        HStack(spacing: 6) {
                            if checking {
                                ProgressView().tint(.black).scaleEffect(0.7)
                            }
                            Text(checking ? "正在核对…" : "验证完了，接着播")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.black)
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Theme.gold))
                    }
                    .buttonStyle(.plain)
                    .disabled(checking)
                }
                .padding(.vertical, 12)
            }
        }
    }

    /// 点「验证完了」：直接问一句 115 现在还认不认这个号。
    /// 没解限就说清楚、让页面自己再试一次；解限了就关掉这一页、回去重取地址。
    @MainActor
    private func finish() async {
        checking = true
        let still = await Cloud115.shared.accountFlagged()
        checking = false
        if still {
            hint = "115 那边还写着账号异常，回去看看页面上还剩哪一步没做（有时要再点一次验证、或者把弹出的框确认掉）"
            reloadToken += 1
            return
        }
        onDone()
    }
}

/// 只负责把 115 的验证页渲染出来，顺便把现有登录态灌进去。
private struct VerifyWeb: UIViewRepresentable {
    let initial: String
    let reloadToken: Int

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: cfg)
        view.isOpaque = false
        view.backgroundColor = .white
        inject(view)
        if let u = URL(string: initial) { view.load(URLRequest(url: u)) }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        // token 变了 = 要重新拉一次页面
        guard context.coordinator.token != reloadToken else { return }
        context.coordinator.token = reloadToken
        inject(view)
        if let u = URL(string: initial) { view.load(URLRequest(url: u)) }
    }

    func makeCoordinator() -> Box { Box() }

    final class Box {
        var token = 0
    }

    /// 115 的登录态是按 .115.com 这一整个域下的 cookie，
    /// 验证页在 captchaapi.115.com，属于同一个域，灌进来它就认。
    private func inject(_ view: WKWebView) {
        guard let raw = Cloud115Session.shared.cookie, !raw.isEmpty else { return }
        let map = Cloud115Session.sanitize(Cloud115Session.parse(raw))
        let store = view.configuration.websiteDataStore.httpCookieStore
        for (k, v) in map {
            var props: [HTTPCookiePropertyKey: Any] = [
                .name: k,
                .value: v,
                .domain: ".115.com",
                .path: "/",
                .secure: "TRUE",
            ]
            props[.expires] = Date().addingTimeInterval(7 * 24 * 3600)
            if let c = HTTPCookie(properties: props) { store.setCookie(c) }
        }
    }
}
