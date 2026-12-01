# ADR-0021：文档 Schema v7、字幕导入与传输容错基线

状态：接受。日期：2026-12-01。

## 决定

- **任务文档 Schema v7**：`.voxline` 文档格式升级至 `currentFormatVersion = 7`，承接外挂字幕导入来源标识（`importedSubtitleOrigin`）、未匹配译文条目暂存（`unmatchedTranslationEntries`）与扩展的任务/媒体处理检查点状态。
- **内嵌与外挂字幕导入**：导入媒体时若包含匹配语言的 `tx3g` 文本字幕轨道，自动读取为初始台词并跳过本地语音转写；同步支持 SRT/VTT 原文与译文导入及基于时间轴的译文对齐。
- **本地模型默认基线与测试边界**：将 `Turbo`（626 MB）设为默认端侧模型以兼顾准确率与推理速度；`make test` 串行运行不含 `VoxlineWhisperKitTests` 的全部测试目标，避免常规测试触发外部模型下载。
- **网络与载荷容错参数**：
  - OpenAI 兼容翻译按分批字幕输入序列化体积限制为 `12,000` 字节（`SubtitleTranslationBatchPlanner.maximumPayloadBytes`，含前后各 2 句上下文，不含系统提示词；默认批大小 30，超时 90s），触发响应截断或格式错误时先重试一次再二分拆分；
  - 云端转写超时 300s（OpenAI Audio 上传上限 25 MB；对话音频协议单段上限 8s / 1 MB，基于 16 kHz `EnergyVAD` 切分）；
  - HTTP 重试退避在服务端未返回有效 `Retry-After` 响应头时回退为固定序列 `[5s, 15s, 45s]`（最多 3 次）；共享 iCloud 检查点默认合并发布窗口为 60s。
  - iOS 工程配置 `NSAllowsArbitraryLoads = true`，配合端点 URL 校验（允许任意有效 `http`/`https` 主机）支持用户连接自定义 HTTP OpenAI 兼容端点。

## 理由

在保证 `.voxline` 向后诊断可追溯的前提下演进 Schema v7，减少用户对已有字幕视频重复执行昂贵的语音转写；明确载荷、超时与退避边界可防止长对话场景下模型上下文溢出或触发服务端限流雪崩。
