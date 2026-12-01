# ADR-0020：双构建体系、应用分发与更新链路

状态：接受。日期：2026-12-01。

## 决定

macOS 端继续采用 SwiftPM（`Package.swift`）配合 Python 打包脚本组装标准 `.app`、签名并与 Sparkle 框架合入；iOS 端独立维护 `Voxline.xcodeproj` 以支持设备架构与模拟器测试。依赖 `argmax-oss-swift` 锁定于经验证提交以固定 `WhisperKit` 行为，`Sparkle` 锁定为 `2.10.0`。

分发与自动更新采用以下链路：

- **macOS 自动更新**：集成 Sparkle 2.10.0 与 Ed25519 签名公钥（`Resources/SparklePublicKey.txt`）；生成 `appcast.xml` 时指定 `--maximum-deltas 0` 禁用差分更新包，确保每次更新独立校验完整归档；队列正在执行任务时推迟自动重启安装。
- **Homebrew Cask 同步**：稳定版 Release 发布后由 `homebrew.yml` 自动校验 `SHA256SUMS.txt` 并更新 `Casks/voxline.rb`；当默认分支开启分支保护时自动回退为创建 PR。
- **Ad-hoc 与未签名分发**：GitHub Release 流水线在未配置 Developer ID 签名与公证凭据时，自动降级生成 ad-hoc 签名的 Mac 草稿包（不强制生成 Sparkle appcast）；iOS 产物通过 `ditto --norsrc --noextattr` 生成未签名 `Voxline-unsigned.ipa` 供侧载，并通过 GitHub Releases `/releases/latest` 检查更新。

## 理由

SwiftPM 原生管理跨模块纯 Swift 依赖与 macOS 命令行测试，避免为 Mac 端额外维护复杂 Xcode 工程；iOS 端则依赖 Xcode 处理设备签名、Asset Catalog 与模拟器测试。禁用 Sparkle 增量包可降低多版本并存时的补丁维护与校验失败风险；支持 ad-hoc 与未签名 IPA 兼顾个人开发者侧载与无证书构建验证。
