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

    init(onPick: @escaping ([URL]) -> Void, onCancel: (() -> Void)?) {
        self.onPick = onPick
        self.onCancel = onCancel
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        FilePickerPresenter.release(controller)
        if urls.isEmpty { onCancel?() } else { onPick(urls) }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        FilePickerPresenter.release(controller)
        onCancel?()
    }
}

enum FilePickerPresenter {

    private static var retained: [ObjectIdentifier: FilePickerBox] = [:]

    static func makePicker(types: [UTType], allowsMultiple: Bool) -> UIDocumentPickerViewController {
        let list = types.isEmpty ? [UTType.item] : types
        let vc = UIDocumentPickerViewController(forOpeningContentTypes: list, asCopy: false)
        vc.allowsMultipleSelection = allowsMultiple
        vc.shouldShowFileExtensions = true
        return vc
    }

    /// 不经过 SwiftUI 的 sheet，直接弹到最顶层控制器上。
    static func present(types: [UTType],
                        allowsMultiple: Bool = false,
                        onPick: @escaping ([URL]) -> Void,
                        onCancel: (() -> Void)? = nil) {
        DispatchQueue.main.async {
            guard let host = topViewController() else {
                onCancel?()
                return
            }
            let vc = makePicker(types: types, allowsMultiple: allowsMultiple)
            let box = FilePickerBox(onPick: onPick, onCancel: onCancel)
            retained[ObjectIdentifier(vc)] = box
            vc.delegate = box
            host.present(vc, animated: true, completion: nil)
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
