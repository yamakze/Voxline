# Changelog

## 1.10.0 - 2027-01-01

### Proofreading and export

- Preview a new transcript for consecutive subtitles or a time range before replacing text. Other cues keep their edits.
- Find and replace across a media item or selected subtitles, review timing and repeated lines, and correct drift using two sync points.
- Resume playback and proofreading separately on each device. Undo and redo up to 20 edits in a session.
- Export SRT, WebVTT, plain text or timestamped Markdown for selected lines, a full transcript or multiple media items.
- Retranslate or polish selected subtitles even when other translation batches remain unfinished; unaffected batches stay ready to resume.

---

### 校对与导出

- 选中连续字幕或指定时间段重新转写，对照新旧字幕后再替换，保留范围外的校对成果。
- 支持在当前媒体或选区内查找替换，按时间、阅读速度、重复内容和翻译问题筛选字幕，用两个时间点校准字幕漂移。
- 在本机分别记住播放和校对位置。一次校对会话内可撤销、重做最近 20 次修改。
- 支持导出 SRT、WebVTT、纯文本和带时间戳的 Markdown，可导出所选字幕、完整字幕或批量导出多个媒体的字幕。
- 存在未完成的翻译或润色批次时，仍可直接重新翻译或润色所选字幕，未涉及的批次保留待继续恢复。

## 1.9.3 - 2026-12-31

### TinyASR on-device transcription

- Add TinyASR as a fourth transcription engine on Mac, iPhone and iPad, with fast offline recognition and compact language packs (~30–40 MB each).
- Download, verify and remove TinyASR language packs on demand in Model Management or Task Configuration.
- Select an explicit source language when using TinyASR; existing interruption checkpoints and subtitle segmentation apply automatically.

### Settings and model management

- Unify language pack, model, resolver and iCloud sync status controls across Task Configuration and Settings.

---

### TinyASR 本地转写

- 在 Mac、iPhone 和 iPad 上新增 TinyASR 本地转写引擎，体积轻巧（单语言包约 30–40 MB）、识别速度快。
- 在「模型管理」或任务配置中按需下载、校验和删除 TinyASR 语言包。
- 使用 TinyASR 时需明确指定原文语言，并沿用现有的断点恢复与字幕切分流程。

### 设置与模型管理

- 统一任务配置与设置页中的语言包、模型、解析器与 iCloud 同步状态和操作。

## 1.9.2 - 2026-12-31

- During video encoding, view the average processing speed and estimated time left. The final subtitle embedding step is shown separately.
- Embed subtitles as the video is written to avoid buffering all subtitle samples in memory.
- Keep local media protected if another copy of the same task still needs it for transcription.

---

- 视频编码时显示平均处理倍速和预计剩余时间，最后的字幕内封阶段单独提示。
- 内封字幕时按需写入字幕样本，减少长视频的内存占用。
- 同一任务的其他副本仍需转写时，保留对应本地媒体的删除保护。

## 1.9.1 - 2026-12-30

**Upgrading from 1.8.1?** The Mac app requires macOS 26 or later. Let task changes finish syncing on all devices before updating.

### Export and transcription

- Export SRT subtitles and video from one panel. Choose selectable or burned-in subtitles, with optional video enhancement. Switching settings keeps your preview position.
- Scrub through the export preview with less CPU use on Mac.
- Transcribe a single recording again using the task’s settings. Confirming clears that recording’s subtitles, edits and brief. If translation is enabled, it starts after transcription.

---

**从 1.8.1 升级时**，请先确认各设备的任务修改已同步完成。Mac 版需要 macOS 26 或更高版本。

### 导出与转写

- 统一字幕和视频导出面板。可单独导出 SRT，或为视频选择内封、烧录字幕和画质增强。切换设置时保留预览位置。
- 降低 Mac 上拖动导出预览时间轴时的 CPU 占用。
- 支持按任务设置重新转写单个音视频。确认后会清除该媒体的原文、译文、校对修改和简报。若已启用翻译，转写完成后会自动翻译。

## 1.9.0 - 2026-12-29

### Before updating

**Voxline for Mac now requires macOS 26 or later.** Keep 1.8.1 on macOS 15. iPhone and iPad still require iOS or iPadOS 18 or later. Let pending task changes finish syncing on each device before updating. If you see a conflict after updating, compare the local and shared versions before choosing which to keep.

### Video and playback

- Compare original and enhanced frames, try a five-second clip, then export with optional embedded or burned-in subtitles. Playback enhancement is independent of export settings.
- Use Core Image for denoising, sharpening and 2× upscaling. On supported devices running macOS 26 or iOS 26 and later, use Apple super resolution or interpolate to 60 fps.
- Proofread video in full screen and continue listening from the lock screen on iPhone and iPad. Fixed a crash when entering full screen on iPhone.

### Downloads and editing

- Choose an available Bilibili video quality. Large files and multi-part videos download faster.
- Open long subtitle lists faster and reduce disk writes during proofreading and translation. Interrupted work resumes from saved checkpoints.
- On Mac, missing external files no longer trigger a format warning or prevent removal of unrelated local copies.

---

### 更新前

**Mac 版最低系统要求提升至 macOS 26。** 使用 macOS 15 的用户请保留 1.8.1。iPhone 和 iPad 仍支持 iOS 18 和 iPadOS 18 及以上版本。更新前请确认各设备的任务修改已同步完成。如升级后提示冲突，请先对比本地与共享版本，再选择要保留的版本。

### 视频增强与播放

- 对比原画与增强效果，试算 5 秒片段，再选择无字幕、内封字幕或烧录字幕导出。播放增强可独立开关。
- 支持 Core Image 降噪、锐化和 2× 放大。搭载 macOS 26、iOS 26 或更高版本的受支持设备可使用 Apple 超分或补帧至 60 fps。
- 支持全屏校对视频，iPhone 和 iPad 可在锁屏后继续收听。修复 iPhone 进入全屏时可能闪退的问题。

### 下载与校对

- Bilibili 可选择可用画质，加快大文件和多 P 视频下载。
- 加快长字幕列表加载，减少校对和翻译时的磁盘写入。任务中断后可从已保存的进度继续。
- 修复 Mac 上外部媒体丢失时误报格式错误、导致其他本地副本无法移除的问题。

## 1.8.1 - 2026-12-26

### iCloud

- Optionally sync glossaries and proofreading appearance across devices. Glossaries merge by target language without changing existing tasks.
- Compare subtitle edits and timing changes before resolving a task conflict. When turning off sync, you can see which tasks could not be copied to this device.
- Remove downloaded original media in Storage to free up space while keeping the originals in iCloud.

### Mac

- Scroll more smoothly through long transcripts, especially near the end.
- Task lists, task details and proofreading now share the same title layout. Fixed narrow title backgrounds on macOS 26 and a wrapping subtitle mode label.
- Click anywhere on a storage group header to expand or collapse it.

---

### iCloud

- 可分别开启常用术语和校对外观同步。词表按目标语言合并，已有任务的术语保持不变。
- 处理任务冲突前可对比字幕增删、修改和时间轴变化。关闭同步时，可查看哪些任务未能复制到本机。
- 在存储管理中移除已下载的原媒体，释放本机空间，原文件仍保留在 iCloud。

### Mac

- 长字幕列表快速滚动更流畅，尤其是接近末尾时。
- 统一全部任务、任务详情和校对页的标题布局，修复 macOS 26 上短标题背景过窄、校对页「模式」标签换行的问题。
- 点击存储分组标题栏的任意位置即可展开或收起。

## 1.8.0 - 2026-12-25

### Before updating

**Voxline 1.8.0 uses task format v10 and cannot open tasks saved by 1.7.0 or earlier.** Back up your tasks and export any subtitles you need before updating. Keep the previous app to edit older tasks. Update all devices that share new tasks through iCloud.

### New

- Transcribe with Deepgram or ElevenLabs and see speaker labels in proofreading when the service supplies them.
- Download Whisper Large v3 Full or Distil Whisper Large v3 in Model Management for higher accuracy or faster English on-device transcription.
- Save a glossary for each target language. With an API translation service, you can also generate a context brief for each media file and edit its terminology.
- Filter subtitles that need review, inspect issues such as missing numbers and repeated lines, then retranslate or polish selected translations on Mac, iPhone or iPad.

### Improved

- Speech chunks favor pauses, cloud uploads use lossless FLAC for OpenAI, Deepgram and ElevenLabs, and local Whisper keeps the detected language when a task resumes.
- Translation requests include neighboring dialogue around separated selections. Interrupted revisions can resume without discarding completed batches.
- Existing Qwen service settings move to the native DashScope transcription API and retain their saved credentials.

---

### 升级前请注意

**Voxline 1.8.0 使用 v10 任务格式，无法打开 1.7.0 及更早版本保存的任务。** 升级前请备份任务文件，并导出需要的字幕。如需继续编辑旧任务，请保留旧版应用。通过 iCloud 共享新任务时，请同步升级各台设备。

### 新增

- 云端转写新增 Deepgram 和 ElevenLabs。服务返回说话人信息时，校对页会显示说话人标签。
- 模型管理新增 Whisper Large v3 Full 和 Distil Whisper Large v3，可按需选择更高精度或更快的英文端侧识别模型。
- 可按目标语言保存常用术语。使用 API 翻译服务时，还可为每项媒体生成上下文摘要并编辑术语。
- 在 Mac、iPhone 和 iPad 上筛选「待检查」字幕，查看数字遗漏、译文重复等问题，选中后可重新翻译或润色。

### 改进

- 语音分段优先选择停顿处，OpenAI、Deepgram 和 ElevenLabs 改用无损 FLAC 上传，本地 Whisper 恢复任务时沿用已识别的语言。
- 选中多处不连续字幕时，翻译请求会带上各处相邻的对白。重新翻译或润色中断后，可保留已完成的批次并继续处理。
- 已配置的通义千问服务自动迁移至百炼原生转写接口，保留已保存的密钥。

## 1.7.0 - 2026-12-24

### New

- In Settings → Appearance, choose a subtitle font style (System Default, Rounded or Serif), switch the bilingual translation color (Amber, Accent or Neutral), and select either a Card or Gradient player subtitle backdrop. Each section now shows its live preview next to its controls.
- On Mac, tint the workspace with your chosen accent color or choose a local window wallpaper with adjustable opacity and optional softening. The image stays on this Mac and is preserved when you reset appearance defaults.

### Improved

- Both Mac and iPhone/iPad proofreading players now use native system AVKit playback controls while keeping cue-looping tools outside the video canvas and preserving subtitle click-through.
- Simplified task, media, service and media resolver lists across Mac and iPhone/iPad with icon-only status indicators, compact Mac media rows, native grouped iOS service lists and aligned Mac Settings groups.
- Refined iPhone and iPad onboarding, link-import disclosures and localized task and subtitle actions.

### Fixed

- Changing a media resolver's configuration now invalidates cached link results and provides an explicit action to resolve the link again.
- Invalid script URLs now show their error inline inside the import sheet, and adding a cloud transcription service works directly from the service-switching sheet.

---

### 新增

- 在「设置 → 外观」中选择字幕字体（系统默认、圆体或衬线体）、双语译文颜色（琥珀、强调色或中性）以及播放器字幕背景（卡片或渐变），每个分组就近展示实时预览。
- 在 Mac 上可将工作区微染为当前强调色，或导入本地图片作为窗口背景，并调节不透明度与柔化效果。原图仅保存在本机，恢复外观默认时会保留图片。

### 改进

- Mac、iPhone 和 iPad 校对播放器统一改用系统原生 AVKit 播放控件，逐句循环等校对工具保留在画面之外，字幕继续支持点击穿透。
- 精简了双端任务列表、媒体详情、服务配置与媒体解析器列表，统一为纯图标状态指示、Mac 紧凑媒体行、iOS 原生分组列表和一致的 Mac 设置分组样式。
- 优化了 iPhone 和 iPad 的首次引导、链接导入展示以及任务与字幕操作文案。

### 修复

- 修改媒体解析器配置后，原有链接解析结果会自动失效，并提供显式的重新解析入口。
- 无效的解析器脚本链接现在会直接在导入弹窗内提示错误，更换转写服务弹窗内也可以直接添加新服务。

## 1.6.0 - 2026-12-22

### New

- In Settings, open Storage on Mac or Storage Management on iPhone and iPad to see how much space media, caches, models and tasks use. Remove downloads or local copies imported from Photos while keeping your subtitles and edits. You may need to relink the media to play it again or export a video.
- Clear processing caches separately or review files no longer used by any task. Voxline shows which tasks share a local copy before you remove it.
- In Settings → Appearance, choose an accent color and preview subtitle styles. Start with a proofreading preset or adjust text size, spacing, language order and how the current line is highlighted.
- Adjust subtitle size, position and background opacity in the player. These settings stay on this device and leave exported videos unchanged.

### Improved

- Expand each storage category to browse files 20 at a time. You can select all eligible items without expanding the entire list.
- The Mac sidebar now shows the number of installed media resolvers.

---

### 新增

- 在设置中打开「存储」（Mac）或「存储管理」（iPhone 和 iPad），查看本机媒体、缓存、模型和任务的占用。移除下载的媒体或从相册导入的本地副本后，字幕和校对记录会保留。再次播放或导出视频时，可能需要重新关联媒体。
- 支持单独清理处理缓存，也可以查看并清理没有任务使用的文件。移除本地副本前，可查看哪些任务共用这份媒体。
- 在「设置 → 外观」中选择强调色，实时预览字幕样式。可直接套用校对预设，也可分别调整原文和译文字号、行距、双语顺序和当前句高亮方式。
- 播放器字幕可调整字号、位置和背景不透明度。外观设置仅保存在当前设备，不影响导出视频的字幕样式。

### 改进

- 存储列表按类别展开，每次显示 20 项。无需逐页展开即可全选符合清理条件的项目。
- Mac 侧栏现在会显示已安装的媒体解析器数量。

## 1.5.0 - 2026-12-22

### New

- Import media from direct links, podcast RSS feeds and Bilibili. Choose a stream and any available subtitles before downloading, or add a custom JavaScript resolver for other sites.
- Transcribe on device with Apple Speech on supported Macs, iPhones and iPads running macOS 26 or iOS 26 or later. Select the source language and download its speech resources as needed. WhisperKit remains the default.
- Import videos from Photos on iPhone and iPad. Subscribe to the Voxline source in AltStore or SideStore for updates.

### Improved

- On Mac, use the arrow keys to move between subtitles, R to replay a line and ⌘Return to save an edit and move to the next line.
- Cloud transcription and translation can run together as subtitles become ready. Voxline reduces concurrent uploads when the service asks it to slow down.
- WhisperKit releases idle models when the system is low on memory.

### Fixed

- Resume translation after switching playback files without losing manual edits or retranslating completed lines.
- Prevent deletion of a task while it is waiting to start processing.

---

### 新增

- 支持从媒体直链、播客 RSS 和哔哩哔哩导入。下载前可选择音视频流和附带字幕，其他站点可通过自定义 JavaScript 解析器扩展。
- 在支持的 macOS 26、iOS 26 及更高版本设备上，可选择 Apple 语音识别进行本地转写。选定源语言后可按需下载语言资源。默认仍使用 WhisperKit。
- iPhone 和 iPad 可直接从相册导入视频，也可在 AltStore 或 SideStore 中订阅 Voxline 更新。

### 改进

- 在 Mac 上校对时，按上下方向键切换字幕，按 R 重播当前句，按 ⌘Return 保存并进入下一句。
- 云端转写过程中，已识别的字幕可分批翻译。遇到服务限流时，自动减少同时上传的音频片段。
- 系统内存紧张时，WhisperKit 会释放闲置模型。

### 修复

- 更换播放文件后可继续翻译，保留人工校对内容，跳过已译字幕。
- 任务已加入队列、尚未开始处理时，也会阻止误删。

## 1.4.0 - 2026-12-14

### Before you update

**Voxline 1.4.0 uses task format v9 and cannot open tasks saved by 1.3.0 or earlier.** Back up your task files and export any subtitles you need before updating. Keep the previous app if you need to continue editing older tasks. Update all devices that share new tasks through iCloud.

### Improved

- Long recordings start transcribing while audio extraction continues. Translation can start as soon as a stable batch of subtitles is ready.
- Locate a failed segment in the player, transcribe it again, or confirm that you want to skip it. Skipped ranges stay marked so you can fill them in later.
- Keep proofreading while an export runs in the background. Reopen the export to check progress or retrieve the finished video.
- Process independent cloud requests concurrently and save checkpoints with less work on the main thread.

### Fixed

- Retry Whisper timing failures with new decoding windows when saved timestamps cannot be recovered. Completed segments and manual edits are preserved.
- Keep valid media in the import batch when an accompanying subtitle file fails to load.
- Preserve newer local edits during iCloud publication and stop queued and active original-media uploads when sync is disabled.

---

### 升级前请注意

**Voxline 1.4.0 使用 v9 任务格式，无法打开 1.3.0 及更早版本保存的任务。** 升级前请备份任务文件，并导出需要的字幕。如需继续编辑旧任务，请保留旧版应用。通过 iCloud 共享新任务时，请同步升级各台设备。

### 改进

- 长音视频可边提取音频边转写，首批字幕稳定后即可开始翻译。
- 可在播放器中定位失败片段，单独重新识别，或确认后跳过。任务会保留缺失范围，方便日后补识别。
- 导出视频时可收起窗口继续校对，随时重新打开查看进度或取回成品。
- 云端请求支持有界并发，保存处理进度时减少主线程开销。

### 修复

- Whisper 时间戳无法恢复时，改用新的推理窗口重新识别失败片段，保留已完成的结果和手动校对内容。
- 关联字幕文件导入失败时，仍可保存同批次中有效的媒体。
- iCloud 写入期间保留较新的本地编辑，关闭同步时停止正在进行和排队中的原媒体上传。

## 1.3.0 - 2026-12-01

### Improved

- Added direct download and retry actions to model management and applied translation service selections immediately.
- Reduced subtitle segmentation work and limited playback and processing updates to the relevant proofreading views.
- Moved the final coordinated write for original media off the main thread during iCloud sync.
- On Mac, use ⌘N to create a task and ⌘T to open a new tab.

### Fixed

- Keep iOS embedded-subtitle exports in separate temporary folders so exports with the same name do not overwrite each other.
- Reserve the local Whisper model from the start of transcription through inference to prevent overlapping model operations.
- Fixed the Mac build script on the Bash version shipped with macOS.

---

### 改进

- 模型管理可直接下载和重试。选择翻译服务后立即应用。
- 减少字幕切分开销，将播放和处理进度更新限定在对应的校对控件。
- iCloud 同步原媒体时，将最终文件写入协调移出主线程。
- Mac 上使用 ⌘N 新建任务，⌘T 新建标签页。

### 修复

- iOS 内封字幕成品使用独立临时目录，避免同名导出互相覆盖。
- 本地转写从开始到推理结束持续独占 Whisper 模型，防止模型操作交叠。
- 修复 Mac 构建脚本在系统自带 Bash 下退出的问题。

## 1.2.2 - 2026-11-13

### Improved

- Simplified Mac and iOS task lists and media details with lighter grouped rows, concise status signals, and fewer repeated statistics.
- Moved audio-track information, subtitle counts, and processing-stage details into an on-demand media panel while keeping active progress and retry controls available.
- Redesigned iOS iCloud settings with native form sections, vertical sync statistics, and better handling of long folder names.
- Applied Mac accent tinting to the main content background while keeping cards, floating controls, and the sidebar neutral.
- Isolated progress updates within individual media rows and reused a single sync-state snapshot per list update.

### Fixed

- Restored mouse interaction with Mac task deletion and ordering controls.
- Prevented errors from one task appearing in another task's details, and kept execution errors separate from sync publication failures.
- Fixed iOS error expansion and retry controls triggering media navigation, and kept long titles stable when expanding errors.
- Kept the Mac proofreading video's black background within the video area so it no longer covers the window toolbar.

---

### 改进

- 精简 Mac 与 iOS 任务列表和媒体详情，使用轻量分组行与状态信号，移除重复统计。
- 音轨、字幕数和完整处理阶段移至按需打开的媒体详情面板，保留当前处理进度与重试操作。
- iOS iCloud 设置改用原生分组表单和纵向同步统计，改善长文件夹名称的显示。
- Mac 主题微染集中应用于主内容背景，卡片、悬浮控件和侧边栏保持中性材质。
- 将进度刷新隔离到媒体行内部，每次列表更新复用一份同步状态快照。

### 修复

- 恢复 Mac 任务删除与排序控件的鼠标点击。
- 防止其他任务的错误出现在当前任务详情中，分离执行错误与同步发布错误。
- 修复 iOS 错误展开、重试误触媒体导航，保持错误展开前后的长标题排版稳定。
- Mac 校对视频的黑色背景限定在视频区域，避免覆盖窗口工具栏。

## 1.2.1 - 2026-11-02

### Fixed

- Retry malformed or truncated translation responses once, then split a failing batch into smaller, independently validated batches. Completed batches are saved so retrying only processes unfinished subtitles.
- Fixed sandbox permission errors when exporting videos with embedded or burned-in subtitles by staging output in a system-provided replacement directory.

---

### 修复

- 翻译响应格式错误或被截断时先重试一次，再将失败批次拆小并逐批完整校验、保存；重试时复用已完成成果，仅处理未完成字幕。
- 视频导出使用系统提供的临时替换目录，修复内封软字幕与烧录硬字幕导出时的沙盒存储权限错误。

## 1.2.0 - 2026-10-26

### Added

- Mac appearance settings with live preview, supporting Light, Dark, and System modes, binary accent tinting (Glacier Azure or None), and opacity adjustment.

### Improved

- Used native macOS save panels for SRT, embedded soft subtitle, and burned-in video exports with overwrite confirmation.
- Unified task and model status signals across the task library and settings, with full VoiceOver accessibility support.
- Separated floating glass controls from content card materials on macOS, and isolated appearance tint previews to commit only on slider release.
- Unified subtitle editing sheet routes (insert, adjust timing, split, merge) and localized hover states to reduce view redraws.
- Consolidated video export file transactions across soft subtitle muxing and GPU burn-in rendering.
- Cached language picker options and stabilized task configuration form drafts.
- Limited playback progress display updates to 10 Hz and displayed the playback clock in whole seconds while retaining precise subtitle timing.
- Aligned transcription provider interfaces, and decoupled diagnostic evidence caching from task checkpoint commits.
- Scoped audio extraction checks to the selected track without blocking on unrelated video track errors.
- Refactored core documentation to consolidate architecture boundaries, product specifications, and development workflows.

### Fixed

- Stabilized timeline scrubbing and playback seeking: paused and coarse-seeked while dragging, accurately aligned and restored playback state on release, and coalesced redundant seek requests.
- Prevented transcript auto-follow from interrupting manual browsing until playback resumes or a cue is clicked.
- Rendered accurate video frames during paused seeks on macOS via synchronized sample decoding within native video bounds, and released resources upon playback resume.
- Disabled video frame analysis during macOS proofreading to reduce CPU and GPU overhead.
- Preserved complete transcript text and segment timing when word-level tokenization is incomplete or missing.
- Handled generative cloud transcription results with invalid or missing timestamps by falling back to audio chunk boundaries without discarding text.
- Ensured sheet actions and buttons remain visible and accessible across different proofreading window sizes.

---

### 新增

- Mac 外观偏好设置：支持浅色、深色与跟随系统模式，提供冰川天青二元微染与浓度调节，并支持设置页实时联动预览。

### 改进

- Mac 字幕导出（SRT 外挂、软字幕封装、硬字幕压制）改用系统原生保存面板，支持目标路径选取与文件覆盖确认。
- 统一任务库与偏好设置中的任务与模型状态指示器（信号灯体系），并完善 VoiceOver 辅助功能标签。
- 分离 Mac 悬浮玻璃控件与内容卡片材质，外观微染浓度调节改为松手后一次性提交，避免频繁触发界面重绘。
- 统一字幕结构编辑（单句插入、校时、拆分、合并）弹窗路由，将悬停状态收敛在行内，降低列表刷新开销。
- 规范视频导出文件事务，统一软字幕内封与硬字幕压制的文件覆盖检查、临时写入与原子发布逻辑。
- 缓存语言选择器选项与排序结果，稳定任务配置表单草稿状态。
- 播放进度显示最多每秒刷新 10 次，播放时间显示到秒，字幕定位与校时仍保留毫秒精度。
- 统一转写引擎接口抽象，将诊断证据缓存与核心检查点落盘解耦，缓存异常不阻断转写成果提交。
- 音频提取仅核验所选音轨解码能力，非目标轨道错误不阻断主流程。
- 重构收敛工程架构、产品需求规格与开发工作流核心文档，消除重复说明。

### 修复

- 稳定进度条拖动与定位交互：拖动期间暂停播放并进行粗定位，松手后精确对齐并恢复播放状态，合并冗余 Seek 请求。
- 手动滚动字幕列表后持续暂停自动跟随，点击字幕定位或恢复播放时重新对齐。
- Mac 暂停定位时通过同步样本解码精准补偿视频帧，画面严格限制在视频边界内，恢复播放或离页时即时释放。
- Mac 校对播放期间禁用原生视频帧分析，降低 CPU 与 GPU 功耗。
- 词级对齐失效或分词不完整时保留宏观分段起止时间戳，切片末尾空白不丢弃正文字符。
- 云端生成式转写服务返回无效或缺失时间标注时，自动回退至音频块区间承载正文，保障台词完整。
- 修复双语校对与弹窗表单在不同窗口尺寸与动态字体下的布局遮挡问题。

## 1.1.2 - 2026-10-23

### Improved

- Reduced playback control updates and subtitle search work on long videos across macOS and iOS.
- Reused burn-in previews when changing encoding or output quality, and cached localized language choices.
- Limited burn-in preview menus to 50 evenly sampled cues, including the first and last; exported videos still include every subtitle.
- Reduced Mac window compositing work by isolating surface shadows from text and controls.

### Fixed

- Preserved playback position when cancelling media relinking.
- Kept iOS export preview players and temporary files stable across view updates.
- Used subtitle IDs to distinguish preview choices with identical start times.

---

### 改进

- 减少 macOS 与 iOS 长视频播放控件刷新及字幕搜索开销。
- 切换编码或输出质量时复用烧录预览，缓存语言名称及其本地化排序结果。
- 烧录预览菜单最多保留 50 条均匀采样台词，包含首尾；成品仍包含全部字幕。
- 将 Mac 材质阴影与文字、控件分离，减少窗口合成开销。

### 修复

- 取消重新关联媒体时保留当前播放位置。
- iOS 成品预览在界面刷新时保留播放器及临时文件。
- 使用字幕 ID 区分起点时间相同的预览选项。

## 1.1.1 - 2026-10-21

### Improved

- Refined the Mac workspace with in-window task navigation, a docked player, standalone settings, and task creation and opening commands.
- Improved glass-style surfaces on macOS 15 with translucent fills, gradient highlights, and softer shadows.
- Reduced idle interface work, processing progress updates, and word timestamp alignment overhead.
- Streamlined iOS imports, playback cleanup, and temporary export ownership across previews and sharing.

### Fixed

- Restored focused subtitle search and protected editing drafts when switching pages or media.
- Recovered transcription text at chunk boundaries and kept whitespace and zero-duration words with adjacent speech.
- Improved subtitle export cancellation and output validation, and rejected paths in temporary export file names.
- Prevented opening another Mac window from interrupting active cloud processing with redundant service reloads.

---

### 改进

- 优化 Mac 工作区：窗口内切换任务、停靠播放器、独立设置窗口，以及新建和打开任务快捷命令。
- 改善 macOS 15 玻璃质感，调整半透明底色、渐变高光与柔和阴影。
- 减少界面空闲刷新、处理进度更新和词级时间戳对齐开销。
- 简化 iOS 导入流程，完善播放资源释放，以及预览和分享期间的临时导出文件管理。

### 修复

- 恢复当前媒体的字幕搜索与快捷键聚焦，切换页面或媒体时保护编辑草稿。
- 恢复转写分块边界文本，将空白词和零时长词保留在相邻语音字幕中。
- 改善字幕导出取消和输出校验，拒绝临时导出文件名中包含路径。
- 避免新开 Mac 窗口重复加载服务配置，干扰正在进行的云端处理。

## 1.1.0 - 2026-10-13

### Added

- Import SRT and VTT subtitles for associated audio or video on macOS and iOS. Adding MP4, MOV or M4V videos automatically imports an available tx3g text track.
- Import translations with time-based matching and a preview; save unmatched entries and assign them later. Imported source subtitles use the existing translation, proofreading and export workflow without speech recognition.
- Preserve overlapping subtitles in playback, proofreading and SRT output; display all simultaneous text in embedded and burned-in video exports.
- Check for Mac updates with Sparkle and signed update feeds. iOS supports version checks and IPA downloads for manual installation.
- Refreshed application icon and update settings.

### Fixed

- Resume update checks after leaving and reopening the update page.
- Keep subtitle import drafts consistent when reading fails or the task changes during preview.
- Undo subtitle imports and speech-recognition switches with their complete source and checkpoint state.
- Restore the Mac task menu's sync conflict recovery entry and keep unselected versions as separate tasks.

---

### 新增

- macOS 与 iOS 支持为关联的音视频导入 SRT、VTT 字幕；添加 MP4、MOV、M4V 视频时自动导入可用的 tx3g 文本字幕轨。
- 译文导入支持按时间匹配与结果预览；未匹配内容可保存并稍后分配。导入原文后沿用翻译、校对与导出流程，无需语音识别。
- 播放、校对与 SRT 保留重叠字幕；软字幕与硬字幕视频同时呈现重叠区的完整文本。
- Mac 接入 Sparkle 更新检查及签名更新源；iOS 支持版本检查和 IPA 下载，安装由用户自行完成。
- 更新应用图标和更新设置。

### 修复

- 离开更新页面后重新进入，可继续检查更新。
- 字幕读取失败或预览期间任务发生变化时，导入草稿保持一致。
- 撤销字幕导入或切换语音识别时，完整恢复字幕来源与检查点状态。
- 恢复 Mac 任务菜单的同步冲突恢复入口，未选版本另存为独立任务。

## 1.0.0 - 2026-10-10

### Added

macOS and iOS.

- First public release of Voxline — a high-performance native subtitle transcription, translation, and proofreading workstation for Apple platforms.
- Full on-device WhisperKit integration with Core ML hardware acceleration, supporting Tiny, Base, Small, Large v3, and Turbo models with zero network required once downloaded.
- Cloud audio transcription fallback supporting OpenAI Audio Transcriptions (`/v1/audio/transcriptions`), Google Gemini Audio Chat, and Alibaba Cloud DashScope / Qwen Audio Chat protocols.
- Dual translation engines — 100% offline Apple system translation using installed language models (no API key required) and OpenAI-compatible context-aware LLM batch translation.
- Synchronized bilingual proofreading player powered by AVPlayer with Source / Translation / Bilingual views, 0.5x–2.0x playback rates, ±5s seek, millisecond subtitle jump, and audio waveform visualization.
- Comprehensive subtitle timeline editing: cue insertion, timestamp adjustment, natural sentence split, adjacent cue merging, and global timecode offsets.
- Native subtitle export and video packaging: external SRT subtitles (Source, Translation, Bilingual), lossless tx3g soft subtitle MP4 remuxing, and GPU-accelerated hard subtitle burn-in via Core Image.
- Atomic checkpoint persistence and resilient workflow recovery; manual edits are strictly protected against late asynchronous responses.
- Multi-device continuity: portable `.voxline` task document import/export and optional synchronization via user-selected iCloud Drive shared folders.
- Native Apple design system featuring Liquid Glass materials, dark mode, VoiceOver accessibility labels, and HIG-compliant keyboard navigation.

---

### 新增

macOS 与 iOS。

- Voxline 首个正式公开发布版本——专为 Apple 平台打造的高性能原生音视频字幕转写、翻译与校对工作台。
- 全流程端侧 WhisperKit 集成与 Core ML 硬件加速，支持 Tiny、Base、Small、Large v3 与 Turbo 全系列模型，模型下载后可离线转写，音频保留在本机。
- 云端音频转写算力补充，支持 OpenAI 兼容 Audio Transcriptions（`/v1/audio/transcriptions`）、Google Gemini 音频聊天与阿里云百炼 Qwen 音频聊天协议。
- 双引擎智能翻译——Apple 本机离线翻译（语言模型下载后无需联网或 API Key）及 OpenAI 兼容具备前后上下文感知的大模型批量翻译。
- 原生 AVPlayer 沉浸式双语校对播放器，支持原文/译文/双语三种视图，0.5x ~ 2.0x 变速回放，±5s 快速跳转，毫秒级字幕定位，纯音频声波视图。
- 精细化时间轴与结构编辑：单句插入、时间戳微调、自然断句智能拆分、相邻字幕一键合并及整轨全局时间轴平移。
- 全能字幕与视频导出：原文/译文/双语三种 SRT 外挂文件，无损 tx3g MP4 软字幕内封封装，以及 Core Image GPU 硬件加速的视频硬字幕压制。
- 原子检查点与断点续做机制，持久化落地转写分段与翻译批次，严格防止迟到响应覆盖人工校对。
- 跨设备协同与存储：支持 `.voxline` 任务文档跨端导入导出，以及用户授权的 iCloud Drive 共享文件夹无损同步。
- Apple 原生设计质感：适配系统 Liquid Glass 流体玻璃材质、深色模式、完整 VoiceOver 辅助功能标签与 HIG 快捷键交互。
