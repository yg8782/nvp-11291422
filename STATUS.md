# 夜匣 · 当前状态（2026-11-24）

## 当前版本
- 4.291.0(337) — 按 .ips 定位到「主线程栈溢出在视图类型实例化」，树拆五块 + 轻量播放页保底

## 337 改了什么（这一轮是被 .ips 直接指到病灶的）

用户给的 `NightVault-2026-11-24-211948.ips`（**4.288.0 / 334**，死机瞬间 21:19:46.846，
和留痕里 `ui-build-start · 常规建整棵树` 同一毫秒）：

```
exception: EXC_BAD_ACCESS / SIGSEGV · KERN_PROTECTION_FAILURE at 0x16b27bf00
vmRegionInfo: 故障地址落在 STACK GUARD（16b278000-16b27c000），下面就是 thread 0 的 1008K 栈
thread 0（com.apple.main-thread）triggered，栈从顶到底吃满，sp 已经掉进 guard 页
栈顶几十帧：swift::Demangle::TypeDecoder::decodeMangledType ⇄ decodeGenericArgs
底层三帧：PlayerScreen.playContent.getter → closure #1 in PlayerScreen.body.getter → AG::Graph::update
```

**结论（不用再猜）**：不是 Jetsam、不是 0x8badf00d、不是 EXC_BAD_ACCESS 空指针 ——
是**主线程栈溢出**。栈被 Swift 运行时的「类型名递归解析」吃穿的，而那一层层挂在
`playContent` 上：播放页是一个 ZStack 里塞十几个 if 攒出来的**一个巨大视图类型**，
运行时为了把这个具体类型造出来（`__swift_instantiateConcreteTypeFromMangledName`）
要递归解析它的名字，1M 栈不够 → 撞 guard 页 → 进程被信号打掉。
所以 mpv-surface / kernel-build 一次都没出现，main 心跳却一直在回拍 —— 全都对得上。

### 337 动的两处
1. **把树拆成五块**：`l0StageLayer / l0ChromeLayer / l0WebLayer / l0PanelLayer / l0ToastLayer`，
   每块各自擦成 `AnyView` 并铺满父层；顶层只剩五个 AnyView。谁都不再是一个人扛几千层的大类型。
   新增打点：`ui-chunk-1..5`，下次一眼看出死在第几块。
2. **轻量播放页（保底）**：`NVLiteUI`（`nv.ui.lite`）。上一次是**被信号打死且停在造视图那一段**
   （player-build / player-body / ui-build-start / ui-l0 / ui-build-done / player-alive）
   → 这一轮起播先只挂「画面 + 底部细进度 + 返回键 + 一颗『载入完整控制条』」。
   用户手动升完整版，**撑过 8 秒**才收旗（`ui-full-survived`）；撑不住旗就留着，下次还是轻量版，
   不会再「点一次闪一次」。

### 还没验的
- 本机没有 Xcode，337 只过了云端编译；轻量版与拆块的布局要真机看一眼（尤其常驻返回键和底部条的位置）。

## 336 的成果（没白做，留着）

## 335 的成果（没白做，留着）
- 假心跳 `player-alive` 已修（改用内存标记，重启即归零）
- 建树切成两半：`ui-l0` / `ui-l0-end` / `ui-build-done`，能分开「建树时死」和「建完摆上屏时死」
- 手势层改第二波（晚 0.6s）；取直链三段打点

## 336 改了什么（导入链整段重写）

用户症状：系统文件选择器已经弹出、文件也选中了，**点右上「打开」没有任何反应**。
（截图：选中 `www.98T.la@SNOS-…stored`，6.64 GB，列表最右边那个。）

### 旧代码的三处硬伤（全在这里）
1. **后缀不认识就直接扔**：`guard videoExts.contains(ext) else { failed += 1 }`。
   这个文件后缀是 `.stored`，不在 mp4/mkv 白名单里 → 一个字节都不拷，界面上只 `failed += 1`，
   连句原因都没有。用户看到的就是「点了没反应」。
2. **裸 `FileManager.copyItem` 拷第三方文件提供者的地址**（网盘 / SMB / Filza 挂的盘 / 下载器目录）。
   provider 给的是安全作用域地址，没走 `NSFileCoordinator` 协调读，经常直接抛错。
3. **抛错后的兜底是 `Data(contentsOf: .mappedIfSafe)` 整部读进内存**。
   6.64 GB 的片子 = 当场把进程撑死。表现就是：点了 → 没动静 → App 没了。

### 现在的做法
- **后缀不认识就读文件头认容器**：mp4/mov/m4v/3gp(ftyp)、mkv/webm(1A45DFA3)、avi(RIFF+AVI)、
  flv、rmvb(.RMF)、ogv(OggS)、wmv(3026B275)、ts(0x47)、mpg(000001BA)。
  下载器改过后缀、网盘给的 `.stored` 这类，认出来照样收（目标文件名换成真后缀）。
- **`NSFileCoordinator` 协调读**（`.withoutChanges`），provider 文件按规矩拿。
- **字节流分块拷**（4 MB 一块），边拷边回进度；不再有任何「整部读进内存」的路径。
- **进度可见**：按钮上直接显示「导入中 37%」，开始导入先弹一句「收到 N 个，开始导入…」。
- **失败原因可见**：带上具体原因（不是能播的格式 / 空间不够要 X 剩 Y / 没有读权限 /
  源文件读不到了 / 没拷进来（系统原话）），完成时一条 toast 说清。
- **空间预检**：拷贝前先比「文件大小 + 200M」和可用空间，不够就别白等半小时。
- **选择器兜底**：present 失败重试 3 次；弹出来 2 秒后若既没 pick 也没 cancel 就自己没了
  → 打点 `import-picker-silent` 并提示「系统没把文件交回来，再点一次『导入』试试」。
  这样即使系统真不回调，用户也不会对着一个不动的界面干等。
- delegate 释放改成异步：不再在自己的回调里把 delegate 抽掉（那是「回调走一半人没了」的死法）。

### 新增留痕（下次直接看这几行）
- `import-picked` — 选择器回调到底有没有来
- `import-start` — 开始导入，几个文件
- `import-done` — 成几部、败几个、第一条原因
- `import-picker-silent` — 系统收了选择器但没交文件（真凶在这里）

## 这一轮的关键判断（下次别再当新问题查）
- `launch` 是 App **每次启动**的分界线，不是起播埋点。
- `player-alive` 假心跳已在 335 修掉，别再当证据。
- 崩溃那条线（起播整树重算）和导入这条线**是两件事**，别混。

## 已经排除掉的原因（下次不要再当新问题查）
- Jetsam / 内存被收（起播那条线）
- 主线程卡死被看门狗杀（起播那条线）
- 内核建立压在 viewDidLoad 主线程 → 332
- 本地库缩略图全盘重扫 → 332
- 崩溃回调 write 被同名方法遮挡 → 331
- 片单 rebuild 每信号重算 → 332
- 转场那一帧背整棵树 → 333

## 还在等的东西
- iPad 上的系统崩溃日志：设置 → 隐私与安全性 → 分析与改进 → 分析数据 →
  `NightVault-2026-11-24-*.ips`（起播闪退那条线仍然缺它）

## 工程约定
- 改代码 → `git push origin HEAD:main` 触发 GitHub Actions（.github/workflows/build-ipa.yml）
- 产物在 Actions artifact `NightVault-ipa`
- 本机无 Xcode / swift 工具链，只能靠云端编译验证
