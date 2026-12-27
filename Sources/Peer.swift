import Foundation
import WebRTC

/// One peer per Live call. Device capture and audio playback are provided by native WebRTC.
final class Peer: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let encoders = RTCDefaultVideoEncoderFactory()
        if let h264 = RTCDefaultVideoEncoderFactory.supportedCodecs().first(where: { $0.name.uppercased() == "H264" }) {
            encoders.preferredCodec = h264
        }
        return RTCPeerConnectionFactory(encoderFactory: encoders, decoderFactory: RTCDefaultVideoDecoderFactory())
    }()

    private(set) var connection: RTCPeerConnection?
    private(set) var channel: RTCDataChannel?
    private var microphone: RTCAudioTrack?
    private(set) var videoSender: RTCRtpSender?
    var onEvent: ((Object) -> Void)?
    var onLost: (() -> Void)?
    var onChannel: ((RTCDataChannel) -> Void)?
    var onAudioLevel: ((Double) -> Void)?
    private var disconnect: DispatchWorkItem?

    static func make(_ delegate: RTCPeerConnectionDelegate) throws -> RTCPeerConnection {
        let settings = RTCConfiguration()
        settings.sdpSemantics = .unifiedPlan
        settings.bundlePolicy = .maxBundle
        settings.continualGatheringPolicy = .gatherOnce
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = factory.peerConnection(with: settings, constraints: constraints, delegate: delegate) else {
            throw LiveError.media
        }
        return peer
    }

    @MainActor func offer(microphoneEnabled: Bool = true) async throws -> String {
        let pc = try Self.make(self)
        connection = pc
        if microphoneEnabled {
            let track = Self.factory.audioTrack(withTrackId: "voice")
            microphone = track
            guard pc.add(track, streamIds: ["live"]) != nil else { throw LiveError.media }
        } else {
            // Loopback tests only negotiate audio, without starting a device.
            guard pc.addTransceiver(of: .audio) != nil else { throw LiveError.media }
        }
        let config = RTCRtpTransceiverInit()
        config.direction = .sendOnly
        guard let video = pc.addTransceiver(of: .video, init: config),
              let events = pc.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration()) else {
            throw LiveError.media
        }
        // An encoder preference does not constrain SDP. Screen content may otherwise switch to VP8.
        let codecs = Self.factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo).codecs
        let h264 = codecs.filter { $0.name.caseInsensitiveCompare("H264") == .orderedSame }
        guard !h264.isEmpty else { throw LiveError.negotiation }
        try video.setCodecPreferences(h264, error: ())
        videoSender = video.sender
        channel = events
        events.delegate = self
        let offer = try await pc.offer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        try Task.checkCancellation()
        try await pc.setLocalDescription(offer)
        return try await Self.gather(pc)
    }

    static func gather(_ pc: RTCPeerConnection) async throws -> String {
        let timeout = ContinuousClock.now + .seconds(9)
        while pc.iceGatheringState != .complete {
            guard ContinuousClock.now < timeout else { throw LiveError.ice }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        try Task.checkCancellation()
        guard let description = pc.localDescription else { throw LiveError.negotiation }
        return description.sdp
    }

    @MainActor func accept(_ sdp: String) async throws {
        guard let pc = connection else { throw LiveError.media }
        try await pc.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
    }

    /// A local preview proves capture only. Wait for the new sender to actually transmit H.264.
    @MainActor func publish(_ track: RTCVideoTrack, onAttached: () -> Void = {}) async throws {
        guard let pc = connection, let sender = videoSender else { throw LiveError.media }
        let baseline = await Self.sentBytes(pc)
        try Task.checkCancellation()
        guard connection === pc else { throw CancellationError() }
        sender.track = track
        guard sender.track?.trackId == track.trackId else { throw LiveError.noVideo }
        onAttached()
        let deadline = ContinuousClock.now + .seconds(7)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(150))
            guard connection === pc, sender.track?.trackId == track.trackId else { throw CancellationError() }
            let current = await Self.sentBytes(pc)
            try Task.checkCancellation()
            if current.contains(where: { $0.value > (baseline[$0.key] ?? 0) }) { return }
        }
        throw LiveError.noVideo
    }

    private static func sentBytes(_ peer: RTCPeerConnection) async -> [String: UInt64] {
        let report = await peer.statistics()
        var bytes: [String: UInt64] = [:]
        for (id, entry) in report.statistics where entry.type == "outbound-rtp" && entry.values["kind"] as? String == "video" {
            guard let codecID = entry.values["codecId"] as? String,
                  let mime = report.statistics[codecID]?.values["mimeType"] as? String,
                  mime.lowercased() == "video/h264",
                  let count = entry.values["bytesSent"] as? NSNumber else { continue }
            bytes[id] = count.uint64Value
        }
        return bytes
    }

    func mute(_ value: Bool) {
        microphone?.isEnabled = !value
    }

    @discardableResult
    func send(_ event: Object) -> Bool {
        guard let channel, channel.readyState == .open,
              let data = try? JSONSerialization.data(withJSONObject: event) else { return false }
        return channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func updateMeter() {
        connection?.statistics { [weak self] report in
            var level = 0.0
            for stat in report.statistics.values where stat.values["kind"] as? String == "audio" {
                guard stat.type == "media-source" || stat.type == "inbound-rtp" else { continue }
                level = max(level, (stat.values["audioLevel"] as? NSNumber)?.doubleValue ?? 0)
            }
            let sample = level
            DispatchQueue.main.async { self?.onAudioLevel?(sample) }
        }
    }

    func shutdown() {
        disconnect?.cancel()
        onEvent = nil
        onLost = nil
        onAudioLevel = nil
        onChannel = nil
        microphone?.isEnabled = false
        videoSender?.track = nil
        channel?.delegate = nil
        channel?.close()
        connection?.delegate = nil
        connection?.close()
        channel = nil
        connection = nil
        microphone = nil
        videoSender = nil
    }

    func dataChannelDidChangeState(_ channel: RTCDataChannel) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.channel === channel else { return }
            if channel.readyState == .closed { self.onLost?() }
        }
    }

    func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard buffer.data.count < 4 * 1024 * 1024,
              let event = try? JSONSerialization.jsonObject(with: buffer.data) as? Object else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.channel === channel else { return }
            self.onEvent?(event)
        }
    }

    func peerConnection(_ pc: RTCPeerConnection, didChange stateChanged: RTCPeerConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.connection === pc else { return }
            self.disconnect?.cancel()
            if stateChanged == .failed || stateChanged == .closed {
                self.onLost?()
            } else if stateChanged == .disconnected {
                let work = DispatchWorkItem { [weak self, weak pc = pc] in
                    if pc?.connectionState == .disconnected { self?.onLost?() }
                }
                self.disconnect = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
            }
        }
    }

    func peerConnection(_ pc: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        DispatchQueue.main.async { [weak self] in self?.onChannel?(dataChannel) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}
