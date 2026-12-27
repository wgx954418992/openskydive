# OpenSkydive

[English](README.en.md) · 受 [OpenAI 官方 Skydive](https://openai.com/index/meet-skydive/) 启发的开源全双工语音与桌面控制项目

## 全双工核心逻辑

**AI 说话时能听见你插话，操作电脑时也能继续对话。**

1. **同时听和说。** [WebRTC](Sources/Peer.swift) 在同一条连接上持续上传麦克风音频、播放 `gpt-live-1.2` 的语音回复。播放时麦克风保持开启，屏幕或摄像头画面通过 H.264 视频轨一同发送。
2. **边聊边执行。** GPT-Live 把桌面任务委托给 `gpt-6.3-astra`（可选 `gpt-6.1-terra`）。授权后，[独立的 WebSocket 通道](Sources/Control.swift)接收 `desktop_control` 调用，Rust 驱动依次执行，客户端回传最新画面。语音通道无需等待动作完成。

**试试插话**　说「帮我列一份露营清单」，趁 AI 还在回答时补一句「只去一天，不用带帐篷」。

[![特别推荐 · 码友邦 AI · 多模型对话、PDF 阅读、图片处理和 PPT 制作](docs/mayoubang.svg)](https://ai.mayoubang.cn/?lang=zh-CN)

## macOS · 部署并开始通话

需要 macOS 14+、Xcode 命令行工具、Rust 和 Cargo。客户端直连 OpenAI，无需部署服务器。

```sh
git clone https://github.com/wgx954418992/openskydive.git
cd openskydive
./build.sh
open target/OpenSkydive.app
```

1. 选择「仅语音」，填入自己的 [OpenAI API Key](https://platform.openai.com/api-keys)，点击「开始通话」。API 按用量计费。
2. 需要操作电脑时，点击「共享主显示器」→「允许操控主显示器」，按提示授权。
3. 打开空白文稿，说「把刚才的清单写进去」。插话不会撤销操控，**按 Esc 可立即停止操控。**

## Windows · 接入 Win32 驱动

在已有的 Rust 项目中运行以下命令，需要 MSVC 工具链和 Windows SDK。

```powershell
cargo add myb-desktop-control --git https://github.com/wgx954418992/openskydive.git
cargo build --release
```

宿主负责通话和画面采集。用 `Window::bind(hwnd, pid)` 绑定已授权的前台窗口，再用 `Controller::execute` 发送操作。[查看 Windows 接入示例](native/desktop-control/README.md#windows)

[模型调用代码](Sources/LiveProtocol.swift) · [技术栈](docs/architecture.zh-CN.md) · [权限与排错](docs/guide.zh-CN.md) · [MIT](LICENSE)
