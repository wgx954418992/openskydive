import AppKit
import Foundation

/// Own the Rust worker until both cancellation and the last asynchronous dispatch have returned.
// Shared operations are a bounded Rust channel and atomic status/cancellation flags only.
final class InputDriver: @unchecked Sendable {
    private let handle: UnsafeMutableRawPointer

    init(_ target: ShareTarget, speed: Int) throws {
        guard let ptr = osd_open(target.pid, target.id, Int32(speed)) else { throw LiveError.control }
        handle = ptr
    }

    var status: Int32 { osd_status(handle) }
    var pointer: OSDPointer? {
        let sample = osd_pointer(handle)
        return sample.visible ? sample : nil
    }

    static func check(_ status: Int32) throws {
        switch status {
        case 1: return
        case 2: throw LiveError.access
        case 3: throw LiveError.interrupted
        case 4: throw LiveError.stale
        case 5: throw LiveError.invalidAction
        case 8: throw LiveError.review
        case 9: throw LiveError.focusChanged
        case 10: throw LiveError.frameExpired
        case 11: throw LiveError.screenChanged
        default: throw LiveError.control
        }
    }

    func checkGrant() throws { try Self.check(status) }

    func cancel() { osd_cancel(handle) }

    func execute(_ payload: Data) async throws {
        let code: Int32 = await withCheckedContinuation { resume in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let result = payload.withUnsafeBytes { bytes in
                    osd_execute(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
                }
                resume.resume(returning: result)
            }
        }
        try Self.check(code)
    }

    deinit { osd_destroy(handle) }
}

/// Only complete, successful sideband responses for this grant are eligible for local dispatch.
struct CommandQueue {
    struct Call {
        let id: String
        let started: TimeInterval
        // Invalid arguments still require a matching tool result. They must never reach the driver.
        let actions: [Object]?
    }

    private struct Response {
        let delegation: String
        let started = ProcessInfo.processInfo.systemUptime
        var calls: [Int: Call] = [:]
    }
    private var pending: [String: Response] = [:]
    private var seen: Set<String> = []

    mutating func revoke() {
        pending.removeAll()
    }

    private mutating func begin(_ id: String, for delegation: String) throws {
        guard !id.isEmpty, pending[id] == nil else { return }
        if pending.count >= 16 {
            let cutoff = ProcessInfo.processInfo.systemUptime - 60
            pending = pending.filter { $0.value.started > cutoff }
            guard pending.count < 16 else { throw LiveError.queueFull }
        }
        pending[id] = Response(delegation:delegation)
    }

    mutating func receive(_ envelope: Object) throws -> [Call]? {
        if envelope["type"] as? String == "session.delegation.created",
           let info = envelope["delegation"] as? Object, info["target"] as? String == "responses",
           let key = info["id"] as? String, let id = info["response_id"] as? String {
            try begin(id,for:key)
            return nil
        }
        guard envelope["type"] as? String == "response.event",
              let event = envelope["event"] as? Object, let type = event["type"] as? String else { return nil }
        let delegation = envelope["delegation_id"] as? String ?? ""
        let response = event["response"] as? Object
        let id = response?["id"] as? String ?? event["response_id"] as? String
        if type == "response.created" {
            if let id { try begin(id,for:delegation) }
            return nil
        }
        // An event without a response ID is unambiguous only for one in-flight response.
        let responseID: String
        if let id {
            responseID = id
        } else {
            let matches = pending.filter { $0.value.delegation == delegation }
            guard matches.count == 1, let key = matches.keys.first else { return nil }
            responseID = key
        }
        guard let active = pending[responseID], active.delegation == delegation else { return nil }
        switch type {
        case "response.output_item.done":
            guard let item = event["item"] as? Object, item["type"] as? String == "function_call",
                  item["name"] as? String == DesktopTool.name else { return nil }
            guard item["status"] as? String == "completed", let key = item["call_id"] as? String,
                  !key.isEmpty, key.utf8.count <= 256 else { return nil }
            guard seen.insert(key).inserted else { return nil }
            let index = event["output_index"] as? Int ?? active.calls.count
            guard index >= 0, active.calls.count < 64, active.calls[index] == nil else {
                pending[responseID] = nil
                throw LiveError.invalidAction
            }
            do {
                let actions = try DesktopTool.actions(item)
                pending[responseID]?.calls[index] = Call(id:key, started:active.started, actions:actions)
            } catch LiveError.invalidAction {
                pending[responseID]?.calls[index] = Call(id:key, started:active.started, actions:nil)
            } catch {
                pending[responseID] = nil
                throw error
            }
        case "response.failed", "response.incomplete", "response.cancelled":
            pending[responseID] = nil
        case "response.completed":
            pending[responseID] = nil
            guard response?["status"] as? String == "completed", id == responseID, !active.calls.isEmpty else { return nil }
            return active.calls.sorted { $0.key < $1.key }.map(\.value)
        default: break
        }
        return nil
    }
}

/// The trusted native sideband owns tool registration. The WebRTC data channel never enters this handler.
@MainActor
final class Control {
    enum State: Equatable { case off, preparing, enabled }
    private(set) var state = State.off {
        didSet {
            guard oldValue != state else { return }
            onState?(state)
        }
    }
    weak var log: ActivityLog?
    var onState: ((State) -> Void)?
    var onError: ((LiveError) -> Void)?
    private var socket: URLSessionWebSocketTask?
    private var monitor: Task<Void, Never>?
    private var receiver: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var execution: Task<Void, Never>?
    private var enabling: Task<Void, Never>?
    private var input: InputDriver?
    private weak var video: Video?
    private var updateID: String?
    private var queue = CommandQueue()
    private var invalidatedAt: TimeInterval = 0
    private var epoch = UUID()
    private var attached = false
    private var currentSource: Source?
    private var backendUpdate: (id: String, model: String, level: Reasoning, finish: (Bool) -> Void)?
    private var backendTimeout: Task<Void, Never>?

    func attach(_ network: OpenAI, id: String, key: String) {
        guard let url = URL(string: "wss://api.openai.com/v1/live/sessions/" + id + "/attach") else { return }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        let ws = network.session.webSocketTask(with: request)
        ws.maximumMessageSize = 8 * 1024 * 1024
        socket = ws
        network.onSocketOpened = { [weak self] opened in
            guard let self, self.socket === opened, !self.attached else { return }
            self.attached = true
            self.log?.add(tr("logConnected"))
            if let source = self.currentSource { self.sharing(source) }
            self.heartbeat = Task { [weak self, weak opened] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(15))
                        guard let opened, self?.socket === opened else { return }
                        do {
                            try await Self.ping(opened)
                        } catch LiveError.timeout {
                            guard self?.socket === opened, opened.state == .running else { throw LiveError.timeout }
                            self?.log?.add(tr("logPingRetry"), .warning)
                            try await Self.ping(opened)
                        }
                    } catch {
                        guard let opened, self?.socket === opened else { return }
                        self?.log?.failure(tr("logHeartbeat"), error)
                        self?.close()
                        self?.onError?(.sideband)
                        return
                    }
                }
            }
        }
        // 先收取旁路事件，握手通过 didOpen 确认，不能等第一个 pong 才开始读。
        ws.resume()
        receiver = Task { [weak self] in
            do {
                while !Task.isCancelled {
                    let received = try await ws.receive()
                    guard self?.socket === ws else { return }
                    let data: Data
                    switch received {
                    case .string(let text): data = Data(text.utf8)
                    case .data(let bytes): data = bytes
                    @unknown default: continue
                    }
                    guard let event = try JSONSerialization.jsonObject(with: data) as? Object else { continue }
                    try await self?.receive(event)
                }
            } catch {
                guard let self, self.socket === ws else { return }
                self.log?.failure("WebSocket", error)
                self.close()
                self.onError?(error as? LiveError ?? .sideband)
            }
        }
    }

    /// 断线或取消时，URLSession 可能为同一次 ping 再次回调。
    /// finish 只接受第一个终态，后续 pong、超时、错误均不能再次唤醒等待者。
    static func waitForPong(timeout: Duration = .seconds(8),
                            send: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        let (stream, result) = AsyncThrowingStream<Void, Error>.makeStream()
        let expiry = Task {
            try await Task.sleep(for: timeout)
            result.finish(throwing: LiveError.timeout)
        }
        defer {
            expiry.cancel()
            result.finish()
        }
        try Task.checkCancellation()
        send { error in result.finish(throwing: error) }
        var it = stream.makeAsyncIterator()
        _ = try await it.next()
        try Task.checkCancellation()
    }

    private static func ping(_ ws: URLSessionWebSocketTask) async throws {
        try await waitForPong { ws.sendPing(pongReceiveHandler: $0) }
    }

    static func backendChange(_ model: String, level: Reasoning, id: String) -> Object {
        let config: Object = ["model":model,"reasoning":["effort":level.rawValue]]
        return ["type":"session.update","event_id":id,
                "session":["delegation":["type":"responses","responses":config]]]
    }

    func changeBackend(_ model: String, level: Reasoning, finish: @escaping (Bool) -> Void) {
        guard attached, backendUpdate == nil, OpenAI.validModel(model) else { finish(false); return }
        let id = UUID().uuidString
        backendUpdate = (id, model, level, finish)
        backendTimeout = Task { [weak self] in
            do {
                try await self?.send(Self.backendChange(model, level:level, id:id))
                try await Task.sleep(for:.seconds(10))
                self?.log?.failure("session.update", LiveError.timeout)
            } catch is CancellationError { return }
            catch { self?.log?.failure("session.update", error) }
            if self?.backendUpdate?.id == id { self?.finishBackend(false) }
        }
    }

    private func finishBackend(_ success: Bool) {
        let pending = backendUpdate
        backendUpdate = nil
        backendTimeout?.cancel()
        backendTimeout = nil
        pending?.finish(success)
    }

    func enable(video: Video, speed: Int) throws {
        guard state == .off, let target = video.target, video.source == .screen else { throw LiveError.stale }
        guard attached else { throw LiveError.sideband }
        guard AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary),
              CGPreflightPostEventAccess() || CGRequestPostEventAccess(),
              CGPreflightListenEventAccess() || CGRequestListenEventAccess() else { throw LiveError.access }
        state = .preparing
        let grant = UUID()
        epoch = grant
        self.video = video
        enabling = Task { [weak self] in
            guard let self else { return }
            do {
                if !target.isDisplay {
                    guard let application = NSRunningApplication(processIdentifier: target.pid) else { throw LiveError.stale }
                    if !application.isActive { _ = application.activate(options: []) }
                    for _ in 0..<30 where !application.isActive {
                        try await Task.sleep(nanoseconds: 50_000_000)
                    }
                    guard application.isActive else { throw LiveError.stale }
                }
                guard self.epoch == grant else { return }
                let driver = try InputDriver(target, speed: speed)
                self.input = driver
                for _ in 0..<80 where driver.status == 0 {
                    try await Task.sleep(nanoseconds: 25_000_000)
                }
                try driver.checkGrant()
                guard self.epoch == grant else { return }
                let id = UUID().uuidString
                self.updateID = id
                let keys = target.isDisplay && target.id == CGMainDisplayID() ? DesktopTool.systemKeys : []
                let definition = DesktopTool.definition(width:video.dimensions.0,height:video.dimensions.1,search:keys)
                if !keys.isEmpty { self.log?.add(tr("logSearchKeys") + " · " + keys.joined(separator:"+")) }
                try await self.send(Self.tools([definition], id:id))
                try await Task.sleep(nanoseconds: 8_000_000_000)
                if self.updateID == id { throw LiveError.timeout }
            } catch {
                if self.epoch == grant { self.disable(error as? LiveError ?? .sideband) }
            }
        }
    }

    static func tools(_ tools: [Object], id: String) -> Object {
        return ["type":"session.update", "event_id":id, "session":[
            "delegation":["type":"responses","responses":["tools":tools]]
        ]]
    }

    private func receive(_ event: Object) async throws {
        let type = event["type"] as? String
        if type == "session.closed" { close(); return }
        if type == "error" || type == "response.event" || type == "session.delegation.failed" {
            log?.provider(event)
        }
        if type == "session.updated", let pending = backendUpdate, event["client_event_id"] as? String == pending.id {
            let delegation = (event["session"] as? Object)?["delegation"] as? Object
            let backend = delegation?["responses"] as? Object
            let level = (backend?["reasoning"] as? Object)?["effort"] as? String
            finishBackend(backend?["model"] as? String == pending.model && level == pending.level.rawValue)
            return
        }
        if type == "error" {
            let error = event["error"] as? Object
            let request = error?["client_event_id"] as? String ?? event["client_event_id"] as? String
            if let pending = backendUpdate, request == pending.id {
                finishBackend(false)
            } else if state == .preparing && (error?["code"] as? String == "responses_validation_failed" || (updateID != nil && request == updateID)) {
                disable(.response)
            } else if state == .enabled && error?["code"] as? String == "responses_validation_failed" {
                invalidateView()
                onError?(.response)
            }
            return
        }
        if type == "session.updated", let id = updateID, event["client_event_id"] as? String == id,
           state == .preparing, let driver = input {
            updateID = nil
            do { try driver.checkGrant() }
            catch { disable(error as? LiveError ?? .control); return }
            video?.bindControl(driver)
            state = .enabled
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    if Task.isCancelled { return }
                    do { try driver.checkGrant() }
                    catch { self?.disable(error as? LiveError ?? .control); return }
                }
            }
            let area = video?.target?.isDisplay == true ? "display" : "window"
            try await send(Self.context("Computer control is enabled for the shared \(area). Delegate explicitly requested actions immediately. You can operate the desktop while the user is speaking. Ordinary voice interruptions do not cancel authorized work. Do not announce this change."))
            return
        }
        guard state == .enabled else { return }
        // A speech interruption can discard one delegate response. The queue retires only
        // its uncommitted calls; the grant and other completed commands remain independent.
        let grant = epoch
        do {
            guard let calls = try queue.receive(event) else { return }
            // Keep receiving cancellation/disconnect events while the native worker is moving.
            let previous = execution
            execution = Task { [weak self] in
                await previous?.value
                guard let self, !Task.isCancelled, self.epoch == grant else { return }
                do {
                    for item in calls {
                        guard self.epoch == grant, !Task.isCancelled else { return }
                        try await self.execute(item, grant:grant)
                    }
                    guard self.epoch == grant, !Task.isCancelled else { return }
                    try await self.send(["type":"response.create","event_id":UUID().uuidString])
                } catch {
                    guard grant == self.epoch else { return }
                    if !(error is LiveError) { self.log?.failure(tr("logAction"), error) }
                    self.disable(error as? LiveError ?? .control)
                }
            }
        } catch let error as LiveError where error == .invalidAction || error == .queueFull {
            invalidateView()
            log?.add(error.message, .warning)
        } catch {
            if grant == epoch { disable(error as? LiveError ?? .control) }
        }
    }

    static func context(_ text: String) -> Object {
        ["type":"session.instructions.append","event_id":UUID().uuidString,"delegation_id":NSNull(),"content":text]
    }

    private func invalidateView() {
        invalidatedAt = ProcessInfo.processInfo.systemUptime
    }

    private func execute(_ item: CommandQueue.Call, grant: UUID) async throws {
        guard let driver = input, let video else { throw LiveError.stale }
        var notice = ""
        do {
            try driver.checkGrant()
            guard let actions = item.actions else { throw LiveError.invalidAction }
            let available = video.hasFrame
            guard grant == epoch, !Task.isCancelled else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let age = max(0,now - item.started)
            if available, item.started > invalidatedAt, age < 11.5 {
                let names = actions.compactMap { $0["type"] as? String }
                log?.add(tr("logAction") + " · " + names.joined(separator:" → "))
                let payload: Object = ["id":item.id, "actions":actions, "age":Int(age * 1000),
                                       "width":video.dimensions.0, "height":video.dimensions.1]
                try await driver.execute(JSONSerialization.data(withJSONObject:payload))
                guard grant == epoch else { return }
                // A rendered frame arrives every 33 ms while the desktop is changing.
                let elapsed = ProcessInfo.processInfo.systemUptime - now
                log?.add(tr("logDelivery") + " · " + String(Int(elapsed * 1000)) + " ms")
                try await Task.sleep(for:.milliseconds(36))
            } else {
                log?.add(LiveError.frameExpired.message, .warning)
                notice = "No inputs were sent. The previous view expired. Re-evaluate the requested step from this new frame. "
            }
        } catch LiveError.invalidAction {
            invalidateView()
            log?.add(LiveError.invalidAction.message, .warning)
            notice = "No inputs sent. The batch failed validation. Check coordinates, key names and text against this view. Use a different valid action. "
        } catch let error as LiveError where error == .focusChanged || error == .frameExpired {
            invalidateView()
            log?.add(error.message, .warning)
            notice = "Batch interrupted. The focus, hit target or view was no longer valid. Some inputs may have run. Check this image before continuing. Do not replay prior actions. "
        }
        guard grant == epoch, !Task.isCancelled else { return }
        try driver.checkGrant()
        let image: (url: String, width: Int, height: Int, pointer: CGPoint?)
        do {
            image = try await video.currentFrame()
        } catch {
            guard grant == epoch, !Task.isCancelled else { return }
            log?.failure(tr("logCapture"), error)
            try await Task.sleep(for:.milliseconds(120))
            guard grant == epoch else { return }
            image = try await video.currentFrame()
        }
        guard grant == epoch else { return }
        try driver.checkGrant()
        try await send(DesktopTool.result(id:item.id, image:image, notice:notice))
    }

    private func send(_ event: Object) async throws {
        guard let socket, attached else { throw LiveError.sideband }
        let data = try JSONSerialization.data(withJSONObject: event)
        try await socket.send(.string(String(decoding: data, as: UTF8.self)))
    }

    func sharing(_ source: Source) {
        currentSource = source
        guard attached else { return }
        let message: String
        switch source {
        case .voice:
            message = "Sharing is now off. Previous images are history, not the current view."
        case .screen:
            message = "The incoming video is now the user's shared desktop or window. Use its current frames to answer visual questions even when keyboard control is off."
        case .camera:
            message = "The incoming video is now a live camera. Answer from current frames."
        }
        Task { [weak self] in
            guard let self, self.currentSource == source else { return }
            do { try await self.send(Self.context(message + " Do not announce this change.")) }
            catch { if self.attached { self.log?.failure("session.instructions.append",error) } }
        }
    }

    func disable(_ error: LiveError? = nil) {
        let active = state != .off
        epoch = UUID()
        video?.bindControl(nil)
        input?.cancel()
        execution?.cancel()
        execution = nil
        input = nil
        video = nil
        enabling?.cancel()
        enabling = nil
        monitor?.cancel()
        monitor = nil
        updateID = nil
        queue.revoke()
        state = .off
        if active && attached {
            Task { [weak self] in
                try? await self?.send(Self.tools([], id: UUID().uuidString))
                try? await self?.send(Self.context("Computer control has stopped. Do not perform more actions. The user is in control."))
            }
        }
        if let error {
            log?.add(tr("logDisabled") + " · " + error.rawValue + " · " + error.message, .error)
            onError?(error)
        } else if active {
            log?.add(tr("logDisabled"))
        }
    }

    func close() {
        attached = false
        currentSource = nil
        finishBackend(false)
        disable()
        heartbeat?.cancel()
        heartbeat = nil
        receiver?.cancel()
        receiver = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
    }
}
