<h1 align="center"><img src="docs/icon.png" width="48" height="48" alt=""> OpenSkydive</h1>
<p align="center">
  <strong>开源全双工语音与桌面控制方案 · Windows 和 macOS 原生输入驱动</strong>
</p>
<p align="center">
  简体中文 · <a href="README.en.md">English</a>
</p>
<p align="center">
  <a href="https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml"><img src="https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml/badge.svg" alt="Windows and macOS CI"></a>
  <a href="native/desktop-control/src/windows.rs"><img src="https://img.shields.io/badge/Windows-Win32-0078D4" alt="Windows Win32"></a>
  <a href="native/desktop-control/src/macos.rs"><img src="https://img.shields.io/badge/macOS-14%2B-414657" alt="macOS 14+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-167D78" alt="MIT License"></a>
</p>

[![特别推荐 · 码友邦 AI · 点击访问官网](docs/mayoubang.svg)](https://ai.mayoubang.cn/?lang=zh-CN)

> **⭐ 推荐 [码友邦 AI](https://ai.mayoubang.cn/?lang=zh-CN)** · 如果你还需要在手机和电脑上切换多种模型、阅读 PDF、处理图片或制作 PPT，可以试试码友邦 AI。官网提供 **macOS、Windows、iOS 和 Android** 客户端。

## 从 OpenAI 官方 Skydive 到 OpenSkydive

[OpenAI 官方 Skydive](https://openai.com/index/meet-skydive/) 让你在 ChatGPT 桌面端用语音或文字指挥电脑。它开始点击、输入后，你仍然可以补充要求、改变方向或停止任务。官方产品的使用方法见 [Mac 和 Windows 指南](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows)。

**OpenSkydive** 是受这一交互方式启发的独立开源实现，与 OpenAI 无隶属关系。**助手一边说话、一边操作电脑时，怎样还能听见你的新要求？** OpenSkydive 用 GPT-Live 处理全双工语音，用 Responses 模型规划操作，再由本机 Rust 驱动检查和执行。

## 技术栈

| 层次 | 技术与实现 | 源码 |
| --- | --- | --- |
| 语音与推理 | [GPT-Live 1.2](https://developers.openai.com/api/docs/models/gpt-live-1.2) 同时听和说。[Responses 委托](https://developers.openai.com/api/docs/guides/live-delegation)默认使用 `gpt-6.3-astra`，通话中可切换委托模型及推理级别。 | [LiveProtocol.swift](Sources/LiveProtocol.swift) |
| 音视频 | [WebRTC M150](https://github.com/stasel/WebRTC/releases/tag/150.0.0) 在同一连接上传输双向音频、单路 H.264 视频和数据通道事件。切换画面时替换视频轨，保留语音连接。 | [Peer.swift](Sources/Peer.swift) · [Video.swift](Sources/Video.swift) |
| 工具调用 | 旁路 WebSocket 处理授权更新和 `desktop_control` 函数调用。Swift 校验调用状态，按编号去重，按输出顺序排队。 | [Control.swift](Sources/Control.swift) · [DesktopTool.swift](Sources/DesktopTool.swift) |
| 共享控制器 | Rust 的 `Controller<D: Driver>` 统一处理坐标映射、轨迹、按键释放和取消。`unicode-segmentation` 按字素簇拆分文本。 | [控制器](native/desktop-control/src/lib.rs) · [轨迹](native/desktop-control/src/motion.rs) |
| Windows | `windows-sys` 调用 Win32 `SendInput`，按显示器处理 DPI，检查前台窗口、PID、焦点控件和用户输入，使用系统光标。 | [windows.rs](native/desktop-control/src/windows.rs) |
| macOS | SwiftUI 管理通话，ScreenCaptureKit 采集画面。Swift 通过 C 接口调用 Rust 静态库，Objective-C、CoreGraphics 和 AppKit 负责事件投递及独立指针。 | [SwiftUI](Sources/OpenSkydive.swift) · [桥接](native/src/lib.rs) · [驱动](native/desktop-control/macos/Driver.m) |

## 全双工与桌面操作如何并行

例如，你让助手在空白文稿里列露营清单。它边回答边输入时，你可以接着说「改成一日游，帐篷换成野餐垫」。全双工让助手在播放回复时继续接收麦克风音频。桌面动作走单独的执行队列，通话无需等待这批输入结束。

```mermaid
sequenceDiagram
    participant App as 客户端
    participant Live as GPT-Live
    participant Agent as Responses
    participant Driver as Rust 驱动
    App->>Live: POST /v1/live/sessions 交换 SDP
    Live-->>App: session.started
    par 持续通话
        App->>Live: 麦克风音频与可选 H.264 视频
        Live-->>App: 语音回复与字幕事件
    and 用户单独授权操控后
        App->>Live: session.update 注册 desktop_control
        Live-->>App: session.updated 确认
        Live->>Agent: 委托桌面任务
        Agent-->>App: 通过旁路返回已完成的函数调用
        App->>Driver: 校验并依次执行动作
        Driver-->>App: 投递状态与指针位置
        App->>Agent: 工具结果与最新画面
    end
```

### 一次工具调用如何落到桌面

`desktop_control` 只接受结构化动作。下面是一个示例参数，坐标相对于当前视频帧左上角。实际坐标应由模型根据当前画面确定。

```json
{
  "actions": [
    { "type": "click", "x": 320, "y": 180, "button": "left" },
    { "type": "type", "text": "OpenSkydive" }
  ]
}
```

1. **确认调用。** 客户端等待匹配的 `session.updated` 才开启操控。只处理成功完成的响应，按 `call_id` 去重，再按 `output_index` 排序。字幕不会触发键鼠。
2. **校验与执行。** 每批最多 64 个动作。驱动先检查整批参数，再逐步核对窗口、落点和画面时效。中断时释放已按下的按键和鼠标按钮，已执行部分不会自动重放。
3. **核对结果。** macOS 客户端从共享视频流取最新帧，叠加独立指针，编码为 JPEG，随 `function_call_output` 发回模型。驱动报告事件投递状态，模型通过新画面检查界面是否真的发生了变化。

## 构建与测试

两个平台共用 Cargo 工作区和一份 `Cargo.lock`。从仓库根目录构建，使用稳定版 Rust 和 Cargo。离线测试不需要 API Key。

```sh
git clone https://github.com/wgx954418992/openskydive.git
cd openskydive
```

### Windows · Win32 原生驱动

使用 Rust MSVC 工具链、Visual Studio C++ 生成工具和 Windows SDK。在 PowerShell 运行以下命令。

```powershell
cargo build --locked --release -p myb-desktop-control
cargo test --locked -p myb-desktop-control --all-targets
```

Windows 提供可嵌入的 Rust 输入库。宿主负责通话、采集窗口画面和取得用户授权。用 [`Window::bind(hwnd, pid)`](native/desktop-control/src/windows.rs) 绑定已授权的前台窗口，再交给 `Controller::new`。绑定时系统光标须位于目标窗口内，用户接管或前台窗口变化会中断操作。当前仓库中的图形通话客户端使用 macOS 框架。

### macOS · 图形客户端与原生驱动

需要 macOS 14 及以上、Xcode 命令行工具、Swift 和 macOS SDK。构建脚本复用 SwiftPM 缓存或下载 WebRTC，并核对 SHA-256。生成的应用采用本地临时签名，未经 Apple 公证。

```sh
./build.sh
./Tests/run.sh
open target/OpenSkydive.app
```

启动时默认在本机预览整个主显示器。建议先选「仅语音」，输入自己的 OpenAI API Key，开始通话并允许麦克风访问。语音和委托模型按 [OpenAI API 用量](https://developers.openai.com/api/docs/pricing#live-session-duration)计费。共享主显示器后可另行授权操控，详情见[使用与权限说明](docs/guide.zh-CN.md)。

> [!IMPORTANT]
> 共享音视频和工具截图会发送给 OpenAI。请先关闭敏感内容。macOS 独立指针模式下，插话或手动使用键鼠不会自动暂停已授权的动作。**按 Esc 或点击「立即停止操控」可撤销授权。** 登录、支付和发送消息等步骤请亲自完成。

[桌面驱动与指针实验室](native/desktop-control/README.md) · [参与贡献](CONTRIBUTING.md) · [报告问题](https://github.com/wgx954418992/openskydive/issues) · [MIT 许可](LICENSE)
