# EchoScribe 听记 · Qwen3-ASR 版

在 [AudioCap](https://github.com/insidegui/AudioCap)（macOS 进程音频捕获）基础上，接入自建
**Qwen3-ASR** 服务，支持**实时转录**与**离线转录**两种模式。原始 `live-transcript/AudioCap`
保持不动，这是一份独立工程（用 XcodeGen 生成）。工程内部的 target 名、Bundle ID、数据目录
仍沿用 `AudioCap`，只是应用显示名换成了「EchoScribe 听记」，避免影响现有签名与已保存的会话数据。

## 生成 & 构建

```bash
cd /Users/xvan/agent-home/AudioCap
xcodegen generate          # 由 project.yml 生成 AudioCap.xcodeproj（新增/删除 .swift 后重跑）
open AudioCap.xcodeproj     # Xcode 里 Run
# 或命令行编译校验：
xcodebuild -project AudioCap.xcodeproj -scheme AudioCap -configuration Debug \
  -destination 'platform=macOS' build
```

> 需要 `brew install xcodegen`。工程沿用原 `Config/Main.xcconfig`(含权限所需的
> `-D ENABLE_TCC_SPI`)、entitlements、签名 team。

## 使用流程

1. 首次运行授予「录制其他 App 音频」权限。
2. **启动后先选模式**：实时转录 / 离线转录。右上齿轮或选择页的「服务器设置」配置地址。
3. 选择要捕获的进程 → Start / Stop。
   - **实时**：边播边出字幕，可开「悬浮字幕」。
   - **离线**：Stop 后自动上传整段音频并显示转写结果。
4. 「切换模式」可返回重选。

## 两个模式 ↔ 两套 Qwen3-ASR 部署

| 模式 | 客户端 | 协议 | 对应 docker（`qwen3-asr/`） | 默认地址 |
|---|---|---|---|---|
| 实时 | `QwenStreamingClient` | `POST /api/start`·`/api/chunk`·`/api/finish`（16k/mono/float32 裸流，攒 500ms 上传） | `docker-compose.streaming.yml` | `http://127.0.0.1:8000` |
| 离线 | `QwenOfflineClient` | `POST /v1/audio/transcriptions`（multipart，16-bit WAV） | `docker-compose.yml` | `http://127.0.0.1:8000` |

两个地址**各自独立配置**（存 UserDefaults），因为流式与离线是两套不能同时跑的部署，
可能在不同主机/端口。局域网直连示例：`http://192.168.31.91:8000`。

## 关键实现

- `ASRConfig` — 服务器地址/模型名/APIKey/语言，持久化 + 派生 URL。
- `AudioSink` 协议 — 解耦录制与消费端；`ProcessTapRecorder` 按 `wantsFloat32` 决定重采样为
  float32(实时) 还是 int16(离线)，逐缓冲喂给当前 sink。
- `AudioResampler` — `AVAudioConverter` 把源格式降到 16kHz 单声道，支持 int16 / float32 输出。
- `QwenStreamingClient` — 串行 `OperationQueue` 保证 start→chunk…→finish 顺序，累积 500ms 成块上传。
- `QwenOfflineClient` — 录音期间累积 int16，Stop 时 `WAVWriter` 封 WAV 后 multipart 上传。
- UI：`ModeSelectionView`(启动选择) → `MainView` → `ProcessSelectionView`(采集) +
  `TranscriptView`(实时) / `OfflineTranscriptView`(离线) + `SettingsView`(设置 sheet)。

## 网络权限说明

- entitlements 已含 `com.apple.security.network.client`。
- `Info.plist` 加了 `NSAppTransportSecurity → NSAllowsArbitraryLoads`(允许连自建服务的明文
  HTTP) 与 `NSLocalNetworkUsageDescription`。首次连局域网 IP，macOS 15+ 可能弹「本地网络」授权。
