# NightVault

iPad 私人影音客户端（iOS 16+，arm64）。播放核心用 libmpv（MPVKit），支持本地片库、
115 直链、在线片墙、字幕挂载、音轨/字幕轨直选。

- 当前版本：4.271.0（build 316）
- Bundle ID：com.nightvault.player
- 工程文件由 `project.yml` 生成（xcodegen）

## 云端出包（Codemagic）

1. codemagic.io 用 GitHub 登录，添加本仓库
2. 构建时选 `NightVault IPA` 这个 workflow，点 Start new build
3. 跑完在 Artifacts 里下载 `NightVault.ipa`
4. 用 TrollStore 装到 iPad 上（不签名包）

`codemagic.yaml` 已经把这几步都写好了：装 xcodegen → 生成工程 → 解析 MPVKit →
把 framework 的 MinimumOSVersion 拉回 16.0 → 编译（关签名）→ 打 ipa。

## 目录

```
project.yml          工程定义（版本号、源文件清单、编译参数）
Sources/App          入口
Sources/Model        数据与业务（115、本地库、收藏、设置）
Sources/Net          网络与解析（片墙、字幕、封面、播放源）
Sources/Player       libmpv 播放器
Sources/UI           界面
Resources/           Info.plist、图标、内置数据
scripts/             构建辅助脚本
```
