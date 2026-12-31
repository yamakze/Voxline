# 数据处理与隐私说明 · Data Handling & Privacy

Voxline 不运营账号服务，亦不设立中心化数据收集或字幕后端服务。所有处理均在用户本地设备，或由用户显式配置的第三方服务终端进行。

Voxline does not operate an account service or a centralized subtitle backend. All processing occurs on the local device or via service endpoints explicitly configured by the user.

## 数据去向与网络边界 · Data Destinations

| 业务操作 / Operation | 数据流向 / Destination | 说明 / Description |
| --- | --- | --- |
| 端侧 WhisperKit 转写<br>Local WhisperKit Transcription | 本地设备处理<br>On-device processing | 音频在设备本地 Core ML 环境下解码并转写；模型权重与分词器按需从 HuggingFace（`argmaxinc/whisperkit-coreml` 与 `openai/whisper-*`）下载至应用沙盒。<br>Audio is decoded and transcribed locally via Core ML; model weights and tokenizers are downloaded on demand from HuggingFace into the application sandbox. |
| 端侧 TinyASR 转写<br>Local TinyASR Transcription | 本地设备处理<br>On-device processing | 音频在设备本地经内嵌 TinyASR 运行库转写；语言包与共享 Silero VAD 模型按需从固定 HuggingFace 提交（`TelegramMessenger/TinyASR`）下载，校验字节数与 SHA-256 后存入应用沙盒。<br>Audio is transcribed locally via the embedded TinyASR library; language packs and the shared Silero VAD model are downloaded on demand from a pinned HuggingFace commit (`TelegramMessenger/TinyASR`), verified by byte size and SHA-256, and stored in the application sandbox. |
| Apple 本地转写<br>On-Device Apple Speech | 本地设备处理<br>On-device processing | 在支持的 macOS 26+ 与 iOS 26+ 设备上调用系统 `SpeechAnalyzer` 完成端侧识别，语音语言资源由系统按需下载。<br>Transcribed on device via Apple `SpeechAnalyzer` on supported macOS 26+ and iOS 26+ devices; speech language assets are downloaded on demand by the system. |
| Apple 翻译<br>Apple Translation | 本地设备处理<br>On-device processing | 调用系统翻译框架与本地已安装的离线语言包完成翻译，无外部网络请求。<br>Processed locally using system translation frameworks and installed offline language assets. |
| 云端语音转写<br>Cloud Transcription | 用户配置的服务端点<br>Configured provider endpoint | 提取后的音频切片以无损 FLAC 或 16 kHz PCM16 WAV 格式发送至用户填写的服务接口（OpenAI Audio、Deepgram、ElevenLabs、Gemini、百炼原生转写），并可附带自定义转写提示词或关键词。支持 HTTPS 与用户自定义的 HTTP 兼容端点（iOS 工程配置 `NSAllowsArbitraryLoads = true`）。<br>Extracted audio chunks are encoded as lossless FLAC or 16 kHz PCM16 WAV and sent to the user-configured endpoint (OpenAI Audio, Deepgram, ElevenLabs, Gemini, or DashScope), optionally with a prompt or keyterms (HTTPS or custom HTTP; `NSAllowsArbitraryLoads = true` on iOS). |
| API 智能翻译<br>API Translation | 用户配置的服务端点<br>Configured provider endpoint | 待翻译字幕文本、说话人标签、单句时长、前后滑动上下文（各 2 句及不连续选区的场景间上下文）、自定义系统提示词与可选上下文简报/术语表发送至配置的服务接口；开启上下文简报时会额外发送最多 60 句抽样台词，润色模式还会附带当前译文与质检提示。<br>Subtitle text, speaker labels, cue durations, sliding context (up to 2 neighboring cues and gap context for sparse selections), system prompts, and optional context briefs/glossaries are sent to the configured endpoint; brief generation sends up to 60 sampled cues, and polish requests also include current drafts and quality hints. |
| 媒体链接导入与解析器<br>Media Link Import & Resolvers | 目标媒体站点或远程解析端点<br>Target media hosts or remote endpoints | 仅在用户主动输入链接或导入远程脚本时触发；支持直链/HLS、播客 RSS / Apple Podcasts / 小宇宙、Bilibili（含可选 Cookie）、用户配置的 Cobalt / yt-dlp 远程服务，以及用户手动安装的自定义 JavaScript 解析器所访问的地址。<br>Triggered only on explicit URL or remote script import; connects to direct/HLS hosts, Podcast RSS / Apple Podcasts / Xiaoyuzhou, Bilibili (with optional cookie), user-configured Cobalt / yt-dlp endpoints, or hosts requested by custom JavaScript resolvers. |
| iCloud 同步（可选）<br>Optional iCloud Sync | 用户授权的 iCloud Drive 目录<br>User-selected iCloud Drive folder | 仅在用户手动选择授权目录后生效；同步任务元数据与字幕文本，源媒体文件需显式勾选后才参与拷贝。<br>Active only when explicitly enabled; synchronizes task metadata and subtitle text. Source media is copied only if configured. |
| 应用更新<br>App Updates | GitHub Releases | macOS 端 Sparkle 默认开启自动更新检查，访问 `github.com/yamakze/Voxline/releases/latest/download/appcast.xml` 并校验 Ed25519 签名；iOS 端在用户手动检查时请求 `api.github.com/repos/yamakze/Voxline/releases/latest`。<br>On macOS, Sparkle checks `releases/latest/download/appcast.xml` automatically by default with Ed25519 signature verification; on iOS, manual checks query the GitHub Releases API. |

## 凭据安全与敏感信息 · Credentials & Storage

- **凭据安全存储**：第三方转写与翻译服务的 API Key，以及媒体解析器的私密字段（如 Bilibili Cookie、远程解析服务 API Key），均异步保存在本机系统 Keychain 中，不同步至其他设备。
- **任务文档隔离**：导出的 `.voxline` 任务文档、检查点文件与同步数据均不包含任何 API Key 或解析器凭据。共享任务文件可能包含字幕台词、说话人标签、媒体文件名/时长元数据、已配置的服务 Base URL、转写提示词、翻译系统提示词、上下文简报与术语表。

## 本地存储与诊断数据 · Local Data & Diagnostics

- **设备存储内容**：应用沙盒内保存任务状态、下载的模型权重、通过链接下载或 iOS 相册导入的受管媒体副本、媒体访问安全书签、提取的临时 PCM 音频分块、用于断点恢复的检查点文件，以及 macOS 端本地窗口壁纸副本（仅存本机，不同步）。
- **诊断证据记录**：执行日志与检查点可能包含部分识别出的文本片段与服务端原始返回结果，仅保存在本机用于错误排查与恢复。
- **导出与分享**：导出的 SRT 字幕文件、压制视频与软字幕 MP4 均通过系统标准保存面板或系统分享表单进行分发，生命周期归属于目标路径。

## 第三方服务与支持反馈 · Third-Party Services & Reporting

- **数据留存与账单**：第三方云端转写、翻译与远程媒体解析服务的数据留存策略、处理延迟与调用计费完全由各服务提供商或自建端点决定；iCloud 存储由用户个人的 Apple ID 控制。在使用第三方服务处理敏感音视频前，请审阅对应服务商的隐私与数据协议。
- **问题反馈规范**：在提交 Issue 或公开错误日志时，请使用公开可分发的测试样例，并务必剔除私有台词、API 凭据、私有媒体信息及敏感诊断缓存。
