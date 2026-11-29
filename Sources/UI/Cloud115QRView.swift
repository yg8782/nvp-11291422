import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins

// MARK: - 115 扫码登录（iPad 端二维码，不开网页）

/// 打开就是一张 115 发给 iPad 客户端的二维码，用手机 115 App 扫一下、点确认，登录态直接落进 App。
/// 全程不开网页、不借 Mac 浏览器身份，扫完换来的是 iPad 端的登录态，
/// 跟之后取流播放用的是同一个身份，115 不会把它当成另一台设备。
struct Login115QRView: View {
    @Environment(\.dismiss) private var dismiss
    var onUseWeb: () -> Void = {}
    var onUseAccount: () -> Void = {}

    @State private var ticket: Cloud115QRLogin.Ticket?
    @State private var qr: UIImage?
    @State private var tip = "正在跟 115 要二维码…"
    @State private var phase: Phase = .loading
    @State private var pollTask: Task<Void, Never>?
    @State private var diag = Cloud115QRLogin.Diag()
    @State private var fetching = false
    @State private var polls = 0
    @State private var selfDrawn = false
    @State private var lastBeat = Date()
    @State private var waitSecs = 0
    @State private var showBorrow = false
    @Environment(\.scenePhase) private var scenePhase

    private enum Phase {
        case loading, waiting, scanned, confirmed, expired, failed
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    Spacer(minLength: 6)

                    qrCard
                        .frame(maxWidth: 300)
                        .padding(.horizontal, 24)

                    Text(tip)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(phase == .confirmed ? .green : Theme.dim)
                        .multilineTextAlignment(.center)
                        .lineSpacing(3)
                        .padding(.horizontal, 30)
                        .padding(.top, 18)
                        .animation(.none, value: tip)

                    if phase != .confirmed && phase != .loading {
                        VStack(spacing: 8) {
                            HStack(spacing: 6) {
                                ProgressView().scaleEffect(0.6).frame(width: 16, height: 16)
                                Text(phase == .scanned ? "等你在手机上点确认" : "扫完点这里，不用干等")
                                    .font(.system(size: 11))
                                    .foregroundColor(Theme.gold.opacity(0.85))
                            }

                            Button {
                                manualFetch()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(fetching ? "正在取…" : "我已经在手机上确认了")
                                        .font(.system(size: 12, weight: .semibold))
                                }
                                .foregroundColor(.black)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Theme.gold))
                            }
                            .disabled(fetching)
                        }
                        .padding(.top, 8)
                    }

                    // 加设备不该扫码:第二台 iPad 点这里,向已经登着的那台借票。
                    // 以前这条路只藏在设置页里(还排在保管端长卡后面),用户翻不到。
                    Button {
                        showBorrow = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "ipad.and.iphone")
                                .font(.system(size: 12, weight: .semibold))
                            Text("这台不扫码 · 从另一台 iPad 借票")
                                .font(.system(size: 12, weight: .semibold))
                        }
                        .foregroundColor(Theme.gold)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().stroke(Theme.gold.opacity(0.65), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)

                    if phase == .waiting && waitSecs >= 40 {
                        VStack(spacing: 6) {
                            Text("115 那边一直没看到这次扫码。换这条路最省事：")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.dim)
                                .multilineTextAlignment(.center)
                            Button {
                                pollTask?.cancel()
                                onUseWeb()
                            } label: {
                                Text("改用网页扫码")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 7)
                                    .background(Capsule().fill(Theme.gold))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.top, 8)
                    }

                    if !diag.text.isEmpty && phase != .confirmed {
                        Text(diag.text)
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundColor(Theme.dim.opacity(0.55))
                            .multilineTextAlignment(.leading)
                            .lineLimit(4)
                            .textSelection(.enabled)
                            .padding(.horizontal, 24)
                            .padding(.top, 6)
                    }

                    Spacer(minLength: 10)

                    VStack(spacing: 10) {
                        Button {
                            start()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("换一张码")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            .foregroundColor(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Capsule().fill(Theme.gold))
                        }
                        .disabled(phase == .loading)

                        HStack(spacing: 14) {
                            Button {
                                pollTask?.cancel()
                                onUseAccount()
                            } label: {
                                Text("用账号密码登录")
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundColor(Theme.gold.opacity(0.9))
                                    .padding(.vertical, 6)
                            }

                            Button {
                                pollTask?.cancel()
                                onUseWeb()
                            } label: {
                                Text("网页扫码")
                                    .font(.system(size: 12))
                                    .foregroundColor(Theme.dim)
                                    .padding(.vertical, 6)
                            }
                        }
                    }
                    .padding(.horizontal, 40)
                    .padding(.bottom, 14)
                }
            }
            .navigationTitle("二维码登录 115")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") {
                        pollTask?.cancel()
                        dismiss()
                    }
                    .foregroundColor(Theme.dim)
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showBorrow) {
            Cloud115BorrowSheet()
        }
        .onAppear {
            // 从后台回来 / 被别的页面盖过再回来：循环可能已经被打断，
            // 界面却还停在最后一行状态上（看着就是「一直 90038、一直不动」）。
            // 心跳超过 20 秒没走，就当它死了，重新开一轮。
            if pollTask == nil {
                start()
            } else if Date().timeIntervalSince(lastBeat) > 20, phase != .confirmed {
                start()
            }
        }
        .onDisappear { pollTask?.cancel() }
        .onChange(of: scenePhase) { ph in
            guard ph == .active else { return }
            if pollTask == nil || (Date().timeIntervalSince(lastBeat) > 20 && phase != .confirmed) {
                start()
            }
        }
    }

    // MARK: - 二维码卡片

    private var qrCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.white)

            if let qr {
                Image(uiImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(14)
                    .opacity(phase == .expired ? 0.25 : 1)
            } else if phase == .failed {
                VStack(spacing: 8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(.system(size: 26))
                        .foregroundColor(.black.opacity(0.55))
                    Text("码没出来")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.black.opacity(0.55))
                }
            } else {
                ProgressView()
                    .scaleEffect(1.1)
                    .tint(.black.opacity(0.6))
            }

            if phase == .expired {
                VStack(spacing: 8) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 24))
                        .foregroundColor(.black.opacity(0.7))
                    Text("码失效了")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.black.opacity(0.7))
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(phase == .confirmed ? Color.green : Theme.gold.opacity(0.55), lineWidth: 2)
        )
    }

    // MARK: - 流程

    private func start() {
        pollTask?.cancel()
        ticket = nil
        qr = nil
        phase = .loading
        tip = "正在跟 115 要二维码…"
        pollTask = Task { @MainActor in await runSession() }
    }

    @MainActor
    private func runSession() async {
        // 码只在 115 说它失效时才换，**不再按钟点自己换**。
        //
        // 以前是固定 5 分钟换一张，换的那一下屏幕上的图跟着变。你要是正好在换之前用旧图扫，
        // 手机那头回「已登录 Mac 网页版」，这边问的却是新码，于是永远回「请扫描二维码 / 90038」，
        // 页面就一直赖着不动 —— 诊断行里那句 code=90038 就是这么来的。
        var live: [(t: Cloud115QRLogin.Ticket, born: Date)] = []
        var renews = 0
        while !Task.isCancelled {
            let t: Cloud115QRLogin.Ticket
            do {
                t = try await Cloud115QRLogin.shared.newTicket()
            } catch {
                phase = .failed
                tip = (error as? LocalizedError)?.errorDescription ?? "拿不到二维码，点「换一张」再试"
                return
            }
            if Task.isCancelled { return }
            ticket = t
            live.append((t, Date()))

            var img = await Cloud115QRLogin.shared.qrImage(t)
            if img == nil { img = await Cloud115QRLogin.shared.qrImage(t) }   // 官方图偶尔抽一次，重试一次
            let drawn = (img == nil)
            if img == nil { img = Login115QRView.makeQR(t.payload) }
            if Task.isCancelled { return }
            guard let img else {
                phase = .failed
                tip = "二维码没画出来，点「换一张」再试"
                return
            }
            qr = img
            selfDrawn = drawn
            polls = 0
            lastBeat = Date()
            waitSecs = 0
            phase = .waiting
            tip = "用手机 115 App 扫上面这张码\n扫完在手机上点一下「确认登录」"

            var needNew = false
            var rounds = 0
            let born = Date()
            while !Task.isCancelled && !needNew {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                if Task.isCancelled { return }
                rounds += 1

                let r = await Cloud115QRLogin.shared.poll(t)
                if Task.isCancelled { return }
                polls += 1
                lastBeat = Date()
                waitSecs = Int(Date().timeIntervalSince(born))
                diag = r.diag
                diag.live = "第 \(polls) 次 · \(selfDrawn ? "本机画的码" : "115 官方图") · 问了 \(waitSecs) 秒"
                switch r.state {
                case .waiting:
                    if phase != .waiting {
                        phase = .waiting
                        tip = "用手机 115 App 扫上面这张码\n扫完在手机上点一下「确认登录」"
                    } else if rounds % 5 == 0 {
                        // 一行秒数，让人看得出它一直在问，不是卡死了
                        let secs = Int(Date().timeIntervalSince(born))
                        tip = "用手机 115 App 扫上面这张码\n扫完在手机上点一下「确认登录」\n（已经在等 \(secs) 秒）"
                    }
                case .scanned:
                    if phase != .scanned {
                        phase = .scanned
                        tip = "扫到了，在手机上点「确认登录」"
                    }
                case .expired:
                    needNew = true
                case .failed:
                    break
                case .confirmed:
                    if let ck = r.cookie, !ck.isEmpty {
                        await finish(ck, ua: t.ua)
                        return
                    }
                }

                // 上一张码也问一句（每 6 轮一次）：换码那一瞬你扫的可能是上一张，
                // 那张要是已经确认了，照样得认。
                if rounds % 6 == 0 {
                    for old in live where old.t.uid != t.uid {
                        let rr = await Cloud115QRLogin.shared.poll(old.t)
                        if Task.isCancelled { return }
                        if case .confirmed = rr.state, let ck = rr.cookie, !ck.isEmpty {
                            diag = rr.diag
                            await finish(ck, ua: old.t.ua)
                            return
                        }
                    }
                }

                // 每 12 秒不看 status，直接拿这张码换一次票。
                // 有些账号 115 的 status 会一直回 90038，可换票是通的 —— 这条把那种情况兜住。
                if rounds % 10 == 0, let p = await Cloud115QRLogin.shared.probe(t) {
                    if Task.isCancelled { return }
                    if let pck = p.cookie, !pck.isEmpty {
                        diag = p.diag
                        await finish(pck, ua: t.ua)
                        return
                    }
                    if !p.diag.logged.isEmpty {
                        diag.logged = p.diag.logged     // 保留上面那行状态，换成换票结果
                        diag.ticket = p.diag.ticket
                    }
                }

                // 兜底：115 一直不说失效（网络抽风），挂太久也换一张，免得挂死在一张死码上
                if Date().timeIntervalSince(born) > 900 { needNew = true }
            }
            if Task.isCancelled { return }
            live = Array(live.suffix(2))
            renews += 1
            if renews > 6 {
                phase = .expired
                tip = "这张码放太久失效了，点「换一张」"
                return
            }
            phase = .loading
            tip = "这张码到点了，正在自动换一张…"
        }
    }

    /// 手机上点了确认、并且登录态已经换到手：到这一步就算登录成功，直接关页。
    ///
    /// 以前这里要再问 115 三轮「这份算不算数」才肯关，问不通就停在二维码上——
    /// 结果就是「扫码页一直没反应，可是点开视频照样能播」。登录态能不能用，
    /// 最终由取流说话，不该让一次核对把已经到手的会话判死。
    @MainActor
    private func finish(_ cookie: String, ua: String) async {
        phase = .confirmed
        tip = "扫到了，正在保存登录态…"

        // 身份一定跟着这张码走：电脑端的码用电脑端身份，App 端的码用 App 身份，
        // 两边混了 115 会当成换了设备。
        Cloud115.shared.saveCookie(cookie, ua: ua, origin: "qr")
        // 扫完立刻把「登录失效」这个标记撤掉：不然这一页关了，播放页还按失效处理，
        // 下一部片又弹扫码（用户说的「看一个片扫一次」）。
        Cloud115AutoLogin.shared.markLoginRestored("已登录 · 扫码登录")

        ToastHub.shared.show("115 已登录，登录态存在本机 ✓")
        tip = "登录成功 · 扫这一次就够了，以后不用再扫"
        try? await Task.sleep(nanoseconds: 600_000_000)
        dismiss()

        // 核对只是去 115 那边报个到、顺手收续期字段，结论不影响这次登录。
        Task.detached { _ = await Cloud115.shared.checkLogin(cookie: cookie, ua: ua) }
    }

    /// 「我已经在手机上确认了」：用户不想干等轮询时，直接换一次。
    private func manualFetch() {
        guard let t = ticket, !fetching else { return }
        fetching = true
        tip = "正在向 115 取登录态…"
        Task { @MainActor in
            let r = await Cloud115QRLogin.shared.forceExchange(t)
            diag = r.diag
            diag.live = "手动换票 · 码 \(String(t.uid.prefix(6))) · \(selfDrawn ? "本机画的码" : "115 官方图")"
            fetching = false
            if let ck = r.cookie, !ck.isEmpty {
                await finish(ck, ua: t.ua)
            } else {
                phase = .scanned
                tip = "还没取到登录态。去手机上再点一次「确认登录」，然后点这里重试；\n一直不行就点下面「网页扫码」，那条路不靠这个接口。"
            }
        }
    }

    // MARK: - 兜底：自己画一张码

    private static func makeQR(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let out = filter.outputImage else { return nil }
        let scaled = out.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let ctx = CIContext(options: nil)
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
