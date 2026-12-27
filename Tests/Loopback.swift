import AppKit
import Foundation
import WebRTC

enum Failure: Error { case check(String) }

func expect(_ ok: Bool, _ message: String) throws {
    if !ok { throw Failure.check(message) }
}

final class Sink: NSObject, RTCVideoRenderer {
    private let lock = NSLock()
    private var decoded = 0
    private var foundMarker = false
    var receivedMarker: Bool { lock.withLock { foundMarker } }
    var count: Int { lock.withLock { decoded } }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, frame.width > 0, frame.height > 0 else { return }
        let buffer = frame.buffer.toI420()
        let x = Int(buffer.width) / 4
        let y = 3 * Int(buffer.height) / 4
        var black = 0
        var white = 0
        for i in 0..<18 {
            for j in 0..<18 {
                let value = buffer.dataY[(y+i)*Int(buffer.strideY) + x+j]
                if value < 27 { black += 1 }
                if value > 140 { white += 1 }
            }
        }
        lock.withLock {
            decoded += 1
            if black > 35 && white > 6 { foundMarker = true }
        }
    }
}

@main
struct Loopback {
    static func main() async {
        do {
            try messages()
            try await pongs()
            try toolContract()
            try logsAndModels()
            try await run()
            print("PASS OpenSkydive offline tests")
        } catch {
            print("FAIL",error)
            exit(1)
        }
    }

    /// URLSession can deliver another completion during close, after a successful pong.
    @MainActor static func pongs() async throws {
        try await Control.waitForPong { reply in
            reply(nil)
            reply(LiveError.disconnected)
        }
        do {
            try await Control.waitForPong { reply in
                reply(LiveError.disconnected)
                reply(nil)
            }
            throw Failure.check("lost first error")
        } catch LiveError.disconnected {}
        var late: (@Sendable (Error?) -> Void)?
        do {
            try await Control.waitForPong(timeout: .milliseconds(10)) { late = $0 }
            throw Failure.check("missing heartbeat timeout")
        } catch LiveError.timeout {}
        late?(nil)
        late?(LiveError.sideband)
        let pending = Task { @MainActor in
            try await Control.waitForPong { _ in }
        }
        await Task.yield()
        pending.cancel()
        do {
            try await pending.value
            throw Failure.check("cancel must stop ping")
        } catch is CancellationError {}
        for _ in 0..<100 {
            try await Control.waitForPong { reply in
                reply(nil)
                DispatchQueue.global().async { reply(LiveError.disconnected) }
            }
        }
        print("PASS duplicate pong, first error, timeout, late callback, cancellation and 100 deferred errors")
    }

    @MainActor static func toolContract() throws {
        let definition = DesktopTool.definition(width:1184,height:768,search:["CMD","SHIFT","F"])
        let update = Control.tools([definition],id:"enable")
        let session = update["session"] as? Object
        let delegation = session?["delegation"] as? Object
        let config = delegation?["responses"] as? Object
        let tools = config?["tools"] as? [Object]
        try expect(tools?.count == 1 && tools?.first?["type"] as? String == "function", "registered tool type")
        try expect(tools?.first?["name"] as? String == DesktopTool.name && JSONSerialization.isValidJSONObject(update), "tool schema")
        let parameters = tools?.first?["parameters"] as? Object
        let fields = parameters?["properties"] as? Object
        let actions = fields?["actions"] as? Object
        let items = actions?["items"] as? Object
        let variants = items?["anyOf"] as? [Object] ?? []
        let kinds = variants.compactMap { variant -> String? in
            let properties = variant["properties"] as? Object
            let type = properties?["type"] as? Object
            return (type?["enum"] as? [String])?.first
        }
        let allowed = ["move","click","double_click","scroll","drag","keypress","type","wait","handoff"]
        try expect(variants.count == allowed.count && Set(kinds) == Set(allowed), "generic desktop actions only")
        let description = definition["description"] as? String ?? ""
        try expect(description.contains("1184 x 768") && description.contains("SHIFT"),"stream dimensions and configured shortcut")
        try expect(!description.lowercased().contains("screenshot"),"no separate capture step")
        let result = DesktopTool.result(id:"lookup",image:("data:image/jpeg;base64,AA==",640,360,CGPoint(x:128,y:250)))
        let item = result["item"] as? Object
        let output = item?["output"] as? [Object]
        try expect(item?["call_id"] as? String == "lookup" && item?["type"] as? String == "function_call_output", "matching output")
        try expect(output?.last?["type"] as? String == "input_image", "image output")
        try expect((output?.first?["text"] as? String)?.contains("(128, 250)") == true,"hotspot in model coordinates")
        let cursor = OSDPointer(x:0.25,y:0.75,down:false,visible:true)
        try expect(PointerOverlay.pixel(cursor,width:1280,height:720) == CGPoint(x:320,y:540),"video hotspot")
        try expect(PointerOverlay.pixel(cursor,width:1440,height:900) == CGPoint(x:360,y:675),"video frame hotspot")
        do {
            _ = try DesktopTool.actions(["arguments":#"{"actions":[{"type":"click"},{"type":"handoff"}]}"#])
            throw Failure.check("handoff must stop the entire batch")
        } catch LiveError.review {}
        print("PASS desktop tool registration, image output and handoff")
    }

    @MainActor static func logsAndModels() throws {
        for bad in ["","bad model","token\n","sk-test-sample","https://invalid.test"] {
            try expect(!OpenAI.validModel(bad),"invalid model accepted")
        }
        let change = Control.backendChange(OpenAI.terra,level:.xhigh,id:"next")
        let config = ((change["session"] as? Object)?["delegation"] as? Object)?["responses"] as? Object
        try expect(change["type"] as? String == "session.update" && config?["model"] as? String == "gpt-6.1-terra","delegate switch")
        try expect(config?["tools"] == nil && (config?["reasoning"] as? Object)?["effort"] as? String == "xhigh","preserve tools")
        let log = ActivityLog()
        let error: Object = ["type":"error","event_id":"first","error":["code":"model_not_found","param":"delegation.responses.model",
                                                                      "message":"sk-test-example sensitive text"]]
        log.provider(error)
        log.provider(error)
        log.provider(["type":"session.input_transcript.delta","delta":"private input"])
        log.provider(["type":"response.event","event":["type":"response.failed","response":["error":["code":"tool_failed"]]]])
        try expect(log.entries.count == 2 && log.entries.first?.text.contains("model_not_found") == true &&
                   log.entries.last?.text.contains("tool_failed") == true, "log error deduplication")
        try expect(!log.entries.contains { $0.text.contains("sensitive") || $0.text.contains("sk-") }, "log leaked data")
        for n in 0..<204 { log.add(String(n)) }
        try expect(log.entries.count == 200 && log.entries.first?.text == "4","bounded log")
        log.clear()
        try expect(log.entries.isEmpty,"clear log")
        print("PASS Terra update, model IDs, API and delegate errors, log limits and privacy")
    }

    static func messages() throws {
        var captions = Captions()
        let first: Object = ["type":"session.input_transcript.delta", "start_ms":0,"end_ms":230,"event_id":"v1","delta":"Hello "]
        let second: Object = ["type":"session.input_transcript.delta", "start_ms":231,"end_ms":480,"event_id":"v2","delta":"世界"]
        try expect(captions.append(second) && captions.append(first) && !captions.append(first), "caption IDs")
        try expect(captions.latest(input:true) == "Hello 世界", "caption order")
        var queue = CommandQueue()
        func event(_ type: String, item: Object? = nil, id: String = "r") -> Object {
            var part: Object = ["type":"response." + type, "response":["id":id, "status":"completed"]]
            if let item { part["item"] = item }
            return ["type":"response.event","event":part,"delegation_id":"d"]
        }
        let item: Object = ["type":"function_call","name":DesktopTool.name,"call_id":"call1","status":"completed",
                            "arguments":#"{"actions":[{"type":"wait"}]}"#]
        try expect(try queue.receive(event("output_item.done",item:item)) == nil,"orphan")
        _ = try queue.receive(event("created"))
        _ = try queue.receive(event("output_item.done",item:item))
        try expect(try queue.receive(event("completed",id:"old")) == nil,"other response")
        try expect(try queue.receive(event("completed"))?.first?.id == "call1","completed action")
        queue.revoke()
        _ = try queue.receive(event("created"))
        _ = try queue.receive(event("output_item.done",item:item))
        try expect(try queue.receive(event("completed")) == nil,"duplicate")
        _ = try queue.receive(["type":"session.delegation.created", "delegation":["id":"d","target":"responses","response_id":"r"]])
        var revoked = item
        revoked["call_id"] = "canceled-call"
        _ = try queue.receive(event("output_item.done",item:revoked))
        queue.revoke()
        try expect(try queue.receive(event("completed")) == nil,"revoked before completion")
        var other = item
        other["call_id"] = "call2"
        _ = try queue.receive(event("created"))
        _ = try queue.receive(event("output_item.done",item:other))
        _ = try queue.receive(event("cancelled"))
        try expect(try queue.receive(event("completed")) == nil,"cancelled")
        var malformed = item
        malformed["call_id"] = "bad-arguments"
        malformed["arguments"] = #"{"actions":[]}"#
        _ = try queue.receive(event("created"))
        _ = try queue.receive(event("output_item.done",item:malformed))
        let invalid = try queue.receive(event("completed"))?.first
        try expect(invalid?.id == "bad-arguments" && invalid?.actions == nil,"report rejected call without dispatch")
        other["call_id"] = "next-call"
        _ = try queue.receive(event("created"))
        _ = try queue.receive(event("output_item.done",item:other))
        try expect(try queue.receive(event("completed"))?.first?.actions?.count == 1,"continue after rejected call")
        other["call_id"] = "call3"
        other["pending_safety_checks"] = [["id":"review1"]]
        _ = try queue.receive(event("created"))
        do {
            _ = try queue.receive(event("output_item.done",item:other))
            throw Failure.check("safety review")
        } catch LiveError.review {}
        try expect(Video.size(width:3840,height:2160)?.0 == 1280 && Video.size(width:3840,height:2160)?.1 == 720,"size")
        try expect(Video.size(width:0,height:720) == nil,"invalid size")
        for (w,h) in [(1200,768),(1200,784),(1200,884),(3024,1964),(1680,1050),(5120,1440),(1080,1920),(768,1024)] {
            guard let (width,height) = Video.size(width: Double(w),height:Double(h)) else { throw Failure.check("missing size") }
            try expect(width % 2 == 0 && height % 2 == 0 && ((width+15)/16)*((height+15)/16) <= 3600, "exceeds H.264 frame limit")
            try expect(abs(Double(width)/Double(w)-Double(height)/Double(h)) <= 2 / Double(min(w,h)), "aspect ratio changed")
        }
        var turns = CommandQueue()
        _ = try turns.receive(event("created"))
        _ = try turns.receive(event("output_item.done",item:item))
        _ = try turns.receive(["type":"session.input_transcript.delta","delta":"continue"])
        _ = try turns.receive(["type":"response.event","delegation_id":"speech","event":["type":"response.cancelled"]])
        try expect(try turns.receive(event("completed"))?.first?.id == "call1", "unrelated speech must not cancel actions")
        var concurrent = CommandQueue()
        func output(_ id: String, call: String, index: Int) -> Object {
            var next = item
            next["call_id"] = call
            return ["type":"response.event","delegation_id":"d",
                    "event":["type":"response.output_item.done","response_id":id,"output_index":index,"item":next]]
        }
        _ = try concurrent.receive(event("created",id:"a"))
        _ = try concurrent.receive(event("created",id:"b"))
        _ = try concurrent.receive(output("a",call:"second",index:2))
        _ = try concurrent.receive(output("b",call:"separate",index:0))
        _ = try concurrent.receive(output("a",call:"first",index:1))
        _ = try concurrent.receive(output("a",call:"first",index:1))
        try expect(try concurrent.receive(event("completed",id:"b"))?.map(\.id) == ["separate"],"response isolation")
        try expect(try concurrent.receive(event("completed",id:"a"))?.map(\.id) == ["first","second"],"output index ordering")
        print("PASS concurrent responses, ordered calls and duplicates")
        var longCall = CommandQueue()
        for index in 0..<530 {
            var action = item
            action["call_id"] = "long-\(index)"
            _ = try longCall.receive(event("created"))
            _ = try longCall.receive(event("output_item.done",item:action))
            try expect(try longCall.receive(event("completed"))?.first?.id == "long-\(index)", "unexpected long-session shutdown")
        }
        print("PASS 530 consecutive tool responses")
        print("PASS transcript order, cancellation, deduplication, safety checks and video scaling")
    }

    @MainActor static func run() async throws {
        let a = Peer()
        let b = Peer()
        let remote = try Peer.make(b)
        var dataChannel: RTCDataChannel?
        var gotEvent = false
        b.onChannel = { dataChannel = $0 }
        a.onEvent = { event in
            if event["type"] as? String == "session.started" { gotEvent = true }
        }
        defer {
            a.shutdown()
            remote.close()
        }
        let sdp = try await a.offer(microphoneEnabled:false)
        for effort in Reasoning.allCases {
            let config = OpenAI.backend(effort)
            try expect(config["model"] as? String == "gpt-6.3-astra", "wrong delegate")
            try expect((config["reasoning"] as? Object)?["effort"] as? String == effort.rawValue, "wrong effort")
        }
        let custom = try OpenAI.request(key:"local-test",offer:sdp,reasoning:.low,voice:"test-voice",delegate:OpenAI.terra)
        let bodyJSON = try JSONSerialization.jsonObject(with:custom.httpBody!) as? Object
        let session = bodyJSON?["session"] as? Object
        let backend = (session?["delegation"] as? Object)?["responses"] as? Object
        try expect(session?["model"] as? String == "test-voice" && backend?["model"] as? String == "gpt-6.1-terra","custom session models")
        let request = try OpenAI.request(key: "local-test-not-a-credential",offer:sdp,reasoning:.medium)
        guard let body = request.httpBody, let input = try JSONSerialization.jsonObject(with:body) as? Object else {
            throw Failure.check("missing request")
        }
        try expect(request.httpMethod == "POST" && request.url?.absoluteString == "https://api.openai.com/v1/live/sessions", "endpoint")
        try expect((input["session"] as? Object)?["model"] as? String == "gpt-live-1.2", "model")
        try expect((input["transport"] as? Object)?["sdp"] as? String == sdp, "offer")
        try expect(!String(decoding:body,as:UTF8.self).contains("local-test-not-a-credential"),"key in body")
        do {
            _ = try OpenAI.answer(Data(),status:401)
            throw Failure.check("401")
        } catch LiveError.invalidKey {}
        do {
            _ = try OpenAI.answer(Data(#"{"error":{"code":"credit_balance_exhausted","type":"insufficient_quota"}}"#.utf8),status:429)
            throw Failure.check("missing quota error")
        } catch LiveError.credit {}
        do {
            _ = try OpenAI.answer(Data(),status:429)
            throw Failure.check("missing rate limit")
        } catch LiveError.limited {}
        try await remote.setRemoteDescription(RTCSessionDescription(type:.offer,sdp:sdp))
        let answer = try await remote.answer(for:RTCMediaConstraints(mandatoryConstraints:nil,optionalConstraints:nil))
        try await remote.setLocalDescription(answer)
        let remoteSDP = try await Peer.gather(remote)
        let json = try JSONSerialization.data(withJSONObject:["session":["id":"live_stub"],"transport":["type":"webrtc","sdp":remoteSDP]])
        let reply = try OpenAI.answer(json,status:201)
        try await a.accept(reply.sdp)
        print("PASS offer/answer, audio m-line, H.264, data channel, masked credentials and 401")
        for _ in 0..<160 {
            if dataChannel?.readyState == .open { break }
            try await Task.sleep(nanoseconds:50_000_000)
        }
        guard let dataChannel, dataChannel.readyState == .open else { throw Failure.check("RTC channel") }
        let started = try JSONSerialization.data(withJSONObject:["type":"session.started"])
        try expect(dataChannel.sendData(RTCDataBuffer(data:started,isBinary:false)), "send data")
        guard let track = remote.receivers.compactMap({$0.track as? RTCVideoTrack}).first else {
            throw Failure.check("remote video")
        }
        let sink = Sink()
        track.add(sink)
        defer { track.remove(sink) }
        for source in [Source.screen,.camera] {
            let video = Video(source)
            let publishing = Task { try await a.publish(video.track) }
            let before = sink.count
            let (width,height) = source == .screen ? Video.size(width:1200,height:884)! : (640,360)
            for step in 0..<80 {
                var sample: CVPixelBuffer?
                let code = CVPixelBufferCreate(nil,width,height,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    [kCVPixelBufferIOSurfacePropertiesKey:[:]] as CFDictionary,&sample)
                guard code == 0, let sample else { throw Failure.check("pixel buffer") }
                CVPixelBufferLockBaseAddress(sample,[])
                for plane in 0..<2 {
                    memset(CVPixelBufferGetBaseAddressOfPlane(sample,plane),plane == 0 ? Int32(80+step*2) : 128,
                           CVPixelBufferGetBytesPerRowOfPlane(sample,plane)*CVPixelBufferGetHeightOfPlane(sample,plane))
                }
                CVPixelBufferUnlockBaseAddress(sample,[])
                let cursor = OSDPointer(x:0.25,y:0.75,down:false,visible:true)
                let pixels = source == .screen ? video.overlay.video(sample,cursor:cursor) : sample
                video.push(pixels, at:CMClockGetTime(CMClockGetHostTimeClock()))
                try await Task.sleep(nanoseconds:65_000_000)
                if sink.count-before >= 4 { break }
            }
            try await publishing.value
            if source == .screen {
                try expect(sink.receivedMarker, "missing pointer at the expected hotspot in decoded H.264")
                print("PASS black and white pointer in received H.264 video")
            }
            a.videoSender?.track = nil
            video.stop()
            print("decoded",source.rawValue,sink.count-before)
            try expect(sink.count-before >= 4, "missing remote frames")
        }
        let report = await remote.statistics()
        let codecs = report.statistics.values.filter { $0.type == "inbound-rtp" && $0.values["kind"] as? String == "video" }
            .compactMap { $0.values["codecId"] as? String }
            .compactMap { report.statistics[$0]?.values["mimeType"] as? String }
        print("RTC received video codecs", codecs)
        try expect(codecs.contains(where: { $0.lowercased() == "video/h264" }), "H.264 delivery")
        try expect(gotEvent && a.connection?.connectionState == .connected,"same live connection")
        print("PASS synthetic screen/camera replacement and live events")
    }
}
