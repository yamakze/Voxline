<div align="right">

[English](README.md) | **简体中文**

</div>

<div align="center">

<img src="docs/screenshots/icon.png" width="140" alt="Voxline" />

# Voxline

**macOS 与 iOS 音视频字幕转写、翻译与校对工作台**

SwiftUI 原生构建 · WhisperKit · Apple Translation · 软硬字幕导出 · iCloud 同步

[![Platform](https://img.shields.io/badge/平台-macOS%2026%2B%20%7C%20iOS%2018%2B-blue?logo=apple)](#构建与运行)
[![Swift](https://img.shields.io/badge/Swift-6.2-F05138?logo=swift&logoColor=white)](Package.swift)
[![License](https://img.shields.io/badge/许可-MIT-green)](LICENSE)

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/screenshot-tasks.png" alt="多媒体任务队列" /></td>
    <td width="50%"><img src="docs/screenshots/screenshot-config.png" alt="任务与参数配置" /></td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/screenshots/screenshot-proofreading.png" alt="双语字幕逐行校对与播放" /></td>
    <td width="50%"><img src="docs/screenshots/screenshot-burnin.png" alt="原生视频硬字幕压制与导出" /></td>
  </tr>
</table>

<details>
  <summary><b>更多</b></summary>
  <br />
  <table>
    <tr>
      <td width="50%"><img src="docs/screenshots/screenshot-appearance.png" alt="外观与主题设置" /></td>
      <td width="50%"><img src="docs/screenshots/screenshot-models.png" alt="端侧模型管理" /></td>
    </tr>
  </table>
  <table>
    <tr>
      <td width="33%"><img src="docs/screenshots/screenshot-ios-proofreading.png" alt="iOS 双语字幕校对" /></td>
      <td width="33%"><img src="docs/screenshots/screenshot-ios-resolvers.png" alt="iOS 媒体解析器" /></td>
      <td width="33%"><img src="docs/screenshots/screenshot-ios-storage.png" alt="iOS 存储管理" /></td>
    </tr>
  </table>
</details>

</div>

## 产品简介

**Voxline** 是一款追求 **Apple 原生质感与系统级能力**的音视频字幕工具，采用 SwiftUI 原生构建。

项目支持全流程端侧处理：本地媒体与链接导入、WhisperKit 端侧 Core ML、TinyASR 与 Apple 语音识别、Apple 翻译、双语校对与视频字幕封装导出，并支持按需配置云端转写、API 翻译与 iCloud 文件夹同步。

## 功能特性

- 📂 **批量媒体与链接导入** — 多选导入本地音视频文件（MP4、MOV、M4V、M4A、MP3、WAV）、iOS 相册视频导入，以及直链、HLS、播客 RSS / Apple Podcasts / 小宇宙、Bilibili（分 P、清晰度选择、DASH 音视频合并与字幕）、自建 Cobalt / yt-dlp 远程解析服务和自定义 JavaScript 解析器导入，自动解析封装格式、时长、体积及多音轨信息。
- 🎙️ **WhisperKit 本地转写** — 原生集成 WhisperKit 引擎与 Core ML 硬件加速，支持 Tiny、Base、Small、Turbo、Large v3、Large v3 Full 与 Distil Large v3 模型，优先按停顿分段并在恢复任务时沿用已识别语言。
- ⚡ **TinyASR 本地转写** — 轻量快速的离线转写引擎，按语言按需下载并校验约 30–40 MB 的模型包（Apache-2.0），支持 macOS 与 iOS。
- 🎧 **Apple 本地转写** — 使用系统自带语音识别，按需下载语言包（macOS 26+、iOS 26+，需设备支持）。
- ☁️ **云端音频转写** — 支持 OpenAI Audio Transcriptions、Deepgram Nova、ElevenLabs Scribe、Google Gemini 与阿里云百炼原生转写协议，支持无损 FLAC 上传，服务返回说话人信息时在校对页显示说话人标签。
- 📄 **已有字幕导入** — 导入 SRT、VTT 原文与译文；添加 MP4、MOV、M4V 视频时自动读取文本字幕轨。译文支持按时间匹配与预览，未匹配内容可保留并稍后分配。
- 🌐 **双引擎翻译与质量校对** —
  - **Apple 翻译**：系统原生离线翻译，已下载语言包即可完全离线运行，免配置 API Key；
  - **OpenAI 兼容 API 翻译**：LLM 批量翻译，支持自定义单批字幕数量、模型 ID、系统提示词、按目标语言保存常用术语、按媒体生成与编辑上下文简报和术语表、本地质量检查与「待检查」筛选，以及按句或批量重译与反思润色。
- ▶️ **双语校对播放器** — 双端采用系统原生 AVKit 播放控件，支持原文、译文与双语对照三种视图、重叠字幕、毫秒级字幕定位跳转、逐句循环与 Mac 键盘快捷键操作。可从上次位置继续校对，预览局部重新转写结果、批量替换、双点校准时间、撤销与重做。
- ✂️ **时间轴与结构编辑** — 完备的字幕轴时间线操作：单句插入、逐句起止时间微调、自然断句拆分、相邻字幕一键合并、时间轴全局平移。
- 🎞️ **字幕导出与视频封装** —
  - **字幕导出** — 将原文、译文或双语字幕保存为 SRT、WebVTT、纯文本或带时间戳的 Markdown，支持选区和多媒体批量导出。
  - **内封软字幕**：无损封装含独立字幕轨的 MP4 视频；
  - **硬字幕压制**：基于 Core Image 与 AVAssetExportSession 原生 GPU 烧录 SDR 视频，提供画面预览，支持选择字幕类型、H.264/HEVC 编码、输出质量与字号。
- ✨ **视频画质增强** — 支持独立切换播放画质与增强导出 SDR 视频，提供 Core Image 降噪、锐化、色彩调整与 2× 放大、60 fps 补帧及 Apple 超分（macOS 26+、iOS 26+，需设备支持），支持原画对照预览、片段试算以及可选无字幕、内封或烧录字幕导出。
- 🛡️ **原子检查点与断点续做** — 转写分段、翻译批次与中断的重译/润色任务持久化落地，保证应用退出、崩溃或手动取消不损坏已完成成果。
- 📲 **跨设备协同与本机存储** — 支持通过 `.voxline` 文档在 macOS 与 iOS 之间导入导出，通过用户授权的 iCloud Drive 共享文件夹同步任务与字幕进度，并在存储管理中分类查看和清理受管媒体、处理缓存、模型与未引用文件。
- 🔄 **应用更新** — Mac 通过 Sparkle 检查更新、验证更新包签名并安装，正在处理任务时等待队列停止后重启；iOS 支持版本检查与 IPA 下载，安装由用户自行完成。
- 🎨 **外观定制与 Apple 原生交互** — 支持自定义强调色、字幕字体风格、双语译文配色与播放器字幕背景，Mac 端支持工作区微染与本地窗口壁纸，同时适配深色模式、VoiceOver 辅助功能标签与符合 HIG 规范的键盘快捷键导航。

## 安装与使用

系统要求：macOS 26+（支持 Apple Silicon 与 Intel 架构）、iOS / iPadOS 18+。

### macOS

Homebrew

```bash
brew tap yamakze/voxline https://github.com/yamakze/Voxline.git
brew install --cask yamakze/voxline/voxline
```

更新

```bash
brew update
brew upgrade --cask yamakze/voxline/voxline
```

手动下载

从 [Releases](https://github.com/yamakze/Voxline/releases/latest) 下载，将 `Voxline.app` 拖入「应用程序」文件夹即可。

> [!NOTE]
> 首次打开时可能会提示「无法打开“Voxline”，因为 Apple 无法检查其是否包含恶意软件」或提示应用已损坏。
>
> 可通过以下任一方式正常打开：
> 1. **快捷键打开**：在「访达」的「应用程序」中按住 `Control` 键并点按 `Voxline.app`，在弹出菜单中选择「打开」，并在确认弹窗中再次点击「打开」；
> 2. **系统设置放行**：前往 macOS「系统设置」→「隐私与安全性」，在“安全性”分栏找到被拦截的 Voxline，点击「仍要打开」；
> 3. **终端移除隔离标记**：在终端执行命令：`xattr -cr /Applications/Voxline.app`

### iOS / iPadOS

订阅官方 AltStore / SideStore 更新源，可在设备端接收更新并一键覆盖安装：

```text
https://raw.githubusercontent.com/yamakze/Voxline/master/altstore-source.json
```

- [添加到 SideStore](sidestore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Fyamakze%2FVoxline%2Fmaster%2Faltstore-source.json)
- [添加到 AltStore](altstore://source?url=https%3A%2F%2Fraw.githubusercontent.com%2Fyamakze%2FVoxline%2Fmaster%2Faltstore-source.json)

每次发版也附带未签名 `ipa`，支持使用 [Sideloadly](https://sideloadly.io) 或 Xcode 手动签名安装。升级时保持同一 Apple ID 可保留本地任务与已下载模型。

## 构建与运行

要求 macOS 26+、Xcode 26.2+（Swift 6.2），以及用于从源码构建固定版本 [TinyASR](docs/tinyasr.md) 静态库的 `rustup`。

```bash
# macOS
make build            # 编译 Mac 应用包（dist/macos/Voxline.app）
make run              # 重新编译并直接启动 Mac 应用
make lint             # 检查 Swift 模块边界
make test             # 运行边界检查、分发脚本测试与核心 Swift 测试套件
make benchmark        # 运行 Release 基准，含本地 Whisper 的 FLEURS 质量评估

# iOS 与发布打包
make ios              # 为 iOS 模拟器构建
make ios-run          # 在 iOS 模拟器中安装并启动
make ios-test         # 运行 iOS 单元测试与 UI 测试
make ipa              # 构建未签名的 Release IPA（dist/ios/Voxline-unsigned.ipa）
make release          # 构建带版本号的通用 Mac ZIP、iOS IPA 与校验文件
make clean            # 清理编译缓存和索引，保留依赖和 dist/ 成品
```

[基准测试选项与报告](docs/benchmarks.md)

## 架构设计

[Package.swift](Package.swift) 定义模块依赖。

## 文档

- [数据处理与隐私说明](docs/privacy.md)
- [更新日志](CHANGELOG.md)

## License

[MIT](LICENSE)
