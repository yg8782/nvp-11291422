import Foundation

/// 站上已经生成好的中文字幕：进播放页自动拉下来挂上，不用手动挑。
/// 索引在 /subtitles/index.json（key = 片子的 id / pickcode）。
enum SubtitleRemote {

    static func fetch(id: String, base: String) async -> String? {
        guard !id.isEmpty, !base.isEmpty else { return nil }
        let root = base.hasSuffix("/") ? base : base + "/"
        guard let indexURL = URL(string: root + "subtitles/index.json") else { return nil }

        // 索引同样是加密的，先解；解不开再退明文
        var payload: Data?
        if let encURL = URL(string: root + "subtitles/index.enc"),
           let (enc, _) = try? await URLSession.shared.data(from: encURL),
           let plain = try? VaultAPI.vaultDecrypt(enc) {
            payload = plain
        } else if let (raw, _) = try? await URLSession.shared.data(from: indexURL) {
            payload = raw
        }

        guard let data = payload,
              let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let ent = dict[id] as? [String: Any],
              let name = ent["vtt"] as? String, !name.isEmpty else { return nil }

        guard let fileURL = URL(string: root + "subtitles/" + name) else { return nil }
        guard let (sub, _) = try? await URLSession.shared.data(from: fileURL), !sub.isEmpty else {
            return nil
        }

        let ext = (name as NSString).pathExtension.isEmpty ? "vtt" : (name as NSString).pathExtension
        let dest = SubtitleStore.subtitleDir.appendingPathComponent(id + "." + ext)
        try? sub.write(to: dest)

        // 已经有了就换成站上这份（可能是后来才生成/更新的）
        return dest.path
    }
}
