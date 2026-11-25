import Foundation

/// 本机字幕库的管家：导入、认片、手动绑定、默认时间偏移、清理。
///
/// 以前这块只是「往 Subtitles 文件夹里塞文件」，塞进去就没人管了：
/// 文件名对不上就永远挂不上，GBK 的字幕塞进来是乱码，轴偏了每次开播都得手调。
/// 这里把这三件事一次解决：
///
/// 1. 导入时把编码统一成 UTF-8（GBK / GB18030 / Big5 / UTF-16 都认），
///    播放器读到的永远是正常中文；
/// 2. 认不出片名的字幕可以「手动指定给某一部片」，绑定存下来，以后开播自动挂；
/// 3. 每条字幕可以存一个默认时间偏移，进片自动应用，不用每次手动拖。
///
/// 字幕本体还是放在 Documents/Subtitles 里，跟以前完全兼容。
@MainActor
final class SubtitleLibrary: ObservableObject {

    static let shared = SubtitleLibrary()

    /// 库里的一条字幕
    struct Entry: Identifiable, Hashable {
        let id: String          // 文件名（含扩展名），唯一键
        let url: URL
        let size: Int64
        let code: String        // 从文件名认出来的番号，认不出是空
        let stem: String        // 去掉番号/后缀后的片名，给模糊匹配用
        let cues: Int           // 字幕条数
        let encoding: String    // 导入时识别出的原编码
        var offset: Double      // 默认时间偏移（秒）
        var boundItemID: String?    // 手动指定给哪一部片（VideoItem.id）
        var boundTitle: String?     // 那一部片的标题（只用来显示）
        var boundCode: String?      // 那一部片的番号（换个入口进来也能认出）

        var isBound: Bool { boundItemID != nil || (boundCode?.isEmpty == false) }
    }

    @Published private(set) var entries: [Entry] = []
    @Published private(set) var busy = false
    /// 界面上那句状态（导入结果 / 出错原因）
    @Published var message: String = ""
    /// 库每变一次 +1，外面靠它判断要不要刷新
    @Published private(set) var rev: Int = 0

    private struct Meta: Codable {
        var offset: Double = 0
        var boundItemID: String?
        var boundTitle: String?
        var boundCode: String?
        var encoding: String = ""
    }

    private var meta: [String: Meta] = [:]
    /// 字幕条数按文件名缓存：重排顺序、改偏移都会触发 reload，
    /// 每次都把整个文件读一遍的话，库一大就是干耗电。
    private var cuesCache: [String: Int] = [:]
    private let metaKey = "nv.sub.meta.v1"

    private init() {
        loadMeta()
        reload()
    }

    // MARK: - 元数据

    private func loadMeta() {
        guard let data = UserDefaults.standard.data(forKey: metaKey),
              let m = try? JSONDecoder().decode([String: Meta].self, from: data) else { return }
        meta = m
    }

    private func saveMeta() {
        if let data = try? JSONEncoder().encode(meta) {
            UserDefaults.standard.set(data, forKey: metaKey)
        }
    }

    // MARK: - 扫描

    /// 重新扫一遍字幕目录，把每条字幕的基本信息算出来
    func reload() {
        let dir = SubtitleStore.subtitleDir
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []

        var list: [Entry] = []
        list.reserveCapacity(files.count)
        for f in files {
            let ext = f.pathExtension.lowercased()
            guard SubtitleStore.extensions.contains(ext) else { continue }
            let name = f.lastPathComponent
            let size = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            let code = SubtitleSearch.code(from: name)
            let stem = SubtitleAuto.videoStem(name)
            // 条数按文件名缓存，同一份文件不会被反复解
            let m = meta[name]
            list.append(Entry(id: name, url: f, size: size, code: code, stem: stem,
                              cues: cuesOf(f), encoding: m?.encoding ?? "",
                              offset: m?.offset ?? 0,
                              boundItemID: m?.boundItemID,
                              boundTitle: m?.boundTitle,
                              boundCode: m?.boundCode))
        }
        list.sort { a, b in
            // 没指定给任何片的排前面——那些才是需要处理的
            if a.isBound != b.isBound { return !a.isBound }
            return a.id.localizedStandardCompare(b.id) == .orderedAscending
        }
        entries = list
        rev += 1
    }

    /// 字幕条数：只数时间轴行，跟别处保持一致
    private func cuesOf(_ url: URL) -> Int {
        let key = url.lastPathComponent
        if let hit = cuesCache[key] { return hit }
        var n = 0
        if let data = try? Data(contentsOf: url), data.count < 8_000_000 {
            let text = SubtitleSearch.decode(data)
            if !text.isEmpty {
                if text.contains("-->") {
                    n = SubtitleAuto.cueCount(text)
                } else {
                    // ASS/SSA：数 Dialogue 行
                    n = text.split(separator: "\n").reduce(0) { acc, line in
                        acc + (line.hasPrefix("Dialogue:") ? 1 : 0)
                    }
                }
            }
        }
        cuesCache[key] = n
        return n
    }

    var count: Int { entries.count }

    var boundCount: Int { entries.filter { $0.isBound }.count }

    var unboundCount: Int { entries.filter { !$0.isBound }.count }

    var statusText: String {
        if entries.isEmpty { return "字幕库还是空的：点下面从「文件」导入，或者同步 115 里的字幕目录" }
        var s = "本机字幕库 \(entries.count) 条"
        if boundCount > 0 { s += " · 已指定 \(boundCount) 条" }
        s += " · 待认领 \(unboundCount) 条"
        return s
    }

    // MARK: - 导入（统一转成 UTF-8）

    /// 从「文件」App 选进来的字幕（可多选），全部转成 UTF-8 存进字幕库。
    /// 返回：成功条数、失败条数、第一条导入后的路径（播放页当场挂用）
    @discardableResult
    func importFiles(_ urls: [URL]) -> (ok: Int, fail: Int, firstPath: String?) {
        guard !urls.isEmpty else { return (0, 0, nil) }
        busy = true
        defer { busy = false }

        var ok = 0, fail = 0
        var firstPath: String?
        for url in urls {
            let needsScope = url.startAccessingSecurityScopedResource()
            defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

            guard let data = try? Data(contentsOf: url), !data.isEmpty else { fail += 1; continue }
            guard let decoded = Self.decodeText(data) else { fail += 1; continue }
            // 拿到的东西得真像字幕，别把 jpg 之类塞进来当字幕
            let looksLikeSub = decoded.text.contains("-->")
                || decoded.text.contains("[Script Info]") || decoded.text.contains("Dialogue:")
            guard looksLikeSub else { fail += 1; continue }

            let name = Self.sanitize(url.lastPathComponent)
            guard !name.isEmpty else { fail += 1; continue }
            let dest = SubtitleStore.subtitleDir.appendingPathComponent(name)
            do {
                try decoded.text.write(to: dest, atomically: true, encoding: .utf8)
                var m = meta[name] ?? Meta()
                m.encoding = decoded.encoding
                meta[name] = m
                cuesCache.removeValue(forKey: name)
                ok += 1
                if firstPath == nil { firstPath = dest.path }
            } catch {
                fail += 1
            }
        }
        saveMeta()
        reload()
        if ok > 0 {
            message = "导进来 \(ok) 条字幕" + (fail > 0 ? "，\(fail) 条没读出来" : "")
        } else {
            message = "没导进来：看看选的是不是 .srt / .ass / .ssa / .vtt 文件"
        }
        return (ok, fail, firstPath)
    }

    /// 「加载本地字幕」用的导入：从「文件」里选的这一条，原样收进字幕库并返回落盘路径。
    ///
    /// 跟上面 `importFiles` 的差别，都是实际踩出来的：
    ///   · **认 .zip / .gz 字幕包**：站上下的字幕常常是一个 srt 套在压缩包里，
    ///     带密码的那种也按「站点配置 → 字幕包解压密码」试一遍，不用用户先解压；
    ///   · **保留原扩展名**：.ass / .ssa / .vtt 直接存原样（mpv 认，样式不丢），
    ///     只有压缩包才落成 .srt；
    ///   · **同名覆盖**：用户改完字幕重新选一次，挂上的就该是新那份，别留一堆 `(1)`。
    @discardableResult
    func importLocalFiles(_ urls: [URL])
        -> (ok: Int, fail: Int, firstPath: String?, names: [String], errors: [String]) {
        guard !urls.isEmpty else { return (0, 0, nil, [], []) }
        busy = true
        defer { busy = false }

        var ok = 0, fail = 0
        var firstPath: String?
        var names: [String] = []
        var errors: [String] = []

        for url in urls {
            let needsScope = url.startAccessingSecurityScopedResource()
            defer { if needsScope { url.stopAccessingSecurityScopedResource() } }

            let display = url.lastPathComponent
            guard let data = try? Data(contentsOf: url), !data.isEmpty else {
                fail += 1; errors.append("「\(display)」读不出来"); continue
            }
            // 字幕再大也就几 MB，几十 MB 的一定不是字幕，别把内存撑爆
            guard data.count <= 48 * 1024 * 1024 else {
                fail += 1; errors.append("「\(display)」太大了，不像字幕文件"); continue
            }

            let ext = url.pathExtension.lowercased()
            let isArchive = ext == "zip" || ext == "gz"
                || (data.count >= 2 && data[data.startIndex] == 0x50 && data[data.index(after: data.startIndex)] == 0x4b)

            var text: String?
            var saveExt = ext
            if isArchive {
                // 包里抽出来的统一是 SRT 文本（ass 也转过来了）
                text = SubtitleParsing.subtitleText(from: data)
                saveExt = "srt"
            } else if SubtitleStore.extensions.contains(ext) {
                text = Self.decodeText(data)?.text
            }
            // 扩展名不认识、或者按文本解失败（网盘有时把类型改掉）：再当压缩包 / 裸字幕试一次
            if text == nil {
                text = SubtitleParsing.subtitleText(from: data)
                if text != nil, !SubtitleStore.extensions.contains(saveExt) { saveExt = "srt" }
            }
            guard var body = text, !body.isEmpty else {
                fail += 1; errors.append("「\(display)」不是字幕：认不出时间轴"); continue
            }
            let looksLikeSub = body.contains("-->") || body.contains("[Script Info]") || body.contains("Dialogue:")
            guard looksLikeSub else {
                fail += 1; errors.append("「\(display)」里没有字幕内容"); continue
            }

            // 落盘名字：压缩包按包名（去掉 .zip）存成 .srt，其余按原名
            let base = url.deletingPathExtension().lastPathComponent
            if saveExt.isEmpty || saveExt == "gz" { saveExt = "srt" }
            let name = Self.sanitize(base.isEmpty ? "本地字幕" : base) + "." + saveExt

            let dest = SubtitleStore.subtitleDir.appendingPathComponent(name)
            do {
                // 统一成 UTF-8 + LF：老播放器不认 BOM，CRLF 也有读串行的
                body = body.replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                // BOM 留着的话，老播放器第一行会冒方块
                if body.hasPrefix("\u{FEFF}") { body.removeFirst() }
                try body.write(to: dest, atomically: true, encoding: .utf8)
                var m = meta[name] ?? Meta()
                m.encoding = isArchive ? "UTF-8（从压缩包取出）" : (Self.decodeText(data)?.encoding ?? "UTF-8")
                meta[name] = m
                cuesCache.removeValue(forKey: name)
                ok += 1
                names.append(name)
                if firstPath == nil { firstPath = dest.path }
            } catch {
                fail += 1; errors.append("「\(display)」存不进字幕库")
            }
        }

        saveMeta()
        reload()
        if ok > 0 {
            message = "本地字幕进来了 \(ok) 条" + (fail > 0 ? "，\(fail) 条没认出来" : "")
        } else if let first = errors.first {
            message = first
        }
        return (ok, fail, firstPath, names, errors)
    }

    /// 文件名里去掉 / 和 : 这类落不了盘的字符
    private static func sanitize(_ raw: String) -> String {
        raw.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 编码识别：UTF-8 / UTF-16 先试，然后 GB18030（大陆坛子最常见）和 Big5，
    /// 两种中文编码都解一遍，看谁解出来的常用汉字多就用谁——只看「能不能解」不够，
    /// GBK 的字幕硬用 Big5 解也能解出来，只是满屏生僻字。
    static func decodeText(_ data: Data) -> (text: String, encoding: String)? {
        if let s = String(data: data, encoding: .utf8), !s.isEmpty, !s.contains("\u{FFFD}") {
            return (s, "UTF-8")
        }
        if data.count % 2 == 0, let s = String(data: data, encoding: .utf16), !s.isEmpty {
            return (s, "UTF-16")
        }

        let gb = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.big5.rawValue)))

        var best: (text: String, encoding: String, score: Double)?
        if let s = String(data: data, encoding: gb), !s.isEmpty, !s.contains("\u{FFFD}") {
            best = (s, "GB18030/GBK", commonScore(s))
        }
        if let s = String(data: data, encoding: big5), !s.isEmpty, !s.contains("\u{FFFD}") {
            let sc = commonScore(s)
            if best == nil || sc > best!.score {
                best = (s, "Big5", sc)
            }
        }
        if let b = best { return (b.text, b.encoding) }
        if let s = String(data: data, encoding: .isoLatin1), !s.isEmpty {
            return (s, "Latin-1")
        }
        return nil
    }

    /// 常用汉字表。用来在两三种「都能解」的编码里挑对的那个：
    /// GBK 的字幕硬用 Big5 解也能解出来，只是满屏生僻字，这一比就露馅。
    private static let commonHan: Set<Unicode.Scalar> = Set("""
        的一是不了在人我有他这个们中来上大为和国地到以说时要就出会可你对生能而子那得
        于着下自之年过发后作里用道行所然家种事成方多经么去法学如都同现当没动面起看定
        天分还进好小部其些主样理心她本前开但因只从想实日军者意它与长把机十民第公此已
        工使情明性知全三又关点正业外将两高间由问很最重并物手应战向头文体政美相见被利
        什二等产或新己制身果加西斯月话合回特代内信表化老给世位次度门任常先海通教儿原
        东声提立及比员解水名真论处走义各入几口认条平系气题活尔更别打女变四神总何电数
        安少报才结反受目太量再感建务做接必场件计管期市直德资命山金指克许统区保至队形
        社便空决治展马科司五基眼书非则听白却界达光放强即像难且权思王象完设式色路记南
        品住告类求据程北边死张该交规万取拉格望觉术领共确传师观清今切院让识候带导争运
        笑飞风步改收根干造言联持组每济车亲极林服快办议往元英士证近失转夫令准布始怎呢
        存未远叫台单影具罗字爱击流备兵连调深商算质团集百需价花党华城石级整府离况亚请
        技际约示复病息究线似官火断精满支视消越器容照须九增研写称企八功吗包片史委乎查
        轻易早曾除农找装广显吧阿李标谈吃图念六引历首医局突专费号尽另周较注语仅考落青
        随选列武红响虽推势参希古众构房半节土投某案黑维革划敌致陈律足态护七兴派孩验责
        营星够章音跟志底站严巴例防族供效续施留讲型料终答紧黄绝奇察母京段依批群项故按
        河米围江织害斗双境客纪采举杀攻父苏密低朝友诉止细愿千值仍男钱破网热助倒育属坐
        帝限船脸职速刻乐否刚威毛状率甚独球般普怕弹校苦创假久错承印晚兰试股拿脑预谁益
        阳若哪微尼继送急血惊伤素药适波夜省初喜卫源食险待述陆习置居劳财环排福纳欢雷警
        获模充负云停木游龙树疑层冷洲冲射略范竟句室异激汉村哈策演简卡罪判担州静退既衣
        您宗积余痛检差富灵协角占配征修皮挥胜降阶审沉坚善妈刘读啊超免压银买皇养伊怀执
        副乱抗犯追帮宣佛岁航优怪香著田铁控税左右份穿艺背阵草脚概恶块顿敢守酒岛托央户
        烈洋哥索胡款靠评版宝座释景顾弟登货互付伯慢欧换闻危忙核暗姐介坏讨丽良序升监临
        亮露永呼味野架域沙掉括舰鱼杂误湾吉减编楚肯测败屋跑梦散温困剑渐封救贵枪缺楼县
        尚毫移娘朋画班智亦耳恩短掌恐遗固席松秘谢鲁遇康虑幸均销钟诗藏赶剧票损忽巨炮旧
        端探湖录叶春乡附吸予礼港雨呀板庭妇归睛饭额含顺输摇招婚脱补谓督毒油疗旅泽材灭
        逐莫笔亡鲜词圣择寻厂睡博勒烟授诺伦岸奥唐卖俄炸载洛健堂旁宫喝借君禁阴园谋宋避
        抓荣姑孙逃牙束跳顶玉镇雪午练迫爷篇肉嘴馆遍凡础洞卷坦牛宁纸训私庄祖丝翻暴森塔
        默握戏隐熟骨访弱蒙歌店鬼软典欲萨伙遭盘爸扩盖弄雄稳忘亿刺拥徒姆杨齐赛趣曲刀床
        迎冰虚玩析窗醒妻透购替塞努休虎扬途侵刑绿兄迅套贸毕唯谷轮库迹尤竞街促延震弃甲
        伟麻川申缓潜闪售灯针哲络抵朱埃抱鼓植纯夏忍页杰筑折郑贝尊吴秀混臣雅振染盛怒舞
        """.unicodeScalars)

    /// 常用汉字占比。挑编码用。
    static func commonScore(_ text: String) -> Double {
        var han = 0, common = 0
        for ch in text.unicodeScalars {
            guard ch.value >= 0x4E00, ch.value <= 0x9FFF else { continue }
            han += 1
            if commonHan.contains(ch) { common += 1 }
        }
        guard han > 0 else { return 0 }
        return Double(common) / Double(han)
    }

    // MARK: - 绑定 / 偏移 / 删除

    /// 把这条字幕手动指定给某一部片（名字对不上也能挂）
    func bind(_ entry: Entry, to item: VideoItem) {
        var m = meta[entry.id] ?? Meta()
        m.boundItemID = item.id
        m.boundTitle = item.displayTitle
        m.boundCode = item.code.isEmpty ? nil : item.code
        meta[entry.id] = m
        saveMeta()
        reload()
        message = "「\(entry.id)」以后自动挂到《\(item.displayTitle)》"
    }

    /// 取消指定
    func unbind(_ entry: Entry) {
        var m = meta[entry.id] ?? Meta()
        m.boundItemID = nil
        m.boundTitle = nil
        m.boundCode = nil
        meta[entry.id] = m
        saveMeta()
        reload()
        message = "已取消「\(entry.id)」的指定"
    }

    /// 这条字幕的默认时间偏移（秒）。正数 = 字幕往后推
    func setOffset(_ entry: Entry, _ sec: Double) {
        var m = meta[entry.id] ?? Meta()
        m.offset = max(-120, min(120, (sec * 10).rounded() / 10))
        meta[entry.id] = m
        saveMeta()
        reload()
    }

    func delete(_ entry: Entry) {
        try? FileManager.default.removeItem(at: entry.url)
        cuesCache.removeValue(forKey: entry.id)
        meta.removeValue(forKey: entry.id)
        saveMeta()
        reload()
        message = "删掉了「\(entry.id)」"
    }

    func deleteAll() {
        for e in entries { try? FileManager.default.removeItem(at: e.url) }
        cuesCache.removeAll()
        meta.removeAll()
        saveMeta()
        reload()
        message = "字幕库已清空"
    }

    // MARK: - 给播放器用

    /// 只查「手动指定」这一条：播放前最先问它，命中了就不必再去网上折腾。
    /// 传进来的是 115 的 pickcode 或者站上条目 id，两个都认；再按番号兜一层。
    func boundEntry(itemID: String, code: String) -> Entry? {
        for e in entries where e.isBound {
            if !itemID.isEmpty, let id = e.boundItemID, id == itemID { return e }
        }
        let want = code.trimmingCharacters(in: .whitespaces)
        guard !want.isEmpty else { return nil }
        let norm = Self.normCode(want)
        for e in entries where e.isBound {
            if let bc = e.boundCode, !bc.isEmpty, Self.normCode(bc) == norm { return e }
        }
        return nil
    }

    /// 这部片该用哪条字幕：先看手动指定的，再按番号 / 片名认。
    /// 认出来的不会有副作用（只是给播放器一个提示），认错了播的时候还能手动换。
    func entry(for item: VideoItem) -> Entry? {
        let code = item.code.trimmingCharacters(in: .whitespaces)
        // 1) 手动指定的最优先
        for e in entries where e.isBound {
            if let id = e.boundItemID, id == item.id { return e }
        }
        // 同一部片从别的入口进来（站上 / 115 / 外站）id 会不一样，
        // 番号没有的欧美片就只能靠标题认
        for e in entries where e.isBound {
            if let t = e.boundTitle, !t.isEmpty, t == item.displayTitle { return e }
        }
        if !code.isEmpty {
            let norm = Self.normCode(code)
            for e in entries where e.isBound {
                if let bc = e.boundCode, !bc.isEmpty, Self.normCode(bc) == norm { return e }
            }
        }
        // 2) 文件名里带番号
        if !code.isEmpty {
            let norm = Self.normCode(code)
            for e in entries where !e.code.isEmpty && Self.normCode(e.code) == norm { return e }
        }
        // 3) 按片名词命中率（欧美片没番号，靠这条）
        let want = Self.tokens(item.displayTitle)
        guard want.count >= 3 else { return nil }
        var best: (Entry, Int)?
        for e in entries {
            let have = Set(Self.tokens(e.stem))
            let hit = want.filter { have.contains($0) }.count
            guard hit >= 3, Double(hit) / Double(want.count) >= 0.6 else { continue }
            if best == nil || hit > best!.1 { best = (e, hit) }
        }
        return best?.0
    }

    /// 播放时该给这条字幕设多少偏移
    func offset(forPath path: String) -> Double {
        let name = URL(fileURLWithPath: path).lastPathComponent
        return meta[name]?.offset ?? 0
    }

    nonisolated private static func normCode(_ s: String) -> String {
        s.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    private static let stopWords: Set<String> = [
        "the", "and", "with", "for", "her", "his", "she", "him", "full",
        "hd", "uhd", "uncut", "remastered", "part", "xxx", "p2p", "wrb",
        "hdr", "hevc", "aac", "web", "dl", "mp4", "mkv", "2160p", "1080p", "4k"
    ]

    /// 纯数字里这些是画质/规格，不是片名内容
    private static let skipNumbers: Set<String> = ["720", "1080", "2160", "480", "360", "1440", "240", "60"]

    /// 片名切词。**日期数字要留着**——欧美片没番号，片名就是「Vixen 25 02 07」这种，
    /// 把数字全当垃圾滤掉以后只剩一个 vixen，任何一部 Vixen 的片都能对上，
    /// 反而认不出来。留着 25/02/07 三个数字，命中率才算得准。
    /// 代价是画质数字（1080/2160）要单独排掉，不然每部片都「命中」。
    private static func tokens(_ s: String) -> [String] {
        s.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { w in
                if w.isEmpty || stopWords.contains(w) { return false }
                if w.allSatisfy({ $0.isNumber }) {
                    return w.count >= 2 && !skipNumbers.contains(w)
                }
                return w.count >= 3
            }
    }

    /// 预览前几句（挑字幕里的正文，跳过序号和时间轴）
    func preview(_ entry: Entry, lines: Int = 6) -> String {
        guard let data = try? Data(contentsOf: entry.url) else { return "" }
        let text = SubtitleSearch.decode(data)
        guard !text.isEmpty else { return "" }
        var out: [String] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.contains("-->") { continue }
            if Int(line) != nil { continue }
            if line.hasPrefix("[") || line.hasPrefix("Dialogue:") || line.contains(":") && line.count < 26 {
                continue
            }
            // 去掉 ASS 的花括号标签
            var clean = line
            while let a = clean.firstIndex(of: "{"), let b = clean.firstIndex(of: "}"), a < b {
                clean.removeSubrange(a...b)
            }
            clean = clean.trimmingCharacters(in: .whitespaces)
            if clean.isEmpty { continue }
            out.append(clean)
            if out.count >= lines { break }
        }
        return out.joined(separator: "\n")
    }
}

/// 字幕对时偏移，按「这部片」记。
/// 以前是按每次新生成的临时字幕文件名记的——字幕文件每次带新 UUID，
/// 用户调好的偏移重开一次就归零，等于白调。所以这里改成跟片子绑。
enum SubOffsetStore {
    static func key(for item: VideoItem) -> String {
        let base = item.code.isEmpty ? item.title : item.code
        let k = base.lowercased().filter { $0.isLetter || $0.isNumber }
        return "nv.sub.off." + (k.isEmpty ? "default" : String(k.prefix(90)))
    }

    static func value(for item: VideoItem) -> Double {
        UserDefaults.standard.double(forKey: key(for: item))
    }

    /// 正数 = 字幕往后推。上限 ±120 秒，够覆盖任何剪辑版本差。
    static func save(_ sec: Double, for item: VideoItem) {
        let v = max(-120, min(120, (sec * 10).rounded() / 10))
        UserDefaults.standard.set(v, forKey: key(for: item))
    }
}
