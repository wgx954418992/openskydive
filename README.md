<div align="center">
  <img src="docs/icon.png" width="92" height="92" alt="OpenSkydive">
  <h1>OpenSkydive</h1>
  <p><strong>边听、边说、边操作 Mac 的开源全双工语音助手</strong></p>
  <p>Full-duplex voice and desktop control for macOS</p>
  <p>简体中文 · <a href="README.en.md">English</a></p>
</div>

[![macOS](https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml/badge.svg)](https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml)
[![License MIT](https://img.shields.io/badge/License-MIT-167D78)](LICENSE)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-2463A6)](Resources/Info.plist)

## 从 OpenAI 官方 Skydive 说起

[Skydive](https://openai.com/index/meet-skydive/) 是 OpenAI 在 ChatGPT 桌面端推出的电脑操作功能。你可以用语音或文字告诉它要做什么，授权它查看屏幕、点击和输入。它开始操作后，你仍能补充要求、纠正方向，或者随时叫停。想直接体验官方版本，请看 [Mac 和 Windows 使用指南](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows)。

**OpenSkydive** 是受这一交互方式启发的独立开源项目，与 OpenAI 无隶属关系。它用公开的 [GPT-Live API](https://developers.openai.com/api/docs/guides/live) 和本机桌面驱动，在 macOS 上实现全双工语音、实时画面共享和按次授权的电脑操作。使用自己的 OpenAI API Key 即可运行，无需安装 ChatGPT 或登录码友邦。

> **推荐 [码友邦 AI](https://ai.mayoubang.cn/?lang=zh-CN)** · 如果你还需要在手机和电脑上切换多种模型、阅读 PDF、处理图片或制作 PPT，可以试试码友邦 AI。官网提供 macOS、Windows、iOS 和 Android 客户端。

## 全双工如何工作

在「文本编辑」里打开一份空白文稿，授权后说「帮我列三条露营清单」。当助手一边回答一边输入时，你可以接着说「我们不在外面过夜，把帐篷换成野餐垫」。**全双工**指助手在说话时仍能听见你。桌面操作由另一个模型处理，因此也能在通话中继续执行。

```mermaid
flowchart LR
    Mac["Mac · 麦克风与扬声器"] <-->|WebRTC 双向语音| Live["GPT-Live 1.2"]
    View["主显示器或摄像头"] -->|H.264 视频| Live
    Live <-->|任务与结果| Agent["Responses 委托模型"]
    Agent -->|授权后的 desktop_control| Driver["本机驱动 · Rust + Objective-C"]
    Driver -->|动作结果与最新画面| Agent
```

1. **通话持续进行。** [WebRTC](https://developers.openai.com/api/docs/guides/voice-webrtc?api=live) 在同一条连接上传送双向语音和可选的单路视频。麦克风可独立静音，屏幕与摄像头可在通话中切换。应用不采集系统声音。
2. **操作需要单独授权。** 共享主显示器后，点击「允许操控主显示器」并确认，客户端才通过旁路 WebSocket 注册 `desktop_control` 工具。[Responses 委托模型](https://developers.openai.com/api/docs/guides/live-delegation)根据画面提出操作，语音字幕不会直接触发键鼠。
3. **执行后核对画面。** 驱动先检查整批参数和目标，按顺序点击、拖动、滚动或输入，并过滤重复调用。每批结束后，客户端把带独立指针的最新画面发回模型，供它核对结果。

> [!IMPORTANT]
> **按 Esc 或点击「立即停止操控」可撤销授权。** 插话、移动鼠标或打字不会自动暂停正在执行的操作。停止共享、断线或挂断也会撤销授权。模型可能误点，授权前请关闭敏感内容，登录、支付和发送信息等步骤请亲自完成。

## 在 Mac 上运行

需要 macOS 14 或更新版本、Xcode 命令行工具（含 Swift 和 macOS SDK）以及稳定版 Rust 和 Cargo。构建和离线测试无需 API Key。

```sh
git clone https://github.com/wgx954418992/openskydive.git
cd openskydive
./build.sh
open target/OpenSkydive.app
```

构建脚本优先使用本机 SwiftPM 缓存，缺失时下载 [WebRTC M150](https://github.com/stasel/WebRTC/releases/tag/150.0.0) 并校验 SHA-256。`target/` 中的应用和当前架构的 ZIP 使用本地临时签名，未经 Apple 公证。

### 第一次通话

1. 应用默认预览整个主显示器，可能请求屏幕录制权限。接通前预览仅在本机显示。第一次建议先选「仅语音」，再输入自己的 OpenAI API Key。
2. 默认语音模型是 `gpt-live-1.2`，委托模型是 `gpt-6.3-astra`。确认项目有模型权限，点击「开始通话」并允许麦克风访问。通话期间可以切换委托模型和推理级别。语音和委托用量按 [OpenAI API 价格](https://developers.openai.com/api/docs/pricing#live-session-duration)计费。
3. 试着在助手回答时补充一句要求。需要它看画面时，选择「共享主显示器」或「摄像头」。只有共享主显示器时才能授权操控，首次可能需要在系统设置里允许「辅助功能」和「输入监控」，再重启应用。

**数据去向**　通话音视频和操控回执直连 OpenAI。密钥仅保留在应用进程中，偏好设置只记住已成功使用的模型编号。应用不把录音、视频或工具截图写入文件。运行日志在内存中保留最近 200 条，不记录密钥、转写正文或输入内容。

## 开发与验证

```sh
./Tests/run.sh                 # Rust 工作区测试和本机 WebRTC 回环
cargo test --workspace --locked  # 只运行 Rust 测试
```

回环测试在本机连接两个 WebRTC 端点，检查 H.264 解码、指针位置、画面切换、字幕排序和操控取消。可选的 `./Tests/run.sh --window` 需要有辅助功能、输入监控及录屏权限的终端，只向测试专用窗口发送事件。

| 想了解的部分 | 源码入口 |
| --- | --- |
| 建立通话、处理字幕和切换模型 | [LiveProtocol.swift](Sources/LiveProtocol.swift) · [Session.swift](Sources/Session.swift) |
| 双向音频、视频采集与独立指针 | [Peer.swift](Sources/Peer.swift) · [Video.swift](Sources/Video.swift) · [PointerOverlay.swift](Sources/PointerOverlay.swift) |
| 授权、工具注册、动作排序与回执 | [Control.swift](Sources/Control.swift) · [DesktopTool.swift](Sources/DesktopTool.swift) |
| 原生桥接、输入驱动与指针实验室 | [native](native/src/lib.rs) · [desktop-control](native/desktop-control/README.md) |

欢迎用中文或英文[提交问题](https://github.com/wgx954418992/openskydive/issues)或[参与贡献](CONTRIBUTING.md)。公开日志前请移除个人信息。更多细节见[使用与实现说明](docs/guide.zh-CN.md)。

项目源码采用 [MIT 许可](LICENSE)。WebRTC 和其他第三方依赖保留各自的许可。
