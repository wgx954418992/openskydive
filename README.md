<h1 align="center"><img src="docs/icon.png" width="48" height="48" alt=""> OpenSkydive</h1>
<p align="center">
  <strong>开源全双工语音与桌面控制方案 · Windows 和 macOS 原生输入驱动</strong>
</p>
<p align="center">
  简体中文 · <a href="README.en.md">English</a>　|　灵感来自 <a href="https://openai.com/index/meet-skydive/">OpenAI 官方 Skydive</a>
</p>
<p align="center">
  <a href="https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml"><img src="https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml/badge.svg" alt="Windows and macOS CI"></a>
  <a href="native/desktop-control/src/windows.rs"><img src="https://img.shields.io/badge/Windows-Win32-0078D4" alt="Windows Win32"></a>
  <a href="native/desktop-control/src/macos.rs"><img src="https://img.shields.io/badge/macOS-14%2B-414657" alt="macOS 14+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-167D78" alt="MIT License"></a>
</p>

[![特别推荐 · 码友邦 AI · 点击访问官网](docs/mayoubang.svg)](https://ai.mayoubang.cn/?lang=zh-CN)

> **⭐ 推荐 [码友邦 AI](https://ai.mayoubang.cn/?lang=zh-CN)** · 如果你还需要在手机和电脑上切换多种模型、阅读 PDF、处理图片或制作 PPT，可以试试码友邦 AI。官网提供 **macOS、Windows、iOS 和 Android** 客户端。

## 全双工核心逻辑

**AI 说话时能听见你插话，操作电脑时也能继续对话。**

| 功能 | 模型 | 实现方式 |
| --- | --- | --- |
| 同时听和说 | `gpt-live-1.2` | [WebRTC](Sources/Peer.swift) 同时收发语音。播放回复时麦克风保持开启，屏幕或摄像头画面通过 H.264 视频轨发送。 |
| 边聊边执行 | 默认 `gpt-6.3-astra`<br>可选 `gpt-6.1-terra` | GPT-Live 通过 Responses 委托桌面任务。授权后，[WebSocket](Sources/Control.swift) 接收 `desktop_control` 调用，Rust 驱动依次执行，通话无需等待动作完成。 |

> **试试插话**　说「帮我列一份露营清单」，趁 AI 还在回答时补一句「只去一天，不用带帐篷」。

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
