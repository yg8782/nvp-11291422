import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 系统文件选择器（UIKit 版）。
///
/// 为什么不用 SwiftUI 的 `.fileImporter`、也不用 `.sheet` 包一层：
/// 这一版工程里用到它的地方全都挂在「已经弹出来的 sheet / fullScreenCover 里面」
/// 或者挂在 GeometryReader 里的 ZStack 上。iPadOS 16 上这两种情况下
/// SwiftUI 的弹层经常只是"闪一下就没反应"——点按钮没反应、选完文件回调也不来
/// （表现就是用户说的"文件打开按钮无效"）。
///
/// 现在的做法：直接把 UIDocumentPickerViewController present 到当前最顶上的
/// 那个 UIViewController 上，绕开 SwiftUI 的弹层调度，稳定得多。
struct DocumentPicker: UIViewControllerRepresentable {
    /// 允许的文件类型。给空数组时退回"任意文件"。
    var types: [UTType]
    var allowsMultiple: Bool = false
    /// 选完之后回调。URL 是安全作用域的，用的时候记得 startAccessingSecurityScopedResource。
    var onPick: ([URL]) -> Void
    /// 用户点了取消。有些调用方需要在取消时把状态复位。
    var onCancel: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let vc = FilePickerPresenter.makePicker(types: types, allowsMultiple: allowsMultiple)
        vc.delegate = context.coordinator
        return vc
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: DocumentPicker
        init(_ parent: DocumentPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !urls.isEmpty else { parent.onCancel?(); return }
            parent.onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.onCancel?()
        }
    }
}

// MARK: - 直接把选择器 present 到最顶层

/// 拿着回调的 delegate。系统只 weak 持有 delegate，所以这里自己要留一份强引用，
/// 不然选择器一弹出来 delegate 就没了，选完文件也不会有回调。
final class FilePickerBox: NSObject, UIDocumentPickerDelegate {
    private let onPick: ([URL]) -> Void
    private let onCancel: (() -> Void)?
    /// 是不是已经给过回复了。给过就不再兜底，免得一次点击提示两遍。
    private(set) var answered = false

    init(onPick: @escaping ([URL]) -> Void, onCancel: (() -> Void)?) {
        self.onPick = onPick
        self.onCancel = onCancel
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !answered else { return }
        answered = true
        NVTrace.mark("import-picked", "\(urls.count) 个")
        // 先把回调抓住，再异步放掉 delegate：在自己的回调里立刻把 box 释放掉，
        // 等于回调走到一半把座子抽了，属于「点了没反应」的经典死法之一。
        let pick = onPick
        let cancel = onCancel
        DispatchQueue.main.async { FilePickerPresenter.release(controller) }
        if urls.isEmpty { cancel?() } else { pick(urls) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        guard !answered else { return }
        answered = true
        let cancel = onCancel
        DispatchQueue.main.async { FilePickerPresenter.release(controller) }
        cancel?()
    }

    /// 选择器自己关掉了，可两个回调一个都没来——点「打开」石沉大海就是这个。
    /// 兜底给一句话，别让界面停在「什么都没发生」。
    func silentDismiss() {
        guard !answered else { return }
        answered = true
        NVTrace.mark("import-picker-silent", "选择器关了但没回调")
        ToastHub.shared.show("系统没把文件交回来，再点一次「导入」试试")
        onCancel?()
    }
}

enum FilePickerPresenter {

    private static var retained: [ObjectIdentifier: FilePickerBox] = [:]

    static func makePicker(types: [UTType], allowsMultiple: Bool, asCopy: Bool = false) -> UIDocumentPickerViewController {
        // ⚠️ 类型列表里只要有一条系统认不出来（比如某些网盘给的字幕扩展名），
        // 那一份在选择器里就是灰的、右下角「打开」按不动 —— 用户说的就是这个。
        // 这里始终把 .item（任意文件）和 .data 一起带上，保证没有灰文件。
        var list = types.isEmpty ? [UTType.item] : types
        if !list.contains(.item) { list.insert(.item, at: 0) }
        if !list.contains(.data) { list.insert(.data, at: 0) }
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: list, asCopy: asCopy)
        vc.allowsMultipleSelection = allowsMultiple
        vc.shouldShowFileExtensions = true
        return vc
    }

    /// 不经过 SwiftUI 的 sheet，直接弹到最顶层控制器上。
    static func present(types: [UTType],
                        allowsMultiple: Bool = false,
                        asCopy: Bool = false,
                        onPick: @escaping ([URL]) -> Void,
                        onCancel: (() -> Void)? = nil) {
        DispatchQueue.main.async {
            guard let host = topViewController() else {
                onCancel?()
                return
            }
            let vc = makePicker(types: types, allowsMultiple: allowsMultiple, asCopy: asCopy)
            let box = FilePickerBox(onPick: onPick, onCancel: onCancel)
            retained[ObjectIdentifier(vc)] = box
            vc.delegate = box
            presentWithRetry(vc, on: host, box: box, tries: 0)
        }
    }

    /// 有时候这一刻栈顶还在转场，直接 present 会被系统静默吞掉。让一步重试。
    private static func presentWithRetry(_ vc: UIDocumentPickerViewController,
                                         on host: UIViewController,
                                         box: FilePickerBox,
                                         tries: Int) {
        // 栈顶正压着别的东西（弹窗 / 转场中）：让一步再试。
        // ⚠️ 以前试满 3 次就直接 return —— 不 present、也不回调，
        // 用户看到的就是「点『导入视频』毫无反应」。现在试满次数照样硬着头皮弹一次。
        if host.presentedViewController != nil, tries < 3 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                presentWithRetry(vc, on: topViewController() ?? host, box: box, tries: tries + 1)
            }
            return
        }
        let target = topViewController() ?? host
        guard target.view.window != nil else {
            NVTrace.mark("import-picker-nowindow", "找不到可弹的控制器")
            ToastHub.shared.show("文件选择器弹不出来，退出这一页再点一次「导入」")
            box.silentDismiss()
            return
        }
        target.present(vc, animated: true) {
            watch(vc, box: box, ticks: 0)
        }
    }

    /// 盯住这次选择：两秒后如果它已经不在屏幕上了，却既没 pick 也没 cancel，
    /// 就是系统把选择器收了、文件没交出来——给一句提示，别让用户对着无反应的界面猜。
    private static func watch(_ vc: UIDocumentPickerViewController,
                              box: FilePickerBox,
                              ticks: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if box.answered { return }
            if ticks >= 4 {
                let onScreen = vc.presentingViewController != nil && vc.view.window != nil
                if !onScreen {
                    box.silentDismiss()
                    return
                }
            }
            if ticks < 3600 { watch(vc, box: box, ticks: ticks + 1) }
        }
    }

    static func release(_ vc: UIDocumentPickerViewController) {
        retained.removeValue(forKey: ObjectIdentifier(vc))
    }

    private static func topViewController() -> UIViewController? {
        var window: UIWindow?
        if #available(iOS 15.0, *) {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            window = scenes.flatMap { $0.windows }.first(where: { $0.isKeyWindow })
                ?? scenes.first?.windows.first
        } else {
            window = UIApplication.shared.windows.first(where: { $0.isKeyWindow })
        }
        guard var vc = window?.rootViewController ?? UIApplication.shared.windows.first?.rootViewController else {
            return nil
        }
        // 一层层往下找真正在最上面的那个，弹在它身上才不会"闪一下没了"
        var guardCount = 0
        while guardCount < 8 {
            guardCount += 1
            if let p = vc.presentedViewController, !p.isBeingDismissed {
                vc = p
                continue
            }
            if let nav = vc as? UINavigationController, let t = nav.visibleViewController, t !== vc {
                vc = t
                continue
            }
            if let tab = vc as? UITabBarController, let s = tab.selectedViewController, s !== vc {
                vc = s
                continue
            }
            if let nav = vc as? UINavigationController, let t = nav.visibleViewController {
                vc = t
                continue
            }
            break
        }
        return vc
    }
}
