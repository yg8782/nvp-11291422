# NightVault · 4.308.0 / 354

## 这一轮改了什么（用户 2026-11-25 提的三件事）

### 1) 三部片被塞进「欧美TVB中文合集」，欧美TVB 区反倒少片
根因：中文合集那一格的认法是「目录名带 tvb + 合集/精选/中文/中字」。
周更自动下载的落地目录叫「2026欧美TVB4K合集」——带 tvb、带「合集」，于是整批普通欧美片
被归进中文合集格；欧美TVB 区（只认 8 大厂 + 4K + strictStudio）那边就少了这几部。

改法：
- `isEutvbPack` 收紧：必须带 **中文 / 中字**；并且「2026欧美TVB4K合集」这个下载目录名
  永远排除（双保险）
- 老库不用重扫：`fixEutvbPackOnce`（旗标 `nv.115.eutvbPack.v2`）启动时把 cat 是中文合集、
  但所在目录认不出是中文合集的条目，按 `zone(src:h:res:)` 退回「115·欧美」，再 reconcile 一次

### 2) 同一部片两格都有一份，一份能播一份播不动
新增「换另一份播」：播放页取流失败 / 115 说文件没了时，错误卡上多一颗按钮，
自动换同一部片的另一份（alts 里的 4K / 1080P / 中字版；没有 alts 就按归一化片名在库里找同名条目），
把当前这份记进 goneIDs，pending115Pick 指向新的那份，重新 resolveCloud。
`resolve115Pick` 改成 pending 优先（以前 item.id 永远压过 pending，换了也播回原来那份）。

### 3) 想要「在对应文件夹里删除」
- 详情页动作行多一颗「删除」（只在 item.source == "115" 时出现），确认框写明「进 115 回收站，30 天内能恢复」
- 主屏卡片长按菜单多一项「在 115 里删除（进回收站，能恢复）」
- `CloudLibrary.deleteInCloud(id:)`：找 node + 目录 cid（node.cid → folderID(of:) →
  `sameNameFolders(named:)` 兜底）→ `Cloud115.deleteItems(fids:parent:)`；
  **只有 115 真回成功**才从本机片单 remove，失败把 115 的原话带回去
- `otherCopies(of:title:)` 与 `nodeAndCid(for:)` 是本轮新增的两个工具

## 验证情况
- 本机无 Xcode / swift 工具链，只能云端编译验证；真机效果待用户确认
- 归类修复是「老库迁移 + 新扫盘口径」两条一起改，用户装完不用重扫也能看到那三部回到欧美TVB

## 4.307.0 · 353（2026-11-25 11:55 左右）
用户截图：115 里那部片早删了，片墙卡片还写着「本地已下载完成 · Tushy 26 11 22 …」。
他问的也对——「正常不是应该提示点开离线下载吗」。
1. **病根**：`Record.status == 2`（当时下完留的账）落盘以后就不再变；用户后来在 115 里
   删片腾空间，本机这条记录不会自己知道，卡片就一直骗人。点开才发现文件没了，一路报错。
2. **对账（进页面 / 回前台各一次）**：`XxxClub.verifyStaleDone()` 挑出「记录说下完了、
   主库片单里却找不到」的那些，拿 pickcode 去问 115 —— 只有 115 亲口回
   「不存在 / 已删除 / 没有找到」才退回 `status = 0`（磁力链、名字、封面一个不动），
   卡片改回「115 里已删 · 点开重下」。断网 / 掉登录 / 接口抽风返回 nil，一律不动状态，
   核过「还在」的 pickcode 记 30 分钟不再问；单轮最多问 20 条，防风控。
   `localByHash` 空（片单还没对上过）时整段跳过，免得把一整屏正常的卡问一遍。
3. **点开前再核一次**：`request()` 碰到 `done` 记录不再直接 .ready，先问文件在不在；
   没了就退回并当场重新提交离线，卡片上直接开始显示「离线中」。
4. **播放时撞上「不存在」也退**：PlayerScreen 那句「115 亲口说文件没了」原来只往
   CloudLibrary 记已删名单，现在同时 `XxxClub.noteGoneInCloud()` 把片墙这条退回去。
5. `record(for:)` 补了按 pickcode 找（以前只按 infohash，可播的卡永远找不到记录）。
6. `deletedInCloud` 记在记录里并参与留存，重下成功后自动清掉。

## 4.306.0 · 352（2026-11-25 11:45 左右）
用户要求：在 115 里新建一个文件夹（「历年欧美TVB 4K 中文合集」），以后往里丢视频，
客户端同步一次就能在**对应专区**显示并播放——不用改代码、不用手工点「扫这个目录」。
1. **新增一格「欧美TVB 中文合集」**（紧跟「欧美TVB」后面）：
   收的只有一个来源——115 里名字带 `TVB` 且带 `合集/精选/中文/中字/sub` 的目录。
   目录里有什么这一格就有什么，别的区的片不会混进来（合集目录的片在「欧美TVB」那格
   不再重复出现）。
2. **扫盘自动带上它**：以前只扫挂载目录 + 根目录里认得出名字的几个文件夹。现在
   ① 根目录里出现这种名字 → 直接加进扫描名单；
   ② 根目录没有 → 在已经要扫的那几个目录里再往下一层找（有人会把它收在「欧美系列4K…」下），
      115 限流，所以只翻这几个，不整盘乱翻；
   ③ 深度 3（子层照收，folder 固定记成合集目录名，中字标不掉）。
   网盘里改名了就把新名字发我，规则是按名字认的。
3. **归区不被画质带走**：每一格按目录定，探到 4K 也不会被改成「115·欧美」；
   探分辨率时 700 以下照旧删，但合集这一格例外（字幕组转的多半是 480/540）。
4. **不被归并吃掉**：跟卡卡那一格一样，合集的节点不参与 mergeWestern——
   否则「同厂牌 + 同日期」会把不同片子当成同一部的多个版本并掉。
5. 厂牌筛选 / 发行日期排序 / 空状态文案都接上了；详情页分区名显示「欧美TVB·中文合集」。
6. 老库不用重扫：库里已有的片，只要所在目录名认得出，打开就自动补进这一格。

## 4.305.0 · 351（2026-11-25 11:30 左右）
用户：字幕已经下到本机，「本地选中加载」——就是要在播放页里挑本机文件挂上去。
1. **那条路原来是死的**：播放页是 fullScreenCover，字幕导入口三处都靠 SwiftUI `.sheet`
   再套一个 UIDocumentPicker。iPadOS 16 上在这种层层叠叠的弹层里起文件选择器，
   经常「点一下什么也不发生 / 选了文件也没回调」，用户看到的就是按钮没用。
   现在三处（字幕面板「加载本地字幕」、控制条那张字幕图标、播放设置里的那颗）
   统一走 `LocalSubtitlePick` → `FilePickerPresenter`，直接 present 到最顶层控制器。
   设置 → 字幕库的「从「文件」导入」也换成同一条路。
2. **选了就挂、还记住**：以前挂上完事，重开这部片又得再选。现在导入后与自动匹配走
   同一套（`mountLocalSubtitle`：体检 → 挂 → 偏移），并把这条字幕**绑给这部片**
   （`SubtitleLibrary.bind`），下次开播 `boundEntry` 直接命中，不再去网上折腾。
3. **认压缩包**：`importLocalFiles` 支持直接选 .zip / .gz 字幕包（带密码的按站点配置那张表试），
   包里抽出 srt；.ass / .ssa / .vtt 保留原格式（样式不丢），统一 UTF-8 + LF、去掉 BOM。
   同名覆盖，不留一堆 `(1)`。
4. **115 浏览器播也一起**：加载的这份如果是 SRT，顺手写进 `web115Sub`，
   115 网页播放那层浮层立刻有字。
5. 文案：面板里直接写清「已经下好字幕就点这里，挂上就记住这部片」。

## 4.304.0 · 350（2026-11-25 10:55 左右）
用户又贴了一次「站点体检」，三行全是「磁力 0」，看着像站上没磁力了。
1. **那是体检自己数错了地方**：体检只在**列表页**上数 `a[href^=magnet:]`，而本站的磁力只写在
   **详情页**里，列表页一条都不挂 → 永远显示 0。这不是站变了。
2. 体检现在会**自动点进一条详情页**再报一行（`详情页 /torrents/details/xxx：…`），
   并且额外数「源码里 magnet:?xt=urn:btih: 出现几次」——详情页那一行才说明磁力到底在不在。
3. 列表页上若源码里其实有磁力（少数站），也会补一句「源码里有 N 条磁力」。

## 4.303.0 · 349（2026-11-25 10:40 左右）
用户截图：115 播放页「中文字幕」面板停在「搜索中…」，关键词 `milfy25.08.22`，字幕一直没挂上。
1. **同目录字幕认不出的根**：视频名 `Milfy.25.08.22.Sophia.Locke.XXX.2160P` 过 `videoStem`
   之后点是空格，字幕名（`www.98t.la@Milfy.25.08.22.Sophia.Locke.srt`）还带点 → 比前缀永远不等，
   同目录明明有字幕也判 rank 0。新增 `flatKey`（去站点前缀/分隔符/画质词，milfty=milfy），
   同目录、115 全盘、本机字幕库三处统一先抹平分隔符再比。`nameRank`：全等 100 / 前缀 62 /
   包含 48 / 词重合（≥3 词且 ≥70%，两边日期必须一致）45。
2. **目录 id 缺失**：从「离线 / 最近」那排点进来时 `file.folderID` 是空的，同目录这条路整条被跳过。
   现在用 `CloudLibrary.folderID(of:)` 反查补上。
3. **面板直接列同目录字幕**：认不出也能量出来，点一条就挂（`SubtitleAuto.mount`）。
4. **搜索词自动填**：以前填 `file.code`（欧美片是空），现在用 `searchHint`（欧美片给「Sophia Locke」）。
5. **不再干等**：搜索过程把当前阶段实时写在面板上；欧美片预算 32 秒（外网本来就没中字），
   到点给结论 + 列出同目录字幕，不再永远「搜索中…」。
6. **115 全盘搜关键词**：以前拼的是 `25 08 22 Sophia`（全数字加半个人名，搜不出东西），
   现在只用纯字母词（`Sophia Locke` / `Milfy Sophia Locke`）。

## 4.302.0 · 348（2026-11-25 09:00 左右）
用户三条 + 一条字幕的事：
1. **4K 区里还有 1080** —— 画质判定补最后一路：115 报回来的**真实高度**（`h`）优先，
   `pxH > 0` 时只认 `>= 2000`，标签写 4K、躺在 4K 目录里都不算。以前只判字符串。
2. **2021 的片排在最前面** —— 八个系列的日期一律以官网总账为准（重传的人把片名改成 26 11 20 也没用）；
   核不上官网、片名里也没有日期的，dateKey 归 0，排到最后，不再冒充新片。
3. **官网今天的新片不显示** —— 8 系列选单里的排序 `list[].date` 是收录日期，
   换成 `releaseDate()`（官网优先），新片不会再被埋；官网新片条（站上还没资源）原来只在片墙里，
   现在主屏欧美TVB 和 8 系列页都摆一条。
4. **加密字幕包**（98t.la）：密码走配置 `subtitle.zipPassword`（默认 `www.98t.la@4YoZgmo79s`），
   `SubtitleParsing` 加了 ZipCrypto 解密（flag bit0 / 12 字节头 / CRC 尾字节校验）。
5. **密码自动推**：站上的规律是 `www.98t.la@` + 系列 + 六位年月日（用户给的
   `www.98t.la@Milfy251022` 对应 `milfy.25.10.22.…`），拿到包先按包里那个 srt 的名字自己推一遍密码，
   推不出来再用配置里那张表。
6. **Milfty 拼法**：`milfty` 加进厂牌别名表，映射到 Milfy —— 用户 115 里的片名就是这么写的，
   以前认不出系列，官网封面/日期都挂不上。
7. **同目录字幕**：视频叫 `xxx.4K`、字幕叫 `xxx` 也认（以前只认字幕名长于视频名）。

# 夜匣 · 当前状态（2026-11-25）

## 346 这一轮（用户：1080 混进只收 4K 的区；官网今天的新片客户端没更新）
### 病根一：4K 区里的 1080
`VaultCategory.eutvb` 那道 4K 门槛挂在偏好 `nv.eutvb.only4k` 上，默认 **false** ——
老版本写过一次 false 就永远 false，于是这一区连 1080 一起铺出来（截图里那张 2021 年的
Deeper 带着 1080P 角标躺在 4K 区就是这么来的）。现在这一区**只认 4K，不挂开关**：
判定看 `is4KQuality`（片名/文件名明写 1080p 直接否、`res` 字段写 1080 直接否、再看 4K 标）。
筛选条的部数统计同步改死，不再跟着开关漂。
### 病根二：官网今天发的片进不来
「官网新片」那一排以前拿「墙上这一家最新到哪天」当基准去比。索引天生滞后一两天 →
官网今天发的永远差一截 → 这一排永远是空的。现在改成**按日期开窗**：
官网最近 14 天发过的场次里、墙上还没有的（按官网场景 id 或系列+发片日期去重）就摆出来，
今天发的排最前。今天官网新发、站上还没搬的是 Milfy 11-25《Curvy Models Reverse Gangbang》。
### 顺带
- 版本 4.300.0 / 346。
- 这一排只是提示位，不进主库、不算可播片；站上搬来后点「更新片单」就转正。

## 345 这一轮（用户截图：八个系列的卡片整面墙空白胶片，只有零星一两张有图）
### 病根
官图全部直连各家官网 CDN（`cdn.vixen.com` / `cdn.blacked.com` …）。用户网络里这些域名
连不上（TLS/SNI 被掐），`ImageStore` 连续两张失败就把该主机压 3 分钟 → 走官图的片全空白；
站上那批图（imgxclub）一直正常，所以只有这八个系列空。343 版还不认 `application/octet-stream`，也会全空。
### 这一版的修法
1. **官图全部搬到自家站**：3910 张原图（原尺寸 640×724、原样不压）上传到
   `https://magnet-vault.web.zaka.live/vg/<sha256(原地址)前20位>.jpg`（398MB，rsync 完毕）。
2. 新增 `Sources/Net/CoverMirror.swift`：官网 CDN 的地址运行时按同一算法换成镜像地址；
   镜像根地址进站点配置 `cover.mirror`，以后换机器不用重装。
3. `AppStore.computeCoverURL` 出口统一过镜像；片墙下载列表、演员栏两处直连也改了。
4. 卡片 `CardCover` 改三级回退：镜像 → 官网原址 → 站上原图；`CoverImage` 换地址时重置失败回调。
### 以后重新镜像
`Resources/vixen-group.json` 的 `scenes[].cover` 逐个 curl 到 `vg/`，再
`rsync -az vg root@部署机:/var/www/magnet-vault/`。地址变了就是新文件名，得重跑一遍。


## 344 这一轮（用户截图：点 Tushy 一片空白，八个系列全都没封面）

### 三个病根
1. **系列区把「已下载」当不存在** — `XxxClub.rebuildCards()` 以前调 `makeCard(r)`（默认 hideLocal）。
   115 里下过的片从 cards 里直接消失；用户 115 里 8 厂 4K 下得多，点进 Tushy 就一片空。
   现在 cards 永远带上已下载（卡片自己标「本地已下载完成」），只有「全部」那一档在视图里滤掉。
2. **官网封面被当成 "不是图" 丢掉** — `ImageStore.probe` 以前 `if !ct.hasPrefix("image/")` 直接 fail。
   `cdn.tushy.com` / `cdn.vixen.com` 那批竖版主图声明的是 `application/octet-stream`，里面装的是正经 JPEG。
   结果：八个系列只要走官图，整面墙黑卡。现在只挡 text/html/json/xml，是不是图交给解码判定。
3. **卡片判定系列靠片名猜** — 现在索引里的 `series` / `vg` 直接写进卡片（`seriesHint` / `vgHint`），
   `studioLookup` 先认 `vgHint` 查官网场景、再认 `seriesHint`；`siteCover` 存站上原图，
   官图取不到时卡片退到站上那张（只退一次），不再一挂就黑。

### 顺带
- 版本 4.298.0 / 344。

## 版本历史
- 4.297.0(343) — 八个「大厂」改成 Vixen Group 的八个**系列**；片区只认官网真实场景

## 343 这一轮（用户：8 系列里还是混着别家的片，Vixen / Deeper 最严重）

### 用户纠正的事实（这一版按这个改）
- `Vixen / Deeper / Tushy / Tushy Raw / Blacked / Blacked Raw / Milfy / Wifey`
  **不是八家厂商**，是一家 **Vixen Group** 旗下的八个**系列**。
- 封面要用 Vixen Group 官网的官图；**真正的发片日期也只有官网有**（站上那个是收录日期）。

### 病根
以前「这一条属于哪个系列」= 看片名开头那段文字。**站上写着 Vixen 不是证据** ——
上传的人把别家的片改成 Vixen 开头，或者片名里本来就带系列名，就混进来了。
342 只是把「整串 contains」收紧成「只看开头」，挡不住这种。

### 做了什么
1. **服务端抓官网总账**（`/tmp/vg/crawl_official.py` → `nv-vixengroup.json`，1.3MB）
   八个系列站各翻全量：`vixen / deeper / tushy / blacked / milfy / wifey / blackedraw / tushyraw`，
   共 **3910 场**（Blacked 823 / Tushy 681 / Vixen 648 / Blacked Raw 591 / Deeper 483 /
   Tushy Raw 399 / Milfy 188 / Wifey 97）。每场带：官方系列、发片日期、场景名、演员、官方竖版封面。
   发布：`https://magnet-vault.web.zaka.live/nv-vixengroup.json`
2. **索引按官网核一遍**（`enrich.py`）：4324 条里，标题自称八个系列的一共 1641 条，
   **1635 条对上了官网真实场景**；索引里每条多出 `series / vg / vgtitle / site_poster`，
   `date` 改成官网发片日期、`poster` 换成官网封面。剩下 6 条对不上的（合集、官网没有的老片）不进片区。
3. **客户端新增 `Sources/Net/VixenGroupCatalog.swift`**：取总账 + 落盘缓存 + 片名对场景。
   匹配口径：系列（片名开头）→ 发片日期 ±3 天 → 演员名/片名撞词打分（≥4 才算）；
   日期差太远的退回全系列找，但必须撞到官网写的演员名且只有一个最像的。
4. **片区只认核过的**：
   - 片墙 `XxxClub.studioName` 只出官网核过的系列；没核过返回空（进不了「8 系列」）
   - 「欧美TVB」`VideoItem.strictStudio` 同样只认核过的（本地 115 那批也一视同仁）
   - 封面：片墙用索引里的官网图；本地片在 `AppStore.computeCoverURL` 里优先官网封面
   - 日期：详情页/卡片用官网发片日期（站上写错的整批日期被纠正）
5. **文案**：筛选条「全部厂商」→「全部系列」，片墙「只看 8 大厂」→「只看 8 系列」。
6. 站点配置多一项 `vixen.catalog`（可改地址），配置版本 2026.11.25.2。
7. **官网那份数据直接打进客户端**：`Resources/vixen-group.json`（3910 场，含系列 / 发片日期 /
   演员 / 官方封面地址）。开机先读内置那份（永远都在，不怕忘了跑脚本、也不怕服务器地址换），
   本机缓存比它新就用缓存，联网拿到更新再覆盖。设置 → 关于 多一行
   「Vixen Group 总账 3910 场 · 内置 · 2026-11-25」，一眼看得出包里带的是哪一份。
   抓取/整理脚本也收进仓库：`scripts/vixengroup/`（crawl_official.py / build_catalog.py / enrich_index.py）。
8. **封面一律官图 + 按官网尺寸**：主屏卡片、片墙卡片、详情页三处封面都走
   `AppStore.computeCoverURL`，八个系列命中官网场景就返回官网那张（`mainPortrait` 640×724）。
   卡片框比例改成官网原始比例 **320 × 362**（别的片仍 2:3），不再拿 2:3 的框去裁掉两边；
   解码上限对系列片提到 760，官图不会被缩成糊图。

### 没验的
- 本机没有 Xcode / 真机：343 只过了云端编译 + 索引/封面链接实测；
  「点 Vixen 只出 Vixen」要在真机上点一遍才算最终确认。

## 当前版本
- 4.296.0(342) / 上一版 4.295.0(341) — 片墙改成「服务器抓、客户端读索引」：搜片不再看站上脸色，
  每条片子从 1 张图变成 4～5 张（封面 + 详情页截图）

## 342 这一轮（用户四条：厂牌混、1080 混、日期错、图标点不到）

1. **厂牌混进来的根**：`MagnetParse.studio` 是「整串 contains」，演员名和片名里的普通词
   全被当成厂牌 —— `LegalPorno … Kate Vixen`（演员叫 Kate Vixen）进了 Vixen、
   `GlowingDesire … Harder Faster Deeper` 进了 Deeper、`LoveHerFeet … Lick My Wifey Feet`
   进了 Wifey。新增 `studioLeading()`：只认片名**开头**那一段（站上命名是「厂牌 YY MM DD …」）。
   片墙 `studioName`、主库 `strictStudio`（欧美TVB 的厂牌筛选就靠它）、演员栏三处统一成这套。
2. **1080 混进专区**：`is4KQuality` 以前只要标签带 4K、路径带 /4k/ 就算 4K，
   片名里明写 1080p 的也算进去了。现在片名/文件名写明 1080p、1080i 的一律不算 4K。
   `playableItems` 和「N 部本地已下载完成」那个数字也只数 8 大厂 4K。
3. **日期错**：索引里的 `date` 是站上的 **Added Date（收录日期）**，不是发行日期。
   客户端 `ingest` 一律用片名解析出的发行日期覆盖；`AppStore.releaseDate` 排序改成
   「片名日期 > 文件名日期 > date 字段」；详情页把两个日期分开显示
   「发行 2023-05-12 · 站上收录 2026-11-24」。
   服务端 `crawl_xc.py` 同步：date 取片名发行日期、收录日期存 `added`；
   `issue_date()` 认 2024.03.01 / 21 10 2026（日在前）/ 26 11 22 三种写法。
4. **图标点不到**：片墙厂牌条字号 11.5→15、整颗高 44；主屏 `FilterChip` 12.5→14.5、
   高 32→40，整块 `contentShape` 吃点击。


## 341 这一轮（用户：「XXXClub 那个搜不出东西、两个图长时间放在那」）

### 病根（查清了，不是猜）
1. **搜不出东西**：`search()` 一上来就在 App 里开 WKWebView 现场抓站。
   实测 `xxxclub.to` 对本机出口回 **502**（Cloudflare 边缘报错），撞人机验证时
   页面同样是空的；再加上搜索模板只在「第一次为空」时探测，一旦存下失效模板就永远搜空。
   → 现象就是「搜什么都 0 条」，而片墙还挂着几天前的旧卡。
2. **永远那两张图**：`XxxClub.Record` 只有 `cover` 一个字段，详情页解析只取
   `og:image` / 最大一张图。实测详情页里其实有 **1 张海报 + 4 张截图**
   （`img-thumbnail` 是 `/1s/` 小图，把 `/1s/` 换成 `/1/` 就是大图），我们全扔了。

### 做了什么
1. **服务端抓取脚本**（不入包）：列表页每页 51 条 → 详情页取磁力 + 海报 + 全部截图 +
   分类/大小/Added Date/演员，输出 `nv-xxxclub.json`。
   本轮跑出 **2556 条 / 2026-10-29～11-24 / 4K 1275 + 1080 1219**，2508 条带 4 张截图。
2. **索引发布到站上**：`https://magnet-vault.web.zaka.live/nv-xxxclub.json`（1.6MB）。
   以后更新片单 = 重跑脚本 + scp 覆盖，客户端不用发版。
3. **客户端新增 `Sources/Net/XxxClubFeed.swift`**：取索引 + Caches 落盘（断网用上次那份）
   + 地址可在「站点配置 · xxxclub.feed」里改。
4. **`XxxClub` 新增 `refreshFeed / ingest`**：按 infohash 并进 `records`，
   **下载状态（status / fileID / note）一个都不动**；并完走一遍 `collapse` 去重。
5. **搜索改成索引优先**：`search()` 先本地搜（`localHits`，整串命中优先、多个词按命中数排），
   命中就直接出结果（离线也秒出）；没命中才走原来的站上抓。
   界面多了「站上再搜」（索引里没有的片才去站上找）。
6. **图集**：`Record.imgs` 存全套截图；卡片长按 →「看图集（N 张）」，整张铺开看。
7. 顶栏「更新片单」= 刷新索引（快、稳）；原来的现场抓片保留成「再抓一批」。
8. **筛选口径按用户定死**：
   - 8 大厂 = `MagnetParse.studioAliases` 那 8 个名字
     （Blacked / Blacked Raw / Tushy / Tushy Raw / Vixen / Deeper / Milfy / Wifey；
     Slayed、VixenPlus 按老规矩排除）→ **只留 4K**
   - 其他厂 → 不限画质，同一部片多版本由 `collapse`/`better` 取最高画质那一版
   - 顶栏「只收 4K」是额外全局过滤，默认关
9. **8 大厂的 4K 单独按厂搜**（`/torrents/search/4/<厂>`）：每家 9 页，
   抓回 1819 条 4K、合并后索引 **4324 条**（4K 3049 / 1080p 1217），
   8 大厂 4K 合计 **1813 条**（Vixen 384 / Milfy 312 / Blacked Raw 257 /
   Blacked 211 / Deeper 202 / Tushy 201 / Tushy Raw 135 / Wifey 111）。
   以前墙上就那几张，是因为只翻过「4K 最新」目录，这 8 家在里面只有几十条。

### 没动的地方
- 播放页一行没改（338 的轻量播放页 / 类型名压缩原样）。
- 磁力库那一页没动，数据仍是 `nv-magnets.json`。

## 当前版本
- 4.293.0(339) — 磁力库做进客户端：主屏分类条多一格「磁力库」，点开是整页
  （封面 / 介绍图 / 磁力三块，按天分组、页头写最新一天新增几条）

## 339 这一轮（用户：「没做进客户端啊」「一个磁力分封面和介绍图+磁力」「封面要大看的清」）

### 做了什么
1. **数据走网络，不打包进 App**：站上多了一份 `nv-magnets.json`
   （`https://magnet-vault.web.zaka.live/nv-magnets.json`，600 条 / 82 天 / 约 450KB）。
   由 `magnet-vault/make_client_json.py` 从 `items.json` 加工：补 `display / region / mb / imgN`。
   以后「更新磁力库」= 重抓 + 跑一次这个脚本 + scp 上去，客户端重新进页面就拿到，不用发新版。
2. **客户端新增 `Sources/Model/MagnetLibrary.swift`**：取数 + Caches 落盘（断网也能翻上次那份）
   + 按天分组 + 最新一天计数 + 厂牌统计。
3. **新增 `Sources/UI/MagnetLibraryView.swift`**：按天分组的封面墙、搜索（番号/片名/女优/厂牌）、
   欧美/日本切换、厂牌快筛、封面档位（自动/大图/三列，记在 `nv.magnet.cols`）。
4. **新增 `Sources/UI/MagnetDetailView.swift`**：一条三块 ——
   封面（可左右翻 + 缩略图条 + 点开双指放大）→ 字段表 → 影片预览（介绍图整张）→ 磁力块
   （一键复制 / 直接丢 115 云下载 / 打开原帖）。
5. **入口**：主屏分类条末尾一格「磁力库」（和 XXXClub 那些格同一行），点开全屏页。

### 封面尺寸口径（用户明确要求「要大看得清」）
- 自动档：≥1200 宽 4 列，≥700 宽 3 列，其余 2 列（iPad 上一律 3 列起）
- 顶栏那颗「自动/大图/三列」可手动切；两列档在 iPad 上卡宽约 490
- 卡片图高 = 卡宽 / 1.5；详情封面高 = 可用宽 / 1.55（横版图正好铺满，不裁）

### 这个版本没动的地方
- 播放页完全没改（338 的轻量播放页 / 类型名压缩原样保留）
- 磁力库和片库是两套数据：库里点「送 115 离线」下完，才会出现在 115 库那一格
- 本机无 Xcode，339 只过了云端编译；封面档位和详情页布局要真机看一眼

## 历史
## 338 这一轮（用户给的 `NightVault-2026-11-25-021311.ips`，4.291.0 / 337）

### .ips 说了什么（和 337 那份一字不差）
```
exception: EXC_BAD_ACCESS / SIGSEGV · KERN_PROTECTION_FAILURE at 0x16edbbfe8
vmRegionInfo: 故障地址在 STACK GUARD（16edb8000-16edbc000）末端，往下就是 thread 0 的 1008K 栈
thread 0（main）triggered；栈顶 47 帧全是 swift::Demangle::TypeDecoder::decodeMangledType ⇄ decodeGenericArgs
底下三帧：__swift_instantiateConcreteTypeFromMangledName ← closure #1 in PlayerScreen.playContent.getter
        ← PlayerScreen.playContent.getter ← closure #1 in PlayerScreen.body.getter ← AG::Graph::update
```
结论不变：**主线程栈溢出，凶手是运行时把那个超深视图类型「造」出来时的类型名递归解析。**

### 337 为什么没救下来（这次查清了）
把 337 的 ipa 拆开看符号表：
- `l0StageLayer` 返回的 `AnyView<...>` 那一个匿名类型名 **1494 字符**，挂在 63 个符号上；
- `playContent` 自己的 closure 类型只有 237 字符 —— 也就是说：**五个「分块」全被编译器内联回了同一个位置**，
  `AnyView(...)` 这一层擦除发生在最外层，编译器把每块的巨类型原样搬到了调用点。
  分成五块只换了「在哪写」，没换「类型有多深」。所以 337 的崩溃点和 334 完全一致。

### 338 改了什么
1. **`NVLayerStack(layers: [AnyView])`**：层与层之间用「数组 + ForEach」叠，不用 `ZStack { a(); b(); c() }`。
   这一处的类型永远是 `ZStack<ForEach<Range<Int>, Int, AnyView>>`，跟里面塞几层、每层多复杂无关。
2. **长 if/else 链改成「普通函数 + 提前 return」**：`l0StageLayer` 里那七个分支
   （画面 / 网页 / 换源 / missav / embed / 115 / 兜底）以前是七层 `_ConditionalContent` 套娃，
   现在拆成 `stageMainLayer` + `stagePlayer / stageRenewing / stageEmbed / stageCloud / stageChain / stageNoSource`，
   判断完全不走 ViewBuilder，谁都不套谁。面板层、toast 层同样改成数组 append。
3. **验证（不是嘴上说）**：338 编出来的包里
   - `l0StageLayer` 的类型符号：63 个 → **1 个**，最长 1494 → **100** 字符
   - `playContent`：最长 237 → **100** 字符
   - `playerTree`：98 字符
   也就是起播这条路上「运行时要去解析的那个名字」小了一个数量级。
4. **轻量播放页默认先上**：`NVLiteUI.on` 在没记录过时返回 true。
   第一次进播放页只有「画面 + 底部细进度 + 返回键 + 金色『载入完整控制条』」；
   点金键升完整版，撑过 8 秒写 false（`ui-full-survived`），以后就一直是完整版。
   撑不住则旗留着，下次还是轻量版 —— 不会再「点一次闪一次」。

### 还没验的
- 本机没有 Xcode / 真机，338 只过了云端编译 + 包内符号核对；轻量版的实际布局要真机看一眼。

## 还没动、但类型最大的一批（下次崩溃的话按这个顺序收）
按 338 包内符号表统计（匿名类型名长度，长度≈嵌套深度）：
- `subtitlePanel` 2068 / `qualityPanel` 1774 / `topBar` 1426 / `audioPanel` 1401 / `liteStage` 1341 / `diagPanel` 1260
这些是「打开面板才建」的，起播时不会碰；但**轻量版就在用 `liteStage`(1341)**，
要是轻量版也闪，下一个就拆它。

## 337 的成果（留着）
- 假心跳 `player-alive` 已修（内存标记，重启即归零）
- 建树切两半：`ui-l0` / `ui-l0-end` / `ui-build-done`
- 手势层第二波（晚 0.6s）；取直链三段打点
- `ui-chunk-1..5` 打点

## 336 的成果（留着）
导入链重写：认文件头(不看后缀)、NSFileCoordinator 协调读、4M 分块流式 + 进度、失败原因可见、
空间预检、选择器兜底(`import-picker-silent`)。

## 工程约定
- 改代码 → `git push origin HEAD:main` 触发 GitHub Actions（`.github/workflows/build-ipa.yml`）
- 产物在 Actions artifact `NightVault-ipa`
- 本机无 Xcode / swift 工具链，只能靠云端编译验证
- 崩溃日志分析套路（已验证好用）：`.ips` 里的 `vmRegionInfo` 看是不是 STACK GUARD →
  看 thread 0 栈顶是不是 Demangle → 拿 ipa 里的符号表量「同一个函数挂着的匿名类型名有多长」
