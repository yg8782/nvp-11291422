import SwiftUI
import WebKit

/// 站点人机验证页。
///
/// xxxclub.to 这类站在 Cloudflare 后面，第一次进来会要你「确认一下是人类」。
/// 抓取用的那个网页容器是离屏的：能自动过的就自动过了，
/// 要真点一下的那种过不去，界面上只会看到「标题（空）」——
/// 以前到这一步就没辙了。
///
/// 这一页把同一份 cookie 容器（`WKWebsiteDataStore.default()`）里的那个验证页
/// 摆到台前：过完 cookie 就落在容器里，抓取那边立刻复用，不用重开 App。
struct SiteVerifyView: View {
    /// 站地址（http(s)://xxx 或光秃秃的域名都行）
    let base: String
    /// 过没过（true = 确认过了）
    var onDone: (_ ok: Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var reloadToken = 0
    @State private var hint = "等它自己跳过去；要你点「确认」就点一下"
    @State private var passed = false
    /// 撞上验证时要不要自动弹出来（默认开）
    @State private var autoPop = SiteChallenge.autoVerify

    private var host: String { SiteChallenge.base(base) }

    private var startURL: String {
        var s = base.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.lowercased().hasPrefix("http") { s = "https://" + s }
        return s
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.gold)
                    Text("过验证 · \(host)")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        onDone(false)
                        dismiss()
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
                    .foregroundColor(passed ? Theme.gold : Theme.dim)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 18)
                    .padding(.bottom, 8)

                SiteVerifyWeb(initial: startURL, reloadToken: reloadToken)
                    .background(Color.white)

                // 以后所有站都用这一套：撞上验证就自动弹这一页，过完自动接着抓
                Toggle(isOn: $autoPop) {
                    Text("撞上验证时自动弹出来（不用再去点顶栏）")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim)
                }
                .toggleStyle(SwitchToggleStyle(tint: Theme.gold))
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .onChange(of: autoPop) { v in SiteChallenge.autoVerify = v }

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
                        SiteChallenge.shared.markVerified(host)
                        onDone(true)
                        dismiss()
                    } label: {
                        Text("已经过了，回片墙")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(Theme.gold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.vertical, 12)
            }
        }
        // 每秒看一眼 cookie：站点一放行就自己收，不用等人回来点。
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if Task.isCancelled { break }
                if await SiteChallenge.hasClearance(host: host) {
                    passed = true
                    hint = "过了 · 抓取那边已经在用了"
                    SiteChallenge.shared.markVerified(host)
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    onDone(true)
                    dismiss()
                    return
                }
            }
        }
    }
}

/// 和抓取共用同一个 cookie 容器 + 同一份 UA 的网页容器。
private struct SiteVerifyWeb: UIViewRepresentable {
    let initial: String
    let reloadToken: Int

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        // 必须是 .default()：抓取用的是它，换一个容器过了也白过
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        cfg.userContentController.addUserScript(SiteChallenge.stealthScript())

        let w = WKWebView(frame: .zero, configuration: cfg)
        w.customUserAgent = SiteChallenge.ua
        w.allowsBackForwardNavigationGestures = true
        w.backgroundColor = .white
        w.isOpaque = true
        context.coordinator.web = w
        context.coordinator.token = reloadToken
        context.coordinator.load(initial)
        return w
    }

    func updateUIView(_ w: WKWebView, context: Context) {
        guard context.coordinator.token != reloadToken else { return }
        context.coordinator.token = reloadToken
        context.coordinator.load(initial)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        weak var web: WKWebView?
        var token = 0

        func load(_ s: String) {
            guard let u = URL(string: s) else { return }
            var req = URLRequest(url: u)
            req.timeoutInterval = 40
            web?.load(req)
        }
    }
}
