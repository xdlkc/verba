# Verba（言辞）

[English](./README.md) | 简体中文

**Verba** 是一款面向 macOS 的本地优先实时双语字幕、结构化会议纪要、音近检索与 Obsidian 同步工具。

- **本地设备端音频采集与语音识别**：使用 macOS CoreAudio Process Tap（`CATapDescription`）直接捕获系统播放声与可选现场麦克风（无需录屏权限），通过 Apple 设备端语音识别（macOS 26+ 使用 `SpeechAnalyzer` / `SpeechTranscriber`，macOS 14.4+ 回退 `SFSpeechRecognizer`）将语音转为文字。**原始音频绝不离开你的 Mac。**
- **Rust 后端核心（`verba-engine`）**：负责双语翻译调度、汉字拼音音近/同音纠错引擎、渐进式结构化会议纪要与鱼骨图生成、全文+音近检索、Markdown/SRT/Obsidian 同步导出，以及本地 Axum HTTP + SSE 服务（`127.0.0.1:4391`）。
- **本地 Loom AI 网关**：所有翻译、语境词表纠偏和会议纪要整理均通过本机 [Loom](https://github.com/xdlkc/loom) 网关（`http://127.0.0.1:4319/v1` + `hub.key` 鉴权）完成，并按优先级并发调度（实时字幕翻译优先于纪要整理、纪要整理优先于批量文件导入）。

## 核心功能

1. **实时字幕与说话人区分**
   - 自动模式在本机用普通话、英语两个识别器同时试听开场语音，比对转写后选用更可信的结果。静音八秒后再次开口，或转写明显不通顺时，会重新比对。其他语言可手动指定。
   - 系统根据音高、消除音量影响后的频带特征和立体声声像，在每场会话中区分最多八位远端说话人。可选的现场麦克风将你的发言标为“我”，并抑制播放回声。聆听时也可以切换麦克风或输出设备。
   - 浮层同时展示说话人、当前原文及对应译文，原文与译文各预留两行，左对齐显示。可直接拖动、缩放，在工具栏开启鼠标穿透，按 `⌃⌥S` 解锁。未锁定时，此快捷键切换浮层显隐；也可按 `⌃⌥L` 直接切换穿透。
   - 仅将文本发送给本机 Loom 网关，地址使用回环 IP 或 `localhost`。定稿翻译最多参考前四条带说话人标签的双语字幕，临时翻译参考前两条。即使关闭自动纠错，Loom 仍会结合主题、摘要、术语表和个人词表来衔接术语与代词。
2. **结构化实时会议纪要与鱼骨图**：
   - 自动提炼会议标题、核心摘要、时间轴议题、因果/权衡鱼骨图、结论、带负责人的可点击时间戳待办，以及中英对照术语表；
   - 防截屏浮动笔记窗口（默认 `sharingType = .none`）提供窄栏、卡片和双栏三种自适应布局；
   - 支持音近错字实时确认条，将纠偏结果持续写入本地专有词表。
3. **会议归档、音近搜索与播放同步**：
   - 支持搜索会议标题、原句、译文、纪要要点、结论、待办负责人和术语。中文同音匹配按完整音节判断，结果标记为「音近」。
   - 内置录音回放进度条（`system.m4a`）与倍速切换（`1.0x`、`1.25x`、`1.5x`、`2.0x`），点击时间戳或搜索结果可定位文字并跳转录音；
   - 点击任一说话人标签，可单独调整本句归属，也可为该说话人在整场会话中命名，旧记录同样支持。纪要可根据明确的自我介绍或称呼补全尚未命名的说话人。上翻时暂停自动跟随，点击“回到最新字幕”即可恢复。
4. **本地音视频导入与 Obsidian 自动同步**：
   - 支持导入 `.m4a`、`.mp3`、`.wav`、`.mp4`、`.mov` 等 AVFoundation 支持的音视频文件，在停顿处分段，连续讲话时选取低能量处分段；每段保留原始媒体时间戳和声学说话人编号，设备端转写后交由 Loom 翻译并生成纪要。
   - 自动发现本机 Obsidian Vault，支持导出带有 YAML frontmatter 的 Markdown 或 `.srt` 双语字幕并同步到指定文件夹。
   - 如果你在 Obsidian 中编辑了导出的笔记，Verba 会保留该文件。下次会议内容变化时，Verba 会另存新版本，同名时给文件名加编号。首次同步旧索引时，无法确认来源的差异也会保留。

## 架构目录

```text
verba/
├── Cargo.toml                  # Rust 核心服务与 CLI（verba-engine，Apache-2.0）
├── VERSION                     # 应用版本号（0.1.0）
├── src/
│   ├── main.rs                 # CLI：serve / status / search / export / notes
│   ├── server.rs               # Axum HTTP + SSE 本地服务（127.0.0.1:4391）
│   ├── loom.rs                 # Loom OpenAI 网关客户端、hub.key 读取与优先级队列
│   ├── translator.rs           # 实时/单句/导入双语翻译 + 语境词表纠错 Prompt
│   ├── notes.rs                # 增量/分段长会结构化纪要与鱼骨图生成
│   ├── correction.rs           # 中文拼音同音判定、英文拼写距离、用户手动修正反推
│   ├── heard.rs                # 流式识别清洗、句子断句与连缀合并
│   ├── search.rs               # 会议纪要 + 中文音近检索
│   ├── export.rs               # Markdown（YAML frontmatter）/ SRT / Obsidian 文件夹同步导出
│   ├── store.rs                # 本地 ~/Library/Application Support/Verba 会话存储
│   └── config.rs               # 设置、专有词表、Obsidian Vault 自动发现
├── macos/
│   ├── Package.swift           # SwiftPM 原生 macOS 应用（macOS 14.4+）
│   ├── Resources/Info.plist    # 应用信息与音频/语音识别权限说明
│   ├── Sources/
│   │   ├── Verba/              # CoreAudio Tap、声纹聚类、设备端 ASR、导入与 AppKit/SwiftUI 界面
│   │   └── VerbaIcon/          # 程序化生成应用图标
│   └── Tests/VerbaTests/       # 设备端声纹区分、静音分段、回声门控与识别管线测试
└── scripts/
    ├── build.sh                # 编译 Rust + Swift 并打包签名为 build/Verba.app
    ├── swiftpm.sh              # 独立 CommandLineTools / Xcode SwiftPM 工具链适配脚本
    └── test.sh                 # 运行 Rust 和 Swift 测试、Clippy 检查与 Swift 编译验证
```

## 环境要求

- macOS 14.4 及以上版本（`LSMinimumSystemVersion = 14.4`）
- Xcode Command Line Tools / Swift 6 工具链与 Rust（`1.89+`）
- 本机运行中的 [Loom](https://github.com/xdlkc/loom) 网关（默认监听 `http://127.0.0.1:4319`，密钥位于 `~/Library/Application Support/ModelHub/.local/hub.key`，可通过 `MODEL_HUB_DATA_DIR` 覆盖）

## 构建与运行

```bash
# 运行 Rust 和 Swift 测试、Clippy 静态检查与 Swift 编译验证
./scripts/test.sh

# 编译打包 build/Verba.app（自动内嵌 release 版 verba-engine；加 --dev 使用 debug 版 Swift）
./scripts/build.sh

# 打开应用
open build/Verba.app
```

也可以直接使用 `verba-engine` CLI 排查状态、检索、导出或重新生成会议纪要（可用 `--data-dir` 或 `VERBA_DATA_DIR` 覆盖默认数据目录 `~/Library/Application Support/Verba`）：

```bash
cargo run --bin verba-engine -- serve --port 4391
cargo run --bin verba-engine -- status --json
cargo run --bin verba-engine -- search "音近关键词"
cargo run --bin verba-engine -- export <session-id> --format markdown
cargo run --bin verba-engine -- export <session-id> --format srt
cargo run --bin verba-engine -- notes <session-id> --fresh
```

## 开源许可

依据 [`Cargo.toml`](./Cargo.toml) 声明，本项目采用 **Apache-2.0** 许可证。
