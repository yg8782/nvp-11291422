import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 「加载本地字幕」这条路唯一的入口：从「文件」里挑一条字幕，直接挂到正在播的这部片上。
///
/// 为什么不用 SwiftUI 的 `.sheet` 包 DocumentPicker：
/// 播放页本身是 fullScreenCover，播放设置面板又是压在它上面的一层 sheet。
/// iPadOS 16 上在这两层里再弹 UIDocumentPicker，经常是「点一下没反应」或者
/// 「选完文件回调不来」——用户看到的就是「导本地字幕那颗按钮是死的」。
/// 所以这里统一走 FilePickerPresenter，直接 present 到最顶上那个控制器，
/// 绕开 SwiftUI 的弹层调度。
@MainActor
enum LocalSubtitlePick {

    /// 认的字幕类型。
    /// 除了 srt / ass / ssa / vtt，还收 .zip：站上下的字幕包基本都是一个 srt 套在压缩包里，
    /// 让用户先解压一遍再选，纯属白折腾。
    static var types: [UTType] {
        var out: [UTType] = []
        for ext in ["srt", "ass", "ssa", "vtt", "sub", "smi", "sbv", "zip"] {
            guard let t = UTType(filenameExtension: ext) else { continue }
            if !out.contains(t) { out.append(t) }
        }
        out.append(.plainText)
        // 有些网盘 / 文件 App 交出来的字幕类型是 octet-stream，
        // 不带上 .data 的话它们在选择器里是灰的，点不动。
        out.append(.data)
        return out
    }

    static func present(onPick: @escaping ([URL]) -> Void,
                        onCancel: (() -> Void)? = nil) {
        FilePickerPresenter.present(types: types,
                                    allowsMultiple: true,
                                    onPick: onPick,
                                    onCancel: onCancel)
    }
}
