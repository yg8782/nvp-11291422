import SwiftUI
import WebKit
import UIKit

// MARK: - 115 登录入口

/// 默认走二维码：扫一次，登录态就落在这台 iPad 上，之后全靠自动续期。
/// 账号密码页留着当备用——不想扫码、或者号要换的时候才用。
struct Login115View: View {
    var autoRun: Bool = false
    @State private var useQR = true
    @State private var useWeb = false

    var body: some View {
        if useWeb {
            LoginWeb115View()
        } else if useQR {
            Login115QRView(onUseWeb: { useWeb = true },
                           onUseAccount: { useQR = false })
        } else {
            Login115AccountView(autoRun: autoRun, onUseQR: { useQR = true })
        }
    }
}

// MARK: - 115 网页登录（备用）

struct LoginWeb115View: View {
    @Environment(\.dismiss) private var dismiss
    @State private var tip = "用手机 115 App 扫屏幕上的二维码 · 扫一次就够，登录态存在本机、自动续期"
    @State private var reloadKey = 0
    @State private var finished = false

    /// 「好了」按钮：手动核对一次。不只看 cookie 有没有，得 115 认才算登录成功。
    private func manualCheck() {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            guard let found = Cloud115.extractCookie(from: cookies) else {
                DispatchQueue.main.async { self.tip = "还没检测到登录，扫完等两秒再点一次" }
                return
            }
            DispatchQueue.main.async { self.tip = "正在让 115 核对登录态…" }
            Task { [self] in
                let r = await Cloud115.shared.checkLogin(cookie: found, ua: LoginWebView.desktopUA)
                await MainActor.run {
                    if r.verdict == .ok {
                        Cloud115.shared.saveCookie(found, ua: LoginWebView.desktopUA, origin: "web")
                        self.finished = true
                        self.tip = "登录成功 · 已存进本机，以后不用再扫"
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.dismiss() }
                    } else if r.verdict == .unknown {
                        self.tip = "\(r.message)。网络好了再点一次「好了」"
                    } else if r.needVerify {
                        self.tip = "\(r.message)。先去 115 App 把「账号异常 / 需要验证」点掉"
                    } else {
                        self.tip = "\(r.message)。重新扫一次码"
                    }
                }
            }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                Color.black.ignoresSafeArea()

                LoginWebView(reloadKey: reloadKey, onStatus: { msg in
                    if !finished { tip = msg }
                }) { cookie in
                    guard !finished else { return }
                    Cloud115.shared.saveCookie(cookie, ua: LoginWebView.desktopUA, origin: "web")
                    finished = true
                    tip = "登录成功 · 已存进本机，以后不用再扫"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { dismiss() }
                }
                .ignoresSafeArea()

                HStack(spacing: 8) {
                    Image(systemName: finished ? "checkmark.circle.fill" : "qrcode.viewfinder")
                        .font(.system(size: 13))
                        .foregroundColor(finished ? Color.green : Theme.gold)
                    Text(tip)
                        .font(.system(size: 12))
                        .foregroundColor(finished ? Color.green : Theme.dim)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    if !finished {
                        Button {
                            reloadKey += 1
                            tip = "重新加载中…"
                        } label: {
                            Text("刷新")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Theme.gold))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.92))
            }
            .navigationTitle("网页扫码登录 115")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("取消") { dismiss() }
                        .foregroundColor(Theme.dim)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("好了") { manualCheck() }
                    .foregroundColor(Theme.gold)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

/// 115 登录页容器：用桌面版页面（桌面版才有二维码），并自动识别扫码成功
struct LoginWebView: UIViewRepresentable {
    let reloadKey: Int
    var onStatus: ((String) -> Void)? = nil
    let onLogin: (String) -> Void

    static let desktopUA = Cloud115.desktopUA
    static let loginURL = "https://115.com/?ct=login&ac=web"

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.defaultWebpagePreferences.preferredContentMode = .desktop
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.backgroundColor = .black
        web.isOpaque = false
        web.customUserAgent = LoginWebView.desktopUA
        web.scrollView.minimumZoomScale = 0.5
        web.scrollView.maximumZoomScale = 3
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        context.coordinator.loadedKey = reloadKey
        context.coordinator.onStatus = onStatus
        context.coordinator.start(web: web, onLogin: onLogin)
        let stamp = Int(Date().timeIntervalSince1970)
        // 先把旧的 115 登录态清干净再打开，不然会拿过期 cookie 误判成已登录
        context.coordinator.clear115Cookies {
            web.load(URLRequest(url: URL(string: "\(LoginWebView.loginURL)&nv=\(stamp)")!))
        }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.onLogin = onLogin
        context.coordinator.onStatus = onStatus
        guard context.coordinator.loadedKey != reloadKey else { return }
        context.coordinator.loadedKey = reloadKey
        context.coordinator.resurfaceCount = 0
        let stamp = Int(Date().timeIntervalSince1970)
        uiView.load(URLRequest(url: URL(string: "\(LoginWebView.loginURL)&nv=\(stamp)")!))
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var onLogin: ((String) -> Void)?
        var onStatus: ((String) -> Void)?
        var loadedKey = -1
        private var timer: Timer?
        private var resurfaceTimer: Timer?
        private var done = false
        private var candidate = ""
        private var checking = false
        private var nextTry = Date.distantPast
        var resurfaceCount = 0

        /// 把页面里的二维码搬到一个白底全屏层上，钉在屏幕正中
        /// 115 的登录卡片在窄屏上会被挤到可视区外，直接找 img 必然扑空；
        /// 这里只认二维码本身，找到了就整页盖住，保证扫码区永远在正中央。
        private let surfaceJS = """
        (function(){
          var BID = 'nv115big';
          function qrSource(){
            var sel = ['#js_login_qrcode_img','.qrcode-center img','.login-qrcode img',
                       '.qrcode-login img','img[src*="115.com/scan"]','img[src*="qrcode"]'];
            for (var i=0;i<sel.length;i++){
              var e = document.querySelector(sel[i]);
              if (e && (e.currentSrc || e.src)) return e;
            }
            var cvs = document.querySelector('canvas');
            if (cvs) {
              try { if (cvs.width > 80 && cvs.height > 80) return cvs; } catch(err) {}
            }
            return null;
          }
          function stage(){
            var box = document.getElementById(BID);
            if (!box) {
              box = document.createElement('div');
              box.id = BID;
              box.style.cssText = 'position:fixed;left:0;top:0;right:0;bottom:0;width:100%;height:100%;'
                + 'background:#ffffff;z-index:2147483647;display:flex;flex-direction:column;'
                + 'align-items:center;justify-content:center;-webkit-overflow-scrolling:touch;';
              var t1 = document.createElement('div');
              t1.textContent = '用手机 115 App 扫一扫';
              t1.style.cssText = 'font:600 21px -apple-system,Helvetica;color:#1b1b1b;margin-bottom:24px;';
              var im = document.createElement('img');
              im.id = BID + 'img';
              im.style.cssText = 'width:min(70vw,340px);height:min(70vw,340px);background:#fff;display:block;';
              var t2 = document.createElement('div');
              t2.textContent = '扫完会自动登录，这页自己关掉';
              t2.style.cssText = 'font:400 14px -apple-system,Helvetica;color:#8a8a8a;margin-top:20px;';
              box.appendChild(t1); box.appendChild(im); box.appendChild(t2);
              (document.body || document.documentElement).appendChild(box);
            }
            box.style.display = 'flex';
            return box;
          }
          function showcase(){
            var card = document.querySelector('login-card');
            if (!card || card.dataset.nvMoved === '1') return;
            card.dataset.nvMoved = '1';
            card.style.position = 'fixed';
            card.style.left = '50%';
            card.style.top = '50%';
            card.style.transform = 'translate(-50%,-50%)';
            card.style.zIndex = '2147483646';
            card.style.background = '#fff';
            card.style.display = 'block';
            card.style.visibility = 'visible';
            card.style.width = '430px';
            card.style.maxWidth = '96vw';
            card.style.padding = '24px';
            card.style.borderRadius = '14px';
            card.style.boxShadow = '0 10px 50px rgba(0,0,0,.22)';
          }
          function sync(){
            var el = qrSource();
            if (!el) {
              showcase();
              var btn = document.querySelector('#js_login_qrcode_refresh')
                     || document.querySelector('#js_login_qrcode_offline_refresh');
              if (btn) { try { btn.click(); } catch(e) {} }
              return false;
            }
            try { el.scrollIntoView({block:'center'}); } catch(e) {}
            var src = '';
            if (el.tagName === 'CANVAS') {
              try { src = el.toDataURL('image/png'); } catch(e) { return false; }
            } else {
              src = el.currentSrc || el.src || '';
            }
            if (!src || src.length < 60) return false;
            stage();
            var im = document.getElementById(BID + 'img');
            if (im && im.getAttribute('src') !== src) im.setAttribute('src', src);
            return true;
          }
          window.__nv115sync = sync;
          if (!window.__nv115timer) {
            window.__nv115timer = setInterval(function(){
              if (window.__nv115sync) window.__nv115sync();
            }, 800);
          }
          return sync() ? 'QR' : 'WAIT';
        })();
        """

        /// 打开登录页前先清掉旧的 115 cookie，免得拿过期登录态误判成“登录成功”。
        /// 登录态和那些埋点/实验分组全清（后者只会把请求头撑到网关回 400），
        /// 设备身份那几项留着，115 才认得出还是这台机器。
        func clear115Cookies(_ completion: @escaping () -> Void) {
            let store = WKWebsiteDataStore.default()
            store.httpCookieStore.getAllCookies { cookies in
                let keep = Cloud115Session.deviceKeys
                let group = DispatchGroup()
                for c in cookies where c.domain.contains("115.com") {
                    if keep.contains(c.name) && c.value.count <= 128 { continue }
                    group.enter()
                    store.httpCookieStore.delete(c) { group.leave() }
                }
                group.notify(queue: .main) { completion() }
            }
        }

        func start(web: WKWebView, onLogin: @escaping (String) -> Void) {
            self.onLogin = onLogin
            done = false
            resurfaceCount = 0
            candidate = ""
            checking = false

            timer?.invalidate()
            let t = Timer(timeInterval: 1.2, repeats: true) { [weak self] _ in
                guard let self, !self.done else { return }
                WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
                    guard let cookie = Cloud115.extractCookie(from: cookies) else { return }
                    DispatchQueue.main.async { self.consider(cookie) }
                }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }

        /// 抓到 cookie 先别急着存：等它连续两次读出来一模一样，再让 115 核对一次。
        /// 扫码刚通过那一下 cookie 是陆续下发的，抓早了存进去的是一份还没生效的，
        /// 之后每部片都会被告知「登录超时」。
        private func consider(_ cookie: String) {
            guard !done, !checking, Date() >= nextTry else { return }
            if cookie != candidate {
                candidate = cookie
                onStatus?("已抓到登录信息，正在等 115 确认…")
                return
            }
            checking = true
            let ua = LoginWebView.desktopUA
            Task { [weak self] in
                let r = await Cloud115.shared.checkLogin(cookie: cookie, ua: ua)
                await MainActor.run {
                    guard let self else { return }
                    self.checking = false
                    if r.verdict == .ok {
                        Cloud115.shared.saveCookie(cookie, ua: ua, origin: "web")
                        self.finish(cookie)
                    } else {
                        self.candidate = ""
                        self.nextTry = Date().addingTimeInterval(r.verdict == .unknown ? 4 : 6)
                        if r.verdict == .unknown {
                            self.onStatus?("网络没通，正在重试…")
                        } else if r.needVerify {
                            self.onStatus?("\(r.message)。先去 115 App 把「账号异常 / 需要验证」点掉")
                        } else {
                            self.onStatus?("\(r.message)。再扫一次码")
                        }
                    }
                }
            }
        }

        private func finish(_ cookie: String) {
            guard !done else { return }
            done = true
            timer?.invalidate()
            resurfaceTimer?.invalidate()
            onLogin?(cookie)
        }

        func stop() {
            timer?.invalidate()
            resurfaceTimer?.invalidate()
            timer = nil
            resurfaceTimer = nil
        }

        /// 页面落在营销首页时，把“登录”入口点开
        private let clickLoginJS = """
        (function(){
          if (document.querySelector('#js_login_qrcode_img')) return 'HAS';
          var all = [].slice.call(document.querySelectorAll('a,button,span,div,li'));
          var words = ['登录','登 录','立即登录','登录/注册','登录 / 注册'];
          for (var i=0;i<all.length;i++){
            var e = all[i];
            var t = (e.innerText || '').trim();
            if (words.indexOf(t) < 0) continue;
            if (!e.offsetParent) continue;
            if (e.querySelector('a,button')) continue;
            var r = e.getBoundingClientRect();
            if (r.width < 8 || r.height < 8) continue;
            try { e.click(); } catch(err) {}
            return 'CLICK';
          }
          return 'NONE';
        })();
        """

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            // 页面加载完先等 JS 渲染，再反复把二维码找出来放大
            resurfaceTimer?.invalidate()
            resurfaceCount = 0
            let t = Timer(timeInterval: 1.5, repeats: true) { [weak self, weak webView] _ in
                guard let self, let webView, !self.done else { return }
                self.resurfaceCount += 1
                if self.resurfaceCount > 40 {
                    self.resurfaceTimer?.invalidate()
                    return
                }
                // 前 30 秒一直没出码，说明可能还停在营销页，试着把登录入口点开
                if self.resurfaceCount == 8 || self.resurfaceCount == 16 {
                    webView.evaluateJavaScript(self.clickLoginJS) { _, _ in }
                }
                webView.evaluateJavaScript(self.surfaceJS) { _, _ in }
            }
            RunLoop.main.add(t, forMode: .common)
            resurfaceTimer = t
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {}

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {}

        // 115 可能弹新窗口，就地加载
        func webView(_ webView: WKWebView,
                     createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction,
                     windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = navigationAction.request.url {
                webView.load(URLRequest(url: url))
            }
            return nil
        }
    }
}

// MARK: - 115 片库

struct Cloud115LibraryView: View {
    @EnvironmentObject var store: AppStore
    /// 片库数目一律现读 CloudLibrary.shared.count，不再在本地存快照。
    /// v264 之前这里是一份 @State 快照，只在几个固定操作后刷新 —— 后台扫描完
    /// 数目已经变了、界面还写着旧数（7943 的库显示成 4602 就是这么来的）。
    /// 这个「现读」交给下面那个只画两行数的小视图，它自己隔几秒醒一次，
    /// 不再把整页（连同几千条列表）跟着重算。
    @State private var libraryBusy = false
    /// 一键同步进行到哪一步（登录中 / 同步中），显示在按钮上
    @State private var syncStage = ""
    /// 已存账号的脱敏号码（进来取一次，别在 body 里反复摸钥匙串）
    @State private var builtinMasked = ""
    @State private var folders: [CloudFile] = []
    @State private var files: [CloudFile] = []
    @State private var loading = false
    @State private var error: String?
    @State private var showLogin = false
    /// 115 说这个号要验证：把它的验证页直接开在 App 里，别让人干看着一句提示
    @State private var showVerify = false
    /// true = 这次是「登录失效自动重登」，false = 用户主动点登录（可以换号）
    @State private var loginAuto = false
    /// 自动登录每进一次页面只试一次，别跟用户拉锯
    @State private var autoLoginTried = false
    /// 「点一下登录」这一下正在跑
    @State private var oneTapBusy = false
    /// 这一下跑到哪一步了 / 结果是什么
    @State private var oneTapText = ""
    @State private var path: [(String, String)] = [("根目录", "0")]
    @State private var playingFile: CloudFile?
    @State private var studioFilter: String = "全部"
    @State private var loggedIn = Cloud115.shared.isLoggedIn
    /// 后台静默登录的状态（这一页只负责显示它在干嘛，不再弹整屏登录页）
    @ObservedObject private var auto115 = Cloud115AutoLogin.shared
    @State private var doctorBusy = false
    @State private var doctorText = ""
    /// 卡卡自查那行点过复制没有（点一下变「已复制」，方便他贴给我看）
    @State private var kakaNoteCopied = false

    /// Lada / LTX 里有多少部不用登 115 就能看
    @State private var freeText = ""
    @State private var showMounts = false
    /// 清理片库面板（移除 / 分区清 / 对账）
    @State private var showCleanup = false
    @State private var mountCount = CloudLibrary.shared.mounts.count
    @State private var mountText = CloudLibrary.shared.mountText

    // 搜索：先搜已扫进片库的，再一键搜网盘全盘
    @State private var searchText = ""
    @State private var searchWeb = false
    @State private var libNodes: [CloudLibrary.Node] = []
    @State private var webHits: [CloudFile] = []
    @State private var webBusy = false
    @State private var webError: String?
    @State private var webSearched = ""
    @State private var searchTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool

    private var keyword: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 包里存着账号密码（这一版通常还带着一份预置登录态）：兜底这条路走得通，
    /// 只是要人点一下——不再看那个自动登录开关，开关只管「要不要开机就自己撞」。
    private var canAutoLogin115: Bool {
        Cloud115Account.shared.hasSaved || Cloud115PresetSession.shared.available
    }

    private var searching: Bool { !keyword.isEmpty }

    // 115 登录态：扫一次之后靠这个条看着它一直是活的
    @State private var verifiedText = Cloud115Session.shared.verifiedText
    @State private var renewBusy = false

    private var currentCID: String { path.last?.1 ?? "0" }

    /// 片商这一排：只在目录重新列完之后算一次。
    /// 以前是每次界面刷新都拿几千个文件名现算一遍，白耗。
    @State private var studiosList: [String] = ["全部"]

    private var studios: [String] { studiosList }

    private static func makeStudios(_ files: [CloudFile]) -> [String] {
        let set = Set(files.compactMap { $0.studio.isEmpty ? nil : $0.studio })
        return ["全部"] + set.sorted()
    }

    private var visibleFiles: [CloudFile] {
        guard studioFilter != "全部" else { return files }
        return files.filter { $0.studio == studioFilter }
    }

    /// 整个目录一条大小都没拿到。
    /// 这不是「文件是空的」——115 经常对回收站恢复出来、或者刚转存还没落地的条目
    /// 只给一个壳（名字在、pickcode 在、大小给 0）。这行提示只把事实说出来，
    /// 让人知道是「115 没报大小」，不是他这一批片子真的没内容。
    private var zeroSizeNote: String? {
        guard visibleFiles.count >= 2, visibleFiles.allSatisfy({ $0.size <= 0 }) else { return nil }
        return "这 \(visibleFiles.count) 条 115 一条大小都没给（都显示「—」）。先点一条进播放页：能播就只是没报大小，播不出就是空壳条目，得回 115 重新恢复或重新转存一次。"
    }

    private func zeroSizeBanner(_ note: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "questionmark.circle.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(Theme.gold.opacity(0.9))
                .padding(.top, 1)
            Text(note)
                .font(.system(size: 11))
                .foregroundColor(Theme.dim)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10)
            .fill(Theme.gold.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .stroke(Theme.gold.opacity(0.28), lineWidth: 1))
    }

    var body: some View {
        Group {
            if !loggedIn {
                VStack(spacing: 0) {
                    searchBar
                    if searching {
                        searchResults
                    } else {
                        notLoggedIn
                    }
                }
            } else {
                content
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fullScreenCover(isPresented: $showLogin, onDismiss: {
            loggedIn = Cloud115.shared.isLoggedIn
            verifiedText = Cloud115Session.shared.verifiedText
            if let e = error, e.hasPrefix("正在用预置账号") { error = nil }
            if loggedIn {
                Task {
                    await Cloud115.shared.keepAlive(force: true)
                    await MainActor.run { verifiedText = Cloud115Session.shared.verifiedText }
                    await load()
                }
            }
        }) {
            Login115View(autoRun: loginAuto)
        }
        .fullScreenCover(isPresented: $showVerify, onDismiss: {
            // 验完回来自己重列一次，不用人再点「重试」
            Task { await load() }
        }) {
            Cloud115VerifyView {
                showVerify = false
            }
        }
        .fullScreenCover(item: $playingFile) { file in
            CloudPlayerScreen(file: file)
        }
        .sheet(isPresented: $showMounts, onDismiss: {
            mountCount = CloudLibrary.shared.mounts.count
            mountText = CloudLibrary.shared.mountText
        }) {
            Mount115View()
        }
        .task {
            if CloudLibrary.shared.nodes.isEmpty {
                await CloudLibrary.shared.bootstrap()
                store.refreshCloud()
            }
            // Lada / LTX 的免登录索引：先把站上那份拉下来，这次进来就能按它播
            await FreeSource.shared.refreshIfNeeded(base: Defaults.site)
            store.refreshCloud()
            refreshFreeText()
            mountCount = CloudLibrary.shared.mounts.count
            mountText = CloudLibrary.shared.mountText
            doctorText = CloudPlayDoctor.shared.lastText
            builtinMasked = Cloud115Account.shared.masked
            if Cloud115.shared.isLoggedIn {
                // 进来先跟 115 真对一次：对得上就顺手续期（登录态就是这么一直活着的）。
                // 对不上先拿包里那份预置登录态顶上——这一步不打扰人，成了就是「打开即用」。
                let r = await Cloud115.shared.keepAlive(force: true)
                verifiedText = Cloud115Session.shared.verifiedText
                // 真过期了就给条明白话，别让人只看到列目录失败
                if let r, r.verdict == .expired {
                    // 先试包里带的那份随包登录态：它还有效就是「打开即用」，不扫码、不输密码
                    let presetOK = await Cloud115PresetSession.shared.adopt(force: true)
                    if presetOK {
                        verifiedText = Cloud115Session.shared.verifiedText
                        error = nil
                    } else if Cloud115Account.shared.hasSaved {
                        // 存着账号密码（含包外自存那份）：直接扔给后台静默登，不弹整屏登录页
                        let gate = AccountShield.shared.canAutoLogin(.cloud115)
                        if gate.ok, Cloud115AutoLogin.shared.twoStep {
                            error = "115 登录过期了。这个号开了短信验证，得点「重新登录」输一次短信码（或扫一次码），过了以后长期有效。"
                        } else if gate.ok {
                            error = "115 登录过期了（\(r.message)）。正在用这台设备存的账号重登…"
                            Cloud115AutoLogin.shared.start(reason: "登录过期", manual: true)
                        } else {
                            error = "115 登录过期了（\(r.message)）。\(gate.reason)。"
                            Cloud115AutoLogin.shared.ensureLater()
                        }
                    } else if Cloud115Session.shared.isQR {
                        // 没存账号密码、扫码那份还占着位：不换身份、不弹登录窗，后台自己对回来
                        error = "115 这会儿没认上（\(r.message)）。登录态还在本机，后台继续在试。"
                        Cloud115AutoLogin.shared.ensureLater()
                    } else {
                        error = "115 登录失效了（\(r.message)）。点「重新登录」扫一次码，之后长期有效。"
                    }
                } else if let r, r.needVerify {
                    error = r.message
                }
                await load()
                // 你刚往网盘里丢进去的 LTX / Jasna 新片：进来这一页就补一次，
                // 只列目录、不探画质，几秒就完，扫完立刻能在专区里看到（走 115 直链播）
                await CloudLibrary.shared.quickSyncIfStale()
                store.refreshCloud()
            } else if !autoLoginTried {
                autoLoginTried = true
                // 包里不再带任何凭据，所以这一版起也不再有「点一下就自动登上」那种说法：
                // 先把话说清楚，让人一次登对（扫码最快），之后这台机器长期有效、自己续期。
                error = "115 还没登录。点「登录」→ 输账号密码 → 手机收到的短信码填一次；或者直接点「扫码 / 换账号」，用手机 115 App 扫一下。过了以后这台机器长期有效、自己续期。"
                Task {
                    await load()
                    loggedIn = Cloud115.shared.isLoggedIn
                    verifiedText = Cloud115Session.shared.verifiedText
                    if loggedIn { error = nil }
                    await CloudLibrary.shared.quickSyncIfStale()
                    store.refreshCloud()
                }
            }
        }
        .onChange(of: auto115.running) { running in
            guard !running else {
                if !auto115.lastMessage.isEmpty { error = auto115.lastMessage }
                return
            }
            // 一轮静默登录收尾：成了就刷新列表，没成就把原因摊开
            oneTapBusy = false
            loggedIn = Cloud115.shared.isLoggedIn
            verifiedText = Cloud115Session.shared.verifiedText
            if loggedIn {
                error = nil
                Task {
                    await load()
                    // 刚登上来就顺手跟网盘对一遍：不用你再点第二次同步
                    await CloudLibrary.shared.quickSyncIfStale()
                    store.refreshCloud()
                    refreshFreeText()
                }
            } else if !auto115.lastMessage.isEmpty {
                error = auto115.lastMessage
            }
        }
    }

    // MARK: - 一键：登录 + 同步

    /// 「同步片库」这一个按钮管两件事：没登录就先拿包里那组账号登上去，登好了自动接着同步。
    /// 全程只点这一下——不扫码、不输密码、也不用点第二次。
    private func syncLibrary() {
        guard !libraryBusy else { return }
        libraryBusy = true
        syncStage = "核对中"
        Task {
            let ok = await ensure115Ready(reason: "点同步")
            guard ok else {
                syncStage = ""
                libraryBusy = false
                return
            }
            syncStage = "同步中"
            let added = await CloudLibrary.shared.scan()
            await store.reload()
            refreshFreeText()
            syncStage = ""
            libraryBusy = false
            ToastHub.shared.show(added > 0
                ? "同步到 \(added) 部新片，已进对应专区"
                : "跟网盘对过了，没有新片")
        }
    }

    /// 保证 115 这一刻真能用。能用就顺手把登录态续一次——「永久登录」就是靠一回回续着活下来的；
    /// 不能用就拿已存账号登，等它登完。返回 false 表示这一趟确实没走通，原因写在 error 上。
    @MainActor
    private func ensure115Ready(reason: String) async -> Bool {
        syncStage = "核对中"
        if Cloud115.shared.isLoggedIn {
            // 真问 115 一次：回包里下发的新 cookie 会被并进本机登录态，寿命就这么往后滚
            let r = await Cloud115.shared.keepAlive(force: true)
            let verdict = r?.verdict ?? .unknown
            if verdict == .expired || verdict == .verify {
                loggedIn = false
                error = verdict == .expired
                    ? "115 登录态过期了，正在用这台设备存的账号自动重登…"
                    : "115 要验证一次，正在用这台设备存的账号重登…"
            } else {
                loggedIn = true
                verifiedText = Cloud115Session.shared.verifiedText
                return true
            }
        }

        // 再试包里带的那份随包登录态：它还有效就是「打开即用」，连密码都不用。
        if await Cloud115PresetSession.shared.adopt(force: true) {
            loggedIn = true
            error = nil
            verifiedText = Cloud115Session.shared.verifiedText
            syncStage = "同步中"
            return true
        }

        guard canAutoLogin115 else {
            error = "115 没登录，本机还没存账号密码：点「重新登录」扫一次码，之后一直是登录状态"
            return false
        }

        // 这个号开了两步验证：密码这条路后面压着短信码，机器收不到短信，
        // 别让你在「正在登录…」上干等两分钟，直接说清楚该点哪儿。
        if auto115.twoStep || auto115.needsUser {
            loggedIn = false
            error = auto115.twoStep
                ? "115 这个号开了短信验证：点「重新登录」，在页面上输一次短信码（或直接扫码），过了以后长期有效"
                : "115 要验证一次：点「重新登录」，在页面上过一次就行"
            return false
        }

        if !auto115.running {
            // 走到这儿是人在按同步/登录，算手动，别被总开关拦住
            Cloud115AutoLogin.shared.start(reason: reason, manual: true)
        }
        syncStage = "登录中"

        // 等它登完：最多两分钟，每 2 秒看一眼。
        // 中途它停下来（要人工验证 / 被冷却闸拦住）就别干等了，直接把原因摊开。
        for i in 0..<60 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if Cloud115.shared.isLoggedIn && !auto115.sessionSuspect {
                loggedIn = true
                error = nil
                verifiedText = Cloud115Session.shared.verifiedText
                return true
            }
            if !auto115.running, i >= 2 { break }
            // 要人工过一次（尤其两步验证）：别干等，立刻把话说清楚
            if auto115.twoStep || auto115.needsUser {
                loggedIn = Cloud115.shared.isLoggedIn
                error = auto115.lastMessage
                return false
            }
        }

        loggedIn = Cloud115.shared.isLoggedIn
        error = auto115.lastMessage.isEmpty ? "115 还没登上，稍后自己会再试一次" : auto115.lastMessage
        return Cloud115.shared.isLoggedIn
    }

    private func refreshFreeText() {
        let st = CloudLibrary.shared.freeStats
        guard st.total > 0 else { freeText = ""; return }
        freeText = "免登录可看 \(st.covered)/\(st.total) 部（Lada / LTX），其余才要登 115"
    }

    private var notLoggedIn: some View {
        let st = CloudLibrary.shared.freeStats
        let tail = "Lada / LTX 那批不登 115 也能播：\(st.covered)/\(st.total) 部。"
        let now = oneTapText.isEmpty
            ? (Cloud115PresetSession.shared.available
                ? "点下面的「登录」：先用包里带着的登录态登上，不扫码、不输密码，几秒的事。\n登上以后登录态一直存在本机、自己续期，不用每次打开都点。"
                : "包里的登录态已经过期了（115 那边清的）。点「登录」输一次账号密码 + 短信码，或者点「扫码 / 换账号」用手机 115 App 扫一下。\n过了以后登录态存在本机、自己续期，不用每次打开都点。")
            : oneTapText
        return EmptyStateView(icon: "icloud.and.arrow.down",
                       title: builtinMasked.isEmpty ? "115 还没登录" : "115 还没登录 · \(builtinMasked)",
                       detail: "\(now)\n\n\(tail)",
                       secondaryTitle: "扫码 / 换账号",
                       secondaryAction: {
                           loginAuto = false
                           showLogin = true
                       },
                       actionTitle: oneTapBusy ? "正在登…" : "登录",
                       action: { runOneTapLogin() })
    }

    /// 「点一下，就等于登录成功」：本机那份 → 包里那份预置登录态 → 账号密码，三步梯子。
    private func runOneTapLogin() {
        guard !oneTapBusy else { return }
        oneTapBusy = true
        oneTapText = "正在登录…"
        Task {
            let r = await Cloud115LoginOnce.run(onStage: { stage in
                Task { @MainActor in oneTapText = stage.rawValue }
            })
            oneTapBusy = r.pending
            oneTapText = r.message
            loggedIn = Cloud115.shared.isLoggedIn
            if r.ok {
                error = nil
                verifiedText = Cloud115Session.shared.verifiedText
                await load()
                await CloudLibrary.shared.quickSyncIfStale()
                store.refreshCloud()
            } else if !r.pending {
                error = r.message
            }
        }
    }

    /// 登录状态条：扫一次之后，靠它看得见登录还活着，也能手动催一下续期
    private var sessionStrip: some View {
        HStack(spacing: 7) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 10))
                .foregroundColor(Theme.gold.opacity(0.9))
            Text(!builtinMasked.isEmpty
                 ? "115 已登录 · \(builtinMasked) · \(verifiedText)"
                 : "115 登录有效 · \(verifiedText)")
                .font(.system(size: 11))
                .foregroundColor(Theme.dim.opacity(0.85))
                .lineLimit(1)
            Spacer(minLength: 6)
            if renewBusy {
                ProgressView()
                    .scaleEffect(0.55)
                    .frame(width: 34, height: 18)
            } else {
                Button {
                    renewBusy = true
                    Task {
                        let r = await Cloud115.shared.keepAlive(force: true)
                        let bad = (r != nil && r?.verdict != .ok)
                        let msg = r?.message
                        await MainActor.run {
                            verifiedText = Cloud115Session.shared.verifiedText
                            renewBusy = false
                            if bad, let m = msg { error = m }
                        }
                    }
                } label: {
                    Text("续期")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(Theme.gold)
                }
                .buttonStyle(.plain)
            }
            Menu {
                Button {
                    renewBusy = true
                    Task {
                        _ = await Cloud115.shared.keepAlive(force: true)
                        await MainActor.run {
                            verifiedText = Cloud115Session.shared.verifiedText
                            renewBusy = false
                        }
                    }
                } label: {
                    Label("立即向 115 续期", systemImage: "arrow.triangle.2.circlepath")
                }
                Button {
                    loginAuto = false
                    showLogin = true
                } label: {
                    Label("重新登录 / 换账号", systemImage: "person.crop.circle")
                }
                Button {
                    runOneTapLogin()
                } label: {
                    Label("点一下登录（用存的账号）", systemImage: "bolt.fill")
                }
                Button(role: .destructive) {
                    Cloud115.shared.clearCookie()
                    verifiedText = Cloud115Session.shared.verifiedText
                    loggedIn = false
                    files = []
                    folders = []
                    studiosList = ["全部"]
                } label: {
                    Label("清除登录态", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13))
                    .foregroundColor(Theme.dim.opacity(0.75))
                    .padding(.leading, 2)
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }

    private var content: some View {
        VStack(spacing: 0) {
            sessionStrip
            libraryBar
            searchBar
            if searching {
                searchResults
            } else {
                breadcrumb
                if !studios.isEmpty && studios.count > 2 {
                    studioBar
                }
                listArea
            }
        }
    }

    // MARK: - 搜索

    /// 一条搜索结果。片库和网盘两路的字段不同，统一成这个给列表用。
    private struct Hit: Identifiable {
        let pickcode: String
        let title: String
        let code: String
        let tag: String
        let sub: String
        let size: Int64
        var id: String { pickcode }

        var sizeText: String {
            guard size > 0 else { return "" }
            let gb = Double(size) / 1_073_741_824
            if gb >= 1 { return String(format: "%.2f GB", gb) }
            return String(format: "%.0f MB", Double(size) / 1_048_576)
        }
    }

    private var searchBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(searching ? Theme.gold : Theme.dim.opacity(0.7))
                TextField("", text: $searchText)
                    .focused($searchFocused)
                    .font(.system(size: 14))
                    .foregroundColor(Theme.text)
                    .tint(Theme.gold)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .submitLabel(.search)
                    .onSubmit {
                        guard searchWeb else { return }
                        Task { @MainActor in startWebSearch(force: true) }
                    }
                    .overlay(alignment: .leading) {
                        if searchText.isEmpty {
                            Text("搜番号或片名 · 比如 SSIS-001")
                                .font(.system(size: 14))
                                .foregroundColor(Theme.dim.opacity(0.55))
                                .allowsHitTesting(false)
                        }
                    }
                if !searchText.isEmpty {
                    Button {
                        clearSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(Theme.dim.opacity(0.65))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 11).fill(Color.white.opacity(searchFocused ? 0.09 : 0.06)))
            .overlay(
                RoundedRectangle(cornerRadius: 11)
                    .stroke(searchFocused ? Theme.gold.opacity(0.55) : Color.white.opacity(0.06), lineWidth: 1)
            )

            HStack(spacing: 8) {
                scopeChip("片库 \(CloudLibrary.shared.count) 部", on: !searchWeb) {
                    searchWeb = false
                    webError = nil
                }
                scopeChip("网盘全盘", on: searchWeb) {
                    searchWeb = true
                    Task { @MainActor in startWebSearch(force: false) }
                }
                Spacer(minLength: 6)
                if searching {
                    Text(searchWeb ? "网盘里搜「\(keyword)」" : "片库命中 \(libNodes.count) 部")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
            }
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 10)
        .onChange(of: searchText) { _ in
            Task { @MainActor in scheduleSearch() }
        }
    }

    private func scopeChip(_ title: String, on: Bool, act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(on ? .black : Theme.dim)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Capsule().fill(on ? Theme.gold : Color.white.opacity(0.06)))
        }
        .buttonStyle(.plain)
    }

    private var searchResults: some View {
        Group {
            if searchWeb {
                webResultArea
            } else {
                libraryResultArea
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var libraryResultArea: some View {
        Group {
            if libNodes.isEmpty {
                EmptyStateView(icon: "magnifyingglass",
                               title: "片库里没搜到",
                               detail: "自动片库的 \(CloudLibrary.shared.count) 部里没有「\(keyword)」。\n可能这部还没同步进片库，去网盘全盘搜一遍试试。",
                               actionTitle: "网盘全盘搜") {
                    searchWeb = true
                    Task { @MainActor in startWebSearch(force: true) }
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(libNodes) { n in
                            resultRow(hit(from: n))
                        }
                        Button {
                            searchWeb = true
                            Task { @MainActor in startWebSearch(force: true) }
                        } label: {
                            Text("片库里就这些 · 去网盘全盘再搜一遍")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundColor(Theme.gold)
                                .padding(.vertical, 12)
                                .frame(maxWidth: .infinity)
                                .background(RoundedRectangle(cornerRadius: 11).stroke(Theme.gold.opacity(0.45), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 30)
                }
            }
        }
    }

    private var webResultArea: some View {
        Group {
            if !Cloud115.shared.isLoggedIn && !webBusy {
                if canAutoLogin115 {
                    EmptyStateView(icon: "icloud.and.arrow.down",
                                   title: "正在用这台设备存的账号登录 115",
                                   detail: "包里的账号密码已经填好，客户端在后台自己登，不用你扫码、不用输密码。\n登好了这里直接出结果；「片库」那栏是本地搜索，本来就不用登录。\n\n当前：\(auto115.lastMessage.isEmpty ? "正在启动…" : auto115.lastMessage)",
                                   secondaryTitle: "手动扫码 / 换账号",
                                   secondaryAction: {
                                       loginAuto = false
                                       showLogin = true
                                   },
                                   actionTitle: auto115.running ? "正在登…" : "再试一次",
                                   action: {
                                       Task {
                                           _ = await Cloud115.shared.prepareCloud(wait: 14, reason: "搜网盘")
                                           await performWebSearch(keyword)
                                       }
                                   })
                } else {
                    EmptyStateView(icon: "icloud.slash",
                                   title: "网盘搜索要登录 115",
                                   detail: "搜已扫进片库的「\(keyword)」不用登录，切回「片库」那栏就行。\n要搜网盘里的全部文件，先登录一次。",
                                   actionTitle: "登录 115") {
                        loginAuto = false
                        showLogin = true
                    }
                }
            } else if webBusy {
                VStack(spacing: 10) {
                    ProgressView().tint(Theme.gold)
                    Text("正在网盘里搜「\(keyword)」…")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let msg = webError {
                if Self.looksLikeVerify(msg) {
                    EmptyStateView(icon: "lock.shield",
                                   title: "115 要验证这个号",
                                   detail: "搜索被 115 挡了，它说的是「\(msg)」。\n这不是网络问题、也不是登录过期，点下面走完验证就正常了。",
                                   actionTitle: "去 115 验证") {
                        showVerify = true
                    }
                } else {
                    EmptyStateView(icon: "exclamationmark.icloud",
                                   title: msg.contains("自动登录") ? "115 正在自动登录" : "网盘没响应",
                                   detail: msg,
                                   actionTitle: "再搜一次") {
                        Task { @MainActor in startWebSearch(force: true) }
                    }
                }
            } else if webHits.isEmpty {
                EmptyStateView(icon: "tray",
                               title: "网盘里也没搜到",
                               detail: "115 全盘搜「\(keyword)」没有视频文件。\n换个番号或片名的关键字再试；片名片段比整句好搜。",
                               actionTitle: "回片库") {
                    searchWeb = false
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(webHits) { f in
                            resultRow(hit(fromWeb: f))
                        }
                        Text("网盘里命中 \(webHits.count) 部 · 只列视频文件")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dim.opacity(0.7))
                            .padding(.top, 6)
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 30)
                }
            }
        }
    }

    private func hit(from n: CloudLibrary.Node) -> Hit {
        let tag: String
        switch n.cat {
        case "115·Lada":   tag = "Jasna"   // Lada / Jasna 都归这一路
        case "115·LTX":    tag = "LTX"
        case "115·4K无码": tag = "4K"
        case "115·欧美":   tag = "欧美"
        case "115·卡卡中文字幕": tag = "卡卡中字"
        case "国产":       tag = "国产"
        default:           tag = "破解"
        }
        return Hit(pickcode: n.id,
                   title: n.title,
                   code: n.code,
                   tag: tag,
                   sub: [n.date, n.res, n.folder].filter { !$0.isEmpty }.joined(separator: " · "),
                   size: n.size)
    }

    private func hit(fromWeb f: CloudFile) -> Hit {
        let title = f.displayTitle
        return Hit(pickcode: f.pickcode,
                   title: title,
                   code: CloudLibrary.codeOf(title),
                   tag: f.is4K ? "4K" : "",
                   sub: f.studio,
                   size: f.size)
    }

    private func resultRow(_ h: Hit) -> some View {
        Button {
            searchFocused = false
            playingFile = CloudFile(pickcode: h.pickcode, name: h.title, size: h.size, isVideo: true)
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.08))
                    Image(systemName: "play.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Theme.gold)
                }
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 5) {
                    Text(h.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 7) {
                        if !h.code.isEmpty {
                            Text(h.code)
                                .font(.system(size: 10, weight: .heavy))
                                .foregroundColor(.black)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Theme.gold))
                        }
                        if !h.tag.isEmpty {
                            Text(h.tag)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(Theme.gold)
                        }
                        if !h.sub.isEmpty {
                            Text(h.sub)
                                .font(.system(size: 10))
                                .foregroundColor(Theme.dim)
                                .lineLimit(1)
                        }
                        if !h.sizeText.isEmpty {
                            Text(h.sizeText)
                                .font(.system(size: 10))
                                .foregroundColor(Theme.dim.opacity(0.85))
                        }
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Theme.dim.opacity(0.5))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 11).fill(Color.white.opacity(0.04)))
        }
        .buttonStyle(.plain)
    }

    private func clearSearch() {
        searchTask?.cancel()
        searchText = ""
        libNodes = []
        webHits = []
        webError = nil
        webSearched = ""
        webBusy = false
        searchWeb = false
        searchFocused = false
    }

    /// 输入变化：片库这一路当场出结果（纯本地），网盘那一路防抖 0.5 秒再发，
    /// 免得打一个字就怼一次接口。
    @MainActor private func scheduleSearch() {
        let kw = keyword
        searchTask?.cancel()
        guard !kw.isEmpty else {
            libNodes = []
            webHits = []
            webError = nil
            webSearched = ""
            webBusy = false
            return
        }
        libNodes = CloudLibrary.shared.search(kw)
        guard searchWeb else { return }
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
            await performWebSearch(kw)
        }
    }

    @MainActor private func startWebSearch(force: Bool) {
        let kw = keyword
        guard !kw.isEmpty else { return }
        if !force, webSearched == kw, !webHits.isEmpty || webBusy { return }
        searchTask?.cancel()
        searchTask = Task { await performWebSearch(kw) }
    }

    @MainActor private func performWebSearch(_ kw: String) async {
        // 没登录态也不用你动手：searchFiles 内部会用本机存的账号在后台登，登好了接着搜
        webBusy = true
        webError = nil
        do {
            let list = try await Cloud115.shared.searchFiles(keyword: kw)
            guard keyword == kw else { return }
            webHits = list
            webSearched = kw
            webBusy = false
        } catch {
            guard keyword == kw else { return }
            webError = (error as? LocalizedError)?.errorDescription ?? "搜不到，再试一次"
            webBusy = false
        }
    }

    /// 自动片库：115 里加了新片，点一下就能同步进片单
    private var libraryBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 12))
                .foregroundColor(Theme.gold)
            VStack(alignment: .leading, spacing: 2) {
                CloudLibraryLiveCounts(busy: libraryBusy, mountText: mountText)
                if !libraryBusy, !CloudLibrary.shared.kakaScanNote.isEmpty {
                    Button {
                        UIPasteboard.general.string = CloudLibrary.shared.kakaScanNote
                        kakaNoteCopied = true
                    } label: {
                        Text(kakaNoteCopied
                             ? "\(CloudLibrary.shared.kakaScanNote) · 已复制"
                             : CloudLibrary.shared.kakaScanNote)
                            .font(.system(size: 10))
                            .foregroundColor(Theme.gold.opacity(0.85))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                }
                if !libraryBusy, !CloudLibrary.shared.packScanNote.isEmpty {
                    Text(CloudLibrary.shared.packScanNote)
                        .font(.system(size: 10))
                        .foregroundColor(Theme.gold.opacity(0.85))
                        .lineLimit(2)
                }
                if !libraryBusy, !freeText.isEmpty {
                    Text(freeText)
                        .font(.system(size: 10))
                        .foregroundColor(Theme.gold.opacity(0.85))
                        .lineLimit(1)
                }
                if doctorBusy || !doctorText.isEmpty {
                    Text(doctorBusy ? (CloudPlayDoctor.shared.progress.isEmpty ? "正在体检…" : CloudPlayDoctor.shared.progress)
                                    : doctorText)
                        .font(.system(size: 10))
                        .foregroundColor(doctorBusy ? Theme.dim : Theme.gold.opacity(0.9))
                        .lineLimit(1)
                }
                if CloudLibrary.shared.hiddenCount > 0 {
                    Button {
                        CloudPlayDoctor.shared.clear()
                        doctorText = ""
                        Task {
                            await store.reload()
                        }
                    } label: {
                        Text("已自动隐藏 \(CloudLibrary.shared.hiddenCount) 部播不了的 · 点这里全部恢复")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.gold.opacity(0.7))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 6)
            Button {
                showMounts = true
            } label: {
                Text(mountCount == 0 ? "挂载目录" : "挂载 \(mountCount)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 5)
                    .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button {
                syncLibrary()
            } label: {
                Text(libraryBusy ? (syncStage.isEmpty ? "同步中" : syncStage)
                                 : (Cloud115.shared.isLoggedIn ? "同步片库" : "登录并同步"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(libraryBusy ? Theme.dim : .black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().fill(libraryBusy ? Color.white.opacity(0.08) : Theme.gold))
            }
            .buttonStyle(.plain)

            Button {
                guard !doctorBusy else { return }
                doctorBusy = true
                doctorText = ""
                Task {
                    await CloudPlayDoctor.shared.run(limit: 30)
                    doctorText = CloudPlayDoctor.shared.progress
                    doctorBusy = false
                }
            } label: {
                Text(doctorBusy ? "检测中" : "播放体检")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(doctorBusy ? Theme.dim : Theme.gold)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().stroke(doctorBusy ? Theme.dim.opacity(0.4) : Theme.gold.opacity(0.7), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Button {
                showCleanup = true
            } label: {
                Text(CloudLibrary.shared.removedInLibrary > 0
                     ? "清理 \(CloudLibrary.shared.removedInLibrary)"
                     : "清理")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(Theme.gold)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 22)
        .padding(.bottom, 8)
        .sheet(isPresented: $showCleanup) {
            LibraryCleanupView()
                .environmentObject(store)
        }
    }

    private var breadcrumb: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(path.enumerated()), id: \.offset) { idx, item in
                    Button {
                        path = Array(path.prefix(idx + 1))
                        Task { await load() }
                    } label: {
                        Text(item.0)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(idx == path.count - 1 ? .black : Theme.dim)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(
                                Capsule().fill(idx == path.count - 1 ? Theme.gold : Color.white.opacity(0.07))
                            )
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
                Button {
                    Task { await load() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.dim)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 10)
        }
    }

    private var studioBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(studios, id: \.self) { s in
                    Button {
                        studioFilter = s
                    } label: {
                        Text(s)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(studioFilter == s ? .black : Theme.dim)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(studioFilter == s ? Theme.gold : Color.white.opacity(0.06)))
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 10)
        }
    }

    private var listArea: some View {
        Group {
            if loading {
                ProgressView().tint(Theme.gold).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error {
                // 115 要验证这个号的时候，它的原话里带「验证 / 账号异常」。
                // 以前这种一律显示成「115 没响应」，按钮是「重新登录」——
                // 重扫一百次也没用，它要的是验证，不是登录。
                if Self.looksLikeVerify(error) {
                    EmptyStateView(icon: "lock.shield",
                                   title: "115 要验证这个号",
                                   detail: "这不是网络问题、也不是登录过期。「\(error)」\n点下面「去 115 验证」，把那页走完；要是那页走不动，就点「手机扫码登录」，用 115 App 扫一次，换一份它肯认的登录态。\n\(buildTag)",
                                   secondaryTitle: "手机扫码登录",
                                   secondaryAction: {
                                       loginAuto = false
                                       showLogin = true
                                   },
                                   actionTitle: "去 115 验证") {
                        showVerify = true
                    }
                } else if Self.isWAF(error) {
                    // 115 的风控把这次请求判成「自动程序」直接拦了。
                    // 重扫登录态没用（它挡的不是身份，是这台设备/这条网络的请求），
                    // 所以只给两条真管用的路：换网络，或者等冷却。
                    EmptyStateView(icon: "hand.raised.slash",
                                   title: "115 这次拦了",
                                   detail: "\(error)\n\n\(buildTag)",
                                   secondaryTitle: "重新登录",
                                   secondaryAction: {
                                       loginAuto = false
                                       showLogin = true
                                   },
                                   actionTitle: Cloud115.wafRemaining > 0 ? "换好网络后再试" : "再试一次") {
                        // 用户自己动手了：把冷作废，让他试这一下（换了网络就通了）
                        Cloud115.clearWAFCooling()
                        Task { await load() }
                    }
                } else if Self.isNetworkish(error) {
                    // 被 115 挡了 / 网络不通：这时候「重新登录」是错的路子（重扫也没用）。
                    // 卡片上照实写它回的是什么，主按钮给「重试」。
                    EmptyStateView(icon: "network.slash",
                                   title: "115 没给数据",
                                   detail: "\(error)\n\n\(buildTag)",
                                   secondaryTitle: "重新登录",
                                   secondaryAction: {
                                       loginAuto = false
                                       showLogin = true
                                   },
                                   actionTitle: "重试") {
                        Task { await load() }
                    }
                } else {
                    EmptyStateView(icon: "exclamationmark.icloud",
                                   title: "115 没响应",
                                   detail: "\(error)\n\n\(buildTag)",
                                   actionTitle: "重新登录") {
                        loginAuto = false
                        showLogin = true
                    }
                }
            } else if folders.isEmpty && visibleFiles.isEmpty {
                EmptyStateView(icon: "tray", title: "这个目录是空的", detail: "换个目录看看。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        if let note = zeroSizeNote {
                            zeroSizeBanner(note)
                        }
                        ForEach(folders) { f in
                            folderRow(f)
                        }
                        ForEach(visibleFiles) { f in
                            fileRow(f)
                        }
                    }
                    .padding(.horizontal, 22)
                    .padding(.bottom, 30)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func folderRow(_ f: CloudFile) -> some View {
        Button {
            path.append((f.name, f.pickcode))
            studioFilter = "全部"
            Task { await load() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 18))
                    .foregroundColor(Theme.gold.opacity(0.85))
                Text(f.name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(Theme.text)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Theme.dim.opacity(0.6))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 13)
            .background(RoundedRectangle(cornerRadius: 11).fill(Color.white.opacity(0.05)))
        }
        .buttonStyle(.plain)
    }

    private func fileRow(_ f: CloudFile) -> some View {
        Button {
            playingFile = f
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.08))
                    Image(systemName: "play.fill")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(Theme.gold)
                }
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 4) {
                    Text(f.displayTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(Theme.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 8) {
                        if !f.studio.isEmpty {
                            Text(f.studio)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Theme.gold))
                        }
                        if f.is4K {
                            Text("4K")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundColor(Theme.gold)
                        }
                        Text(f.sizeText)
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dim)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(Theme.dim.opacity(0.5))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 11).fill(Color.white.opacity(0.04)))
        }
        .buttonStyle(.plain)
    }

    /// 115 那句话是不是在说「这个号要验证」
    static func looksLikeVerify(_ s: String) -> Bool {
        Cloud115.isVerifyTalk(s)
    }

    private func load(allowRepair: Bool = true, attempt: Int = 0) async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let result = try await Cloud115.shared.listFolder(cid: currentCID)
            apply(result)
        } catch {
            let msg = Cloud115.humanError(error)
            // 115 说「登录超时 / 请重新登录」的时候，多半是本机这份登录态被它作废了，
            // 不是真没登录：拿包里那份预置登录态顶一次，顶上就当没事发生，接着把目录列出来。
            // 只在第一次失败时修，修完还失败就照实报，别死循环。
            if allowRepair, Cloud115Session.isAuthError(msg),
               await Cloud115PresetSession.shared.adopt(force: true) {
                await Cloud115.shared.keepAlive(force: true)
                loggedIn = Cloud115.shared.isLoggedIn
                verifiedText = Cloud115Session.shared.verifiedText
                if loggedIn {
                    await load(allowRepair: false, attempt: attempt)
                    return
                }
            }
            // 网络 / 被挡这一类的，自己再试两次再喊人：115 偶尔回一张拦截页，
            // 隔一两秒重来就正常了。点一下「重试」才发现其实没事，很烦。
            //
            // 但「被风控拦了」这一类绝不自动重试：115 是按次数加罚的，
            // 我们在这儿替用户连打三次，等于把他的封禁时间翻几倍。
            if attempt < 2, Self.isNetworkish(msg), !Self.looksLikeVerify(msg), !Self.isWAF(msg) {
                try? await Task.sleep(nanoseconds: UInt64(attempt == 0 ? 1_500_000_000 : 4_000_000_000))
                await load(allowRepair: false, attempt: attempt + 1)
                return
            }
            self.error = msg
        }
    }

    /// 这条错是不是「115 的风控把这次请求挡了」
    static func isWAF(_ s: String) -> Bool {
        for k in ["把这一趟请求挡了", "还在拦这条网络", "自动程序",
                  "waf_agent_protection", "REQUEST_BLOCKED"] where s.contains(k) {
            return true
        }
        return false
    }

    /// 这条错是「网络 / 被 115 挡了」这一类：值得自己重试，不该一上来就叫用户去重新登录
    static func isNetworkish(_ s: String) -> Bool {
        for k in ["HTTP ", "连不上", "连 115 超时", "没网", "网络", "找不到 115", "解析失败",
                  "回的是网页", "不是数据", "没给正经回包"] where s.contains(k) {
            return true
        }
        return false
    }

    /// 底部那行小字：哪一个构建在跑。截图一发，就知道装的是不是这一版。
    private var buildTag: String {
        let info = Bundle.main.infoDictionary
        let v = (info?["CFBundleShortVersionString"] as? String) ?? "?"
        let b = (info?["CFBundleVersion"] as? String) ?? "?"
        return "构建 \(v) (\(b))"
    }

    /// 列表落地：七家之外的老系列（Slayed、Vixen Plus）不进列表，跟主库保持一致
    private func apply(_ result: (folders: [CloudFile], files: [CloudFile])) {
        folders = result.folders
        let list = result.files.filter { f in
            let n = f.name.lowercased()
            return !n.contains("slayed")
                && !n.contains("vixenplus")
                && !n.contains("vixen plus")
                && !n.contains("vixen+")
        }
        files = list
        studiosList = Self.makeStudios(list)
    }
}

// MARK: - 115 播放

struct CloudPlayerScreen: View {
    let file: CloudFile
    @Environment(\.dismiss) private var dismiss

    @State private var url: URL?
    @State private var error: String?
    @State private var loading = true
    /// 115 那边现在走到哪一步了，直接显示在转圈下面
    @State private var phase = "正在取 115 的播放地址…"
    /// 等太久就把「备用源」「浏览器播」亮出来，别让人干等
    @State private var slowHint = false
    @State private var showLogin = false
    @State private var showWeb = false
    @State private var copied = false
    @StateObject private var engine = PlayerEngine()

    // 115 这条播不出来时按番号往下兜：先 missav，再全网免账号站（只认 1080 / 4K）。
    // 客户端里不管从哪儿点开的片，播不了都得有人接住，不能停在这一页。
    @State private var missavURL: URL?
    /// 兜上来的是哪一级：missav 还是全网抓源
    @State private var rescueBadge = "missav 兜底"
    /// 全网抓来那条要带的头
    @State private var rescueHeaders: String?
    @State private var missavNote = ""
    @State private var missavBusy = false
    @State private var rescueDone = false
    @State private var sessionID = 0
    @State private var frameCheck: DispatchWorkItem?

    // 底部控制条（大粗进度条）这一套。
    // 以前这一页压根没有控制条：从 115 库点进来只剩画面和手势提示，
    // 屏幕上找不到进度条、也拖不动，看着就像「进度条丢了」。
    @State private var barSize = KernelSettings.barSize
    @State private var controlsVisible = true
    @State private var hideWork: DispatchWorkItem?
    @State private var scrubbing = false
    @State private var scrubTo: Double = 0

    // 字幕：进页面自动配一条，配不到就留个入口手动搜
    @State private var subPath: String?
    @State private var subConf: Int = 0
    @State private var subText: String = ""
    @State private var subNote: String = ""
    @State private var subBusy = false
    @State private var subMissed = false
    @State private var showSubPanel = false
    @State private var subQuery = ""
    @State private var subTip: String?
    // 同一个文件夹里有哪些字幕：自动认不出片名时直接列出来手点，不用猜该叫什么名字
    @State private var subFiles: [CloudFile] = []
    @State private var subFilesBusy = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let playing = missavURL ?? url {
                MPVSurface(url: playing,
                           startAt: 0,
                           subtitleCandidates: subPath.map { [$0] } ?? [],
                           engine: engine,
                           extraHeaders: missavURL != nil
                            ? (rescueHeaders ?? MissAVSource.shared.mpvHeaders)
                            : Cloud115.shared.playbackHeaders)
                    .id("\(sessionID)-\(playing.absoluteString)")
                    .ignoresSafeArea()
                    // 内核那块画面只负责出图像，触摸全交给上面的手势层，
                    // 不然点画面 / 拖进度会被 UIKit 那层吃掉，表现就是「点了没反应」
                    .allowsHitTesting(false)

                PlaybackGestureLayer(engine: engine,
                                     onSingleTap: { toggleCloudControls() },
                                     onGestureEnded: { showCloudControls() },
                                     onEdgeSwipeBack: { dismiss() })
                    .ignoresSafeArea()

                if missavURL != nil {
                    VStack {
                        HStack {
                            Text(rescueBadge)
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Theme.gold))
                            if !missavNote.isEmpty {
                                Text(missavNote)
                                    .font(.system(size: 10))
                                    .foregroundColor(.white.opacity(0.75))
                                    .lineLimit(2)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 104)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            } else if loading {
                VStack(spacing: 14) {
                    ProgressView().tint(Theme.gold).scaleEffect(1.3)
                    Text(phase)
                        .font(.system(size: 13))
                        .foregroundColor(Theme.dim)
                        .multilineTextAlignment(.center)

                    if !missavNote.isEmpty {
                        Text(missavNote)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.gold.opacity(0.9))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 44)
                    }

                    // 十几秒还没出来就别让人干等：备用源和浏览器播直接摆出来
                    if slowHint {
                        HStack(spacing: 10) {
                            Button {
                                Task { await useBackupSource() }
                            } label: {
                                Text("改用备用源")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 9)
                                    .background(Capsule().fill(Theme.gold))
                            }
                            .buttonStyle(.plain)

                            Button {
                                showWeb = true
                            } label: {
                                Text("浏览器播")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(Theme.gold)
                                    .padding(.horizontal, 20)
                                    .padding(.vertical, 9)
                                    .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                        Text("备用源是 missav / 全网免账号源，画质可能低一档，但不用等 115")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.dim.opacity(0.8))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 50)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "icloud.slash")
                        .font(.system(size: 30))
                        .foregroundColor(Theme.gold)
                    Text("115 没给出播放地址")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.text)
                    Text(error ?? "115 没给播放地址")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                        .multilineTextAlignment(.center)

                    if file.size <= 0 {
                        Text("顺带一句：这一条 115 没报大小（0 字节）。这种多半是回收站恢复、或者刚转存还没落地的空壳条目——名字和地址都有，流是空的。去 115 网页端看一下这个文件多大：那边也是 0 或者打不开，就是这个原因，重新恢复/重新转存一次就好。")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.gold.opacity(0.9))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 40)
                    }

                    if !missavNote.isEmpty {
                        Text(missavNote)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.gold.opacity(0.9))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 40)
                    }

                    VStack(spacing: 9) {
                        HStack(spacing: 10) {
                            Button {
                                Task { await resolve() }
                            } label: {
                                Text("重试")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 24)
                                    .padding(.vertical, 9)
                                    .background(Capsule().fill(Theme.gold))
                            }
                            .buttonStyle(.plain)

                            Button {
                                showWeb = true
                            } label: {
                                Text("浏览器播")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 22)
                                    .padding(.vertical, 9)
                                    .background(Capsule().fill(Theme.gold.opacity(0.85)))
                            }
                            .buttonStyle(.plain)
                        }

                        HStack(spacing: 10) {
                            Button {
                                showLogin = true
                            } label: {
                                Text("重新登录 115")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(Theme.gold)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                            }
                            .buttonStyle(.plain)

                            Button {
                                UIPasteboard.general.string = file.displayTitle
                                copied = true
                            } label: {
                                Text(copied ? "已复制" : "复制片名")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(Theme.gold)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(26)
                .background(RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.85)))
                .padding(.horizontal, 50)
            }

            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 42, height: 42)
                            .background(Circle().fill(Color.black.opacity(0.5)))
                    }
                    .buttonStyle(.plain)

                    Text(file.displayTitle)
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Spacer()

                    Button {
                        if subQuery.isEmpty {
                            // 直接填 file.code 对欧美片是空的，填出来等于没填；
                            // 用专门的提示词：JAV 给番号，欧美片给「人名」这类能搜的词
                            subQuery = SubtitleAuto.searchHint(file.name, code: file.code)
                        }
                        showSubPanel = true
                        Task { await loadFolderSubs() }
                    } label: {
                        HStack(spacing: 5) {
                            if subBusy {
                                ProgressView().tint(.black).scaleEffect(0.7)
                            } else {
                                Image(systemName: "text.bubble.fill")
                                    .font(.system(size: 11, weight: .bold))
                            }
                            Text(subBusy ? "找字幕" : (subPath == nil ? "字幕" : "中字 \(subConf)%"))
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundColor(subPath == nil ? .white : .black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(subPath == nil
                                                   ? Color.black.opacity(0.5)
                                                   : Theme.gold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                Spacer()
            }

            // 播放中才有控制条：展开时是能拖的大进度条，收起后底部留一条细线。
            // 两条点一下都能把控制条叫回来。
            if (missavURL ?? url) != nil, !showSubPanel {
                if controlsVisible {
                    cloudBottomBar
                        .transition(.opacity)
                } else {
                    cloudMiniBar
                        .transition(.opacity)
                }
            }

            if showSubPanel {
                subtitlePanel
            }
        }
        .statusBarHidden(true)
        .fullScreenCover(isPresented: $showLogin) {
            Login115View(autoRun: true)
        }
        .fullScreenCover(isPresented: $showWeb) {
            Cloud115WebPlayScreen(pickcode: file.pickcode,
                                  title: file.displayTitle,
                                  subtitleSRT: subText)
        }
        // 单线路铁律：浏览器播一打开，先把原生这条彻底停掉（不是暂停），
        // 同一部片不允许两条线路同时拉流。关掉浏览器播就重新载入这一条，接着看。
        .onChange(of: showWeb) { on in
            if on {
                engine.stopNativePlayback()
                frameCheck?.cancel()
            } else {
                engine.state.failed = nil
                sessionID += 1
                startFrameCheck()
            }
        }
        .task {
            // 设置里改过进度条粗细，进这一页按最新的画
            barSize = KernelSettings.barSize
            applyCloudSubPosition()
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                if self.loading { self.slowHint = true }
            }
            await resolve()
            await autoSubtitle()
            startFrameCheck()
        }
        .onChange(of: engine.state.failed) { msg in
            guard msg != nil else { return }
            Task { await rescueMissAV("这条流播不了") }
        }
        .onChange(of: url) { _ in
            showCloudControls()
            applyCloudSubPosition()
        }
        .onChange(of: missavURL) { _ in
            showCloudControls()
            applyCloudSubPosition()
        }
        .onChange(of: controlsVisible) { _ in applyCloudSubPosition() }
        .onChange(of: engine.state.duration) { d in
            // 片长一读到就把控制条亮一次（这时候人往往已经等了几秒）
            if d > 1 {
                showCloudControls()
                // 视口这时才定下来，再落一次字幕位置，免得进页面那一瞬间设的被丢掉
                applyCloudSubPosition()
            }
        }
        .onChange(of: showSubPanel) { open in
            if !open { showCloudControls() }
        }
        .onChange(of: engine.state.paused) { paused in
            if paused { showCloudControls() } else { scheduleCloudHide() }
        }
        .onChange(of: engine.state.embeddedChineseSub) { yes in
            // 内核报出「片子里自带中文轨」：把手上的外挂字幕撤掉，用它自己那条
            guard yes, Defaults.skipExternalWhenEmbedded else { return }
            if subPath != nil {
                engine.removeExternalSubtitle()
                subPath = nil
                subText = ""
                subConf = 0
                subNote = "片子自带中文字幕轨 · 不挂外挂字幕"
                subTip = "这部自带中文字幕，外挂的已撤掉"
            } else {
                subConf = 0
                subNote = "片子自带中文字幕轨 · 不挂外挂字幕"
                subTip = "这部自带中文字幕，用片子里那条"
            }
            engine.setSubVisible(true)
        }
        .onDisappear {
            frameCheck?.cancel()
            hideWork?.cancel()
        }
        .onChange(of: showLogin) { open in
            if !open, url == nil { Task { await resolve() } }
        }
    }

    // MARK: - 底部控制条（大粗进度条）

    private func nudgeCloudSubPos(_ delta: Int) {
        KernelSettings.subPos = KernelSettings.subPos + delta
        applyCloudSubPosition()
        subTip = KernelSettings.subPos >= 100 ? "字幕已贴到最底" : "字幕位置：\(KernelSettings.subPos)"
    }

    /// 字幕纵向位置：和别的播放页共用同一个基准值（设置 → 播放 →「位置」）。
    /// 控制条展开时往上让 12 档避开按钮排，收起时只让 3 档，基本贴着画面底。
    private func applyCloudSubPosition() {
        let stored = Double(KernelSettings.subPos)
        let lift: Double = controlsVisible ? 12 : 3
        engine.setSubPosition(Int(max(55, min(100, stored - lift))))
    }

    private func cloudTimeText(_ s: Double) -> String {
        guard s.isFinite, s >= 0, s < 360_000 else { return "--:--" }
        let total = Int(s.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec)
                     : String(format: "%02d:%02d", m, sec)
    }

    /// 现在该显示哪个时间：拖的时候跟着手指，没拖就看内核
    private var cloudNow: Double {
        if scrubbing { return scrubTo }
        return engine.state.seeking ? engine.state.seekTarget : engine.state.time
    }

    private func showCloudControls() {
        if !controlsVisible {
            withAnimation(.easeInOut(duration: 0.2)) { controlsVisible = true }
        }
        scheduleCloudHide()
    }

    /// 点一下画面：有就收，没有就叫出来
    private func toggleCloudControls() {
        if controlsVisible {
            hideWork?.cancel()
            withAnimation(.easeInOut(duration: 0.22)) { controlsVisible = false }
        } else {
            showCloudControls()
        }
    }

    private func scheduleCloudHide() {
        hideWork?.cancel()
        // 设置里开了「控制条常显」：一直挂着，不自己收
        if KernelSettings.controlsAlwaysOn { return }
        // 暂停、正在拖、字幕面板开着，都不收
        if scrubbing || showSubPanel { return }
        if engine.state.paused, engine.state.duration > 1 { return }
        // 片长还没读到 = 刚进来还在起流，多给两秒，别刚亮就黑
        let delay: Double = engine.state.duration > 1 ? 3.6 : 6.0
        let work = DispatchWorkItem { [self] in
            guard !scrubbing, !showSubPanel else { return }
            withAnimation(.easeInOut(duration: 0.25)) { controlsVisible = false }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private var cloudTrackHeight: CGFloat {
        // 比细条粗一档，手指好按，看着也是「大粗进度条」
        max(5, barSize.thinHeight * 2)
    }

    private var cloudBottomBar: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Text(cloudTimeText(cloudNow))
                        .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                        .foregroundColor(.white)
                        .frame(width: 66, alignment: .trailing)

                    cloudSlider

                    Text(engine.state.duration > 1 ? cloudTimeText(engine.state.duration) : "--:--")
                        .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                        .foregroundColor(Theme.dim)
                        .frame(width: 66, alignment: .leading)
                }

                HStack(spacing: 22) {
                    cloudIconButton("gobackward.15") { engine.skip(-15); showCloudControls() }

                    Button {
                        engine.togglePause()
                        showCloudControls()
                    } label: {
                        Image(systemName: engine.state.paused ? "play.fill" : "pause.fill")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 58, height: 58)
                            .background(Circle().fill(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)

                    cloudIconButton("goforward.15") { engine.skip(15); showCloudControls() }

                    // 一键拉伸全屏（手动开）：按一下画面铺满整块屏，再按一下还原。
                    // 跟主页那几个专区的播放器是同一颗按钮、同一套行为。
                    cloudIconButton(engine.stretchFill ? "rectangle.compress.vertical"
                                                       : "rectangle.expand.vertical") {
                        engine.toggleStretchFull()
                        showCloudControls()
                    }

                    cloudIconButton("text.bubble.fill") {
                        if subQuery.isEmpty {
                            // 直接填 file.code 对欧美片是空的，填出来等于没填；
                            // 用专门的提示词：JAV 给番号，欧美片给「人名」这类能搜的词
                            subQuery = SubtitleAuto.searchHint(file.name, code: file.code)
                        }
                        showSubPanel = true
                        Task { await loadFolderSubs() }
                    }

                    Spacer(minLength: 8)

                    Menu {
                        ForEach([0.75, 1.0, 1.25, 1.5, 2.0], id: \.self) { v in
                            Button(String(format: "%gx", v)) {
                                engine.setSpeed(v)
                                showCloudControls()
                            }
                        }
                    } label: {
                        Text(String(format: "%gx", engine.speed))
                            .font(.system(size: 12, weight: .bold).monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 38)
                            .background(Capsule().fill(Color.white.opacity(0.16)))
                    }
                }
            }
            .padding(.horizontal, 26)
            .padding(.top, 18)
            .padding(.bottom, 20)
            .background(
                LinearGradient(colors: [.clear, Color.black.opacity(0.86)],
                               startPoint: .top, endPoint: .bottom)
            )
        }
        .ignoresSafeArea()
    }

    private func cloudIconButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 48, height: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var cloudSlider: some View {
        let dur = engine.state.duration
        let known = dur > 1
        let p = CGFloat(known ? min(1, max(0, cloudNow / dur)) : 0)
        return GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let th = cloudTrackHeight
            let knob = scrubbing ? barSize.knobActive : barSize.knob
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: th)
                    .frame(maxHeight: .infinity, alignment: .center)

                Capsule()
                    .fill(Theme.gold)
                    .frame(width: known ? max(th, w * p) : 0, height: th)
                    .frame(maxHeight: .infinity, alignment: .center)

                Circle()
                    .fill(Color.white)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.4), radius: 3)
                    .offset(x: known ? min(w - knob, max(0, w * p - knob / 2)) : 0)
                    .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard known else { return }
                        hideWork?.cancel()
                        scrubbing = true
                        scrubTo = min(dur, max(0, Double(v.location.x / w) * dur))
                    }
                    .onEnded { v in
                        guard known else {
                            scrubbing = false
                            showCloudControls()
                            return
                        }
                        let t = min(dur, max(0, Double(v.location.x / w) * dur))
                        scrubTo = t
                        engine.seek(to: t)
                        scrubbing = false
                        showCloudControls()
                    }
            )
        }
        .frame(height: max(28, barSize.trackHeight))
    }

    /// 收起之后底部那条细线：永远占着位置，点一下就能把控制条叫回来
    private var cloudMiniBar: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            HStack(spacing: 10) {
                Text(cloudTimeText(engine.state.time))
                    .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 62, alignment: .trailing)

                GeometryReader { geo in
                    let w = max(geo.size.width, 1)
                    let dur = engine.state.duration
                    let p = CGFloat(dur > 1 ? min(1, max(0, engine.state.time / dur)) : 0)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.2))
                            .frame(height: barSize.thinHeight)
                        Capsule()
                            .fill(Theme.gold.opacity(0.95))
                            .frame(width: max(2, w * p), height: barSize.thinHeight)
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(height: barSize.thinHeight)

                Text(engine.state.duration > 1 ? cloudTimeText(engine.state.duration) : "--:--")
                    .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.7))
                    .frame(width: 62, alignment: .leading)
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 14)
            .background(
                LinearGradient(colors: [.clear, Color.black.opacity(0.5)],
                               startPoint: .top, endPoint: .bottom)
            )
            .contentShape(Rectangle())
            .onTapGesture { showCloudControls() }
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { v in
                        // 从底部往上划一把，也算叫控制条
                        if v.translation.height < -10 { showCloudControls() }
                    }
            )
        }
        .ignoresSafeArea()
    }

    private func resolve() async {
        loading = true
        error = nil
        slowHint = false
        phase = "正在取 115 的播放地址…"
        do {
            // 取流这条链最多 14 秒，到点它会自己收手报「迟迟没回音」，
            // 不会再像以前那样挂着转两分多钟让人以为卡死
            let u = try await Cloud115.shared.playURL(pickcode: file.pickcode) { p in
                DispatchQueue.main.async { self.phase = p }
            }
            self.url = u
            loading = false
            return
        } catch {
            self.error = (error as? LocalizedError)?.errorDescription ?? "取不到播放地址"
        }
        // 115 这条路没给出地址：按番号去 missav / 全网找同一部，别把这一页晾着
        phase = "115 没给出地址，正在找备用源…"
        await rescueMissAV(error ?? "115 没给出播放地址")
        loading = false
    }

    /// 转圈界面那颗「改用备用源」：不等 115 了，直接去找同一部的免账号源
    private func useBackupSource() async {
        guard missavURL == nil, !missavBusy else { return }
        phase = "正在找备用源…"
        await rescueMissAV(error ?? "等 115 太久了，先走备用源")
    }

    /// 115 这条播不出来 → 按文件名里的番号去 missav 找同一部。
    /// 认不出番号就明说，不瞎搜一部不相干的顶上。
    private func rescueMissAV(_ why: String) async {
        guard !rescueDone, missavURL == nil else { return }
        rescueDone = true
        missavBusy = true
        defer { missavBusy = false }
        let code = file.code
        guard !code.isEmpty else {
            missavNote = "文件名里没认出番号，免账号站只能按番号找"
            return
        }

        // 第一档：片源站实时取源。
        // 115 这边黑屏的片子有两类：115 没转好码、或者直链被风控按住。
        // 不管哪种，只要番号在片源站上，那儿给的就是一条现签的 m3u8，
        // 比往下走去 missav / 全网快，而且画质常常更好。
        missavNote = "\(why)，正在片源站上要一条现的…"
        if let hit = await RealtimeSource.shared.resolve(code: code) {
            rescueBadge = "实时源"
            rescueHeaders = hit.headers
            missavURL = hit.url
            missavNote = "\(code) · \(hit.res) · \(hit.provider)"
            engine.state.failed = nil
            engine.forcePlay = true
            sessionID += 1
            startFrameCheck()
            return
        }

        // 第二档：missav 上同一个番号
        missavNote = "\(why)，正在 missav 上找 \(code)…"
        let r = await FreeSource.shared.probeLive(code: code)
        if let play = r.play, let u = URL(string: play) {
            rescueBadge = "missav 兜底"
            rescueHeaders = nil
            missavURL = u
            missavNote = "\(code) · \(FreeSource.resOf(play))"
            engine.state.failed = nil
            engine.forcePlay = true
            sessionID += 1
            startFrameCheck()
            return
        }

        // 第二档：全网免账号站按番号现抓，只认 1080 / 4K
        missavNote = "\(r.error ?? "missav 上没有这部")，正在全网免账号站找…"
        let got = await FreeWebSource.shared.resolve(code: code, title: file.name)
        guard let h = got.hit, let u = URL(string: h.play) else {
            missavNote = got.note
            return
        }
        rescueBadge = "全网抓源"
        rescueHeaders = FreeWebSource.headers(for: h)
        missavURL = u
        missavNote = "\(code) · \(h.site) · \(h.res)"
        engine.state.failed = nil
        engine.forcePlay = true
        sessionID += 1
        startFrameCheck()
    }

    /// 十几秒还没画面就当这条播不了，交给上面那套兜底
    private func startFrameCheck() {
        frameCheck?.cancel()
        let work = DispatchWorkItem {
            guard missavURL == nil else { return }
            if engine.state.videoWidth > 0 { return }
            if engine.state.failed != nil { return }
            if engine.state.buffering { return }
            Task { await rescueMissAV("这条流没出画面") }
        }
        frameCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 13, execute: work)
    }

    // MARK: - 中文字幕

    private var subtitlePanel: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
                .onTapGesture { showSubPanel = false }

            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Text("中文字幕")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(Theme.text)
                    Spacer()
                    Button {
                        showSubPanel = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.dim)
                    }
                    .buttonStyle(.plain)
                }

                if subBusy {
                    HStack(spacing: 8) {
                        ProgressView().tint(Theme.gold).scaleEffect(0.8)
                        Text("正在找匹配的字幕…")
                            .font(.system(size: 12))
                            .foregroundColor(Theme.dim)
                    }
                } else if let p = subPath {
                    VStack(alignment: .leading, spacing: 3) {
                        Text((p as NSString).lastPathComponent)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(Theme.gold)
                            .lineLimit(1)
                        Text(subNote)
                            .font(.system(size: 11))
                            .foregroundColor(Theme.dim)
                    }
                } else {
                    Text(subMissed
                         ? "这部没找到匹配的中文字幕。输番号或片名再搜一次试试。"
                         : "进页面就自动找，找不到可以在这里手动搜。")
                        .font(.system(size: 12))
                        .foregroundColor(Theme.dim)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    TextField("番号 / 片名", text: $subQuery)
                        .font(.system(size: 12))
                        .foregroundColor(Theme.text)
                        .autocorrectionDisabled(true)
                        .textInputAutocapitalization(.characters)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.07)))

                    Button {
                        let q = subQuery
                        Task { await searchSubtitle(q) }
                    } label: {
                        Text("搜")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Theme.gold))
                    }
                    .buttonStyle(.plain)
                }

                // 同一个文件夹里的字幕直接列出来。
                // 自动认片靠名字，名字被改过（加后缀、换分隔符）就认不出；
                // 摆在这儿让人看一眼点一条，比反复改名字快得多。
                if subFilesBusy {
                    Text("正在看这个文件夹里有哪些字幕…")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim)
                } else if !subFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("同目录的字幕（\(subFiles.count)）· 点一条直接挂")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Theme.dim)
                        ScrollView {
                            VStack(spacing: 6) {
                                ForEach(subFiles, id: \.pickcode) { f in
                                    Button {
                                        Task { await mountFolderSub(f) }
                                    } label: {
                                        HStack(spacing: 8) {
                                            Image(systemName: "text.bubble")
                                                .font(.system(size: 11))
                                                .foregroundColor(Theme.gold)
                                            Text(f.name)
                                                .font(.system(size: 11))
                                                .foregroundColor(Theme.text)
                                                .lineLimit(1)
                                            Spacer(minLength: 6)
                                            Text(LocalVault.sizeText(f.size))
                                                .font(.system(size: 10))
                                                .foregroundColor(Theme.dim)
                                        }
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 7)
                                        .background(RoundedRectangle(cornerRadius: 8)
                                            .fill(Color.white.opacity(0.06)))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(maxHeight: 132)
                    }
                }

                HStack(spacing: 9) {
                    Button {
                        Task { await autoSubtitle(force: true) }
                    } label: {
                        Text("重新自动匹配")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                    }
                    .buttonStyle(.plain)

                    if subPath != nil {
                        Button {
                            engine.setSubVisible(false)
                            subTip = "字幕已关"
                        } label: {
                            Text("关字幕")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(Theme.gold)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(Capsule().stroke(Theme.gold.opacity(0.4), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }

                // 字幕高低当场就能调：这里跟设置里的「位置」是同一个值，
                // 改了立刻落到画面上，不用退出去改全局。
                HStack(spacing: 9) {
                    Text("字幕位置")
                        .font(.system(size: 11))
                        .foregroundColor(Theme.dim)
                    Button {
                        nudgeCloudSubPos(-4)
                    } label: {
                        Text("往上一点")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().stroke(Theme.gold.opacity(0.4), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    Button {
                        nudgeCloudSubPos(4)
                    } label: {
                        Text("往下一点")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundColor(Theme.gold)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(Capsule().stroke(Theme.gold.opacity(0.4), lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    Text("\(KernelSettings.subPos)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundColor(Theme.dim)
                }

                if let tip = subTip {
                    Text(tip)
                        .font(.system(size: 11))
                        .foregroundColor(Theme.gold.opacity(0.9))
                }
            }
            .padding(20)
            .frame(maxWidth: 430)
            .background(RoundedRectangle(cornerRadius: 16).fill(Color.black.opacity(0.94)))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Theme.gold.opacity(0.35), lineWidth: 1))
            .padding(.horizontal, 40)
        }
    }

    /// 这部片在 115 里的目录 id：自己没带就从主库反查。
    /// 从「离线 / 最近」那几排点进来时 file.folderID 是空的，
    /// 没有目录 id 就永远查不到同目录字幕——明明把字幕放进同一个文件夹也不挂。
    private var folderIDForSubs: String {
        if !file.folderID.isEmpty { return file.folderID }
        return CloudLibrary.shared.folderID(of: file.pickcode) ?? ""
    }

    @MainActor
    private func autoSubtitle(force: Bool = false) async {
        if subBusy { return }
        if subPath != nil && !force { return }
        // 片子里自带中文字幕轨的：不自动挂外挂字幕文件，用片子里那条。
        // 先等内核把轨道表报出来（最多四秒），别先挂一条再撤掉。
        if !force, Defaults.skipExternalWhenEmbedded {
            if engine.controller != nil {
                for _ in 0..<16 {
                    if engine.state.tracksProbed { break }
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
            }
            // 内核报出中文轨，或者文件名本身就写着中字（115 里的中字译本 / 硬字幕）：
            // 都不再自动挂外挂字幕
            if engine.state.embeddedChineseSub
                || EmbeddedSubProbe.titleSaysChineseSub(file.name) {
                subConf = 0
                subMissed = false
                subNote = "片子自带中文字幕轨 · 不挂外挂字幕"
                subTip = "这部自带中文字幕，用片子里那条"
                engine.setSubVisible(true)
                return
            }
        }
        subBusy = true
        subTip = "自动匹配中…"
        // 欧美片没有番号，外网字幕站基本没人做中字。挂在网上等 60 秒没意义，
        // 把时间省下来，也别让人盯着「搜索中…」干等。
        let budget: Double = SubtitleAuto.looksWestern(file.name) ? 32 : 60
        let hit = await SubtitleAuto.auto(name: file.name,
                                          folderID: folderIDForSubs,
                                          pickcode: file.pickcode,
                                          budget: budget,
                                          stage: { s in
                                              DispatchQueue.main.async {
                                                  if self.subBusy { self.subTip = s }
                                              }
                                          })
        subBusy = false
        guard let hit else {
            subMissed = true
            subTip = "这部没找到中文字幕"
            // 自动认不出就把这个文件夹里的字幕摆出来：自己扔进去的那份点一下就挂
            await loadFolderSubs()
            if !subFiles.isEmpty {
                subTip = "没自动配上。同目录有 \(subFiles.count) 份字幕，点一条就挂上"
            }
            return
        }
        apply(hit)
    }

    /// 列一下同一文件夹里的字幕
    @MainActor
    private func loadFolderSubs() async {
        guard !subFilesBusy, subFiles.isEmpty else { return }
        let fid = folderIDForSubs
        guard !fid.isEmpty else { return }
        subFilesBusy = true
        let list = await SubtitleAuto.folderSubtitles(folderID: fid, name: file.name)
        subFiles = list
        subFilesBusy = false
    }

    /// 手点了一条：取下来直接挂，不再挑语言、不再打分
    @MainActor
    private func mountFolderSub(_ f: CloudFile) async {
        if subBusy { return }
        subBusy = true
        subTip = "正在取「\(f.name)」…"
        let hit = await SubtitleAuto.mount(file: f, name: file.name,
                                           code: file.code, pickcode: file.pickcode)
        subBusy = false
        guard let hit else {
            subTip = "这一份没取下来（115 没给内容），换一条试试"
            return
        }
        apply(hit)
        showSubPanel = true
    }

    @MainActor
    private func searchSubtitle(_ q: String) async {
        let query = q.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 3 else {
            subTip = "至少输 3 个字"
            return
        }
        if subBusy { return }
        subBusy = true
        subTip = "搜索中…"
        let t0 = Date()
        let hit = await SubtitleAuto.manual(query: query,
                                            code: file.code,
                                            pickcode: file.pickcode,
                                            budget: 65,
                                            stage: { s in
                                                DispatchQueue.main.async {
                                                    if self.subBusy { self.subTip = s }
                                                }
                                            })
        subBusy = false
        let waited = Int(Date().timeIntervalSince(t0))
        guard let hit else {
            subMissed = true
            subTip = waited >= 60
                ? "等了 \(waited) 秒没结果（几个字幕站都没这部的中文）"
                : "没搜到，换个番号试试"
            await loadFolderSubs()
            if !subFiles.isEmpty {
                subTip = "外网没这部的中文。同目录有 \(subFiles.count) 份字幕，点一条就挂"
            }
            return
        }
        apply(hit)
    }

    @MainActor
    private func apply(_ hit: SubtitleAuto.Match) {
        subPath = hit.path
        subText = hit.text
        subConf = hit.confidence
        subNote = hit.note
        subMissed = false
        subTip = "已挂上中文字幕"
        attachSubtitle(path: hit.path)
    }

    /// 内核可能还没起来（取流比找字幕慢），等它起来再挂
    @MainActor
    private func attachSubtitle(path: String, attempt: Int = 0) {
        if engine.controller != nil {
            engine.setSubVisible(true)
            engine.addSubtitle(path: path)
            return
        }
        guard attempt < 12 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            Task { @MainActor in
                self.attachSubtitle(path: path, attempt: attempt + 1)
            }
        }
    }
}

// MARK: - 115 官方网页播放（App 内兜底）

/// 原生流取不到时，直接用 115 自己的播放页在 App 里放。
/// 关键点：跟扫码登录共用同一个 websiteDataStore 和同一份浏览器身份，
/// 所以 115 认得出这是刚登录的那台设备，不会又判一次「登录超时」。
struct Cloud115WebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsAirPlayForMediaPlayback = true
        cfg.websiteDataStore = .default()
        cfg.defaultWebpagePreferences.preferredContentMode = .desktop
        if #available(iOS 14.0, *) {
            cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        }
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.backgroundColor = .black
        web.isOpaque = false
        web.scrollView.backgroundColor = .black
        web.customUserAgent = LoginWebView.desktopUA
        web.load(URLRequest(url: url))
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct Cloud115WebPlayScreen: View {
    let pickcode: String
    var title: String = ""
    /// 已配好的中文&#23383;幕（srt/vtt 原文），网页播放器里直接叠上去
    var subtitleSRT: String = ""
    @Environment(\.dismiss) private var dismiss

    // 这一页以前只有画面和一颗返回键：网页自己的控件条被关掉了，
    // App 这边又什么都没画，所以从「115 浏览器播」进来根本找不到进度条。
    @State private var cur: Double = 0
    @State private var dur: Double = 0
    @State private var paused = false
    @State private var seekToken = 0
    @State private var seekTo: Double = 0
    @State private var playToken = 0
    @State private var barVisible = true
    @State private var hideWork: DispatchWorkItem?
    @State private var scrubbing = false
    @State private var scrubTo: Double = 0
    @State private var barSize = KernelSettings.barSize

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Cloud115HLSView(pickcode: pickcode,
                            title: title,
                            subtitleSRT: subtitleSRT,
                            onProgress: { t, d in
                                if d > 1 { dur = d }
                                if !scrubbing { cur = t }
                            },
                            seekToken: seekToken,
                            seekTo: seekTo,
                            playPauseToken: playToken,
                            onTap: { toggleBar() },
                            onPaused: { p in
                                let was = paused
                                paused = p
                                if p { showBar() } else if was { scheduleHide() }
                            })
                .ignoresSafeArea()

            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 42, height: 42)
                            .background(Circle().fill(Color.black.opacity(0.6)))
                    }
                    .buttonStyle(.plain)

                    Text("115 直连播放")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                Spacer()
            }

            if barVisible {
                webBar
                    .transition(.opacity)
            } else {
                webThinBar
                    .transition(.opacity)
            }
        }
        .statusBarHidden(true)
        .onDisappear { hideWork?.cancel() }
    }

    // MARK: - 控制条

    private func t(_ s: Double) -> String {
        guard s.isFinite, s >= 0, s < 360_000 else { return "--:--" }
        let total = Int(s.rounded())
        let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec)
                     : String(format: "%02d:%02d", m, sec)
    }

    private var showing: Double {
        if scrubbing { return scrubTo }
        return cur
    }

    private func showBar() {
        if !barVisible {
            withAnimation(.easeInOut(duration: 0.2)) { barVisible = true }
        }
        scheduleHide()
    }

    private func toggleBar() {
        if barVisible {
            hideWork?.cancel()
            withAnimation(.easeInOut(duration: 0.22)) { barVisible = false }
        } else {
            showBar()
        }
    }

    private func scheduleHide() {
        hideWork?.cancel()
        if KernelSettings.controlsAlwaysOn { return }
        if scrubbing { return }
        if paused, dur > 1 { return }
        let delay: Double = dur > 1 ? 3.6 : 6.0
        let work = DispatchWorkItem { [self] in
            guard !scrubbing, !paused else { return }
            withAnimation(.easeInOut(duration: 0.25)) { barVisible = false }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func applySeek(_ to: Double) {
        let target = min(max(0, to), max(dur, 0.01))
        cur = target
        seekTo = target
        seekToken += 1
    }

    private var webBar: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    Text(t(showing))
                        .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                        .foregroundColor(.white)
                        .frame(width: 66, alignment: .trailing)

                    webSlider

                    Text(dur > 1 ? t(dur) : "--:--")
                        .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                        .foregroundColor(Theme.dim)
                        .frame(width: 66, alignment: .leading)
                }

                HStack(spacing: 22) {
                    Button { applySeek(showing - 15); showBar() } label: {
                        Image(systemName: "gobackward.15")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }
                    .buttonStyle(.plain)

                    Button {
                        playToken += 1
                        showBar()
                    } label: {
                        Image(systemName: paused ? "play.fill" : "pause.fill")
                            .font(.system(size: 24, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 58, height: 58)
                            .background(Circle().fill(Color.white.opacity(0.16)))
                    }
                    .buttonStyle(.plain)

                    Button { applySeek(showing + 15); showBar() } label: {
                        Image(systemName: "goforward.15")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(width: 48, height: 48)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 8)
                }
            }
            .padding(.horizontal, 26)
            .padding(.top, 18)
            .padding(.bottom, 20)
            .background(
                LinearGradient(colors: [.clear, Color.black.opacity(0.86)],
                               startPoint: .top, endPoint: .bottom)
            )
        }
        .ignoresSafeArea()
    }

    private var webSlider: some View {
        let known = dur > 1
        let p = CGFloat(known ? min(1, max(0, showing / dur)) : 0)
        return GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let th = max(5, barSize.thinHeight * 2)
            let knob = scrubbing ? barSize.knobActive : barSize.knob
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.22))
                    .frame(height: th)
                    .frame(maxHeight: .infinity, alignment: .center)
                Capsule().fill(Theme.gold)
                    .frame(width: known ? max(th, w * p) : 0, height: th)
                    .frame(maxHeight: .infinity, alignment: .center)
                Circle().fill(Color.white)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(0.4), radius: 3)
                    .offset(x: known ? min(w - knob, max(0, w * p - knob / 2)) : 0)
                    .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        guard known else { return }
                        hideWork?.cancel()
                        scrubbing = true
                        scrubTo = min(dur, max(0, Double(v.location.x / w) * dur))
                    }
                    .onEnded { v in
                        guard known else {
                            scrubbing = false
                            showBar()
                            return
                        }
                        let target = min(dur, max(0, Double(v.location.x / w) * dur))
                        scrubTo = target
                        applySeek(target)
                        scrubbing = false
                        showBar()
                    }
            )
        }
        .frame(height: max(28, barSize.trackHeight))
    }

    private var webThinBar: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                Text(t(cur))
                    .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 62, alignment: .trailing)

                GeometryReader { geo in
                    let w = max(geo.size.width, 1)
                    let p = CGFloat(dur > 1 ? min(1, max(0, cur / dur)) : 0)
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.white.opacity(0.2))
                            .frame(height: barSize.thinHeight)
                        Capsule().fill(Theme.gold.opacity(0.95))
                            .frame(width: max(2, w * p), height: barSize.thinHeight)
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                }
                .frame(height: barSize.thinHeight)

                Text(dur > 1 ? t(dur) : "--:--")
                    .font(.system(size: barSize.timeFont, weight: .semibold).monospacedDigit())
                    .foregroundColor(.white.opacity(0.7))
                    .frame(width: 62, alignment: .leading)
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 14)
            .background(
                LinearGradient(colors: [.clear, Color.black.opacity(0.5)],
                               startPoint: .top, endPoint: .bottom)
            )
            .contentShape(Rectangle())
            .onTapGesture { showBar() }
            .simultaneousGesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { v in
                        if v.translation.height < -10 { showBar() }
                    }
            )
        }
        .ignoresSafeArea()
    }
}

// MARK: - 清理片库

/// 「清理」面板：从这份片单里把片子移出去。
///
/// 三件事，各管一种场景：
/// 1. 已移除多少部 → 一键全部恢复
/// 2. 按专区整片清（网盘里整个目录删干净了，这里一次抹掉）
/// 3. 跟网盘对账（网盘里删了片，同步完点一下，这边跟着没）
///
/// 都只动本机片单：115 网盘里的文件一个字节都不碰，所以怎么点都能退回来。
struct LibraryCleanupView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var store: AppStore

    @State private var tick = 0
    @State private var pendingCat: String?
    @State private var sweep = CloudLibrary.SweepResult()
    @State private var sweepBusy = false

    /// 专区分组跟主屏那几格一一对应（用结构体而不是元组：ForEach 要 id keypath，
    /// Swift 对着元组不支持 keypath，写成元组编译直接过不去）
    struct Zone: Identifiable {
        let cat: String
        let name: String
        var id: String { cat }
    }

    private let zones: [Zone] = [
        Zone(cat: "115·欧美", name: "欧美"),
        Zone(cat: "115·卡卡中文字幕", name: "卡卡欧美中文字幕"),
        Zone(cat: "115·Lada", name: "Jasna / Lada 无码破解"),
        Zone(cat: "115·LTX", name: "LTX"),
        Zone(cat: "115·4K无码", name: "4K 无码"),
        Zone(cat: "115·无码破解", name: "其它无码破解"),
        Zone(cat: "国产", name: "国产"),
    ]

    var body: some View {
        // 让 tick 成为本视图的依赖：恢复 / 清格 / 清理完不重算的话，
        // 上面那行「已移除 N 部」会一直停在老数字（点了像没反应）
        let _ = tick
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("清理片库")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundColor(Theme.text)
                    Spacer()
                    Button("完成") { dismiss() }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(Theme.gold)
                }

                Text("这里移出去的只是这份片单里的条目，115 网盘里的文件一个字节都不动。随时能恢复。")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.dim.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)

                // 已移除 + 恢复
                HStack(spacing: 10) {
                    Text("已移除 \(CloudLibrary.shared.removedInLibrary) 部")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(CloudLibrary.shared.removedInLibrary > 0 ? Theme.gold : Theme.dim)
                    Spacer()
                    Button {
                        let n = CloudLibrary.shared.restoreAllRemoved()
                        guard n > 0 else { return }
                        store.refreshCloud()
                        tick &+= 1
                        ToastHub.shared.show("已恢复 \(n) 部")
                    } label: {
                        Text("全部恢复")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(CloudLibrary.shared.removedInLibrary > 0 ? Theme.gold : Theme.dim.opacity(0.5))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Capsule().stroke(
                                (CloudLibrary.shared.removedInLibrary > 0 ? Theme.gold : Theme.dim.opacity(0.4)).opacity(0.7),
                                lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(CloudLibrary.shared.removedInLibrary == 0)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))

                // 按专区清
                VStack(alignment: .leading, spacing: 0) {
                    Text("按专区清")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(Theme.text)
                        .padding(.bottom, 8)
                    ForEach(zones) { z in
                        let n = CloudLibrary.shared.visibleCount(inCategory: z.cat)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(z.name)
                                    .font(.system(size: 13.5))
                                    .foregroundColor(Theme.text)
                                Text("\(n) 部")
                                    .font(.system(size: 11.5))
                                    .foregroundColor(Theme.dim.opacity(0.8))
                            }
                            Spacer()
                            Button {
                                pendingCat = z.cat
                            } label: {
                                Text("清空这一格")
                                    .font(.system(size: 12))
                                    .foregroundColor(n > 0 ? Theme.gold : Theme.dim.opacity(0.45))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Capsule().stroke(
                                        (n > 0 ? Theme.gold : Theme.dim).opacity(0.55), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .disabled(n == 0)
                        }
                        .padding(.vertical, 9)
                        Divider().background(Color.white.opacity(0.07))
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))

                // 115 亲口说「文件没了」的那批
                //
                // 这一条是对账之外的硬证据：扫盘时目录里的条目还在、只是文件被删了，
                // 对账永远判「跟网盘对得上」，卡片就一直挂着（2026-11-24 实测）。
                // 点开播一次，115 回一句「文件不存在或已删除」，这里就会记上。
                let goneN = CloudLibrary.shared.goneInLibrary
                if goneN > 0 {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("115 里已经没了的")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(Theme.text)
                        Text("播放时 115 自己回「文件不存在或已删除」的那批，共 \(goneN) 部。清掉只是从片单里去掉条目，网盘文件本来就不在了，想找回来点「全部恢复」。")
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.dim.opacity(0.78))
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            let n = CloudLibrary.shared.removeGoneFromLibrary()
                            store.refreshCloud()
                            tick &+= 1
                            ToastHub.shared.show(n > 0 ? "已移出 \(n) 部" : "没有要清的")
                        } label: {
                            Text("清掉这 \(goneN) 部")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(Theme.gold))
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))
                }

                // 对账
                VStack(alignment: .leading, spacing: 10) {
                    Text("跟网盘对账")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(Theme.text)
                    Text("上一轮「同步片库」里没在网盘看到的条目，按这里剔掉。两个保险：有目录没列出来时不动手；要剔的超过全库一成，先只报数，等你确认。")
                        .font(.system(size: 11.5))
                        .foregroundColor(Theme.dim.opacity(0.78))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button {
                            runSweep(force: false)
                        } label: {
                            Text(sweepBusy ? "对账中…" : "开始对账")
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.black)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(sweepBusy ? Color.white.opacity(0.15) : Theme.gold))
                        }
                        .buttonStyle(.plain)
                        .disabled(sweepBusy)

                        if sweep.canForce, sweep.applied == 0 {
                            Button {
                                runSweep(force: true)
                            } label: {
                                Text("确认清掉 \(sweep.missing) 部")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundColor(Theme.gold)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(Capsule().stroke(Theme.gold.opacity(0.7), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    if !sweep.message.isEmpty {
                        Text(sweep.message)
                            .font(.system(size: 11.5))
                            .foregroundColor(Theme.gold.opacity(0.9))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.05)))

                Text("小提示：主屏上长按任意一张 115 库的卡片，也能单独把那一部移出去。")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.dim.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(20)
        }
        .background(Theme.bg.ignoresSafeArea())
        .confirmationDialog(
            pendingCat.map { cat in zones.first { $0.cat == cat }?.name ?? cat } ?? "",
            isPresented: Binding(get: { pendingCat != nil }, set: { if !$0 { pendingCat = nil } }),
            titleVisibility: .visible
        ) {
            Button("清空这一格", role: .destructive) {
                guard let cat = pendingCat else { return }
                let n = CloudLibrary.shared.removeCategory(cat)
                pendingCat = nil
                store.refreshCloud()
                tick &+= 1
                ToastHub.shared.show("已移出 \(n) 部（网盘文件没动）")
            }
            Button("取消", role: .cancel) { pendingCat = nil }
        } message: {
            Text("只是想从片单里移出去，115 网盘里的文件不会动，之后能一键恢复。")
        }
    }

    private func runSweep(force: Bool) {
        sweepBusy = true
        Task { @MainActor in
            let r = CloudLibrary.shared.reconcileWithDisk(force: force)
            sweep = r
            sweepBusy = false
            tick &+= 1
            if r.applied > 0 { store.refreshCloud() }
        }
    }
}

/// 片库顶上那两行数（总数 / 各专区部数）。
///
/// 这两行必须「现读」：后台扫描、播放体检隐藏片都不经过按钮，界面得自己跟上。
/// 但以前那个「每 3 秒戳一下」的计时器挂在整页上，一戳就把本页连同几千条列表
/// 全重算一遍，进 115 库以后一滑就发顿。现在计时器只留在这个小视图里，
/// 醒一次只重画这两行，列表不再被牵着走。
private struct CloudLibraryLiveCounts: View {
    let busy: Bool
    let mountText: String
    @State private var tick = 0

    private static let zones = ["115·Lada", "115·LTX", "115·4K无码",
                                "115·无码破解", "115·欧美",
                                "115·卡卡中文字幕", "国产"]

    var body: some View {
        // 让 tick 成为本视图的依赖
        let _ = tick
        let libCount = CloudLibrary.shared.count
        let progress = CloudLibrary.shared.progressText
        let lastScan = CloudLibrary.shared.lastScanText
        return VStack(alignment: .leading, spacing: 2) {
            Text(busy ? (progress.isEmpty ? "正在同步片库…" : progress)
                      : "自动片库 \(libCount) 部 · \(lastScan)")
                .font(.system(size: 12))
                .foregroundColor(Theme.dim)
                .lineLimit(1)
            if !busy && libCount > 0 {
                let z = CloudLibrary.shared.counts(for: Self.zones)
                Text("Jasna \(z["115·Lada"] ?? 0) · LTX \(z["115·LTX"] ?? 0) · 4K \(z["115·4K无码"] ?? 0) · 欧美 \(z["115·欧美"] ?? 0) · 卡卡中字 \(z["115·卡卡中文字幕"] ?? 0) · 国产 \(z["国产"] ?? 0) · 其它 \(z["115·无码破解"] ?? 0) · \(mountText)")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.gold.opacity(0.8))
                    .lineLimit(1)
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if Task.isCancelled { break }
                tick &+= 1
            }
        }
    }
}
