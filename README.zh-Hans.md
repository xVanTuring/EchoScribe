# EchoScribe · 听记

**[English](README.md) · [简体中文](README.zh-Hans.md)**

一个 macOS app：用 Core Audio 进程音频捕获（process tap，macOS 14.4+）抓取**单个进程的音频**，交给自建的 **[Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR)** 服务转写——也可以完全在本机用进程内的 **MLX/Metal** 引擎跑。支持**实时**与**离线**两种转写模式。

> EchoScribe 是 [insidegui/AudioCap](https://github.com/insidegui/AudioCap)（macOS 进程音频捕获）的一个 fork。保留了 AudioCap 的录制内核，新增 Qwen3-ASR 客户端、转写/会话 UI 以及本地原生引擎。工程内部的 target 名、Bundle ID、数据目录仍沿用 `AudioCap`（只有显示名换成「EchoScribe / 听记」），以免影响现有签名和已保存的会话数据。

## 功能

- **按进程捕获**——捕获任意单个运行中 App 的音频，或整个系统输出。
- **实时模式**——边播边出字幕，可开「悬浮字幕」浮层。
- **离线模式**——把整段录音（或拖入的音/视频文件）整体转写，精度更高、带句子级时间戳；对断线有韧性（可续传上传、重连轮询）。
- **本地原生引擎（Apple Silicon）**——用 [speech-swift](https://github.com/soniqo/speech-swift) + MLX/Metal 在进程内直接跑 Qwen3-ASR，无需任何后端。
- **历史与导出**——浏览已保存会话；导出 SRT / VTT / 纯文本；把实时录制的 take 再走一遍离线路径拿到精确时间戳。
- 完整的 **简体中文 / English** 本地化。

## 环境要求

- **macOS 15.0+**（本地原生引擎的 SwiftPM 平台底线；捕获本身需 14.4+）。
- **Xcode 16+** 与 [`xcodegen`](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）。
- 本地原生引擎：**Apple Silicon** + Metal Toolchain（`xcodebuild -downloadComponent MetalToolchain`），推荐 **≥ 24 GB 内存**。
- 远程模式：一个可达的自建 Qwen3-ASR 服务。

## 生成 & 构建

工程由 `project.yml` 经 XcodeGen 生成，`.xcodeproj` 不手改。

```bash
xcodegen generate          # 增删 .swift 文件后重新生成工程
open AudioCap.xcodeproj     # 在 Xcode 里 Run

# 命令行编译校验（MLX 带 SwiftPM 插件，且只支持 arm64）：
xcodebuild -project AudioCap.xcodeproj -scheme AudioCap -configuration Debug \
  -destination 'platform=macOS' -skipPackagePluginValidation EXCLUDED_ARCHS=x86_64 build
```

> 拉取后首次构建：先装一次 Metal Toolchain（`xcodebuild -downloadComponent MetalToolchain`，约 688 MB）——MLX 要从源码编译 Metal shader。Xcode GUI 里对 `CudaBuild` 插件点一次 **Trust & Enable**。

签名 / 公证的发布打包见 `scripts/package.sh`。

## 两个模式 ↔ Qwen3-ASR

`ASRConfig` 为**每个模式各存一个 base URL**（持久化在 `UserDefaults`）；两者可以指向同一个组合服务，也可以指向不同主机。所有后端 HTTP/格式细节都藏在 `OfflineASRBackend` / `StreamingASRBackend` 协议后（`Transcript/ASRBackend.swift`），实现是 `QwenASRBackend`——API 变了只需再写一个 conformer，不用动调用方。

| 模式 | 端点 | 时间戳 |
|---|---|---|
| **实时** | `POST /v1/stream/start` · `/chunk` · `/finish`，16 kHz / 单声道 / float32 裸流，攒成 ~500 ms 的块 | 服务端不返回 → app 按流式音频位置估一条**草稿时间轴** |
| **离线** | `POST /v1/audio/transcriptions/async`（multipart 16-bit WAV）→ `task_id`，再轮询 `GET /v1/tasks/{id}`（~1 s）拿分块进度与结果 | 真实的**词级 + 句子级**时间戳 |

实时会话会立刻持久化它的草稿时间轴，但同时也存下 WAV——所以历史里提供 **「离线高精度重转」**：重跑离线端点，用精确时间戳覆盖草稿。

## 本地原生引擎（无需后端 · Apple Silicon）

除了连远程服务，Qwen3-ASR 还能**在进程内**（MLX/Metal）完全离线地跑。实时/离线都支持——在设置里切「引擎」即可。

> **内存推荐 24 GB 以上。** ASR 模型（4bit）+ 对齐模型（fp16）同时常驻，加上推理工作集，实测 **18 GB 会吃紧 / 可能 OOM；48 GB 流畅**。远程模式不受此限。

自行把模型下到两个文件夹（从 ModelScope，HF 被墙时好用）：

```bash
pip install modelscope
modelscope download --model aufklarer/Qwen3-ASR-0.6B-MLX-4bit \
  --local_dir ~/models/Qwen3-ASR-0.6B-MLX-4bit
modelscope download --model aufklarer/Qwen3-ForcedAligner-0.6B-4bit \
  --local_dir ~/models/Qwen3-ForcedAligner-0.6B-4bit
```

每个文件夹里应是**平铺**的 `config.json` + `*.safetensors` + tokenizer 文件（合计约 1.7 GB）。然后 **设置 → 引擎 → 本地模型**，分别选这两个目录（模型 ID 保持默认即可，仅用于识别 0.6B/量化位宽，**不联网**）。首次转写会加载 ~1.7 GB 权重进内存（一次性开销）。

> 本地引擎务必用 **Release** 构建——Debug 下 MLX 慢一个数量级、也更吃内存。

## 关键实现

- **`ProcessTap/`**——封装 Core Audio process-tap SPI，把目标进程的音频接进一个私有聚合设备；`ProcessTapRecorder` 把 take 按原始质量（AAC）落盘，同时并行重采样成 **16 kHz 单声道** 供 ASR。
- **`Transcript/ASRBackend.swift`**——`QwenASRBackend`：离线任务异步提交 + 轮询，对断线有韧性（可续传的上传进度、持久化 `task_id` 以便重启后续跑、轮询临时失败退避重试）。
- **`Transcript/SessionDatabase.swift`**——两层存储（GRDB/SQLite 为主 + 每个会话 `session.json` 备份镜像）；列表只读轻量元数据、瞬间出现，打开会话时才懒加载它的分段。
- **UI**——`RootView`（权限门）→ `MainView` → `ModeSelectionView` → `ProcessSelectionView` → `TranscriptView`（实时）+ `SessionDetailView`（逐 take 状态、跨 take 播放器、导出）。

## 权限与 entitlements

- 沙盒 app；entitlements 授予 `audio-input`、`network.client`、用户选择文件读写。
- `NSAppTransportSecurity` 允许明文 HTTP，因为 Qwen3-ASR 后端通常自建在局域网 IP、无 TLS。首次连新的局域网 IP，macOS 15+ 可能弹「本地网络」授权。
- 进程 tap 依赖私有 TCC SPI 开关（`Config/Main.xcconfig` 里的 `-D ENABLE_TCC_SPI`）；去掉它捕获功能就整个失效。

## 致谢

- 上游：**[insidegui/AudioCap](https://github.com/insidegui/AudioCap)**——进程音频捕获内核。
- 语音：**[Qwen3-ASR](https://github.com/QwenLM/Qwen3-ASR)**；本地引擎另用 **[speech-swift](https://github.com/soniqo/speech-swift)** + [MLX Swift](https://github.com/ml-explore/mlx-swift)。

## 许可协议

**BSD 2-Clause**——见 [`LICENSE`](LICENSE)。沿用自上游 AudioCap，保留原始版权（© 2024 Guilherme Rambo）并加上本 fork 的版权。
