# OpenSkydive 技术栈与调用流程

[返回首页](../README.md) · [English](architecture.en.md)

## 技术栈

| 层次 | 技术与实现 | 源码 |
| --- | --- | --- |
| 语音与推理 | [GPT-Live 1.2](https://developers.openai.com/api/docs/models/gpt-live-1.2) 同时听和说。[Responses 委托](https://developers.openai.com/api/docs/guides/live-delegation)默认使用 `gpt-6.3-astra`，通话中可切换委托模型及推理级别。 | [LiveProtocol.swift](../Sources/LiveProtocol.swift) |
| 音视频 | [WebRTC M150](https://github.com/stasel/WebRTC/releases/tag/150.0.0) 在同一连接上传输双向音频、单路 H.264 视频和数据通道事件。切换画面时替换视频轨，保留语音连接。 | [Peer.swift](../Sources/Peer.swift) · [Video.swift](../Sources/Video.swift) |
| 工具调用 | 旁路 WebSocket 处理授权更新和 `desktop_control` 函数调用。Swift 校验调用状态，按编号去重，按输出顺序排队。 | [Control.swift](../Sources/Control.swift) · [DesktopTool.swift](../Sources/DesktopTool.swift) |
| 共享控制器 | Rust 的 `Controller<D: Driver>` 统一处理坐标映射、轨迹、按键释放和取消。`unicode-segmentation` 按字素簇拆分文本。 | [控制器](../native/desktop-control/src/lib.rs) · [轨迹](../native/desktop-control/src/motion.rs) |
| Windows | `windows-sys` 调用 Win32 `SendInput`，按显示器处理 DPI，检查前台窗口、PID、焦点控件和用户输入，使用系统光标。 | [windows.rs](../native/desktop-control/src/windows.rs) |
| macOS | SwiftUI 管理通话，ScreenCaptureKit 采集画面。Swift 通过 C 接口调用 Rust 静态库，Objective-C、CoreGraphics 和 AppKit 负责事件投递及独立指针。 | [SwiftUI](../Sources/OpenSkydive.swift) · [桥接](../native/src/lib.rs) · [驱动](../native/desktop-control/macos/Driver.m) |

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
