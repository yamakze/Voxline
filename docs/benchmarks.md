# Voxline 基准测试

在项目根目录运行。默认使用 Release，按顺序运行五组本地测试，每组 3 轮。模型、外网、窗口和完整视频导出都可单独选择。请关闭其他高负载任务，保持供电、显示器刷新率和窗口遮挡情况一致。

```sh
make benchmark
make benchmark SUITE=workflow EDITS=100
make benchmark SUITE=download LATENCY_MS=25 RATE_MIB=8
make benchmark SUITE=playback UI=1 RUNS=1
make benchmark SUITE=video HEIGHT=720 CODEC=hevc FULL=1
make benchmark SUITE=video APPLE=1 VIDEO_MODE=video4xEmbed CODEC=hevc VIDEO_SECONDS=60 FULL=1 RUNS=1
make benchmark SUITE=video HEIGHT=480 APPLE=1 INTERPOLATE=1 RUNS=1
make benchmark SUITE=speech MODEL=openai_whisper-large-v3-v20240930_626MB
make benchmark SUITE=speech ENGINE=tinyasr VOXLINE_MODEL_DIRECTORY=/路径/TinyASR模型目录
make benchmark SUITE=speech ENGINE=apple
make benchmark BASELINE=tmp/benchmarks/<上次运行目录>/report.json
```

## 如何读报告

每次在 `tmp/benchmarks/<UTC 时间>-<commit>/` 下生成 `report.md`、`report.json` 和各组原始 JSON。工作区有未提交改动时，版本带 `-dirty`。对照运行应选相同机器、系统、Xcode、素材、轮数和选项。脚本按组检查这些条件，只有匹配的组才计算中位数变化。基线为 0 时不计算百分比。负值表示数值下降，耗时和错误率越低越好，吞吐量、PSNR 和 SSIM 越高越好。

每组在独立测试进程中运行，计时排除编译。首轮包含首次使用开销，热轮取后续各轮的中位数。不会清空系统缓存。每轮使用独立工作目录。进程内存峰值按进程生命周期累计，写入量取系统进程 I/O 计数差值，均包含样片准备及测试框架开销，不代表应用独占的 GPU 内存或磁盘空间峰值。

## 测试范围

- **workflow** 使用真实提取器测首次提取与缓存命中，并以 60 秒合成语音测 VAD 分块与 1,000 词字幕切分。用 10,000 条字幕分阶段测导入、初始保存、翻译队列、重新打开、SRT 导出、连续编辑及各自磁盘写入量，其中首批提交直接监听状态变更而非固定轮询；另测含百个转写分段、待译批次与术语简报任务的单句编辑日志体积。其余包含 20 个任务冷启动、翻译中并发编辑、共享同步目录走真实校对入口的连续突发与间隔合并发布、显式发布、20 文档并发重载，以及 200 条字幕的断点恢复。默认 `EDITS=10`。
- **download** 用固定 API 响应运行 Bilibili 单 P、20 P、50 集与 1,000 集 512 KiB 前缀截断 RSS 和远程解析脚本。直链、分片、DASH 和 6 文件 3 路并发下载走本机 HTTP 服务并记录磁盘写入量。默认每请求延迟 5 ms，`RATE_MIB` 指每连接 MiB/s 上限，0 表示不限。流量统计只计测试服务器的媒体响应体。DASH 样本含填充数据，封装后体积会缩小。拒绝 Range 和 ETag 变化由 `make test` 验证。
- **playback** 测播放器就绪、首个可读视频帧、10 次跳转、原画和 Core Image 播放，`APPLE=1` 加测实时超分。播放采样从首帧可读后起表，记录实测帧率与帧间隔分布。分别对 1,000、5,000、10,000、30,000 条双语字幕构建校对索引、纯筛选及含 200 ms 防抖搜索，并在 10,000 条规模下加测 30 条术语表索引、单句增量编辑与撤销。
- **video** 对比同尺寸无滤镜转码、Core Image 2×、Core Image 2× 内封字幕、烧录和原始内封。默认 H.264，可用 `CODEC=hevc` 切换 HEVC，测首次与再次预览、最多 5 秒试算及磁盘写入量、实际编码帧数，以及预览单帧和成品 MP4 多时间点对齐帧画质。`FULL=1` 逐模式导出完整视频，预估偏差按（试算推算时长 / 完整导出耗时 − 1）计算。`APPLE=1` 增加视频与逐帧两种 4× 模型，并测视频模型的内封和烧录，`INTERPOLATE=1` 增加 60 fps 补帧，同时开启时加测视频模型与补帧组合。请先在应用内准备所需模型，设备或输入不支持所选模式时测试失败。
- **speech** 对 [FLEURS 样本](../Quality/FLEURS/NOTICE.md) 运行原有四个场景，支持 `ENGINE=whisper`、`ENGINE=tinyasr` 与 `ENGINE=apple`，并支持通过 `SPEECH_SAMPLES=/绝对路径/样本目录` 评估自定义 16 kHz WAV 与 `samples.json`。保留英文 WER、中日粤文 CER、编辑距离和分母、字幕数量、过短过长及缺词时间戳计数、转写文本，以及识别/切分/评分阶段耗时、不含评分的 `pipeline.RTF` 与总 `RTF`。记录模型加载、识别耗时及可用的首个解码进度。总 RTF 含加载与预处理，计算方式为总耗时除以音频时长。用 `LEVEL_SPEECH=1` 测试实验性增益。样本很少，适合固定输入回归。

## 素材与可选实测

- 默认视频和播放使用 6 秒 30 fps 的渐变、细条纹与移动棋盘格，`HEIGHT` 可取 480、720 或 1080。视频预览在 0.5 秒与 1080p 参考图对齐，按灰度计算 PSNR 和非重叠 8×8 窗口的平均 SSIM，跳过烧录字幕画面。单帧指标衡量参考图还原程度，运动闪烁仍须人工观察。
- `VIDEO_MODE` 可单测一种模式，跳过额外的无损封装。Apple 视频模型用 `APPLE=1` 搭配 `video4x`、`video4xEmbed` 或 `video4xBurn`。合成视频时可设 `VIDEO_SECONDS=60`、300 或 600，最短 6 秒。完整导出的 `full.speed` 是视频时长除以耗时，1 表示实时，`full.MiB` 是成品大小，`full.remux.ms` 统计编码进度到达内封阶段至文件发布的耗时。
- `MEDIA=/绝对路径/片段.mp4` 替换提取、播放和导出的输入，使用首条音轨。可用 `REFERENCE=/绝对路径/高清原片.mp4` 配对时间轴一致的参考片。未提供参考片时不计算真实视频画质分数。完整导出长片前请确认磁盘空间。
- `UI=1` 会显示独立的 macOS 测试窗口，使用实际校对字幕行和合成数据，按 120 个显示周期从头跳至末尾。P95、P99 和超过 100 ms 次数测量主线程显示回调间隔。需要验证实际呈现帧率、播放跟随或编辑时，请按 [macOS 验收约定](macos-ui.md) 启动 Release 应用，用 Instruments 录制同一任务的快速滚动、播放跟随、搜索和编辑。
- 只有提供 `LIVE_URL` 才请求公网。支持 Bilibili 视频页、.xml 或 .rss 订阅源和直链。传入 `LIVE_ENDPOINT` 会把该链接提交到指定的 Cobalt 兼容服务。默认只解析，`LIVE_DOWNLOAD=1` 每轮还下载第一项优先视频流。建议 `RUNS=1`。请使用公开链接，避免在命令行填写密钥。公网数据不作为 CI 门禁。
- Whisper 默认读取 Voxline 容器的 Models 目录。可指定 `VOXLINE_MODEL_DIRECTORY` 为可读取的模型父目录，下面应有 `<MODEL>/installation.json` 及对应文件。不会下载模型。默认全套运行时缺少模型会在报告中标记跳过，单独运行 speech 或明确指定 MODEL 时缺少模型将返回失败。
