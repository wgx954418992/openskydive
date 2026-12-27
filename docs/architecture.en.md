# OpenSkydive architecture and tool calls

[Back to README](../README.en.md) · [简体中文](architecture.zh-CN.md)

## Technology stack

| Layer | Implementation | Source |
| --- | --- | --- |
| Voice and reasoning | [GPT-Live 1.2](https://developers.openai.com/api/docs/models/gpt-live-1.2) listens while speaking. [Responses delegation](https://developers.openai.com/api/docs/guides/live-delegation) defaults to `gpt-6.3-astra`. You can change the delegate and reasoning effort during the call. | [LiveProtocol.swift](../Sources/LiveProtocol.swift) |
| Media transport | One [WebRTC M150](https://github.com/stasel/WebRTC/releases/tag/150.0.0) connection carries two-way audio, one H.264 video track and data channel events. Switching sources replaces the track and keeps the call open. | [Peer.swift](../Sources/Peer.swift) · [Video.swift](../Sources/Video.swift) |
| Tool calls | A sideband WebSocket handles permission updates and `desktop_control` calls. Swift checks completion, deduplicates calls and queues them in output order. | [Control.swift](../Sources/Control.swift) · [DesktopTool.swift](../Sources/DesktopTool.swift) |
| Shared controller | Rust's `Controller<D: Driver>` handles coordinate mapping, motion, key release and cancellation. `unicode-segmentation` splits text into grapheme clusters. | [Controller](../native/desktop-control/src/lib.rs) · [Motion](../native/desktop-control/src/motion.rs) |
| Windows | `windows-sys` calls Win32 `SendInput` with the system cursor. The driver handles per-monitor DPI and checks the foreground window, process ID, focused control and user input. | [windows.rs](../native/desktop-control/src/windows.rs) |
| macOS | SwiftUI manages calls and ScreenCaptureKit captures the display. Swift calls a Rust static library through a C interface. Objective-C, CoreGraphics and AppKit handle event delivery and an independent pointer. | [SwiftUI](../Sources/OpenSkydive.swift) · [Bridge](../native/src/lib.rs) · [Driver](../native/desktop-control/macos/Driver.m) |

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
