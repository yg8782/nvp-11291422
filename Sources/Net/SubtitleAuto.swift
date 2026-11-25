import Foundation

/// 播放时自动给片子配中文字幕，并且**先校验再挂**。
///
/// 这一层是全分区共用的：115 库、Lada/LTX、4K、破解、国产/欧美、missav、全网无码，
/// 只要进播放页就走同一套流程，不存在「这个分区有字幕、那个分区没有」。
///
/// 找的顺序（越前面越准，命中就停）：
///   1. App 里已经存着的（以前挂过、或者你手动导入的）
///   2. 115 网盘同一个文件夹里的字幕文件（压制组常把 .srt/.ass 跟片放一起）
///   3. JAV 中文字幕站（按番号查，一次拿回简/繁多个版本）
///   4. 通用字幕库兜底（欧美片、字幕站没收的番号）
///
/// 在线来的每一条都打分：
///   · 番号对不对得上（大头）
///   · 字幕末句时间 vs 视频真实时长，差太多直接淘汰——挂错时间轴比没字幕还难受
///   · 字幕覆盖率（只覆盖半部片的不要）、条数（只有零星几句的不要）
///   · 第一句是不是开头就出、简体优先
/// 分最高的那条才挂；低于阈值宁可不挂。
enum SubtitleAuto {

    struct Match {
        let path: String
        let text: String
        let note: String
        let code: String
        /// 0...100，越高越确定
        let confidence: Int
        /// 时长核对的结果，nil = 没拿到视频时长，只能按番号认
        let durationRatio: Double?
    }

    private struct Candidate {
        let text: String
        let name: String
        let source: String
        let lang: String
        let endTime: Double
        let startTime: Double
        /// 字幕条数：太少说明是零星片段，不是整部
        let cueCount: Int
        /// 字幕站自己报的片长（秒），0 = 不知道
        let durationHint: Double
        /// 这条是从哪个源来的：jz（中文字幕站）/ jss（JAV 字幕库）/
        /// jz（中文字幕站）/ lib（通用库）/ mt（机翻）/ local
        /// 双源核对只认不同家族的两条，同一个站出两条不算「两个源」
        var family: String = ""
    }

    // MARK: - 主入口

    /// - Parameters:
    ///   - name: 文件名或片名（番号从里面抠）
    ///   - code: 已知番号，空就从 name 里抠
    ///   - folderID: 115 的目录 id，有就先看同目录有没有配套字幕
    ///   - pickcode: 115 的文件 pickcode，用来问真实时长；不是 115 的片子传空
    ///   - durationHint: 片库自带的时长（秒）。有它就不依赖 115 也能核时间轴
    static func auto(name: String, code hint: String = "", folderID: String? = nil,
                     pickcode: String, durationHint: Double = 0,
                     allowOnline: Bool = true,
                     budget: Double = 55,
                     stage: ((String) -> Void)? = nil) async -> Match? {
        let work = Task { () -> Match? in
            await autoCore(name: name, code: hint, folderID: folderID, pickcode: pickcode,
                           durationHint: durationHint, allowOnline: allowOnline, stage: stage)
        }
        return await raceMatch(work, budget: budget)
    }

    /// 一趟匹配最多等多久。到点不管走到哪一步都先交结果，
    /// 面板上不能永远挂着「搜索中…」——那看着就是没反应。
    private static func raceMatch(_ work: Task<Match?, Never>, budget: Double) async -> Match? {
        await withTaskGroup(of: Match?.self) { group in
            group.addTask { await work.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(6, budget) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            work.cancel()
            return first
        }
    }

    /// 单步限时：这一步最多等 seconds 秒，到点就当它没有，接着往下走。
    /// 一条链串好几步，不这么掐着，加起来能拖到两三分钟。
    private static func step<T>(_ seconds: Double, _ body: @escaping () async -> T?) async -> T? {
        let work = Task { await body() }
        return await withTaskGroup(of: T?.self) { group in
            group.addTask { await work.value }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(2, seconds) * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            work.cancel()
            return first
        }
    }

    private static func autoCore(name: String, code hint: String, folderID: String?,
                                 pickcode: String, durationHint: Double,
                                 allowOnline: Bool,
                                 stage: ((String) -> Void)?) async -> Match? {
        let code = resolveCode(hint, name)
        let stem = videoStem(name)
        // 没番号的（欧美片）拿清洗过的片名去比对，不然一节点号对不上词
        let matchStem = code.isEmpty ? cleanQuery(stem) : stem

        // 0) 字幕库里手动指定给这部片的那条：最确定的一条，直接挂，不去网上折腾
        if let bound = await SubtitleLibrary.shared.boundEntry(itemID: pickcode, code: code) {
            let text = (try? String(contentsOf: bound.url, encoding: .utf8)) ?? ""
            // 手动指定的也要是中文的：老版本把英文字幕也存进来过
            if !text.isEmpty, looksChinese(text) {
                return Match(path: bound.url.path, text: text,
                             note: "字幕库里手动指定 · 直接挂",
                             code: code, confidence: 100, durationRatio: nil)
            }
        }

        // 1) 本地已有（以前校验过/手动挂过的，直接信）
        if let hit = localMatch(code: code, stem: stem, pickcode: pickcode) { return hit }

        // 2) 115 同目录（同一部片的配套字幕，最准）
        if let folderID, !folderID.isEmpty {
            let r = await from115(folderID: folderID, code: code, stem: stem)
            if let hit = r.match { return hit }
        }

        // 2.5) 同目录没有：到 115 全盘找这部片自己的字幕文件。
        // 压制组常把字幕单独存一处，只在同目录找会漏掉一大批。
        // 这一步不联网到外站，命中就是这部片自带的中文，比外网机翻准。
        // 中字译本（allowOnline == false）不走这条：画面本身带中文，没必要等它。
        if allowOnline, !pickcode.isEmpty {
            let r = await from115Global(code: code, stem: matchStem, pickcode: pickcode)
            if let hit = r.match { return hit }
        }

        // 画面自带中文的中字译本（115 里的中字成品）：本机 + 同目录都没有就别折腾了。
        // 那种成品本身就是最准的中文，再拿外网机翻盖上去只会更差，还白等十几秒。
        guard allowOnline else { return nil }

        // 3/4) 在线：几个源都问，谁匹配度高挂谁
        var duration = durationHint > 0 ? durationHint : await videoDuration(pickcode: pickcode)
        var candidates: [Candidate] = []
        stage?(code.isEmpty ? "正在查欧美中文字幕（中文字幕站 / 通用库）…" : "正在查 JAV 中文字幕站…")

        if !code.isEmpty {
            for jav in await JavSubtitleSource.candidates(code: code) {
                // 字幕站有时只给日文原版：那不是中文字幕，挂上去等于没字幕。
                // 客户端不再机翻，这种直接跳过。
                if jav.lang == "日文" { continue }
                candidates.append(Candidate(text: jav.text,
                                            name: jav.name,
                                            source: "JAV 中文字幕站",
                                            lang: jav.lang,
                                            endTime: jav.endTime,
                                            startTime: jav.startTime,
                                            cueCount: cueCount(jav.text),
                                            durationHint: jav.durationHint,
                                            family: "jss"))
                // 字幕站报了片长、片库又没给，就拿它当核对基准
                if duration <= 0, jav.durationHint > 0 { duration = jav.durationHint }
            }

            // JAV 中文字幕站已经给出够准的中文（番号对得上、句数够、有片长时
            // 时间轴也对得上）：立刻挂，不再等第二家。
            // 以前这里还要等另一家最多 22 秒，开播后屏幕上十几秒都是空的，
            // 看着就像「字幕根本没做」——其实结果早拿到了。
            if let quick = await finish(candidates.filter { $0.family == "jss" },
                                  code: code, duration: duration, stem: matchStem,
                                  pickcode: pickcode, wantDate: dateKey(name)),
               quick.confidence >= 75 {
                return quick
            }

            // JAV 中文字幕站（javzimu）：按番号再问一家。这家是日本区的首选来源。
            // 但站上搜索是模糊的、错条目不少——这份字幕必须与色花堂自译 / 自提区
            // 对得上才允许挂（用户硬要求）。核对与搜索同时开工，不额外拖时间。
            let sehuaWarm = sehuaStart(code: code, name: matchStem, budget: 16)
            let jz = await JavZimaSubtitle.candidates(code: code, name: matchStem,
                                                      duration: duration, budget: 22, stage: stage)
            var jzKeep: [Candidate] = []
            for h in jz {
                jzKeep.append(Candidate(text: h.text,
                                        name: h.name,
                                        source: "中文字幕站",
                                        lang: h.name.contains("繁体") ? "繁体" : "简体",
                                        endTime: h.endTime,
                                        startTime: h.startTime,
                                        cueCount: cueCount(h.text),
                                        durationHint: 0,
                                        family: "jz"))
            }
            if !jzKeep.isEmpty {
                let att = await sehuaWarm?.value ?? SehuaSubtitleZone.Attestation()
                let (jzOk, jzNote) = SehuaSubtitleZone.verdict(att, text: jzKeep[0].text,
                                                               duration: duration)
                if jzOk {
                    candidates.append(contentsOf: jzKeep)
                    if let quick = await finish(jzKeep,
                                          code: code, duration: duration, stem: matchStem,
                                          pickcode: pickcode, wantDate: dateKey(name)),
                       quick.confidence >= 75 {
                        return addNote(quick, jzNote)
                    }
                } else {
                    stage?("中文字幕站这一份没过色花堂核对：\(jzNote)")
                }
            } else {
                // 字幕站空手：核对任务不用等了，别白占一个网页内核
                sehuaWarm?.cancel()
            }
        }

        // 有番号 = 日本片：只认 JAV 专门字幕站，别的源一概不掺。
        // 混进来的通用库/机翻条目经常「番号对上了、正文是别的片」，比没字幕还坑。
        //
        // 例外：欧美片名被误抠出「番号」（`BangBros.25.03.30.xxx` → `BANGBROS-25`）时，
        // 上面那条日本链必然空手而归——这种一律回落到欧美链，不然整片区永远是「没字幕」。
        var westernFallback = false
        if !code.isEmpty {
            let usable = candidates.contains {
                (score($0, code: code, duration: duration, stem: matchStem,
                       wantDate: dateKey(name))?.score ?? 0) >= 60
            }
            westernFallback = !usable && looksWestern(name)
            if westernFallback { stage?("日文站没有，按欧美片继续找…") }
        }

        if code.isEmpty || westernFallback {
            // 0.5) 欧美片先问 JAV 中文字幕站（按片名搜）。
            // 只给 20 秒预算——开播前不能让人干等，没拿到就走后面的通用库。
            // 这一份同样要过色花堂自译 / 自提区核对（那边收的就是欧美中字）。
            stage?("正在查中文字幕站的欧美中文字幕…")
            let sehuaWarm = sehuaStart(code: code, name: name, budget: 16)
            let jzHits = await JavZimaSubtitle.candidates(code: "", name: name,
                                                          duration: duration, budget: 20, stage: nil)
            var jzKeep: [Candidate] = []
            for jz in jzHits {
                jzKeep.append(Candidate(text: jz.text, name: jz.name,
                                        source: "中文字幕站",
                                        lang: "简体",
                                        endTime: jz.endTime, startTime: jz.startTime,
                                        cueCount: cueCount(jz.text), durationHint: 0,
                                        family: "jz"))
            }
            if !jzKeep.isEmpty {
                let att = await sehuaWarm?.value ?? SehuaSubtitleZone.Attestation()
                let (jzOk, jzNote) = SehuaSubtitleZone.verdict(att, text: jzKeep[0].text,
                                                               duration: duration)
                if jzOk {
                    candidates.append(contentsOf: jzKeep)
                    _ = jzNote
                } else {
                    stage?("中文字幕站这一份没过色花堂核对：\(jzNote)")
                }
            } else {
                sehuaWarm?.cancel()
            }

            // 欧美片没番号，只能靠片名去通用字幕库找。一个查询词不一定搜得到：
            // 先照完整片名搜，不行再把尾巴砍短（厂牌+片名头几个词）再来一遍。
            // 每个结果照样过一遍打分（片名重合度 + 时长吻合），不准的挂不上。
            stage?("正在查通用字幕库…")
            for (idx, q) in westernQueries(stem).enumerated() {
                // 欧美片的条目里基本没有中文版本（实测一部 14 种语言、0 个中文）。
                // 而且查询词一多，每条查询都要真探条目页，第一次开播能等半分钟。
                // 所以只拿最精确的两路去探中文，剩下的交给下面的
                // EnglishSubtitleSource —— 那一步在同一个条目里本来就会优先挑 zh-CN 版本。
                if idx >= 2 { break }
                guard let sub = await step(9, { await SubtitleSearch.chineseSRT(query: q, maxTries: 1) }) else { continue }
                let c = Candidate(text: sub.text,
                                  name: sub.name,
                                  source: "字幕库",
                                  lang: sub.lang,
                                  endTime: sub.endTime,
                                  startTime: SubtitleSearch.firstCueStart(sub.text),
                                  cueCount: cueCount(sub.text),
                                  durationHint: 0)
                candidates.append(c)
                // 这一条已经够准了就不再多搜几趟，省掉播放前的等待
                if let r = score(c, code: code, duration: duration, stem: matchStem,
                                 wantDate: dateKey(name)), r.score >= 75 {
                    break
                }
            }

            // 上面找的全是「网上现成的中文」。一条能用的都没有，说明这几个厂牌
            // 本来就没有中文译制（实测 Vixen/Blacked/Tushy 中文条目几乎是 0）。
            // 客户端的机翻已经移除，这一层只再确认一次通用库里有没有中文原版；
            // 没有就是真没有——宁可不挂，也不把外文字幕冒充成能看的字幕。
            let usable = candidates.contains {
                (score($0, code: code, duration: duration, stem: matchStem,
                       wantDate: dateKey(name))?.score ?? 0) >= 60
            }
            if !usable,
               let en = await step(10, { await EnglishSubtitleSource.subtitle(queries: westernQueries(stem)) }),
               en.isChinese {
                candidates.append(Candidate(text: en.text,
                                            name: en.name,
                                            source: "字幕库 · 中文原版",
                                            lang: "中文",
                                            endTime: en.endTime,
                                            startTime: en.startTime,
                                            cueCount: cueCount(en.text),
                                            durationHint: 0))
            }
        }
        return await finish(candidates, code: code, duration: duration, stem: matchStem,
                      pickcode: pickcode, wantDate: dateKey(name))
    }

    /// 用户手动输一个番号/片名去找
    static func manual(query raw: String, code hint: String = "", pickcode: String = "",
                       durationHint: Double = 0,
                       budget: Double = 65,
                       stage: ((String) -> Void)? = nil) async -> Match? {
        let work = Task { () -> Match? in
            await manualCore(query: raw, code: hint, pickcode: pickcode,
                             durationHint: durationHint, stage: stage)
        }
        return await raceMatch(work, budget: budget)
    }

    private static func manualCore(query raw: String, code hint: String, pickcode: String,
                                   durationHint: Double,
                                   stage: ((String) -> Void)?) async -> Match? {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 3 else { return nil }
        let code = resolveCode(hint, q)
        if let bound = await SubtitleLibrary.shared.boundEntry(itemID: pickcode, code: code) {
            let text = (try? String(contentsOf: bound.url, encoding: .utf8)) ?? ""
            if !text.isEmpty, looksChinese(text) {
                return Match(path: bound.url.path, text: text,
                             note: "字幕库里手动指定 · 直接挂",
                             code: code, confidence: 100, durationRatio: nil)
            }
        }
        if let hit = localMatch(code: code, stem: q, pickcode: pickcode) { return hit }

        var duration = durationHint > 0 ? durationHint : await videoDuration(pickcode: pickcode)
        var candidates: [Candidate] = []

        if !code.isEmpty {
            stage?("正在查 JAV 中文字幕站…")
            for jav in await JavSubtitleSource.candidates(code: code) {
                candidates.append(Candidate(text: jav.text, name: jav.name, source: "JAV 中文字幕站",
                                            lang: jav.lang, endTime: jav.endTime,
                                            startTime: jav.startTime,
                                            cueCount: cueCount(jav.text),
                                            durationHint: jav.durationHint,
                                            family: "jss"))
                if duration <= 0, jav.durationHint > 0 { duration = jav.durationHint }
            }

            // 第二家按番号再问一遍：两家都给、又对得上，直接判「一致」挂上。
            // javzimu 这一份还要过色花堂自译 / 自提区核对（跟搜索同时开工）。
            let sehuaWarm = sehuaStart(code: code, name: q, budget: 16)
            let jz = await JavZimaSubtitle.candidates(code: code, name: q,
                                                      duration: duration, budget: 24, stage: stage)
            var jzKeep: [Candidate] = []
            for h in jz {
                jzKeep.append(Candidate(text: h.text, name: h.name, source: "中文字幕站",
                                        lang: "简体", endTime: h.endTime,
                                        startTime: h.startTime,
                                        cueCount: cueCount(h.text), durationHint: 0,
                                        family: "jz"))
            }
            if !jzKeep.isEmpty {
                let att = await sehuaWarm?.value ?? SehuaSubtitleZone.Attestation()
                let (jzOk, jzNote) = SehuaSubtitleZone.verdict(att, text: jzKeep[0].text,
                                                               duration: duration)
                if jzOk {
                    candidates.append(contentsOf: jzKeep)
                    _ = jzNote
                } else {
                    stage?("中文字幕站这一份没过色花堂核对：\(jzNote)")
                }
            } else {
                sehuaWarm?.cancel()
            }
        }
        stage?("正在查通用字幕库…")
        // 手动搜也只能试一次：以前这里用默认的 6 次重试，一个站慢下来就是好几分钟，
        // 面板上一直「搜索中…」，看着就是卡死了
        if let sub = await step(12, { await SubtitleSearch.chineseSRT(query: q, maxTries: 1) }) {
            candidates.append(Candidate(text: sub.text, name: sub.name, source: "字幕库",
                                        lang: sub.lang, endTime: sub.endTime,
                                        startTime: SubtitleSearch.firstCueStart(sub.text),
                                        cueCount: cueCount(sub.text),
                                        durationHint: 0))
        }

        // 手动搜同样先给中文字幕站一个机会（这块是真人译制，比机翻准）
        // 带假番号的欧美片也一样回落过来（见 autoCore 里那段说明）
        var westernFallback = false
        if !code.isEmpty {
            let usable = candidates.contains {
                (score($0, code: code, duration: duration, stem: q,
                       wantDate: dateKey(q))?.score ?? 0) >= 60
            }
            westernFallback = !usable && looksWestern(q)
        }
        if code.isEmpty || westernFallback {
            stage?("正在查中文字幕站的欧美中文字幕…")
            let sehuaWarm = sehuaStart(code: code, name: q, budget: 16)
            let jzHits = await JavZimaSubtitle.candidates(code: "", name: q,
                                                          duration: duration, budget: 22, stage: nil)
            var jzKeep: [Candidate] = []
            for jz in jzHits {
                jzKeep.append(Candidate(text: jz.text, name: jz.name, source: "中文字幕站",
                                        lang: "简体", endTime: jz.endTime,
                                        startTime: jz.startTime, cueCount: cueCount(jz.text),
                                        durationHint: 0, family: "jz"))
            }
            if !jzKeep.isEmpty {
                let att = await sehuaWarm?.value ?? SehuaSubtitleZone.Attestation()
                let (jzOk, jzNote) = SehuaSubtitleZone.verdict(att, text: jzKeep[0].text,
                                                               duration: duration)
                if jzOk {
                    candidates.append(contentsOf: jzKeep)
                    _ = jzNote
                } else {
                    stage?("中文字幕站这一份没过色花堂核对：\(jzNote)")
                }
            } else {
                sehuaWarm?.cancel()
            }
        }

        // 手动搜也可能碰上「全网没中文」的欧美片。机翻已经移除，
        // 这里只最后问一次通用库有没有中文原版；没有再手输别的番号/片名。
        if code.isEmpty || westernFallback {
            let usable = candidates.contains {
                (score($0, code: code, duration: duration, stem: q,
                       wantDate: dateKey(q))?.score ?? 0) >= 60
            }
            if !usable,
               let en = await step(10, { await EnglishSubtitleSource.subtitle(queries: westernQueries(q)) }),
               en.isChinese {
                candidates.append(Candidate(text: en.text, name: en.name,
                                            source: "字幕库 · 中文原版", lang: "中文",
                                            endTime: en.endTime, startTime: en.startTime,
                                            cueCount: cueCount(en.text), durationHint: 0))
            }
        }
        return await finish(candidates, code: code, duration: duration, stem: q,
                      pickcode: pickcode, wantDate: dateKey(q))
    }

    /// 番号从哪来：优先用传进来的，抠不出来再从片名里抠
    /// 名字看着像欧美片吗（决定要不要走英文片源这条路）。
    ///
    /// 以前只要片名里有**一个汉字**就直接判「不是欧美片」——115 里一堆
    /// 「MILFY 泳池边的下午 1080p」「Vixen 中文字幕 24.05.12」这样的名字，
    /// 整条找字幕的链路被一句话跳过，屏幕上不出字、也不说为什么（2026-11-22 实测：
    /// 一部 MILFY 的片播到 53 秒，一条字幕、一条状态都没有）。
    /// 现在改成：先认厂牌，有厂牌就认；没厂牌再看剥掉中日韩字以后还剩多少英文。
    /// 假名和日本番号照样排除，不会被中文片名带偏。
    static func looksWestern(_ name: String) -> Bool {
        let stem = videoStem(name)
        let up = stem.uppercased()

        // 一、片名里出现了厂牌：混了多少中文都算欧美片
        let marks = ["VIXEN", "BLACKED", "DEEPER", "TUSHY", "BRAZZERS", "BANGBROS",
                     "REALITYKINGS", "REALITY KINGS", "PASSIONHD", "NUBILE", "MILFY",
                     "MYLF", "SLAYED", "WIFEY", "JULESJORDAN", "JULES JORDAN",
                     "NAUGHTY", "PORNHUB", "ONLYFANS", "21SEXTURY", "DORCEL",
                     "EVILANGEL", "TEAMSKEET", "TEAM SKEET", "POVD", "FAMILYSTROKES",
                     "BRATTYSIS", "PERVMOM", "SISLOVESME", "MOFOS",
                     "DIGITALPLAYGROUND", "PRIVATE"]
        for m in marks where up.contains(m) { return true }

        // 二、假名：日片，没有例外
        for u in stem.unicodeScalars where (0x3040...0x30FF).contains(u.value) { return false }

        // 三、日本番号（SSIS-123）也是日片
        if WesternStudio.hasJapaneseCode(stem) { return false }

        // 四、没厂牌就看字母：中日韩字剥掉后还剩几个正经英文词
        var latin = ""
        var han = 0
        for ch in stem {
            guard ch.unicodeScalars.count == 1,
                  let v = ch.unicodeScalars.first?.value else { continue }
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) { han += 1; continue }
            if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) { continue }
            latin.append(ch)
        }
        let words = latin.split(whereSeparator: { !$0.isLetter }).filter { $0.count >= 3 }
        guard words.count >= 2, latin.filter({ $0.isLetter }).count >= 6 else { return false }
        // 中文占大头、英文只是「完整版 / 中文字幕」这种尾巴 → 不算欧美片
        if han >= 8, words.count < 4 { return false }
        return true
    }

    private static func resolveCode(_ hint: String, _ name: String) -> String {
        let fromHint = SubtitleSearch.code(from: hint)
        if !fromHint.isEmpty { return SubtitleSearch.normalize(fromHint) }
        let fromName = SubtitleSearch.code(from: name)
        return fromName.isEmpty ? "" : SubtitleSearch.normalize(fromName)
    }

    // MARK: - 色花堂核对（javzimu 的字幕必须与自译 / 自提区对得上才挂）

    /// 把核对并行跑起来（与字幕站搜索同时进行，不额外拖时间）。
    /// 档位没开就返回 nil，调用处什么都不用管。
    private static func sehuaStart(code: String, name: String,
                                   budget: Double) -> Task<SehuaSubtitleZone.Attestation, Never>? {
        guard SehuaSubtitleZone.wantsCheck else { return nil }
        return Task {
            await SehuaSubtitleZone.attest(code: code, name: name,
                                           needText: SehuaSubtitleZone.mode == .text,
                                           budget: budget)
        }
    }

    /// 预热一次核对结论。门禁档位没开就直接回空结论，不花时间。
    private static func sehuaAttest(code: String, name: String,
                                    budget: Double) async -> SehuaSubtitleZone.Attestation {
        guard SehuaSubtitleZone.wantsCheck else { return SehuaSubtitleZone.Attestation() }
        return await SehuaSubtitleZone.attest(code: code, name: name,
                                              needText: SehuaSubtitleZone.mode == .text,
                                              budget: budget)
    }

    /// 在 Match 的说明里补一句（色花堂核对结论），状态行上直接能看到
    private static func addNote(_ m: Match, _ extra: String) -> Match {
        guard !extra.isEmpty else { return m }
        return Match(path: m.path, text: m.text, note: m.note + " · " + extra,
                     code: m.code, confidence: m.confidence, durationRatio: m.durationRatio)
    }

    // MARK: - 匹配度

    /// 给每个候选打分，挑最高的那个；时间轴差太远的直接淘汰
    // MARK: - 挂之前的两道关：双源一致 → 严格自检 → 打分

    /// 候选收齐之后的收口：
    /// 1) 两个不同站都给了同一部片的字幕、时间轴和文本对得上 → 判「一致」，直接挂，最高权重。
    /// 2) 每条真人译制候选再过一遍严格自检，把挂错片 / 坏时间轴 / 假中文剔掉。
    /// 3) 剩下的交给原来的打分，谁高挂谁。
    private static func finish(_ candidates: [Candidate], code: String, duration: Double,
                               stem: String, pickcode: String,
                               wantDate: String?) async -> Match? {
        if let dual = await dualConfirmed(candidates, code: code, duration: duration, stem: stem,
                                          pickcode: pickcode, wantDate: wantDate) {
            return dual
        }
        // 每条真人译制候选先分「错误 / 无用」两类再剔：错误 = 跟这部片对不上
        // （时间轴偏移、只覆盖半部、编码坏），无用 = 文本本身没价值
        // （碎句、日文没译完、满屏重复、水印广告）。两类分开数，状态行上要看得见。
        var wrong = 0
        var useless = 0
        let passed = candidates.filter { c in
            if c.family.isEmpty && c.source != "字幕库" && c.source != "字幕库 · 中文原版" {
                return true
            }
            let r = SubtitleQuality.check(c.text, duration: duration, code: code, name: c.name)
            switch r.kind {
            case .wrong: wrong += 1
            case .useless: useless += 1
            case .usable: break
            }
            return r.ok
        }
        guard var m = pick(passed, code: code, duration: duration, stem: stem,
                           pickcode: pickcode, wantDate: wantDate) else {
            return nil
        }
        var tail: [String] = []
        if wrong > 0 { tail.append("剔掉 \(wrong) 条错误字幕") }
        if useless > 0 { tail.append("剔掉 \(useless) 条无用字幕") }
        if !tail.isEmpty {
            m = Match(path: m.path, text: m.text, note: m.note + " · " + tail.joined(separator: "、"),
                      code: m.code, confidence: m.confidence, durationRatio: m.durationRatio)
        }
        return m
    }

    /// 双源核对：中文字幕站（jz）对 另一家真人译制源（日本区 jss）。
    /// 两边都得先过自检、再判一致；一致就以 97 的置信度直接挂上，
    /// 不再让机翻或者通用库来抢，也不用用户自己点。
    private static func dualConfirmed(_ candidates: [Candidate], code: String, duration: Double,
                                      stem: String, pickcode: String,
                                      wantDate: String?) async -> Match? {
        guard let jz = bestOf(candidates.filter { $0.family == "jz" },
                              code: code, duration: duration, stem: stem, wantDate: wantDate) else {
            return nil
        }
        let others = candidates.filter { $0.family == "jss" }
        guard let other = bestOf(others, code: code, duration: duration,
                                 stem: stem, wantDate: wantDate) else { return nil }

        let v = SubtitleCrossCheck.agree(jz.text, other.text, duration: duration)
        guard v.agree else { return nil }

        // 两家对上还不够：javzimu 这一份还要过色花堂自译 / 自提区核对（用户硬要求）。
        // 前面多半已经预热过，这里基本是读缓存。
        var sehuaNote = ""
        if SehuaSubtitleZone.wantsCheck {
            let att = await sehuaAttest(code: code, name: stem, budget: 14)
            let (ok, n) = SehuaSubtitleZone.verdict(att, text: jz.text, duration: duration)
            guard ok else { return nil }
            sehuaNote = n
        }

        var note = "\(jz.source) + \(other.source) 双源一致 · 中文 · \(v.note)"
        if !sehuaNote.isEmpty { note += " · \(sehuaNote)" }
        guard let saved = save(text: jz.text, name: jz.name, code: code,
                               pickcode: pickcode, note: note) else { return nil }
        var ratio: Double?
        if duration > 60, jz.endTime > 30 {
            ratio = abs(jz.endTime - duration) / duration
        }
        return Match(path: saved.path, text: saved.text, note: saved.note,
                     code: saved.code, confidence: 97, durationRatio: ratio)
    }

    /// 一组候选里最能用的那条（先过自检，再按原打分挑最高的）
    private static func bestOf(_ list: [Candidate], code: String, duration: Double,
                               stem: String, wantDate: String?) -> Candidate? {
        var best: (Candidate, Int)?
        for c in list {
            guard SubtitleQuality.check(c.text, duration: duration,
                                        code: code, name: c.name).ok else { continue }
            guard let r = score(c, code: code, duration: duration, stem: stem,
                                wantDate: wantDate) else { continue }
            if best == nil || r.score > best!.1 { best = (c, r.score) }
        }
        return best?.0
    }

    private static func pick(_ candidates: [Candidate], code: String,
                             duration: Double, stem: String, pickcode: String,
                             wantDate: String? = nil) -> Match? {
        var best: (c: Candidate, score: Int, ratio: Double)?
        for c in candidates {
            guard let r = score(c, code: code, duration: duration, stem: stem,
                                wantDate: wantDate) else { continue }
            let better: Bool
            if best == nil {
                better = true
            } else if r.score != best!.score {
                better = r.score > best!.score
            } else if r.ratio >= 0, best!.ratio < 0 {
                // 同分：时间轴对得上的那版优先
                better = true
            } else if r.ratio >= 0, best!.ratio >= 0 {
                better = r.ratio < best!.ratio
            } else {
                better = false
            }
            if better { best = (c, r.score, r.ratio) }
        }
        // 60 分以下：番号要么对不上、要么只有零碎线索，宁可不挂
        guard let b = best, b.score >= 60 else { return nil }

        let note: String
        if b.ratio >= 0 {
            let pct = Int(((1 - b.ratio) * 100).rounded())
            note = "\(b.c.source) · \(b.c.lang) · 匹配度 \(b.score)%（时长吻合 \(pct)%）"
        } else {
            note = "\(b.c.source) · \(b.c.lang) · 匹配度 \(b.score)%（按番号认）"
        }
        guard let saved = save(text: b.c.text, name: b.c.name, code: code,
                               pickcode: pickcode, note: note) else { return nil }
        return Match(path: saved.path, text: saved.text, note: saved.note,
                     code: saved.code, confidence: b.score,
                     durationRatio: b.ratio >= 0 ? b.ratio : nil)
    }

    /// 返回 nil = 这条不能要（时间轴明显对不上 / 内容不完整 / 根本不是中文）
    private static func score(_ c: Candidate, code: String,
                              duration: Double, stem: String,
                              wantDate: String? = nil) -> (score: Int, ratio: Double)? {
        // 第一道过滤：语言。只挂中文字幕——日文原版、英文字幕一律不碰，
        // 哪怕这条是唯一一条、哪怕时间轴完全对得上。用户要的是看得懂的中字。
        let lang = c.lang
        if lang.contains("日文") || lang.contains("日语")
            || lang.contains("英文") || lang.contains("英语") {
            return nil
        }
        // 第二道过滤：内容不是中文的直接淘汰——英文、日文原文、乱码字幕
        // 挂上去看着像有字幕，实际一句都读不懂，比没字幕更难受
        guard looksChinese(c.text) else { return nil }

        var s = 0

        // 番号
        if !code.isEmpty {
            let subCode = SubtitleSearch.normalize(SubtitleSearch.code(from: c.name))
            if !subCode.isEmpty, subCode == code {
                s += 70
            } else if !subCode.isEmpty, subCode.contains(code) || code.contains(subCode) {
                s += 45
            } else if subCode.isEmpty {
                // 名字里没番号，但来源本身就是按番号查出来的（JAV 站 / 中文字幕站）
                s += (c.source == "JAV 中文字幕站" || c.source == "中文字幕站") ? 55 : 35
            } else {
                s -= 25
            }
        } else {
            // 没番号（欧美片居多）：只能靠片名相似度，词都对不上就直接否掉
            let overlap = nameOverlap(c.name, stem)
            if overlap == 0 {
                // 真人译制那两个源是拿这部片的搜词直接搜出来的，条目名写成中文也正常；
                // 名字对不上不等于挂错片——交给下面的时长核对去否，别在这里一刀切。
                // 通用库和机翻照旧当场淘汰。
                if c.family == "jz" {
                    s += 8
                } else {
                    return nil
                }
            } else {
                s += overlap
            }

            // 日期：同厂牌同女优的片经常只差这一个日期，词重合度也差不多——
            // 日期对不上就是另一部片，直接淘汰。这条比时长更早、也更硬
            // （欧美片的时长还常常拿不到 115 的元数据）。
            let haveDate = dateKey(c.name)
            if let w = wantDate, let h = haveDate {
                if w == h { s += 50 } else { return nil }
            } else if wantDate != nil {
                // 字幕名里没写日期：没法确认是同一部，降权但不当场枪毙
                // （有些上传者把日期换成了 (rq) 这类后缀）
                s -= 15
            }
        }

        // 内容完整性：只有零星几句的不是整部片的字幕
        if c.cueCount > 0 {
            if c.cueCount < 15 { s -= 35 }
            else if c.cueCount < 60 { s -= 10 }
            else if c.cueCount >= 200 { s += 6 }
        }

        // 时长（最硬的证据）。片库没给时长时才退回字幕站自己报的
        var base = duration
        if base <= 60, c.durationHint > 0 { base = c.durationHint }
        var ratio = -1.0
        if base > 60, c.endTime > 30 {
            ratio = abs(c.endTime - base) / base
            switch ratio {
            case ...0.02: s += 30
            case ...0.06: s += 24
            case ...0.12: s += 15
            case ...0.20: s += 5
            default: return nil          // 差两成以上，挂上去也是错位的
            }
            // 字幕只覆盖半部片的别要
            if c.endTime < base * 0.55 { return nil }
            // 字幕比片还长一截，多半是别部的
            if c.endTime > base * 1.15 { return nil }
        }

        // 第一句该在开头附近出
        if c.startTime > 0, c.startTime < 180 { s += 5 }
        if c.startTime > 300 { s -= 10 }
        // 简体优先（阅读习惯），繁体也算中文
        if c.lang.contains("简") { s += 5 }
        else if c.lang.contains("繁") { s += 2 }

        // 机翻这条本来就是最后一道兜底：没拿到视频时长（比如走全网源、115 没给元数据）
        // 的时候没有时间轴可核，只能靠片名顶——但只给「片名三个实词都对上」的情况加分，
        // 对不上的照样不挂，宁可没字幕也不挂错片。
        if c.source.hasPrefix("英文字幕"), ratio < 0, nameOverlap(c.name, stem) >= 3 {
            s += 12
        }

        return (min(100, max(0, s)), ratio)
    }

    /// 字幕名和视频片名有多少个词对得上（只看长度 > 2 的词）
    private static func nameOverlap(_ subName: String, _ stem: String) -> Int {
        func words(_ t: String) -> Set<String> {
            let base = (t as NSString).deletingPathExtension.lowercased()
            let parts = base.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            return Set(parts.map(String.init).filter { $0.count > 2 })
        }
        let a = words(subName)
        let b = words(stem)
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let common = a.intersection(b).count
        if common >= 3 { return 45 }
        if common == 2 { return 32 }
        if common == 1 { return 15 }
        return 0
    }

    /// 字幕条数。只数时间轴行，够粗也够准
    static func cueCount(_ text: String) -> Int {
        guard text.contains("-->") else { return 0 }
        var n = 0
        for line in text.split(separator: "\n", omittingEmptySubsequences: false)
        where line.contains("-->") {
            n += 1
        }
        return n
    }

    /// 这条字幕是不是中文的。
    /// 汉字太少、假名比汉字还多（日文原文）、拉丁字母压倒性多（英文）、
    /// 或者掺了大批替换字符（编码坏了），都判掉。
    static func looksChinese(_ text: String) -> Bool {
        guard text.count > 80 else { return false }
        var han = 0
        var kana = 0
        var latin = 0
        var broken = 0
        for ch in text {
            guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { continue }
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                han += 1
            } else if (0x3040...0x30FF).contains(v) {
                kana += 1
            } else if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
                latin += 1
            } else if v == 0xFFFD {
                broken += 1
            }
        }
        guard han >= 30 else { return false }
        if kana * 4 > han { return false }          // 假名多 = 日文原文
        if latin > han * 3 { return false }         // 字母远多于汉字 = 英文
        if broken * 20 > han { return false }       // 一堆替换符 = 编码坏了
        return true
    }

    /// 115 报的真实时长（秒）；拿不到就 0，退化成只看番号
    private static func videoDuration(pickcode: String) async -> Double {
        guard !pickcode.isEmpty else { return 0 }
        guard let meta = await Cloud115.shared.videoMeta(pickcode: pickcode) else { return 0 }
        return Double(meta.duration)
    }

    // MARK: - 本地

    static func localMatch(code: String, stem: String, pickcode: String) -> Match? {
        let keys = [code, stem, pickcode].map { $0.lowercased() }
            .filter { !$0.isEmpty }
        guard !keys.isEmpty else { return nil }

        let files = SubtitleStore.all().filter {
            ["srt", "ass", "ssa", "vtt"].contains($0.pathExtension.lowercased())
        }
        // 先按番号/片名精确前缀命中，再退到包含
        var best: (url: URL, rank: Int)?
        for f in files {
            let n = f.deletingPathExtension().lastPathComponent.lowercased()
            var rank = 0
            for (i, k) in keys.enumerated() {
                let base = i == 0 ? 100 : (i == 1 ? 50 : 20)
                if n == k { rank = max(rank, base + 3) }
                else if n.hasPrefix(k) { rank = max(rank, base + 2) }
                else if n.contains(k) { rank = max(rank, base) }
            }
            // 分隔符不一样也得算同一个片名：视频名带点、字幕名带空格（或反过来）
            // 是最常见的一对，光比字符串永远对不上，于是导入的字幕一直不挂。
            let flatRank = nameRank(stem, f.deletingPathExtension().lastPathComponent)
            if flatRank >= 45 { rank = max(rank, flatRank >= 100 ? 103 : 92) }
            guard rank > 0 else { continue }
            // 中文的优先
            if n.contains("zh") || n.contains("chs") || n.contains("chi") || n.contains("cn")
                || n.contains("中文") || n.contains("简") || n.contains("繁") {
                rank += 10
            }
            if best == nil || rank > best!.rank { best = (f, rank) }
        }
        // 欧美片没番号：字幕库里的文件名是「片名 + 厂牌」那种，跟视频文件名
        // 很少一字不差，靠 contains 永远对不上。改用「词命中率」再兜一次。
        if best == nil, code.isEmpty, let fz = localFuzzy(stem: stem) { return fz }
        guard let pick = best else { return nil }
        let text = (try? String(contentsOf: pick.url, encoding: .utf8)) ?? (try? String(contentsOf: pick.url)) ?? ""
        // 只认中文内容：老版本把英文字幕存成 `<番号>.zh.srt`，
        // 于是这部片每次开播都「本地已有 · 直接挂」一条英文上去。
        guard !text.isEmpty, looksChinese(text) else {
            return code.isEmpty ? localFuzzy(stem: stem) : nil
        }
        return Match(path: pick.url.path, text: text, note: "本地已有 · 直接挂",
                     code: code, confidence: 100, durationRatio: nil)
    }

    /// 本地字幕库按「词命中率」匹配（欧美片走这条：没有番号可对）。
    /// 卡卡字幕组那类按片名命名、还把厂牌写进去的字幕，靠这条才认得出。
    /// 门槛卡得死：至少要命中 3 个词、覆盖 6 成以上，宁可没字幕也不挂错片。
    static func localFuzzy(stem: String) -> Match? {
        let stop: Set<String> = ["the", "and", "with", "for", "her", "his", "she", "him",
                                 "full", "hd", "uhd", "uncut", "remastered", "part",
                                 "xxx", "p2p", "wrb", "hdr", "hevc", "aac", "web", "dl"]
        func tokens(_ s: String) -> [String] {
            s.lowercased()
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .map(String.init)
                .filter { $0.count >= 3 && !stop.contains($0) && !$0.allSatisfy { $0.isNumber } }
        }
        let want = tokens(cleanQuery(stem))
        guard want.count >= 3 else { return nil }
        let files = SubtitleStore.all().filter {
            ["srt", "ass", "ssa", "vtt"].contains($0.pathExtension.lowercased())
        }
        var best: (url: URL, score: Double, hit: Int)?
        for f in files {
            let base = f.deletingPathExtension().lastPathComponent
            let have = Set(tokens(base))
            guard !have.isEmpty else { continue }
            let hit = want.filter { have.contains($0) }.count
            guard hit >= 3 else { continue }
            var score = Double(hit) / Double(want.count)
            guard score >= 0.6 else { continue }
            let n = base.lowercased()
            if n.contains("zh") || n.contains("chs") || n.contains("chi") || n.contains("cn")
                || n.contains("中文") || n.contains("简") || n.contains("繁") { score += 0.15 }
            if best == nil || score > best!.score { best = (f, score, hit) }
        }
        guard let pick = best else { return nil }
        let text = (try? String(contentsOf: pick.url, encoding: .utf8))
            ?? (try? String(contentsOf: pick.url)) ?? ""
        // 内容必须是中文，理由同 localMatch
        guard !text.isEmpty, text.contains("-->"), looksChinese(text) else { return nil }
        return Match(path: pick.url.path, text: text,
                     note: "本地字幕库 · 按片名对上 \(pick.hit)/\(want.count) 个词",
                     code: "", confidence: min(95, 60 + pick.hit * 8), durationRatio: nil)
    }

    // MARK: - 片名比对键

    /// 片名比对键：去掉站点前缀、分隔符、画质尾巴，只留字母和数字。
    ///
    /// 这一步是「115 同目录字幕明明在、就是不挂」的根：
    /// 视频名 `Milfy.25.08.22.Sophia.Locke.XXX.2160P.mp4` 过 videoStem 之后点是空格，
    /// 字幕名 `www.98t.la@Milfy.25.08.22.Sophia.Locke.srt` 还带着点，
    /// 两边直接比前缀永远不相等。
    static func flatKey(_ raw: String) -> String {
        var s = raw
        if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
        s = s.lowercased()
        // 同一家厂牌在网盘里有两种拼法（milfy / milfty），必须当成同一个词
        s = s.replacingOccurrences(of: "milfty", with: "milfy")
        var out = ""
        for ch in s where ch.isLetter || ch.isNumber { out.append(ch) }
        for junk in ["2160p", "1080p", "720p", "480p", "4k", "uhd", "hdr", "x264", "x265",
                     "h264", "h265", "hevc", "aac", "webrip", "webdl", "bluray", "xxx"] {
            out = out.replacingOccurrences(of: junk, with: "")
        }
        return out
    }

    /// 片名里能当「人名/片名」用的词（纯字母、三个字母以上）
    private static let nameStop: Set<String> = [
        "www", "com", "net", "la", "the", "and", "for", "with", "xxx", "com",
        "www98tla", "2160p", "1080p", "720p", "4k", "hd", "uhd"
    ]

    private static func nameWords(_ raw: String) -> [String] {
        var s = raw
        if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
        return s.lowercased()
            .split(whereSeparator: { !$0.isLetter })
            .map(String.init)
            .filter { $0.count >= 3 && !nameStop.contains($0) }
    }

    /// 名字重合度打分（给欧美片用：没有番号，只能靠人名/片名对词）
    ///
    /// 两条死规矩：
    /// 1. 至少要重合三个词、且覆盖到视频名的七成，不然宁可不挂——挂错片比没字幕更烦；
    /// 2. 两边都带日期的话日期必须一样，不然同一女优不同场次会互相认错。
    private static func wordScore(_ rawVideo: String, _ rawSub: String) -> Int {
        let v = nameWords(rawVideo)
        let s = Set(nameWords(rawSub))
        guard v.count >= 3 else { return 0 }
        if let a = dateKey(rawVideo), let b = dateKey(rawSub), a != b { return 0 }
        let hit = v.filter { s.contains($0) }.count
        guard hit >= 3, Double(hit) / Double(v.count) >= 0.7 else { return 0 }
        return 45
    }

    /// 字幕名跟视频名对得上多少分（0 = 对不上）
    private static func nameRank(_ rawVideo: String, _ rawSub: String) -> Int {
        let v = flatKey(rawVideo)
        let s = flatKey(rawSub)
        guard !v.isEmpty, !s.isEmpty else { return 0 }
        if v == s { return 100 }
        if s.count >= 8, v.hasPrefix(s) { return 62 }
        if v.count >= 8, s.hasPrefix(v) { return 62 }
        if v.count >= 8, s.contains(v) { return 48 }
        return wordScore(rawVideo, rawSub)
    }

    // MARK: - 115 同目录

    /// 115 同目录的配套字幕。
    ///
    /// 返回两样东西：`match` = 中文的（能直接挂），`english` = 这部片自带的英文/外文原版。
    /// 以前这里不分语言，英文的 `.srt` 也会被当成「配套字幕 100%」挂上去，
    /// 还会以 `.zh.srt` 的名字存进字幕库——下一次开播就被认成「本地已有 · 直接挂」，
    /// 于是一部片永远显示英文。现在外文的只当机翻底稿，绝不直接挂。
    static func from115(folderID: String, code: String, stem: String)
        async -> (match: Match?, english: String?) {
        guard let list = try? await Cloud115.shared.listSubtitles(cid: folderID), !list.isEmpty else {
            return (nil, nil)
        }
        let extOK = ["srt", "ass", "ssa", "vtt"]
        let candidates = list.filter { extOK.contains($0.name.pathExtension_lower) }
        guard !candidates.isEmpty else { return (nil, nil) }

        // 打分：跟视频同名 > 带番号 > 中文标记
        //
        // 以前是拿「点已经换成空格」的 stem 去比「还带点」的字幕名，
        // 115 里几乎每条都带点、带站点前缀，于是永远 rank = 0，
        // 同目录明明放着中文字幕也不挂。现在一律先过 flatKey 抹平分隔符。
        var scored: [(file: CloudFile, rank: Int)] = []
        let codeLower = code.lowercased()
        for f in candidates {
            let base = f.name.deletingExt
            let baseLower = base.lowercased()
            var rank = nameRank(stem, base)
            if !codeLower.isEmpty, baseLower.contains(codeLower) { rank += 80 }
            if baseLower.contains("zh") || baseLower.contains("chs") || baseLower.contains("chi")
                || baseLower.contains("cn") || baseLower.contains("中文") || baseLower.contains("简") {
                rank += 20
            }
            if baseLower.contains("eng") || baseLower.hasSuffix("en") { rank -= 15 }
            if rank > 0 { scored.append((f, rank)) }
        }
        scored.sort { $0.rank > $1.rank }

        var english: String?
        for item in scored.prefix(3) {
            guard let data = await Cloud115.shared.downloadRaw(pickcode: item.file.pickcode) else { continue }
            let text = SubtitleSearch.decode(data)
            guard !text.isEmpty, text.contains("-->") || item.file.name.pathExtension_lower == "ass" else { continue }
            // 不是中文：留作机翻底稿（这部片原配时间轴，比外网抓的准），不挂
            guard looksChinese(text) else {
                if english == nil, text.count > 200 { english = text }
                continue
            }
            let nameHint = code.isEmpty ? item.file.name : code + "." + item.file.name.pathExtension_lower
            guard let hit = save(text: text, name: nameHint, code: code,
                                 pickcode: item.file.pickcode, note: "115 同目录 · 配套字幕") else { continue }
            return (Match(path: hit.path, text: hit.text, note: hit.note,
                          code: code, confidence: 100, durationRatio: nil), english)
        }
        return (nil, english)
    }

    // MARK: - 115 全盘字幕

    /// 同目录里没有字幕时，去 115 全盘找这部片的字幕文件。
    ///
    /// 只在同目录找会漏掉很大一批：压制组、字幕组常常把「片 + 字幕」分开存
    /// （一个装合集、一个专门放字幕），甚至字幕直接丢在上级目录里。
    /// 这条路不联网、只问自己的网盘，命中的就是这部片自己的中文字幕，比外网机翻准得多。
    ///
    /// 认得很紧：文件名必须带番号，或者跟片名有足够多的词重合，否则宁可不挂。
    static func from115Global(code: String, stem: String, pickcode: String)
        async -> (match: Match?, english: String?) {
        guard Cloud115.shared.isLoggedIn else { return (nil, nil) }

        let words = Set(stem.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map(String.init)
            .filter { $0.count >= 3 })
        guard !code.isEmpty || !words.isEmpty else { return (nil, nil) }

        var queries: [String] = []
        if !code.isEmpty {
            queries = [code]
        } else {
            // 欧美片没番号：网盘搜索是按词全文匹配。
            // 以前是从 stem 里砍掉第一个词再取四个词，拼出来是「25 08 22 Sophia」——
            // 三个数字加半个人名，一条都搜不出来。现在只用纯字母词（人名/片名）。
            let words = nameWords(matchStem.isEmpty ? stem : matchStem)
            if words.count >= 2 {
                queries.append(words.suffix(2).joined(separator: " "))   // 女优名：Sophia Locke
            }
            if words.count >= 3, queries.first != words.prefix(3).joined(separator: " ") {
                queries.append(words.prefix(3).joined(separator: " "))   // 厂牌 + 人名
            }
        }

        var seen = Set<String>()
        var picked: [(file: CloudFile, rank: Int)] = []
        for q in queries.prefix(2) {
            guard let list = try? await Cloud115.shared.searchFiles(keyword: q, limit: 120) else { continue }
            for f in list where Cloud115.isSubtitleName(f.name) {
                guard !seen.contains(f.pickcode) else { continue }
                seen.insert(f.pickcode)
                let base = f.name.deletingExt.lowercased()
                var rank = 0
                if !code.isEmpty, base.contains(code.lowercased()) { rank += 80 }
                let hits = words.filter { base.contains($0) }.count
                rank += hits * 12
                if base.contains("zh") || base.contains("chs") || base.contains("cht")
                    || base.contains("chi") || base.contains("cn") || base.contains("中文")
                    || base.contains("简") || base.contains("繁") || base.contains("中字") {
                    rank += 25
                }
                if base.contains("eng") || base.hasSuffix("en") { rank -= 20 }
                // 认得太松的不要：要么带番号，要么片名词对上两个以上
                let ok = (!code.isEmpty && base.contains(code.lowercased()))
                    || hits >= 2
                    || nameRank(stem, base) >= 45
                if ok, rank > 0 { picked.append((f, rank)) }
            }
        }
        picked.sort { $0.rank > $1.rank }

        var english: String?
        for item in picked.prefix(3) {
            guard let data = await Cloud115.shared.downloadRaw(pickcode: item.file.pickcode) else { continue }
            let text = SubtitleSearch.decode(data)
            guard !text.isEmpty, text.contains("-->") || item.file.name.pathExtension_lower == "ass" else { continue }
            // 外文的别当字幕挂（老版本就是在这儿把英文字幕存成 .zh.srt 的），
            // 只留一份当机翻底稿
            guard looksChinese(text) else {
                if english == nil, text.count > 200 { english = text }
                continue
            }
            let nameHint = code.isEmpty ? item.file.name : code + "." + item.file.name.pathExtension_lower
            guard let hit = save(text: text, name: nameHint, code: code,
                                 pickcode: pickcode, note: "115 网盘 · 配套字幕") else { continue }
            return (Match(path: hit.path, text: hit.text, note: hit.note,
                          code: code, confidence: 100, durationRatio: nil), english)
        }
        return (nil, english)
    }

    // MARK: - 面板里手选字幕

    /// 同目录里的字幕清单，给面板直接列出来。
    ///
    /// 自动认片总有认不出的（字幕名被改过、带一串上传者加的后缀）。
    /// 以前认不出就只剩一句「没找到」，用户还得自己去翻目录猜名字；
    /// 现在把这一文件夹里的字幕按「像不像这部片」排好序端上去，点一条就挂。
    static func folderSubtitles(folderID: String, name: String) async -> [CloudFile] {
        guard !folderID.isEmpty else { return [] }
        let video = name.deletingExt
        guard let list = try? await Cloud115.shared.listSubtitles(cid: folderID) else { return [] }
        let extOK = ["srt", "ass", "ssa", "vtt"]
        let usable = list.filter { extOK.contains($0.name.pathExtension_lower) }
        guard !usable.isEmpty else { return [] }
        var scored: [(CloudFile, Int)] = []
        for f in usable { scored.append((f, nameRank(video, f.name.deletingExt))) }
        scored.sort { a, b in
            if a.1 != b.1 { return a.1 > b.1 }
            return a.0.name < b.0.name
        }
        return scored.map { $0.0 }
    }

    /// 挂用户手点的那一份（不再挑语言、不再打分，点了就是要它）
    static func mount(file: CloudFile, name: String, code: String, pickcode: String) async -> Match? {
        guard let data = await Cloud115.shared.downloadRaw(pickcode: file.pickcode) else { return nil }
        let text = SubtitleSearch.decode(data)
        guard !text.isEmpty, text.contains("-->") || file.name.pathExtension_lower == "ass" else {
            return nil
        }
        let ext = file.name.pathExtension_lower
        let resolved = resolveCode(code, name)
        let hint = resolved.isEmpty ? file.name : resolved + "." + ext
        var note = "115 同目录 · 手动选的这一份"
        if !looksChinese(text) { note += "（不是中文）" }
        guard let hit = save(text: text, name: hint, code: resolved,
                             pickcode: pickcode, note: note) else { return nil }
        return Match(path: hit.path, text: hit.text, note: hit.note,
                     code: resolved, confidence: 100, durationRatio: nil)
    }

    // MARK: - 存盘

    @discardableResult
    static func save(text: String, name: String, code: String, pickcode: String, note: String) -> Match? {
        guard !text.isEmpty else { return nil }
        var ext = (name as NSString).pathExtension.lowercased()
        if !["srt", "ass", "ssa", "vtt"].contains(ext) { ext = "srt" }

        var base = code.isEmpty ? pickcode : code
        base = base.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        if base.isEmpty { base = "subtitle-\(Int(Date().timeIntervalSince1970))" }
        let fileName = base + ".zh." + ext
        let dest = SubtitleStore.subtitleDir.appendingPathComponent(fileName)
        do {
            try text.write(to: dest, atomically: true, encoding: .utf8)
        } catch {
            return nil
        }
        return Match(path: dest.path, text: text, note: note, code: code,
                     confidence: 0, durationRatio: nil)
    }

    // MARK: - 小工具

    static func videoStem(_ name: String) -> String {
        var s = name
        if let dot = s.lastIndex(of: "."), s.distance(from: s.startIndex, to: dot) > 3 {
            s = String(s[..<dot])
        }
        // 去掉分辨率/编码这类尾巴，剩下的当片名搜
        for junk in ["1080p", "720p", "4k", "2160p", "x264", "x265", "h264", "h265",
                     "hevc", "aac", "hdr", "uhd", "web-dl", "webrip", "bluray"] {
            s = s.replacingOccurrences(of: junk, with: " ", options: .caseInsensitive)
        }
        s = s.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        return s
    }

    /// 欧美片的查询词。
    ///
    /// 实测教训：把文件名里的日期原样丢进搜索（`Wifey 25 03 22 Jessi Rae`），
    /// subtitlecat 会返回 120 条同厂牌的无关结果，真那部被埋掉；
    /// 去掉数字只留「厂牌 + 女优名」，或者用站上的 `22.03.2025` 写法，命中就精确到 2~3 条。
    /// 所以顺序是「先去噪、再补日期型、最后才原始整名」：
    static func westernQueries(_ stem: String) -> [String] {
        var out: [String] = []
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard t.count >= 3, !out.contains(t) else { return }
            out.append(t)
        }
        let full = cleanQuery(stem)
        let words = full.split(separator: " ").map(String.init)
        // 纯数字词（日期、年份、1080 这类）一律先剔掉——它们只会把搜索搅浑
        let noNum = words.filter { !$0.allSatisfy { $0.isNumber } }

        // 厂牌名在字幕站的搜索里是毒药：实测同一部片
        //   `Tushy Cheerleader Kait` → 120 条，全是 Tushy 家别的老片，真那部被埋掉；
        //   `Cheerleader Kait`       → 24 条，全是这个人，目标就在最前面。
        // 所以「去掉第一个词（基本都是厂牌）」那一版要排在最前面。
        if noNum.count >= 3 {
            let tail = Array(noNum.dropFirst())
            add(tail.joined(separator: " "))
            if tail.count >= 2 { add(tail.prefix(3).joined(separator: " ")) }
        }

        add(noNum.joined(separator: " "))
        if noNum.count >= 3 { add(noNum.prefix(3).joined(separator: " ")) }
        // 再补一条「厂牌 + 日.月.年」：站上条目普遍是这个写法，能精确到一两部
        if let key = dateKey(stem), let head = noNum.first {
            add("\(head) \(dottedDate(key))")
        }
        add(full)
        return out
    }

    /// 手动搜字幕时先替用户把搜索词填好。
    /// 欧美片的原始片名是 `Tushy.26.11.15.Cheerleader.Kait...2160p.P2P` 这种，
    /// 原样丢进去只会搜回一堆同厂牌老片；这里给清洗过的「厂牌 + 人名」版本。
    static func searchHint(_ name: String, code: String) -> String {
        if !code.trimmingCharacters(in: .whitespaces).isEmpty { return code }
        return westernQueries(name).first ?? cleanQuery(name)
    }

    // MARK: - 日期

    /// 从片名/字幕名里抽日期，归一成 `yyyy-mm-dd`。
    /// 认这三种写法（这几个厂牌的文件名/条目名就这几套）：
    ///   `25 03 22`    → 年 月 日（115 里的文件名）
    ///   `2025 03 22`  → 年 月 日（四位年份）
    ///   `22.03.2025`  → 日 月 年（subtitlecat 条目名）
    /// **这个值比片名更硬**：同厂牌同女优的片往往只差日期，光靠词重合会把上一部挂到这一部上。
    static func dateKey(_ raw: String) -> String? {
        let parts = raw.split(whereSeparator: { !$0.isNumber }).map(String.init)
        guard parts.count >= 3 else { return nil }
        for i in 0...(parts.count - 3) {
            if let d = normalizeDate(parts[i], parts[i + 1], parts[i + 2]) { return d }
        }
        return nil
    }

    /// "2025-03-22" → "22.03.2025"（subtitlecat 条目的日期写法）
    private static func dottedDate(_ key: String) -> String {
        let p = key.split(separator: "-")
        guard p.count == 3 else { return key }
        return "\(p[2]).\(p[1]).\(p[0])"
    }

    private static func normalizeDate(_ a: String, _ b: String, _ c: String) -> String? {
        func num(_ s: String) -> Int? { Int(s) }
        guard let x = num(a), let y = num(b), let z = num(c) else { return nil }
        var year = 0, month = 0, day = 0
        if a.count == 4, (1900...2099).contains(x) {
            year = x; month = y; day = z
        } else if c.count == 4, (1900...2099).contains(z) {
            // 日.月.年（站上写法）；两位都 ≤12 时按欧美的日月年惯例
            year = z
            if x > 12, y <= 12 { day = x; month = y }
            else if y > 12, x <= 12 { day = y; month = x }
            else { day = x; month = y }
        } else if a.count == 2, b.count == 2, c.count == 2, (0...99).contains(x) {
            // 年 月 日（两位年份）：00~79 归 20xx
            year = x <= 79 ? 2000 + x : 1900 + x
            month = y; day = z
        } else {
            return nil
        }
        guard (1...12).contains(month), (1...31).contains(day) else { return nil }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    private static func cleanQuery(_ stem: String) -> String {
        // 片名里带一堆站点前缀（hhd800.com@ 之类），砍掉再搜
        var s = stem
        if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)...]) }
        // 欧美片名是点/下划线分隔的：deeper.25.03.30.nicole.aniston.diabolique.2160p
        // 直接搜一串点基本搜不到，先还原成正常片名，再把日期、画质尾巴摘掉
        s = s.replacingOccurrences(of: ".", with: " ")
        s = s.replacingOccurrences(of: "_", with: " ")
        s = s.replacingOccurrences(of: #"\b\d{2}\s\d{2}\s\d{2}\b"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\b(4k|2160p|1080p|720p|xxx|mp4|mkv|p2p)\b"#, with: " ",
                                   options: [.regularExpression, .caseInsensitive])
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        // 「MP4-P2P」这种尾巴被摘掉之后会留一个孤零零的 `-`，带进搜索只会搅浑结果
        s = s.replacingOccurrences(of: #"(^|\s)[-~|]+(\s|$)"#, with: " ", options: .regularExpression)
        while s.contains("  ") { s = s.replacingOccurrences(of: "  ", with: " ") }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 小扩展

extension String {
    var pathExtension_lower: String { (self as NSString).pathExtension.lowercased() }
    var deletingExt: String { (self as NSString).deletingPathExtension }
}
