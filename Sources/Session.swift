import AppKit
import AVFoundation
import ScreenCaptureKit
import WebRTC

@MainActor
final class LiveSession: ObservableObject {
    enum Phase { case idle, connecting, live, ending }
    @Published private(set) var phase = Phase.idle
    @Published private(set) var muted = false
    @Published private(set) var video: Video?
    @Published private(set) var selecting: Source?
    @Published private(set) var controlState = Control.State.off
    @Published private(set) var heard = ""
    @Published private(set) var spoken = ""
    @Published private(set) var meter = 0.0
    let log = ActivityLog()
    @Published private(set) var issue: LiveError? {
        didSet {
            if let issue, log.entries.last?.text.hasSuffix(issue.message) != true {
                log.add(issue.rawValue + " · " + issue.message, .error)
            }
        }
    }
    @Published var voiceModel = UserDefaults.standard.string(forKey:"voiceModel") ?? OpenAI.defaultVoice
    @Published var delegateModel = UserDefaults.standard.string(forKey:"delegateModel") ?? OpenAI.astra
    @Published private(set) var activeDelegate = ""
    @Published private(set) var reasoning = Reasoning.medium
    @Published private(set) var updatingBackend = false
    @Published var initial = Source.screen
    @Published var speed = 1
    @Published var key = ""

    private var peer: Peer?
    private var client: OpenAI?
    private var control: Control?
    private var sessionID: String?
    private var captions = Captions()
    private var opened = false
    private var pendingVideo: Video?
    private var initiating: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var meterTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var currentSourceID = UUID()

    var canStart: Bool { phase == .idle && selecting == nil && !key.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }

    func open() {
        guard !opened else { return }
        opened = true
        selectSource(.screen)
    }

    func setDelegate(_ model: String) {
        delegateModel = model
        applyBackend(reasoning)
    }

    func applyBackend(_ next: Reasoning) {
        guard !updatingBackend else { return }
        delegateModel = delegateModel.trimmingCharacters(in:.whitespacesAndNewlines)
        guard OpenAI.validModel(delegateModel), delegateModel != key else { issue = .modelError; return }
        if phase == .idle {
            reasoning = next
            return
        }
        guard phase == .live, let control, next != reasoning || delegateModel != activeDelegate else { return }
        let model = delegateModel
        updatingBackend = true
        control.changeBackend(model,level:next) { [weak self, weak control] success in
            guard let self, self.control === control else { return }
            self.updatingBackend = false
            guard self.phase == .live else { return }
            if success {
                self.reasoning = next
                self.activeDelegate = model
                UserDefaults.standard.set(model,forKey:"delegateModel")
                self.issue = nil
                self.log.add(tr("delegatedModel") + " · " + model + " · " + next.label)
            } else {
                self.delegateModel = self.activeDelegate
                self.issue = .modelUpdate
            }
        }
    }

    func start() {
        guard canStart else { return }
        key = key.trimmingCharacters(in:.whitespacesAndNewlines)
        voiceModel = voiceModel.trimmingCharacters(in:.whitespacesAndNewlines)
        delegateModel = delegateModel.trimmingCharacters(in:.whitespacesAndNewlines)
        guard OpenAI.validModel(voiceModel), OpenAI.validModel(delegateModel),
              voiceModel != key, delegateModel != key else { issue = .modelError; return }
        log.add(voiceModel + " → " + delegateModel + " · " + reasoning.label)
        phase = .connecting
        captions = Captions()
        heard = ""
        spoken = ""
        issue = nil
        let peer = Peer()
        let client = OpenAI()
        self.peer = peer
        self.client = client
        client.log = log
        let control = Control()
        self.control = control
        control.log = log
        control.onState = { [weak self] state in
            self?.controlState = state
            if state == .enabled { self?.log.add(tr("logEnabled")) }
            if state == .preparing { self?.log.add(tr("arming")) }
        }
        control.onError = { [weak self] in self?.issue = $0 }
        peer.onEvent = { [weak self, weak peer] event in
            guard let self, let peer, self.peer === peer else { return }
            self.receive(event)
        }
        peer.onLost = { [weak self] in
            self?.finish(self?.phase == .ending ? nil : .disconnected)
        }
        peer.onAudioLevel = { [weak self] value in
            self?.meter = min(1, max(0, sqrt(value) * 1.8))
        }
        initiating = Task { [weak self] in
            guard let self else { return }
            do {
                guard await AVCaptureDevice.requestAccess(for: .audio) else { throw LiveError.microphone }
                guard self.peer === peer, !Task.isCancelled else { return }
                self.deadline(seconds: 45)
                let sdp = try await peer.offer()
                guard self.peer === peer, !Task.isCancelled else { return }
                let result = try await client.create(key: self.key, offer:sdp, reasoning:self.reasoning,
                                                     voice:self.voiceModel, delegate:self.delegateModel)
                guard self.peer === peer, !Task.isCancelled else { return }
                self.sessionID = result.id
                control.attach(client, id: result.id, key: self.key)
                try await peer.accept(result.sdp)
            } catch {
                guard self.peer === peer, !Task.isCancelled else { return }
                if !(error is LiveError) { self.log.failure("Live",error) }
                self.finish(error as? LiveError ?? .service)
            }
        }
    }

    private func deadline(seconds: UInt64) {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.finish(self?.phase == .ending ? nil : .timeout)
        }
    }

    /// Do not read actions or desktop permissions from data-channel messages.
    private func receive(_ event: Object) {
        log.provider(event)
        switch event["type"] as? String {
        case "session.started":
            guard phase == .connecting, let peer, sessionID != nil else { return }
            if let info = event["session"] as? Object, let id = info["id"] as? String, id != sessionID {
                finish(.session)
                return
            }
            phase = .live
            activeDelegate = delegateModel
            UserDefaults.standard.set(voiceModel,forKey:"voiceModel")
            UserDefaults.standard.set(activeDelegate,forKey:"delegateModel")
            log.add(tr("online"))
            watchdog?.cancel()
            meterTask = Task { [weak peer] in
                while !Task.isCancelled {
                    peer?.updateMeter()
                    try? await Task.sleep(nanoseconds: 180_000_000)
                }
            }
            if initial != .voice { attach(initial, existing:video) }
        case "session.input_transcript.delta", "session.output_transcript.delta":
            guard captions.append(event) else { return }
            heard = captions.latest(input: true)
            spoken = captions.latest(input: false)
        case "session.closed":
            finish(phase == .ending ? nil : .disconnected)
        case "error":
            if phase == .connecting { finish(.session) }
            else if phase == .live {
                // Live may interrupt speech while the separate Responses delegate is still working.
                issue = .response
            }
        default: break
        }
    }

    func toggleMic() {
        guard phase == .live else { return }
        muted.toggle()
        peer?.mute(muted)
    }

    func selectSource(_ source: Source) {
        guard phase == .idle else { return }
        initial = source
        if source == .screen && (video?.source == .screen || selecting == .screen) { return }
        stopVideo()
        issue = nil
        if source == .screen { attach(.screen) }
    }

    func choose(_ source: Source) {
        guard phase == .live else { return }
        let turningOff = source == video?.source || source == selecting
        stopVideo()
        issue = nil
        guard !turningOff, source != .voice else { return }
        attach(source)
    }

    private func attach(_ source: Source, existing: Video? = nil) {
        let id = UUID()
        currentSourceID = id
        selecting = source
        let input = existing ?? Video(source)
        pendingVideo = input
        input.onFailure = { [weak self] error in
            guard let self, self.currentSourceID == id else { return }
            self.log.failure(tr("logCapture"),error)
            self.stopVideo()
            self.issue = source == .camera ? .camera : .screen
        }
        captureTask = Task { [weak self] in
            do {
                if existing == nil {
                    if source == .screen { try await input.startDesktop() }
                    else { try await input.startCamera() }
                }
                guard let self, self.currentSourceID == id, !Task.isCancelled else { input.stop(); return }
                if self.phase == .live, let peer = self.peer {
                    try await peer.publish(input.track) { input.refresh() }
                    guard self.phase == .live, self.currentSourceID == id, self.peer === peer,
                          !Task.isCancelled else { input.stop(); return }
                    self.control?.sharing(input.source)
                    self.log.add(tr("logSharing") + " · " + tr(source.rawValue))
                } else {
                    guard self.phase == .idle else { input.stop(); return }
                    self.log.add(tr("logPreview"))
                }
                self.pendingVideo = nil
                self.selecting = nil
                self.video = input
            } catch {
                input.stop()
                guard let self, self.currentSourceID == id else { return }
                if !(error is LiveError) { self.log.failure(tr("logCapture"),error) }
                self.stopVideo()
                self.issue = (error as? LiveError) ?? (source == .camera ? .camera : .screen)
            }
        }
    }

    private func stopVideo() {
        currentSourceID = UUID()
        control?.disable()
        if video != nil {
            control?.sharing(.voice)
            log.add(tr("logVideoOff"))
        }
        captureTask?.cancel()
        captureTask = nil
        peer?.videoSender?.track = nil
        pendingVideo?.stop()
        pendingVideo = nil
        video?.stop()
        video = nil
        selecting = nil
    }

    func toggleControl() {
        issue = nil
        if controlState != .off {
            control?.disable()
            return
        }
        guard phase == .live, let video, video.target != nil else { return }
        do { try control?.enable(video: video, speed: speed) }
        catch { issue = error as? LiveError ?? .control }
    }

    func hangup() {
        guard phase != .idle, phase != .ending else { return }
        guard phase == .live else { finish(nil); return }
        phase = .ending
        log.add(tr("ending"))
        // Stop the command channel first. Never race a tools update against session.close.
        control?.close()
        peer?.mute(true)
        stopVideo()
        guard peer?.send(["type":"session.close", "event_id":UUID().uuidString]) == true else {
            finish(nil)
            return
        }
        deadline(seconds: 4)
    }

    func quit() {
        control?.close()
        if phase == .live { peer?.send(["type":"session.close","event_id":UUID().uuidString]) }
        finish(nil)
        key = ""
    }

    private func finish(_ error: LiveError?) {
        watchdog?.cancel()
        initiating?.cancel()
        meterTask?.cancel()
        watchdog = nil
        initiating = nil
        meterTask = nil
        control?.close()
        control = nil
        stopVideo()
        client?.session.invalidateAndCancel()
        client = nil
        peer?.shutdown()
        peer = nil
        sessionID = nil
        muted = false
        updatingBackend = false
        activeDelegate = ""
        meter = 0
        issue = error
        phase = .idle
    }
}
