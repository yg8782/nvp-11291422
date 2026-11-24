import Foundation

/// 崩溃留痕（轻量版）。
///
/// 系统把整个进程收掉的时候，App 自己来不及写任何东西——事后只能靠
/// 设置里的 .ips 一条条猜。所以这里只在关键跳转处各记一行到磁盘：
/// 点卡片、详情页建出来、起播内核。
///
/// 下次启动先看一眼：上次要是没走到「正常退到后台」，就把最后一笔
/// 写进日志，并在设置页能一键复制。这样再闪退，一眼就知道停在哪一步，
/// 不用再靠猜。
enum NVTrace {
    private enum K {
        static let alive = "nv.trace.alive"
        static let last = "nv.trace.last"
        static let pending = "nv.trace.pending"
    }

    private static let queue = DispatchQueue(label: "nv.trace", qos: .utility)
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    static var fileURL: URL? {
        guard let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        return d.appendingPathComponent("nv-trace.log")
    }

    /// 记一笔。step 用短词，extra 放片名这种一眼能认出来的东西。
    /// 写盘放在后台队列，主线程只写一个 UserDefaults 字符串。
    static func mark(_ step: String, _ extra: String = "") {
        let line = "\(stamp.string(from: Date()))  \(step)\(extra.isEmpty ? "" : " · \(extra)")"
        UserDefaults.standard.set(line, forKey: K.last)
        guard let url = fileURL else { return }
        queue.async {
            var text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            text += line + "\n"
            // 只留最后 120 行：排障用，不能越积越大拖慢启动
            var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            if lines.count > 120 { lines = Array(lines.suffix(120)) }
            try? (lines.joined(separator: "\n") + "\n")
                .write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// 启动时调一次：上次没有「活着退出」的标记，就是被系统收掉的。
    static func launchCheck() {
        let d = UserDefaults.standard
        if d.bool(forKey: K.alive) {
            let last = d.string(forKey: K.last) ?? "（没留下记录）"
            d.set(last, forKey: K.pending)
            AccountShield.shared.log("夜匣", "上次异常退出，停在：\(last)", level: "warn")
        } else {
            d.removeObject(forKey: K.pending)
        }
        d.set(true, forKey: K.alive)
    }

    /// 退到后台 / 正常收工时调。这一笔落下去，下次启动就不会误报异常。
    static func cleanExit() {
        UserDefaults.standard.set(false, forKey: K.alive)
    }

    /// 设置页那一行显示的短句
    static var lastLine: String {
        UserDefaults.standard.string(forKey: K.pending)
            ?? UserDefaults.standard.string(forKey: K.last)
            ?? "—"
    }

    /// 整份留痕（给「复制」按钮用）
    static func report() -> String {
        let head = "上次异常退出停在：\(lastLine)\n"
        guard let url = fileURL,
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return head + "（本机没有留痕文件）"
        }
        return head + "\n" + text
    }
}
