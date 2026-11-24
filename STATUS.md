# 夜匣 · 当前状态（2026-11-24）

## 当前版本
- 4.289.0(335) — 装完到「设置 → 关于」核对构建号 335

## 335 改了什么

### 0. 334 的「播放页心跳」是假的，这一版修掉
- 心跳探子原来拿 `PlayGuard.diedInPlayer` 当开关，那是**落盘、跨进程**的旗，只有正常退回主页才收。
  进程闪退重启后，人还在片墙上，它照样每秒写「播放页还活着」——
  21:19:50～21:20:19 那 30 秒全是假心跳，不是播放页在跳。
- 改成内存里的 `NVTrace.isPlayerLive`：播放页 `onAppear` 置位，`onDisappear` / `exitToHome` 清除，
  进程一重启自动归零。

### 1. 死点再切细一格（分得开「建树时死」和「建完摆上去时死」）
- `ui-l0`：落进 playContent 的第一次，附带「当时地址到手没有 / 走哪条分支」
- `ui-l0-end`：整棵树的值建出来了（还没上屏）
- `ui-l1` / `gesture-built`：第二波手势层挂上
- `surface-branch`：画面层那条分支进了
- `cloud-fetch-start/ok/fail`：取直链这三段
> 只有 `ui-l0` → 死在**建这棵树的过程**里；
> 有 `ui-l0-end`、没有 `ui-build-done` → 树建出来了，死在**摆上屏/布局**那一步。
> 两种病，治法完全不同，这一版就是来分开它们的。

### 2. 手势层改成第二波（比画面层晚 0.6s，省内存档晚 1.6s）
- `PlaybackGestureLayer`（单击/双击/上下滑/左右滑/边缘返回全挂一起）不再跟画面层同时建。

## 这一轮的关键判断（下次别再当新问题查）
- `launch` 是 App **每次启动**的分界线，不是起播埋点。它出现＝进程被收掉、App 重启了。
- 重启后那串 `main-hang 卡在 launch` 是真的但没意义：那个新进程只 mark 过 `launch` 这一笔。
- **`player-alive` 那段是假心跳**（见上），别再拿它当"播放页还活着 30 秒"的证据。
- 21:19:46.820 那次：`ui-build-start` 之后**没有 main-hang、没有 ui-build-done、余量 2990M**。
  → 主线程不是卡住，是**进程被硬信号一下打掉**；内存还富余 3 个 G，Jetsam 不可能。
  → 死点就在「`uiReady = true` 触发整棵 body 重算」那一下。
- 现在的首要怀疑：主线程**栈溢出**（这一页 400 多行嵌套 ViewBuilder，泛型类型太深，
  iOS 主线程栈只有 1M，运行时实例化类型元数据递归爆栈＝EXC_BAD_ACCESS，信号处理来不及写任何字）。
  但**没有 .ips 不能定死**，所以 335 先埋点把它切成两半，同时把手势层摘出去。

## 已经排除掉的原因（下次不要再当新问题查）
- Jetsam / 内存被收：81M 占用、余量 2980～3053M（334 留痕已证）
- 主线程卡死被看门狗杀：死前 main-hang 一直在正常回拍
- 内核建立压在 viewDidLoad 主线程 → 332 已挪后台
- 本地库缩略图全盘重扫 → 332 已挪后台 + 合并
- 崩溃回调 write 被同名方法遮挡 / C 函数指针捕获上下文 → 331 已修
- 片单 rebuild 每信号重算 → 332 合并 + 签名跳过
- 转场那一帧背整棵树 → 333 已改两段式（veil / appear 都已落痕）

## 还在等的东西
- iPad 上的系统崩溃日志：设置 → 隐私与安全性 → 分析与改进 → 分析数据 → `NightVault-2026-11-24-*.ips`
  里面会直接写 termination reason（Jetsam / 0x8badf00d / EXC_BAD_ACCESS）＋堆栈。
  有它就不用一轮一轮试探——这是最快的一条路。

## 工程约定
- 改代码 → `git push origin HEAD:main` 触发 GitHub Actions（.github/workflows/build-ipa.yml）
- 产物在 Actions artifact `NightVault-ipa`
- 本机无 Xcode / swift 工具链，只能靠云端编译验证
