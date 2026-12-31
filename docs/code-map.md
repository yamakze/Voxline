# Voxline 代码导航

生产代码位于 `Sources/Voxline/`。表中列出 Swift 文件名，测试列可直接用于 `make test FILTER=… QUIET=1`。模块依赖以 [Package.swift](../Package.swift) 和 `make lint` 为准。

| 要改的行为 | 从这里开始 | 同时检查 | 定向测试 |
|---|---|---|---|
| 任务参数与媒体列表 | App/Views/Task/TaskConfigurationSession | Core/Models/ProcessingTask | TaskConfigurationSessionTests |
| 链接解析与下载 | Media/Resolution/BuiltinMediaResolvers | JSResolverRuntime、RemoteMediaMaterializer | MediaResolutionTests |
| 提取音频与分段 | Media/Audio/AudioExtractor | Workflow/Pipelines/MediaTranscriptionPipeline | AudioExtractionTests |
| TinyASR 转写与语言包 | TinyASR/TinyASRTranscriptionProvider | TinyASRModelStore、TinyASRModelManager、TinyASRPack、App/Views/Components/ResourceStatus、ModelManagementView | VoxlineTinyASRTests\|EndToEndSmokeTests |
| 启动、重新转写、取消、恢复 | Workflow/Queue/TaskProcessingQueue | Core/Models/ProcessingCheckpoint | TaskProcessingQueueTests |
| 翻译请求与拆批 | Workflow/Queue/TaskProcessingQueue+TranslationPlanning | Workflow/Pipelines/SubtitleTranslationPipeline | SubtitleTranslationTests |
| 局部转写预览 | Workflow/Pipelines/MediaTranscriptionPipeline | TranscriptionAudioSlicer、RangeTranscriptionSheet | TaskProcessingQueueTests、EndToEndSmokeTests |
| 字幕选区和批量导出 | Core/Export/SubtitleExporter | MediaExportSheet、TaskDetailView | SubtitleExporterTests |
| 编辑、查找替换、校时和历史 | App/Views/Task/ProofreadingSession | ProofreadingMediaActions、ProofreadingSheets、SubtitleReplacementSheet、TimeOffsetSheet | ProofreadingSessionTests |
| 双端布局与播放跟随 | App/Views/Task/MediaDetailProofreadingView | App/Platform/iOS/IOSMediaDetailView、Media/Playback/MediaPlaybackController | MediaPlaybackControllerTests |
| 导出设置、预览、收起 | App/Views/Sheets/MediaExportSession | VideoExportPanel、VideoExportShelf | ExportSessionIntegrationTests |
| 增强与烧录 | Media/Export/SubtitleBurnInExporter | Media/Video/VideoEnhancement、NativeFrameFilter | SubtitleBurnInTests |
| 内封与音频时间 | Media/Export/SubtitleEmbeddingExporter | SubtitleEmbeddingAudioTiming、VideoExportDestination | SubtitleEmbeddingTests |
| 保存与恢复 | Workflow/Library/TaskLibrary | TaskJournalStore、TaskJournal | TaskJournalTests |
| 共享目录与冲突 | Workflow/Sync/TaskSyncCoordinator | SharedTaskDocuments | SharedTaskDocumentTests |
| 存储清理 | Workflow/Library/LocalStorageManager | App/Views/Settings/StorageManagementView | LocalStorageManagerTests |
| 双语文案 | 各模块 Resources 下的两份 Localizable.strings | Scripts/check-localization.py | LocalizationTests |

## 验证入口

- `make test FILTER='TaskJournalTests|TaskLibraryTests' QUIET=1` 按 Swift 测试名正则筛选。移除 FILTER 运行全套，包含分发脚本测试。
- `make ios-test FILTER=VoxlineIOSUITests/PlaybackUITests QUIET=1` 使用 Xcode 的目标、套件、方法路径。单元测试示例为 `VoxlineIOSTests/IOSCapabilityTests`。精简模式保留完整日志到 `tmp/tests/`。
- `make test-hardware` 在已安装 Apple 模型的 Mac 上运行烧录与帧处理契约。性能比较使用 [Release 基准](benchmarks.md)。
- `make preflight` 检查最新版本与说明，运行双端测试，构建 Universal Mac 和未签名 IPA，校验本地化、压缩包与校验和，生成分发元数据到 `tmp/preflight/release/`。不推送、不公证。已推送的候选分支可手动运行 [ci.yml](../.github/workflows/ci.yml) 验证托管环境。
