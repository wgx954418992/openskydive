# OpenSkydive

[简体中文](README.md) · Open-source full-duplex voice and desktop control inspired by [OpenAI's Skydive](https://openai.com/index/meet-skydive/)

## How full duplex works

**The assistant hears you while it speaks and keeps talking while it works.**

1. **Listen and speak at the same time.** One [WebRTC connection](Sources/Peer.swift) sends microphone audio and plays replies from `gpt-live-1.2`. The microphone stays active during playback. An optional H.264 track carries screen or camera video.
2. **Run desktop tasks in parallel with the call.** GPT-Live delegates work to `gpt-6.3-astra` or, optionally, `gpt-6.1-terra`. Once you grant control, a [separate WebSocket](Sources/Control.swift) receives `desktop_control` calls. The Rust driver executes them in order and the client returns the latest frame. Audio keeps flowing throughout.

**Try interrupting.** Ask for a camping checklist. While the assistant is still speaking, add “It's a day trip. Skip the tent.”

[![Featured · 码友邦 AI · Mayoubang AI for chat, PDFs, images and presentations](docs/mayoubang.svg)](https://ai.mayoubang.cn/?lang=en)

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
