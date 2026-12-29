# iPhone 界面调试

需要 Xcode 和可用的 iPhone 17e 模拟器。验证环境为 iOS 26.3。运行 `Scripts/compile_and_run_ios.sh --list` 查看设备。如需指定设备，在同一轮命令中使用相同的 `SIMULATOR_UDID`。

## 一轮修改

```sh
make ios-ui SCENE=proofreading
# 等待页面稳定，需要时手动滚动、展开或打开键盘
make ios-shot SCENE=proofreading SHOT=before
# 修改代码后重新构建，恢复相同位置
make ios-ui SCENE=proofreading
make ios-shot SCENE=proofreading SHOT=after
open .build/ios/ui/gallery/index.html
```

`ios-shot` 截取模拟器当前画面，SCENE 用于命名。每个场景只保留 before 和 after 两张图，同名覆盖。截图前确认前台是要记录的页面。

只切换场景或显示选项时可以跳过编译。

```sh
make ios-scene SCENE=settings.storage
make ios-scene SCENE=settings.appearance UI_THEME=dark UI_LANGUAGE=en UI_SIZE=large
make ios-ui-test
```

| SCENE | 页面 |
| --- | --- |
| empty | 空任务列表 |
| tasks（默认） | 已完成、草稿、失败和长标题 |
| detail | Field Notes 任务详情 |
| proofreading | 1 秒本地样片和 16 条双语字幕，适合检查排版与编辑 |
| settings | 设置 |
| settings.appearance | 外观与字幕预览 |
| settings.resolvers | 媒体解析器，含内置解析器的开关、配置和详情 |
| settings.storage | 存储管理，含 25 个孤立媒体文件和 25 份处理缓存 |

`UI_THEME=light|dark`、`UI_LANGUAGE=zh-Hans|en`、`UI_SIZE=large`（动态字体 XXXL）仅影响本次启动，省略时跟随系统。UI 测试使用 XCUITest 检查任务和设置导航、链接导入选项及脚本导入错误提示，结果覆盖写入 `.build/ios/ui/Test.xcresult`。

## 隔离和清理

- `ios-ui` 和 `ios-scene` 每次都会卸载并重装模拟器预览应用 `dev.voxline.ios.preview`。其中的修改随之清空。样例来自仓库的 multi-audio.mov，启动时不需要凭据或云端请求。请勿在预览应用内保存凭据或连接真实同步目录。
- `ios-ui-test` 每次重装专用应用 `dev.voxline.ios.uitest` 和专用测试运行器，从空任务列表开始，不清除预览数据或普通 Xcode 测试运行器。
- 预览、UI 测试和常规构建共用模拟器 DerivedData。执行过 `make ios-ui-test`、`make ios` 或 `make ios-run` 后，用 `make ios-ui` 重新构建预览。普通应用仍使用原来的标识和数据。
- **结束后运行 `make ios-ui-clean`**。它会卸载所选模拟器上的预览应用、专用测试应用和专用测试运行器，删除图库、测试结果、模拟器构建产物、索引和编译缓存。保留 Swift 包依赖、构建日志、真机构建产物、macOS 产物和 dist。模拟器关机时会临时启动再关机。需要留档的截图请先复制到其他目录。
- `make clean` 包含本地图库和测试结果，也会清理 macOS 和真机构建产物。它不操作模拟器内的应用。两个清理命令都不会抹掉模拟器、删除系统运行时或操作实体 iPhone。
