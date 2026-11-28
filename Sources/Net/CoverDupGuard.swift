import Foundation
import UIKit
import CoreGraphics

/// 一张图只能当**一部**片的封面。
///
/// 为什么要有这一层：用户截图上实例——DrDaddyPOV 23 11 01、ElegantAngel 26 08 06、
/// MomDrips 26 06 05 这三部不同的片，卡片上是**同一帧画面**（一男两女、暖光、同一堵屏风）。
/// 三张卡看不出差别，等于三张全错。
///
/// 根子在「图」这一侧：给 115 条目找封面的几条路（站上按 pickcode、站上按番号、
/// 公开站按片名）都只问「拿到了吗」，从来不问「这张图是不是已经在给别的片用了」。
/// 站上那边按片名模糊对过一次，同一个厂牌下几条就会全落到同一张图上；
/// 客户端照单全收，于是三张卡长得一模一样。
///
/// 这一层的规矩：**下载回来的原图先算一次感知指纹（dHash）**，
/// 同一张图只认第一个拿它的片；第二个片来要，直接判「这张不能用」，
/// 让 install 去走下一路（换站点 / 换来源），最后还有「从视频自己截一帧」兜底。
///
/// 宁可没图，也不能张冠李戴。没图那一张至少是自己的画面。
enum CoverDupGuard {

    enum Verdict {
        /// 这张图第一次出现，归当前这部片
        case fresh
        /// 同一部片之前就用这张（重存 / 刷新），正常
        case sameOwner
        /// 已经归别的片了 —— 不能用
        case otherOwner
    }

    // MARK: - 指纹

    /// 64 位感知哈希：缩到 9×8 灰度，比较每行左右相邻像素。
    ///
    /// 用感知哈希而不是文件 md5，是因为同一张源图会被裁成不同比例、缩成不同尺寸
    /// （日本区 147:200、欧美区 1256:704），字节完全不同，但「还是那张图」这件事得认出来。
    /// dHash 只关心画面结构，缩放/轻度压缩都不影响。
    static func dHash(_ img: UIImage) -> String? {
        guard let cg = img.cgImage else { return nil }
        let w = 9, h = 8
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok: Bool = buf.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(data: raw.baseAddress,
                                      width: w, height: h,
                                      bitsPerComponent: 8,
                                      bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        var gray = [Int](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let r = Int(buf[i * 4])
            let g = Int(buf[i * 4 + 1])
            let b = Int(buf[i * 4 + 2])
            gray[i] = (299 * r + 587 * g + 114 * b) / 1000
        }

        var bits: UInt64 = 0
        var n: UInt64 = 0
        for y in 0..<h {
            for x in 0..<(w - 1) {
                if gray[y * w + x] > gray[y * w + x + 1] { bits |= (1 << n) }
                n += 1
            }
        }
        return String(format: "%016llx", bits)
    }

    // MARK: - 登记

    private static let lock = NSLock()
    /// hash -> 片子的归一化 key（CoverStore.key 算出来的那个）
    private static var owners: [String: String] = [:]
    /// 被判过「多部片抢同一张」的 hash。这些图一律不可信，哪怕只存过一次。
    private static var bad: Set<String> = []
    private static var loaded = false
    /// 最近被挡下的记录，只给长按诊断看（最多留 60 条）
    private static var rejects: [String] = []
    /// 欠着要清掉的片（它们手里的图被判成「跟别人重复」，得摘了重新找）
    private static var evict: Set<String> = []

    private static var storeURL: URL? {
        guard let c = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return c.appendingPathComponent("nv-cover-dup.json")
    }

    private static func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let u = storeURL,
              let d = try? Data(contentsOf: u),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
        else { return }
        if let o = obj["owners"] as? [String: String] { owners = o }
        if let b = obj["bad"] as? [String] { bad = Set(b) }
        if let r = obj["rejects"] as? [String] { rejects = Array(r.suffix(60)) }
        if let e = obj["evict"] as? [String] { evict = Set(e) }
    }

    /// 取走「需要重新找封面」的那批片（片子 key）。
    /// 由 CoverStore 在每装完一张图之后调一次，顺手把它们手里那张错图删掉。
    static func takeEvicted() -> [String] {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()
        guard !evict.isEmpty else { return [] }
        let out = Array(evict)
        evict.removeAll()
        saveLocked()
        return out
    }

    private static func saveLocked() {
        guard let u = storeURL else { return }
        let obj: [String: Any] = [
            "owners": owners,
            "bad": Array(bad),
            "rejects": Array(rejects.suffix(60)),
            "evict": Array(evict.prefix(400))
        ]
        guard let d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        try? d.write(to: u, options: .atomic)
    }

    /// 这张图能不能给 `owner` 用。
    ///
    /// - Parameter owner: 片子的归一化 key。同一个 key 反复要同一张图是正常刷新，放行。
    static func claim(hash: String, owner: String) -> Verdict {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()

        if bad.contains(hash) { return .otherOwner }

        if let o = owners[hash] {
            if o == owner { return .sameOwner }
            // 两部不同的片抢同一张：这张图从此不可信，谁都不给。
            bad.insert(hash)
            // 先拿到的那个「主人」手里那张也是错的 —— 让它也摘掉重来。
            // 只拉黑不清理的话，第一部片的错图会一直躺在库里（用户看到的就是
            // 「三张卡长得一模一样」，拉黑只挡住了后来那两个）。
            evict.insert(o)
            rejects.append("\(hash) 已有主 · \(owner)")
            if rejects.count > 60 { rejects.removeFirst(rejects.count - 60) }
            saveLocked()
            return .otherOwner
        }

        owners[hash] = owner
        saveLocked()
        return .fresh
    }

    /// 同一部片换了新图：把它名下**旧图**的占位撤掉，
    /// 不然那张旧图会一直挂在它名下，把别的片挡在外面（假冲突）。
    static func releaseOthers(owner: String, keep hash: String) {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()
        var changed = false
        for (h, o) in owners where o == owner && h != hash {
            owners.removeValue(forKey: h)
            changed = true
        }
        if changed { saveLocked() }
    }

    /// 写文件失败之类的情况：把刚占下的位置还回去。
    static func release(hash: String, owner: String) {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()
        if owners[hash] == owner {
            owners.removeValue(forKey: hash)
            saveLocked()
        }
    }

    static func isBad(_ hash: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()
        return bad.contains(hash)
    }

    /// 判某张图彻底不可信（同一张被好几部片共用、分不清谁对）。
    static func markBad(hash: String, reason: String) {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()
        bad.insert(hash)
        owners.removeValue(forKey: hash)
        rejects.append("\(hash) 判废 · \(reason)")
        if rejects.count > 60 { rejects.removeFirst(rejects.count - 60) }
        saveLocked()
    }

    /// 给清库用：全清。
    static func reset() {
        lock.lock(); defer { lock.unlock() }
        loaded = true
        owners.removeAll()
        bad.removeAll()
        rejects.removeAll()
        evict.removeAll()
        saveLocked()
    }

    /// 长按诊断里那几行：最近被挡下的「同一张图抢第二遍」记录。
    static func recentRejects(_ limit: Int = 8) -> [String] {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()
        return Array(rejects.suffix(limit))
    }

    static var stats: String {
        lock.lock(); defer { lock.unlock() }
        ensureLoaded()
        return "指纹 \(owners.count) 张 · 判重 \(bad.count) 张"
    }
}
