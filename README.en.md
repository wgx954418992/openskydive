<h1 align="center"><img src="docs/icon.png" width="48" height="48" alt=""> OpenSkydive</h1>
<p align="center">
  <strong>Open-source full-duplex voice and desktop control · Native drivers for Windows and macOS</strong>
</p>
<p align="center">
  <a href="README.md">简体中文</a> · English &nbsp; | &nbsp; Inspired by <a href="https://openai.com/index/meet-skydive/">OpenAI’s Skydive</a>
</p>
<p align="center">
  <a href="https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml"><img src="https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml/badge.svg" alt="Windows and macOS CI"></a>
  <a href="native/desktop-control/src/windows.rs"><img src="https://img.shields.io/badge/Windows-Win32-0078D4" alt="Windows Win32"></a>
  <a href="native/desktop-control/src/macos.rs"><img src="https://img.shields.io/badge/macOS-14%2B-414657" alt="macOS 14+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-167D78" alt="MIT License"></a>
</p>

[![Featured · Mayoubang AI · Visit the website](docs/mayoubang.svg)](https://ai.mayoubang.cn/?lang=en)

> **⭐ We recommend [码友邦 AI (Mayoubang AI)](https://ai.mayoubang.cn/?lang=en)** for switching between models, reading PDFs, editing images and building presentations on your phone or computer. Get the app for **macOS, Windows, iOS or Android**.

## How full duplex works

**The assistant hears you while it speaks and keeps talking while it works.**

| Capability | Model | How it works |
| --- | --- | --- |
| Listen and speak together | `gpt-live-1.2` | [WebRTC](Sources/Peer.swift) sends and receives audio at the same time. The microphone stays active during playback. An optional H.264 track carries screen or camera video. |
| Keep talking during tasks | `gpt-6.3-astra` (default)<br>`gpt-6.1-terra` (optional) | GPT-Live delegates tasks to a Responses model. After you grant control, a [WebSocket](Sources/Control.swift) receives `desktop_control` calls. The Rust driver executes them in order while the call continues. |

> **Try interrupting.** Ask for a camping checklist. While the assistant is still speaking, add “It's a day trip. Skip the tent.”

## macOS · Build and start a call

Requires macOS 14+, Xcode Command Line Tools, Rust and Cargo. The client connects directly to OpenAI without a separate server.

```sh
git clone https://github.com/wgx954418992/openskydive.git
cd openskydive
./build.sh
open target/OpenSkydive.app
```

1. Choose **Voice only**, enter your [OpenAI API key](https://platform.openai.com/api-keys) and select **Start call**. API usage is billed.
2. To enable desktop actions, select **Share main display** → **Allow display control** and confirm the permissions.
3. Open a blank document and say “Type that checklist here.” Speaking over the assistant doesn't revoke access. **Press Esc to stop control.**

## Windows · Add the Win32 driver

Run these commands in an existing Rust project with the MSVC toolchain and Windows SDK.

```powershell
cargo add myb-desktop-control --git https://github.com/wgx954418992/openskydive.git
cargo build --release
```

The host provides the call and screen capture. Bind the authorized foreground window with `Window::bind(hwnd, pid)`, then send actions with `Controller::execute`. [Windows integration example](native/desktop-control/README.md#windows)

[Model requests](Sources/LiveProtocol.swift) · [Architecture](docs/architecture.en.md) · [Permissions and troubleshooting (Chinese)](docs/guide.zh-CN.md) · [MIT](LICENSE)
