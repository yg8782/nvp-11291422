import Foundation

/// 115 片库的播放体检。
///
/// 干的事：把 115 分类里的片子逐条走一遍「登录 → 清单 → 分片」，
/// 能自动修的当场修（重取签名、改走直链），修不好的记下来不重复试，
/// 下次刷新时再补一次。结果只在本机缓存，不上传。
@MainActor
final class CloudPlayDoctor {

    static let shared = CloudPlayDoctor()

    private let badKey = "nv.115.badstream"
    private let stampKey = "nv.115.check.ts"

    private(set) var checking = false
    private(set) var badIDs: Set<String> = []
    private(set) var fixedIDs: Set<String> = []
    var progress: String = ""
    var lastText: String {
        let t = UserDefaults.standard.double(forKey: stampKey)
        guard t > 0 else { return "还没检测过" }
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: t))
    }

    private init() {
        if let arr = UserDefaults.standard.array(forKey: badKey) as? [String] {
            badIDs = Set(arr)
        }
    }

    private func save() {
        UserDefaults.standard.set(Array(badIDs), forKey: badKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: stampKey)
    }

    func clear() {
        badIDs = []
        fixedIDs = []
        save()
    }

    func isBad(_ pickcode: String) -> Bool { badIDs.contains(pickcode) }

    /// 跑一轮体检。limit 是这一轮最多验多少部（115 请求多了会被限）。
    func run(limit: Int = 30) async {
        guard !checking, Cloud115.shared.isLoggedIn else { return }
        checking = true
        fixedIDs = []
        defer { checking = false; save() }

        let nodes = CloudLibrary.shared.nodes
        guard !nodes.isEmpty else { progress = "115 片库还是空的，先扫一次"; return }

        // 先把上次没修好的重验一遍，再轮到没验过的
        let prevBad = nodes.filter { badIDs.contains($0.id) }
        let rest = nodes.filter { !badIDs.contains($0.id) }
        let queue = Array((prevBad + rest).prefix(limit))

        var fixed = 0, dead = 0
        for (i, n) in queue.enumerated() {
            progress = "正在检测 \(i + 1)/\(queue.count)"
            let diag = await Cloud115.shared.diagnose(pickcode: n.id)
            if diag.url != nil {
                if badIDs.contains(n.id) {
                    badIDs.remove(n.id)
                    fixedIDs.insert(n.id)
                    fixed += 1
                }
            } else {
                badIDs.insert(n.id)
                dead += 1
            }
            if i % 5 == 4 { save() }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        progress = dead == 0
            ? "检测完 \(queue.count) 部，全都能播" + (fixed > 0 ? "（修好 \(fixed) 部）" : "")
            : "检测完 \(queue.count) 部，\(dead) 部暂时播不了" + (fixed > 0 ? "，修好 \(fixed) 部" : "")
        save()
    }
}
