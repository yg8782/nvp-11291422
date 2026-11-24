import SwiftUI
import UIKit
import WebKit

/// missav 账号：账号密码登录、网页登录、账号池、防封状态。
/// 和片源站那块分开放，两套站点的登录方式不一样，混在一起容易乱。
@MainActor
struct MissAVAccountView: View {
    @Environment(\.dismiss) private var dismiss

    @StateObject private var auth = MissAVAuth.shared

    @State private var email: String = MissAVAuth.shared.currentEmail ?? ""
    @State private var password: String = ""
    @State private var remember: Bool = (UserDefaults.standard.object(forKey: "nv.msv.remember") == nil)
        ? true : UserDefaults.standard.bool(forKey: "nv.msv.remember")
    @State private var autoLogin: Bool = MissAVAccountPool.shared.autoLoginEnabled
    @State private var autoSwitch: Bool = MissAVAccountPool.shared.autoSwitchEnabled
    @State private var accounts: [MissAVAccount] = []
    @State private var showWebLogin = false
    @State private var showImport = false
    @State private var importText = ""
    @State private var message: String?
    @State private var tick = 0

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        statusCard
                        loginCard
                        poolCard
                        guardCard
                        Color.clear.frame(height: 24)
                    }
                    .padding(.horizontal, 18)
                    .padding(.top, 14)
                }
            }
            .navigationTitle("MissAV 账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.foregroundColor(Theme.gold)
                }
            }
            .sheet(isPresented: $showWebLogin) {
                MissAVWebLoginView { ok in
                    reload()
                    message = ok ? "网页登录成功，会话已存下" : "网页登录还没完成"
                }
            }
            .sheet(isPresented: $showImport) {
                importSheet
            }
            .task { reload() }
            .onChange(of: tick) { _ in reload() }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 状态卡

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(auth.state == .loggedIn ? Theme.gold : Color.orange.opacity(0.85))
                    .frame(width: 8, height: 8)
                Text(auth.state == .loggedIn ? (auth.currentEmail.map { "已登录 \($0)" } ?? "已登录") : auth.state.label)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(Theme.text)
                Spacer()
                if auth.busy {
                    ProgressView().scaleEffect(0.7).tint(Theme.gold)
                }
            }

            Text(auth.statusText)
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .lineSpacing(3)

            Text("missav 整站挂在 Cloudflare 后面，所以登录只能借真浏览器内核完成：填表、提交、把站点发下来的会话存住。登好之后，抓播放地址和播放请求都带着这份会话。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.7))
                .lineSpacing(2)

            if let message {
                Text(message)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.gold)
                    .lineSpacing(2)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
    }

    // MARK: - 登录

    private var loginCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("账号密码登录")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(Theme.gold)

            field("邮箱", text: $email, secure: false)
            field("密码", text: $password, secure: true)

            Toggle(isOn: $remember) {
                Text("记住密码，被踢自动重登")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.text)
            }
            .toggleStyle(SwitchToggleStyle(tint: Theme.gold))
            .onChange(of: remember) { v in
                UserDefaults.standard.set(v, forKey: "nv.msv.remember")
            }

            Toggle(isOn: $autoLogin) {
                Text("自动登录（开 App / 开播前自己登）")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Theme.text)
            }
            .toggleStyle(SwitchToggleStyle(tint: Theme.gold))
            .onChange(of: autoLogin) { v in
                MissAVAccountPool.shared.autoLoginEnabled = v
            }

            Text("密码存在系统钥匙串里（本机专用），不写进偏好设置，也不进明文备份。不想存就关掉「记住密码」，只留登录会话。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.7))
                .lineSpacing(2)

            HStack(spacing: 10) {
                Button {
                    submit()
                } label: {
                    HStack(spacing: 8) {
                        if auth.busy { ProgressView().tint(.black).scaleEffect(0.8) }
                        Text(auth.busy ? "正在登…" : "登录")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.black)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(auth.busy ? Theme.gold.opacity(0.5) : Theme.gold))
                }
                .buttonStyle(.plain)
                .disabled(auth.busy || email.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)

                Button {
                    showWebLogin = true
                } label: {
                    Text("网页登录")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().stroke(Theme.gold.opacity(0.5), lineWidth: 1))
                }
                .buttonStyle(.plain)

                Spacer()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
    }

    // MARK: - 账号池

    private var poolCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("账号池")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.gold)
                Spacer()
                Text("\(accounts.count) 个号")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim)
            }

            Text(MissAVAccountPool.shared.summary)
                .font(.system(size: 12))
                .foregroundColor(Theme.text.opacity(0.85))

            if accounts.isEmpty {
                Text("还没有号。上面登录一次就会自动收进来；已有现成的号可以直接批量导入。")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim.opacity(0.7))
                    .lineSpacing(2)
            } else {
                VStack(spacing: 8) {
                    ForEach(accounts) { a in
                        accountRow(a)
                    }
                }
            }

            HStack(spacing: 10) {
                Button {
                    importText = ""
                    showImport = true
                } label: {
                    Text("批量导入")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Capsule().stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                }
                .buttonStyle(.plain)

                Toggle(isOn: $autoSwitch) {
                    Text("失效自动换号")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(Theme.text)
                }
                .toggleStyle(SwitchToggleStyle(tint: Theme.gold))
                .onChange(of: autoSwitch) { v in
                    MissAVAccountPool.shared.autoSwitchEnabled = v
                }
            }

            Text("每个号各存一份会话，互不污染。轮换按「最久没用」挑；被站点踢掉的号自动歇 1 分 → 5 分 → 15 分 → 1 小时。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.65))
                .lineSpacing(2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
    }

    private func accountRow(_ a: MissAVAccount) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(a.email)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(1)
                    if MissAVAccountPool.shared.isActive(a.id) {
                        Text("当前")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Theme.gold))
                    }
                    if a.source == "内置" {
                        Text("内置")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().stroke(Theme.gold.opacity(0.5), lineWidth: 1))
                    }
                }
                Text(statusLine(a))
                    .font(.system(size: 11))
                    .foregroundColor(a.health == .dead ? Color.red.opacity(0.85) : Theme.dim.opacity(0.8))
                    .lineLimit(2)
            }
            Spacer(minLength: 4)

            if !MissAVAccountPool.shared.isActive(a.id) {
                Button("切换") {
                    Task {
                        await MissAVAuth.shared.activate(a.id)
                        message = "已切到 \(a.email)"
                        tick += 1
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(Theme.gold)
                .buttonStyle(.plain)
            }

            Button {
                let wasActive = MissAVAccountPool.shared.isActive(a.id)
                MissAVAccountPool.shared.remove(id: a.id)
                // 只有删掉的正好是当前在用的号，才需要把站上的会话一起退掉
                if wasActive { Task { await MissAVAuth.shared.signOut(clearPassword: false) } }
                tick += 1
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 12))
                    .foregroundColor(.red.opacity(0.75))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.04)))
    }

    private func statusLine(_ a: MissAVAccount) -> String {
        var s = a.health.label
        if a.coolLeft > 0 {
            s += " · 还有 \(a.coolLeft / 60 + 1) 分钟"
        }
        if !a.lastError.isEmpty { s += " · \(a.lastError)" }
        if a.health == .healthy && MissAVAccountPool.shared.cookies(for: a.id).contains("=") {
            s += " · 会话已存"
        }
        return s
    }

    // MARK: - 防封

    private var guardCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 11))
                    .foregroundColor(MissAVGuard.isCoolingDown ? Color.orange : Theme.gold)
                Text("防封与伪装")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(Theme.gold)
                Spacer()
                if MissAVGuard.isCoolingDown {
                    Button("马上重试") {
                        MissAVGuard.resetNow()
                        tick += 1
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .buttonStyle(.plain)
                }
            }

            Text(MissAVGuard.statusText)
                .font(.system(size: 12))
                .foregroundColor(MissAVGuard.isCoolingDown ? Color.orange : Theme.dim)

            Text("页面请求串行排队、随机间隔（1.2–2.6 秒），抓流单独排队；每天页面 240 次、登录 8 次、抓流 300 次。撞到人机校验或 403 就自动退避：1 分半 → 5 分 → 15 分 → 30 分 → 1 小时。设备身份每次启动换一套（UA / 语言 / 时区都是同类型浮动），每个号独立会话。")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.65))
                .lineSpacing(2)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
    }

    // MARK: - 导入

    private var importSheet: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()
                VStack(alignment: .leading, spacing: 12) {
                    Text("一行一个：邮箱:密码（也认 邮箱----密码、邮箱 密码）")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                    TextEditor(text: $importText)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundColor(Theme.text)
                        .scrollContentBackground(.hidden)
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.07)))
                        .frame(minHeight: 220)
                    Spacer()
                }
                .padding(18)
            }
            .navigationTitle("批量导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showImport = false }.foregroundColor(Theme.gold)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        let r = MissAVAccountPool.shared.importText(importText)
                        showImport = false
                        message = "导入完成：新增 \(r.added)、更新 \(r.updated)、没认出来 \(r.bad)"
                        tick += 1
                    }
                    .foregroundColor(Theme.gold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    // MARK: - 小工具

    @ViewBuilder
    private func field(_ title: String, text: Binding<String>, secure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.dim)
            Group {
                if secure {
                    SecureField("", text: text)
                } else {
                    TextField("", text: text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .keyboardType(.emailAddress)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 15))
            .foregroundColor(Theme.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.white.opacity(0.07)))
        }
    }

    private func reload() {
        accounts = MissAVAccountPool.shared.accounts
        autoLogin = MissAVAccountPool.shared.autoLoginEnabled
        autoSwitch = MissAVAccountPool.shared.autoSwitchEnabled
        if email.isEmpty, let e = MissAVAuth.shared.currentEmail { email = e }
    }

    private func submit() {
        let mail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !mail.isEmpty, !password.isEmpty else { return }
        message = nil
        Task {
            let ok = await MissAVAuth.shared.login(email: mail, password: password, remember: remember)
            await MainActor.run {
                if ok {
                    message = "登录成功，会话已存下"
                    password = ""
                } else {
                    message = MissAVAuth.shared.statusText + "。不行就用「网页登录」手动登一次。"
                }
                tick += 1
            }
        }
    }
}

/// 网页登录：真的把 missav 的登录页开出来，用户自己登，登完抓会话。
/// 有些站点会加图形验证码或者第三方登录，这种只能人来。
@MainActor
struct MissAVWebLoginView: View {
    @Environment(\.dismiss) private var dismiss
    let onFinish: (Bool) -> Void

    @State private var web: WKWebView?
    @State private var email: String = MissAVAuth.shared.currentEmail ?? ""
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.bg.ignoresSafeArea()

                VStack(spacing: 0) {
                    HStack(spacing: 10) {
                        TextField("登录后填一下账号（存进池里用）", text: $email)
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .foregroundColor(Theme.text)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled(true)
                            .keyboardType(.emailAddress)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))

                        Button {
                            finish()
                        } label: {
                            HStack(spacing: 6) {
                                if busy { ProgressView().tint(.black).scaleEffect(0.7) }
                                Text(busy ? "读取中" : "完成")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.black)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(Theme.gold))
                        }
                        .buttonStyle(.plain)
                        .disabled(busy || web == nil)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)

                    if let message {
                        Text(message)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 6)
                    }

                    MissAVWebView(url: URL(string: MissAVSource.hosts[0] + "/cn/users/sign_in")) { w in
                        web = w
                    }
                }
            }
            .navigationTitle("网页登录 missav")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        onFinish(false)
                        dismiss()
                    }
                    .foregroundColor(Theme.gold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func finish() {
        guard let web else { return }
        busy = true
        message = nil
        Task {
            let ok = await MissAVAuth.shared.adopt(from: web, email: email.trimmingCharacters(in: .whitespaces))
            await MainActor.run {
                busy = false
                if ok {
                    onFinish(true)
                    dismiss()
                } else {
                    message = MissAVAuth.shared.statusText + "。登进去了再点完成。"
                }
            }
        }
    }
}

/// 一个真的 WKWebView（网页登录用）
struct MissAVWebView: UIViewRepresentable {
    let url: URL?
    let onReady: (WKWebView) -> Void

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        cfg.userContentController.addUserScript(WKUserScript(
            source: MissAVFingerprint.injectionSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        let w = WKWebView(frame: .zero, configuration: cfg)
        w.customUserAgent = MissAVFingerprint.ua
        w.navigationDelegate = context.coordinator
        if let url { w.load(URLRequest(url: url)) }
        DispatchQueue.main.async { onReady(w) }
        return w
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {}
}
