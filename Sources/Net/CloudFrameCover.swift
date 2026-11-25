import Foundation
import UIKit
import AVFoundation

/// 115 条目的「视频画面封面」。
///
/// 为什么需要这一层：115 里那几格（欧美TVB 中文合集、卡卡中文字幕、Lada·LTX 合集、
/// 索菲娅专题）的条目是**网盘文件**，本地没有海报；站上片单里能按 pickcode 对上的
/// 只是其中一部分。对不上的那些，以前就一直是一张占位卡 ——
/// 用户看到的「99% 没封面」就是这么来的。
///
/// 现在的规矩：站上/厂商那边都拿不到图，就从**这条视频自己的画面**里截一帧。
/// 一次最多两张、失败只试一次，截到的存本地，之后断网也有图。
enum CloudFrameCover {

    static var dir: URL? {
        guard let c = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let d = c.appendingPathComponent("nv-cloud-frames", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func file(for pickcode: String) -> URL? {
        let name = pickcode.filter { $0.isLetter || $0.isNumber }
        guard !name.isEmpty, let d = dir else { return nil }
        return d.appendingPathComponent(name + ".jpg")
    }

    /// 已经截好的那一帧（没有就 nil）
    static func existing(_ pickcode: String) -> URL? {
        guard let f = file(for: pickcode) else { return nil }
        guard FileManager.default.fileExists(atPath: f.path) else { return nil }
        return f
    }

    /// 从 115 那条流里截一帧。
    ///
    /// 片头常常是 logo / 黑场，往 15% 或 45 秒那儿截；短片段往前退。
    /// 用直连地址，不走本机中转（截一张图没必要起本地服务）。
    static func grab(_ pickcode: String) async -> URL? {
        guard let dest = file(for: pickcode) else { return nil }
        if FileManager.default.fileExists(atPath: dest.path) { return dest }
        guard let url = try? await Cloud115.shared.directPlayURL(pickcode: pickcode) else { return nil }

        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 720, height: 720)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)

        var at = CMTime(seconds: 40, preferredTimescale: 600)
        if let dur = try? await asset.load(.duration), dur.seconds.isFinite, dur.seconds > 6 {
            let target = min(40.0, max(3.0, dur.seconds * 0.15))
            at = CMTime(seconds: target, preferredTimescale: 600)
        }
        // forTimes 只传了一个时间点，回调只会来一次
        let cg: CGImage? = await withCheckedContinuation { cont in
            gen.generateCGImagesAsynchronously(forTimes: [NSValue(time: at)]) { _, img, _, _, _ in
                cont.resume(returning: img)
            }
        }
        guard let cg else { return nil }
        let img = UIImage(cgImage: cg)
        guard let data = img.jpegData(compressionQuality: 0.86) else { return nil }
        do {
            try data.write(to: dest, options: .atomic)
            return dest
        } catch {
            return nil
        }
    }
}

/// 截帧队列：一次最多两张，失败过的这次启动不再重试。
/// 只给「滚到眼前、又确实没图」的卡片用，不抢播放的带宽。
@MainActor
final class CloudFrameQueue: ObservableObject {
    static let shared = CloudFrameQueue()

    /// 每截好一张 +1：主屏订阅它，把新图换上来。
    @Published private(set) var rev = 0
    private var done: Set<String> = []
    private var busy: Set<String> = []
    private var failed: Set<String> = []
    private var active = 0
    private let limit = 2

    func request(_ pickcode: String) {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pc.count >= 8, pc.count <= 40 else { return }
        guard !done.contains(pc), !busy.contains(pc), !failed.contains(pc) else { return }
        guard active < limit else { return }
        busy.insert(pc)
        active += 1
        Task { [weak self] in
            let url = await CloudFrameCover.grab(pc)
            guard let self else { return }
            self.active -= 1
            self.busy.remove(pc)
            if url != nil {
                self.done.insert(pc)
                self.rev &+= 1
            } else {
                self.failed.insert(pc)
            }
        }
    }
}
