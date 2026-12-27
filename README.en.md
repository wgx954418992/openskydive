<h1 align="center"><img src="docs/icon.png" width="48" height="48" alt=""> OpenSkydive</h1>
<p align="center">
  <strong>Open-source full-duplex voice and desktop control · Native drivers for Windows and macOS</strong>
</p>
<p align="center">
  <a href="README.md">简体中文</a> · English
</p>
<p align="center">
  <a href="https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml"><img src="https://github.com/wgx954418992/openskydive/actions/workflows/ci.yml/badge.svg" alt="Windows and macOS CI"></a>
  <a href="native/desktop-control/src/windows.rs"><img src="https://img.shields.io/badge/Windows-Win32-0078D4" alt="Windows Win32"></a>
  <a href="native/desktop-control/src/macos.rs"><img src="https://img.shields.io/badge/macOS-14%2B-414657" alt="macOS 14+"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-167D78" alt="MIT License"></a>
</p>

[![Featured · Mayoubang AI · Visit the website](docs/mayoubang.svg)](https://ai.mayoubang.cn/?lang=en)

> **⭐ We recommend [码友邦 AI (Mayoubang AI)](https://ai.mayoubang.cn/?lang=en)** for switching between models, reading PDFs, editing images and building presentations on your phone or computer. Get the app for **macOS, Windows, iOS or Android**.

## From OpenAI's Skydive to OpenSkydive

[OpenAI's Skydive](https://openai.com/index/meet-skydive/) lets you direct your computer by voice or text in the ChatGPT desktop app. You can add details, change direction or stop a task while it clicks and types. See the [official guide for Mac and Windows](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows) to try it.

**OpenSkydive** is an independent open-source project inspired by that experience. It has no affiliation with OpenAI. **How can the assistant keep listening while it speaks and acts on your desktop?** In OpenSkydive, GPT-Live handles the conversation, a Responses model plans the actions and a local Rust driver validates and executes them.

## Technology stack

| Layer | Implementation | Source |
| --- | --- | --- |
| Voice and reasoning | [GPT-Live 1.2](https://developers.openai.com/api/docs/models/gpt-live-1.2) listens while speaking. [Responses delegation](https://developers.openai.com/api/docs/guides/live-delegation) defaults to `gpt-6.3-astra`. You can change the delegate and reasoning effort during the call. | [LiveProtocol.swift](Sources/LiveProtocol.swift) |
| Media transport | One [WebRTC M150](https://github.com/stasel/WebRTC/releases/tag/150.0.0) connection carries two-way audio, one H.264 video track and data channel events. Switching sources replaces the track and keeps the call open. | [Peer.swift](Sources/Peer.swift) · [Video.swift](Sources/Video.swift) |
| Tool calls | A sideband WebSocket handles permission updates and `desktop_control` calls. Swift checks completion, deduplicates calls and queues them in output order. | [Control.swift](Sources/Control.swift) · [DesktopTool.swift](Sources/DesktopTool.swift) |
| Shared controller | Rust's `Controller<D: Driver>` handles coordinate mapping, motion, key release and cancellation. `unicode-segmentation` splits text into grapheme clusters. | [Controller](native/desktop-control/src/lib.rs) · [Motion](native/desktop-control/src/motion.rs) |
| Windows | `windows-sys` calls Win32 `SendInput` with the system cursor. The driver handles per-monitor DPI and checks the foreground window, process ID, focused control and user input. | [windows.rs](native/desktop-control/src/windows.rs) |
| macOS | SwiftUI manages calls and ScreenCaptureKit captures the display. Swift calls a Rust static library through a C interface. Objective-C, CoreGraphics and AppKit handle event delivery and an independent pointer. | [SwiftUI](Sources/OpenSkydive.swift) · [Bridge](native/src/lib.rs) · [Driver](native/desktop-control/macos/Driver.m) |

## How voice and desktop actions run in parallel

Ask the assistant to write a camping checklist in a blank document. While it replies and types, add “Actually, it's a day trip. Swap the tent for a picnic blanket.” Full-duplex audio keeps the microphone active during playback. Desktop work runs on a separate queue, so the conversation can continue while the driver processes a batch.

```mermaid
sequenceDiagram
    participant App as Client
    participant Live as GPT-Live
    participant Agent as Responses
    participant Driver as Rust driver
    App->>Live: POST /v1/live/sessions to exchange SDP
    Live-->>App: session.started
    par Ongoing call
        App->>Live: Mic audio and optional H.264 video
        Live-->>App: Audio replies and captions
    and After explicit permission
        App->>Live: session.update registers desktop_control
        Live-->>App: session.updated confirms the change
        Live->>Agent: Delegate the desktop task
        Agent-->>App: Completed calls via sideband
        App->>Driver: Validate and execute in order
        Driver-->>App: Delivery status and pointer position
        App->>Agent: Tool result and latest frame
    end
```

### From a tool call to a desktop event

`desktop_control` accepts structured actions. These sample arguments use pixels measured from the top-left corner of the current video frame. In a real call the model picks coordinates from the shared view.

```json
{
  "actions": [
    { "type": "click", "x": 320, "y": 180, "button": "left" },
    { "type": "type", "text": "OpenSkydive" }
  ]
}
```

1. **Confirm the call.** The client waits for the matching `session.updated` before enabling input. It processes only successful responses, deduplicates calls by `call_id` and sorts them by `output_index`. Captions cannot trigger input.
2. **Validate and execute.** The driver checks the entire batch of up to 64 actions before dispatch. It rechecks the target, hit location and age of the observation as it proceeds. On interruption it releases held keys and buttons without replaying completed actions.
3. **Verify the outcome.** The macOS client overlays the assistant's pointer on the latest shared frame, encodes it as JPEG and includes it in `function_call_output`. The driver reports input delivery. The new frame lets the model check what actually changed on screen.

## Build and test

Both platforms use one Cargo workspace and one `Cargo.lock`. Use stable Rust and Cargo. The offline tests require no API key.

```sh
git clone https://github.com/wgx954418992/openskydive.git
cd openskydive
```

### Windows · Native Win32 driver

Install the Rust MSVC toolchain, Visual Studio C++ Build Tools and the Windows SDK. Run these commands in PowerShell from the repository root.

```powershell
cargo build --locked --release -p myb-desktop-control
cargo test --locked -p myb-desktop-control --all-targets
```

Windows support ships as an embeddable Rust input library. The host handles calls, window capture and user consent. Bind the approved foreground window with [`Window::bind(hwnd, pid)`](native/desktop-control/src/windows.rs) and pass it to `Controller::new`. The system cursor must start inside the target. User input or a foreground window change interrupts execution. The graphical call client in this repository uses macOS frameworks.

### macOS · Graphical client and native driver

Use macOS 14 or later and Xcode Command Line Tools with Swift and the macOS SDK. The build script uses the SwiftPM cache or downloads WebRTC, then verifies the SHA-256 digest. It produces an ad hoc signed app without Apple notarization.

```sh
./build.sh
./Tests/run.sh
open target/OpenSkydive.app
```

The app starts with a local preview of your entire main display. For a first call, choose **Voice only**, enter your own OpenAI API key, select **Start call** and allow microphone access. [OpenAI API pricing](https://developers.openai.com/api/docs/pricing#live-session-duration) applies to calls and delegated work. Desktop control requires a separate grant while sharing the main display. See the [detailed guide in Chinese](docs/guide.zh-CN.md).

> [!IMPORTANT]
> Shared media and tool screenshots go to OpenAI. Close sensitive content first. In independent pointer mode on macOS, speaking, typing or moving the mouse won't automatically pause authorized actions. **Press Esc or select Stop control now to revoke access.** Handle sign-ins, payments and sending messages yourself.

[Desktop driver and Pointer Lab](native/desktop-control/README.md) · [Contributing](CONTRIBUTING.md) · [Report an issue](https://github.com/wgx954418992/openskydive/issues) · [MIT License](LICENSE)
