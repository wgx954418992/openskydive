import AppKit
import SwiftUI
import WebRTC

private let cyan = Color(red: 0.48, green: 0.91, blue: 0.98)
private let surface = Color(red: 0.065, green: 0.079, blue: 0.113)

/// Display the same outbound RTC track without a second capture session.
private struct Preview: NSViewRepresentable {
    let video: Video
    final class Coordinator {
        var track: RTCVideoTrack?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> RTCMTLNSVideoView {
        RTCMTLNSVideoView(frame: .zero)
    }
    func updateNSView(_ view: RTCMTLNSVideoView, context: Context) {
        if context.coordinator.track !== video.track {
            context.coordinator.track?.remove(view)
            video.track.add(view)
            context.coordinator.track = video.track
        }
    }
    static func dismantleNSView(_ view: RTCMTLNSVideoView, coordinator: Coordinator) {
        coordinator.track?.remove(view)
        coordinator.track = nil
    }
}

private struct VoiceLight: View {
    let level: Double
    let live: Bool
    @Environment(\.accessibilityReduceMotion) private var reduce
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 24, paused: reduce)) { clock in
            let time = reduce ? 0 : clock.date.timeIntervalSinceReferenceDate
            Canvas { ctx, size in
                let c = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) * 0.34
                let amplitude = live ? 0.05 + level * 0.14 : 0.055
                for index in 0..<24 {
                    let z = Double(index) / 23
                    var path = Path()
                    for step in 0...112 {
                        let a = Double(step) * .pi / 56
                        let wave = sin(3 * a + time + z * 4) + 0.5 * cos(5 * a - time * 0.7)
                        let r = radius * (0.70 + 0.42 * z + amplitude * wave)
                        let point = CGPoint(x: c.x + r * cos(a), y: c.y + r * sin(a))
                        if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
                    }
                    let start = CGPoint(x: c.x-radius, y: c.y-radius)
                    let end = CGPoint(x: c.x+radius, y: c.y+radius)
                    ctx.stroke(path, with: .linearGradient(Gradient(colors: [
                        cyan.opacity(0.85), .blue.opacity(0.46), .purple.opacity(0.69)
                    ]), startPoint: start, endPoint: end), lineWidth: 0.9)
                }
            }
        }
        .background(RadialGradient(colors: [.blue.opacity(0.34), .clear],center:.center,startRadius:4,endRadius:86))
        .overlay(Image(systemName: live ? "waveform" : "paperplane.fill").font(.system(size:34, weight:.light)).foregroundStyle(.white))
        .accessibilityHidden(true)
    }
}

private struct LogPanel: View {
    @ObservedObject var log: ActivityLog

    var body: some View {
        VStack(spacing:8) {
            HStack(spacing:12) {
                Label(tr("logTitle"),systemImage:"text.alignleft")
                    .font(.system(size:12,weight:.medium))
                Spacer()
                Button {
                    let lines = log.entries.map { $0.time + "  " + $0.text }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(lines.joined(separator:"\n"),forType:.string)
                } label: { Image(systemName:"doc.on.doc") }
                .help(tr("copyLog"))
                Button { log.clear() } label: { Image(systemName:"trash") }
                    .help(tr("clearLog"))
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:5) {
                        ForEach(log.entries) { item in
                            HStack(alignment:.firstTextBaseline,spacing:9) {
                                Text(item.time).foregroundStyle(.secondary)
                                Text(verbatim:item.text)
                                    .foregroundColor(item.level == .error ? Color(red:1,green:0.5,blue:0.48) :
                                                        (item.level == .warning ? .orange : .white.opacity(0.88)))
                                    .fixedSize(horizontal:false,vertical:true)
                            }.id(item.id)
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }
                .textSelection(.enabled)
                .font(.system(size:11.5,design:.monospaced))
                .onChange(of:log.entries.last?.id) { _, id in
                    if let id { proxy.scrollTo(id,anchor:.bottom) }
                }
            }.frame(height:87)
        }
        .padding(12)
        .background(Color.black.opacity(0.21),in:RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).stroke(.white.opacity(0.08)))
    }
}

struct OpenSkydiveView: View {
    @ObservedObject var call: LiveSession
    @State private var grant = false
    @State private var started = Date()
    private var display: Bool { call.video?.target?.isDisplay == true }

    private var status: String {
        switch call.phase {
        case .idle: return tr("ready")
        case .connecting: return tr("connecting")
        case .ending: return tr("ending")
        case .live: return tr("online")
        }
    }

    var body: some View {
        VStack(spacing: 11) {
            HStack {
                Text("OpenSkydive").font(.system(size: 19, weight: .semibold, design: .rounded))
                Spacer()
                HStack(spacing: 6) {
                    Circle().fill(call.phase == .live ? Color.green : cyan).frame(width: 7, height: 7)
                    Text(status)
                    if call.phase == .live { Text(started, style: .timer).monospacedDigit().fixedSize() }
                }
                .font(.system(size: 12, weight: .medium)).foregroundStyle(.white.opacity(0.82))
            }
            .padding(.top, 12)

            models

            ZStack {
                if let video = call.video {
                    Preview(video: video)
                        .background(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                        .overlay(alignment: .bottomLeading) {
                            Label(video.target?.app ?? tr(video.source.rawValue),systemImage:video.source == .camera ? "video.fill" : "display")
                                .font(.caption).lineLimit(1).padding(.horizontal, 10).padding(.vertical, 6)
                                .background(.black.opacity(0.64),in:Capsule()).padding(10)
                        }
                } else {
                    VoiceLight(level: call.meter, live: call.phase == .live)
                }
            }
            .frame(maxWidth:.infinity)
            .frame(height:call.phase == .idle ? 140 : 172)
            .overlay(alignment: .bottom) {
                if let selecting = call.selecting {
                    Text(tr(selecting == .screen ? "startingScreen" : "startingVideo")).font(.callout).padding(.vertical, 4)
                }
            }
            if call.phase == .idle {
                setup
            } else {
                conversation
            }
            if let issue = call.issue, [.access,.microphone,.camera,.screenPermission].contains(issue) {
                Button(tr("permissions")) { permissions(issue) }.buttonStyle(.link)
            }
            LogPanel(log:call.log)
        }
        .padding(.horizontal,20).padding(.vertical,16)
        .frame(width:470)
        .background(LinearGradient(colors:[Color(red:0.08,green:0.12,blue:0.18),surface],startPoint:.topLeading,endPoint:.bottomTrailing))
        .preferredColorScheme(.dark)
        .onChange(of: call.phase) { _, phase in
            if phase == .live { started = Date() }
            if phase != .live { grant = false }
        }
        .onChange(of: call.video?.target) { _, _ in grant = false }
        .sheet(isPresented:$grant) { approval }
        .onAppear {
            DispatchQueue.main.async {
                call.open()
                guard let window = NSApp.windows.first(where: { $0.title == "OpenSkydive" }) else { return }
                window.backgroundColor = NSColor(surface)
                window.isMovableByWindowBackground = true
                window.sharingType = .none
                window.standardWindowButton(.zoomButton)?.isHidden = true
            }
        }
        .onDisappear { call.quit() }
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in call.quit() }
    }

    private var models: some View {
        VStack(spacing:7) {
            HStack {
                Text(tr("voiceModel")).frame(width:92,alignment:.leading)
                TextField(OpenAI.defaultVoice,text:$call.voiceModel)
                    .disabled(call.phase != .idle)
                    .help(tr("voiceHelp"))
                Button { call.voiceModel = OpenAI.defaultVoice } label: { Image(systemName:"arrow.counterclockwise") }
                    .buttonStyle(.plain).disabled(call.phase != .idle).help(tr("resetModel"))
            }
            HStack {
                Text(tr("delegatedModel")).frame(width:92,alignment:.leading)
                TextField(OpenAI.astra,text:$call.delegateModel)
                    .onSubmit { call.applyBackend(call.reasoning) }
                if call.phase == .live && call.delegateModel != call.activeDelegate {
                    Button { call.applyBackend(call.reasoning) } label: { Image(systemName:"checkmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(cyan).help(tr("applyModel"))
                }
                Menu {
                    Button("GPT-6.1 Terra") { call.setDelegate(OpenAI.terra) }
                    Button("GPT-6.3 Astra") { call.setDelegate(OpenAI.astra) }
                } label: { Image(systemName:"chevron.down.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            }
            .disabled(call.updatingBackend || call.phase == .connecting || call.phase == .ending)
            HStack {
                Text(tr("reasoningShort")).frame(width:92,alignment:.leading)
                Picker(tr("reasoningLevel"),selection:Binding(get:{call.reasoning},set:call.applyBackend)) {
                    ForEach(Reasoning.allCases,id:\.self) { effort in Text(effort.label).tag(effort) }
                }
                .pickerStyle(.segmented).labelsHidden()
                .frame(maxWidth:.infinity,alignment:.leading)
                .disabled(call.updatingBackend || call.phase == .connecting || call.phase == .ending)
                .help(tr("reasoningLevel"))
            }
        }
        .textFieldStyle(.roundedBorder)
        .font(.system(size:13))
    }

    private var setup: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName:"key").foregroundStyle(.secondary)
                SecureField("OpenAI API Key",text:$call.key).textFieldStyle(.plain)
                    .font(.system(size:14)).onSubmit { call.start() }
                if !call.key.isEmpty {
                    Button { call.key = "" } label: { Image(systemName:"xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal,14).frame(height:40)
            .background(.white.opacity(0.064),in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).stroke(.white.opacity(0.1)))
            HStack(spacing:6) {
                ForEach(Source.allCases, id:\.self) { source in
                    Button { call.selectSource(source) } label: {
                        VStack(spacing:7) {
                            Image(systemName: source == .camera ? "video" : source == .screen ? "display" : "mic")
                                .font(.system(size:17))
                            Text(tr(source.rawValue)).font(.system(size:12,weight:.medium))
                        }
                        .frame(maxWidth:.infinity).frame(height:50)
                        .foregroundStyle(call.initial == source ? cyan : .white.opacity(0.76))
                        .background(call.initial == source ? cyan.opacity(0.12) : .white.opacity(0.04),in:RoundedRectangle(cornerRadius:12))
                        .overlay(RoundedRectangle(cornerRadius:12).stroke(call.initial == source ? cyan.opacity(0.6) : .clear))
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            Button { call.start() } label: {
                Label(tr("start"),systemImage:"phone.fill")
                    .font(.system(size:15,weight:.semibold))
                    .frame(maxWidth:.infinity).frame(height:40)
                    .foregroundStyle(call.canStart ? surface : Color.white.opacity(0.86))
                    .background(call.canStart ? cyan : cyan.opacity(0.20),in:Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain).disabled(!call.canStart)
            Text(tr("keyNote")).font(.system(size:12)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true).lineSpacing(2)
        }
    }

    private var conversation: some View {
        VStack(spacing: 14) {
            if call.phase == .live {
                VStack(alignment:.leading, spacing:8) {
                    if !call.heard.isEmpty {
                        Text(tr("you") + "   " + call.heard)
                            .lineLimit(2).foregroundStyle(.secondary).font(.system(size:13))
                    }
                    Text(call.spoken.isEmpty ? tr("waiting") : call.spoken)
                        .lineLimit(4).font(.system(size:15,weight:.medium)).textSelection(.enabled)
                }.truncationMode(.head).frame(maxWidth:.infinity,minHeight:68,alignment:.leading)
                if call.video?.source == .screen {
                    if call.video?.target != nil {
                        Button {
                            if call.controlState == .off { grant = true }
                            else { call.toggleControl() }
                        } label: {
                            let active = call.controlState != .off
                            Label(tr(active ? (call.controlState == .preparing ? "arming" : "disableControl") : (display ? "authorizeDisplay" : "authorize")),
                                  systemImage:active ? "stop.circle.fill" : "cursorarrow.click")
                                .frame(maxWidth:.infinity).frame(height:36)
                                .foregroundStyle(active ? .orange : cyan)
                                .background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:12))
                        }.buttonStyle(.plain)
                    }
                }
                HStack(spacing:18) {
                    icon(call.muted ? "mic.slash.fill" : "mic.fill", call.muted ? "unmute" : "mute", active: !call.muted) { call.toggleMic() }
                    let camera = call.video?.source == .camera || call.selecting == .camera
                    icon("video.fill",camera ? "disableCamera" : "camera",active:camera) { call.choose(.camera) }
                    let screen = call.video?.source == .screen || call.selecting == .screen
                    icon("display",screen ? "stopShare" : "share",active:screen) { call.choose(.screen) }
                    icon("phone.down.fill","finish",danger:true) { call.hangup() }
                }
            } else {
                ProgressView().controlSize(.small)
                Button(tr("cancel")) { call.hangup() }.disabled(call.phase == .ending)
            }
        }
    }

    private func icon(_ symbol:String, _ label:String, active:Bool = false, danger:Bool = false,
                      action:@escaping () -> Void) -> some View {
        Button(action:action) {
            Image(systemName:symbol).font(.system(size:18,weight:.medium))
                .foregroundStyle(active ? surface : .white)
                .frame(width:52,height:52)
                .background(danger ? Color.red : active ? cyan : .white.opacity(0.13),in:Circle())
                .contentShape(Circle())
        }.buttonStyle(.plain).help(tr(label)).accessibilityLabel(tr(label))
    }

    private var approval: some View {
        VStack(alignment:.leading, spacing:16) {
            Text(tr(display ? "displayTitle" : "controlTitle")).font(.headline)
            Text(call.video?.target?.app ?? "").foregroundStyle(cyan).bold()
            Text(tr(display ? "displayText" : "controlText")).fixedSize(horizontal:false,vertical:true).lineSpacing(3)
            Picker("",selection:$call.speed) {
                Text(tr("slow")).tag(0)
                Text(tr("balanced")).tag(1)
                Text(tr("fast")).tag(2)
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Spacer()
                Button(tr("cancel")) { grant = false }.keyboardShortcut(.cancelAction)
                Button(tr("allow")) {
                    grant = false
                    call.toggleControl()
                }.buttonStyle(.borderedProminent)
            }
        }.frame(width:330).padding(24)
    }

    private func permissions(_ issue:LiveError) {
        let page = issue == .screenPermission ? "ScreenCapture" : issue == .microphone ? "Microphone" : issue == .camera ? "Camera" :
            (!AXIsProcessTrusted() ? "Accessibility" : "ListenEvent")
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_" + page) {
            NSWorkspace.shared.open(url)
        }
    }
}

final class Delegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication) -> Bool { true }
}

@main
struct OpenSkydiveApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) var delegate
    @StateObject private var session = LiveSession()

    var body: some Scene {
        Window("OpenSkydive", id:"main") {
            OpenSkydiveView(call:session)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
    }
}
