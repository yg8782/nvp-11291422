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

        // 片头常常是 logo / 黑场 / 片商 logo：往 20% 或 90 秒那儿截，短的取中间。
        // 以前是 min(40, 15%)：40 秒上下正是片头淡入，截出来一片黑，
        // 卡片看着就是「没有封面」。
        var at = CMTime(seconds: 90, preferredTimescale: 600)
        if let dur = try? await asset.load(.duration), dur.seconds.isFinite, dur.seconds > 6 {
            let target: Double
            if dur.seconds < 90 {
                target = dur.seconds * 0.45
            } else {
                target = min(300.0, max(75.0, dur.seconds * 0.2))
            }
            at = CMTime(seconds: min(target, max(1, dur.seconds - 2)), preferredTimescale: 600)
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

/// 截帧队列：一次最多两三条，失败过的过一阵允许再来。
/// 只给「滚到眼前、又确实没图」的卡片用，不抢播放的带宽。
///
/// 2026-11-26 修一个真 bug：以前写的是
/// `guard active < limit else { return }` —— 队列占满时**后来的请求直接被丢掉**，
/// 而且卡片那一次失败回调只来一遍，这张图就永远不会再被排上。
/// 「欧美TVB 中文合集」那种一格几百条全靠截帧的区，结果就是九成一直空着。
/// 现在改成排队：满了就挂着，位置空出来接着做。
@MainActor
final class CloudFrameQueue: ObservableObject {
    static let shared = CloudFrameQueue()

    /// 每截好一张 +1：主屏订阅它，把新图换上来。
    @Published private(set) var rev = 0
    private var done: Set<String> = []
    private var busy: Set<String> = []
    /// 失败时间。以前是一次失败就整轮不再试；115 登录态晚到、或者网络抖一下，
    /// 那一格就永久空了。现在过 10 分钟允许再来一次。
    private var failed: [String: Date] = [:]
    private var pending: [String] = []
    private var active = 0
    private var limit: Int { NVDevice.compact ? 2 : 3 }

    /// 自检要看这几个数
    private(set) var okCount = 0
    private(set) var failCount = 0

    var statsLine: String {
        "截帧：已存 \(done.count) · 排队 \(pending.count) · 进行中 \(active) · 失败 \(failCount)"
    }

    func request(_ pickcode: String) {
        let pc = pickcode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pc.count >= 8, pc.count <= 40 else { return }
        guard !done.contains(pc), !busy.contains(pc) else { return }
        // 失败 2 分钟后允许再试。以前是 10 分钟：115 登录态刚恢复、或者网络抖一下，
        // 那一格就要空十分钟，用户看到的就是「合集区封面一直不显示」。
        if let t = failed[pc], Date().timeIntervalSince(t) < 120 { return }
        guard !pending.contains(pc) else { return }
        guard pending.count < 600 else { return }
        pending.append(pc)
        pump()
    }

    private func pump() {
        while active < limit, !pending.isEmpty {
            let pc = pending.removeFirst()
            if done.contains(pc) || busy.contains(pc) { continue }
            busy.insert(pc)
            active += 1
            Task { [weak self] in
                let url = await CloudFrameCover.grab(pc)
                guard let self else { return }
                self.active -= 1
                self.busy.remove(pc)
                if url != nil {
                    self.done.insert(pc)
                    self.okCount += 1
                    self.rev &+= 1
                } else {
                    self.failed[pc] = Date()
                    self.failCount += 1
                }
                self.pump()
            }
        }
    }
}
