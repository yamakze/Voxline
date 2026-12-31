# TinyASR 构建与模型说明

Voxline 从固定版本的上游源码编译 TinyASR 的 Rust C API 静态库，不依赖预编译第三方二进制，也不随安装包分发模型权重。

## 源码构建

- 上游仓库：[dkaraush/tinyasr](https://github.com/dkaraush/tinyasr)（Apache-2.0，许可全文见 [TinyASR-LICENSE.txt](../Licenses/TinyASR-LICENSE.txt)）
- 构建脚本：[Scripts/build-tinyasr.sh](../Scripts/build-tinyasr.sh)
- 产物路径：`.build/tinyasr/CTinyASR.xcframework`（包含 macOS Universal `arm64`/`x86_64`、iOS 真机 `arm64` 与 iOS 模拟器 `arm64`/`x86_64`）

本地首次构建需要安装 [rustup](https://rustup.rs/)。执行任意 `make build`、`make test`、`make ios` 或 `make release` 前，`Makefile` 会自动运行 `Scripts/build-tinyasr.sh`，按脚本中固定的 Rust 版本、上游 commit 与脚本校验和生成并缓存 `CTinyASR.xcframework`。上游库不依赖外部 Cargo crate，编译全程使用 `--offline`。

```bash
# 仅构建或刷新 TinyASR 静态库
make tinyasr
```

## 模型语言包与校验

- 模型仓库：[TelegramMessenger/TinyASR](https://huggingface.co/TelegramMessenger/TinyASR)（Apache-2.0）
- 固定版本与校验清单：[TinyASRPack.swift](../Sources/Voxline/TinyASR/TinyASRPack.swift)
- 本地存储位置：`Application Support/Voxline/Models/TinyASR/`

用户在任务配置或模型管理中手动触发下载后，Voxline 按需从固定 commit 下载共享的 `silero_vad.onnx.gz` 与对应语言包 `.tzf.gz`，先校验精确字节数与 SHA-256 摘要，再流式解压并原子落盘。删除最后一个语言包时自动清理共享 VAD 文件。
