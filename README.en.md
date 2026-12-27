<div align="center">
  <img src="docs/icon.png" width="92" height="92" alt="OpenSkydive">
  <h1>OpenSkydive</h1>
  <p><strong>Talk with an assistant while it works on your Mac.</strong></p>
  <p>Open-source, full-duplex voice and desktop control for macOS</p>
  <p><a href="README.md">简体中文</a> · English</p>
</div>

[![macOS](https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml/badge.svg)](https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml)
[![License MIT](https://img.shields.io/badge/License-MIT-167D78)](LICENSE)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-2463A6)](Resources/Info.plist)

## OpenAI's Skydive

[Skydive](https://openai.com/index/meet-skydive/) is a feature of the ChatGPT desktop app. You can speak or type a request and give it permission to see your screen, click and type. You can refine the request, change direction or stop the task as it works. To use OpenAI's product, see the [official guide for Mac and Windows](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows).

**OpenSkydive** is an independent open-source project inspired by that experience. It has no affiliation with OpenAI. It combines the public [GPT-Live API](https://developers.openai.com/api/docs/guides/live) with a local input driver for full-duplex voice, live video and optional desktop control on macOS. Bring your own OpenAI API key. You can run it without the ChatGPT app or a Mayoubang account.

> **We recommend [码友邦 AI (Mayoubang AI)](https://ai.mayoubang.cn/?lang=en)** for switching between models, reading PDFs, editing images and creating presentations across devices. Clients are available for macOS, Windows, iOS and Android.

## How full duplex works

Open a blank TextEdit document. Once you've enabled control, ask the assistant to write a three-item camping checklist. While it replies and types, add “Actually, it's a day trip. Swap the tent for a picnic blanket.” **Full duplex** means the assistant can hear you while it speaks. A separate model handles desktop actions so the conversation can continue throughout the task.

```mermaid
flowchart LR
    Mac["Mac mic and speakers"] <-->|Two-way WebRTC audio| Live["GPT-Live 1.2"]
    View["Display or camera"] -->|H.264 video| Live
    Live <-->|Tasks and results| Agent["Responses delegate"]
    Agent -->|Authorized desktop_control| Driver["Local Rust and Objective-C driver"]
    Driver -->|Result and latest frame| Agent
```

1. **Stay on the call.** One [WebRTC connection](https://developers.openai.com/api/docs/guides/voice-webrtc?api=live) carries two-way audio and one optional video track. Switch between the main display and camera or mute the mic independently. The app leaves system audio out of the capture.
2. **Grant control separately.** While sharing your main display, select **Allow display control** and confirm. The app registers the `desktop_control` tool over a sideband WebSocket. The [Responses delegate](https://developers.openai.com/api/docs/guides/live-delegation) proposes actions based on what it sees. Transcripts cannot trigger input directly.
3. **Check the result.** The driver validates the target and each batch of actions, filters duplicate calls and sends clicks, drags, scrolls and keystrokes in order. After each batch, the app returns the latest frame with the assistant's pointer so the model can check the outcome.

> [!IMPORTANT]
> **Press Esc or choose Stop control now to revoke access.** Talking over the assistant, typing or moving your mouse won't automatically pause an action. Stopping screen sharing, disconnecting or ending the call revokes control. The model can misclick. Close sensitive content first and handle sign-ins, payments and sending messages yourself.

## Run on macOS

Use macOS 14 or later, Xcode Command Line Tools with Swift and the macOS SDK, and stable Rust with Cargo. Building and running local tests requires no API key.

```sh
git clone https://github.com/wgx954418992/openskydive.git
cd openskydive
./build.sh
open target/OpenSkydive.app
```

The build script looks for [WebRTC M150](https://github.com/stasel/WebRTC/releases/tag/150.0.0) in the SwiftPM cache, downloads it if needed and checks its SHA-256 digest. It writes an ad hoc signed app and a ZIP for your Mac's architecture to `target/`. The build has no Apple notarization.

### Your first call

1. The app starts with a local preview of your entire main display and may request Screen Recording permission. The preview stays local until a call connects. Start with **Voice only** and enter your own OpenAI API key.
2. The default voice model is `gpt-live-1.2` and the default delegate is `gpt-6.3-astra`. Check that your project has access to both. Select **Start call** and allow microphone access. You can change the delegate and reasoning level during the call. [OpenAI API pricing](https://developers.openai.com/api/docs/pricing#live-session-duration) applies to the call and delegated work.
3. Try adding a detail while the assistant is speaking. Select **Share main display** or **Camera** to show it something. Only screen sharing supports desktop control. On first use, you may need to grant Accessibility and Input Monitoring in System Settings and reopen the app.

**Privacy.** Media and tool results go directly to OpenAI. The API key lives in process memory. The app remembers model IDs after successful connections or updates. It doesn't save recordings or tool screenshots to files. The in-memory activity log keeps the last 200 entries and excludes keys, transcripts and typed text.

## Development and tests

```sh
./Tests/run.sh                    # Rust workspace and local WebRTC loopback
cargo test --workspace --locked  # Rust tests only
```

The loopback test connects two local WebRTC peers and checks H.264 decoding, pointer placement, track switching, transcript order and cancellation. The optional `./Tests/run.sh --window` test sends input only to a dedicated test window. It needs a terminal with Accessibility, Input Monitoring and Screen Recording permissions.

| Area | Start here |
| --- | --- |
| Call setup, captions and model changes | [LiveProtocol.swift](Sources/LiveProtocol.swift) · [Session.swift](Sources/Session.swift) |
| Audio, video capture and pointer overlay | [Peer.swift](Sources/Peer.swift) · [Video.swift](Sources/Video.swift) · [PointerOverlay.swift](Sources/PointerOverlay.swift) |
| Permissions, tool registration, action order and results | [Control.swift](Sources/Control.swift) · [DesktopTool.swift](Sources/DesktopTool.swift) |
| Native bridge, input driver and Pointer Lab | [native](native/src/lib.rs) · [desktop-control](native/desktop-control/) |

[Report an issue](https://github.com/wgx954418992/openskydive/issues) or [contribute](CONTRIBUTING.md) in English or Chinese. Remove personal information before sharing logs. A [detailed usage and implementation guide](docs/guide.zh-CN.md) is available in Chinese.

OpenSkydive source code is available under the [MIT License](LICENSE). WebRTC and other dependencies retain their respective licenses.
