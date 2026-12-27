import AppKit
import AVFoundation
import ScreenCaptureKit
import WebRTC

enum Source: String, CaseIterable {
    case screen, camera, voice
}

struct ShareTarget: Equatable {
    let pid: Int32
    let id: CGWindowID
    let app: String
    var isDisplay: Bool { pid == 0 }
}

final class Video: NSObject, SCStreamDelegate, SCStreamOutput {
    let source: Source
    let track: RTCVideoTrack
    let overlay = PointerOverlay()
    private let rtc: RTCVideoSource
    private let capturer: RTCVideoCapturer
    private var device: RTCCameraVideoCapturer?
    private var stream: SCStream?
    private(set) var dimensions = (0, 0)
    private let queue = DispatchQueue(label: "com.mayoubang.openskydive.screen", qos: .userInitiated)
    private var closed = false
    var onFailure: ((Error) -> Void)?
    // Only the capture queue owns the last unmarked frame and the animation timer.
    private var lastScreen: CVPixelBuffer?
    private var lastPointer: OSDPointer?
    private var pointerTimer: DispatchSourceTimer?
    private var stopped = false
    private(set) var target: ShareTarget?

    init(_ source: Source) {
        self.source = source
        rtc = Peer.factory.videoSource(forScreenCast: source == .screen)
        track = Peer.factory.videoTrack(with: rtc, trackId: UUID().uuidString)
        capturer = RTCVideoCapturer(delegate: rtc)
    }

    static func size(width: Double, height: Double) -> (Int, Int)? {
        guard width.isFinite, height.isFinite, width >= 2, height >= 2 else { return nil }
        // WebRTC M150 advertises H.264 level 3.1. Even a partially filled 16x16 block
        // counts toward the 3,600-block limit. Fit the largest aspect-preserving frame.
        var ratio = 0.0
        for columns in 1...90 {
            let rows = min(90, 3600 / columns)
            ratio = max(ratio, min(1, Double(columns * 16) / width, Double(rows * 16) / height))
        }
        return (max(2, Int(width * ratio) / 2 * 2), max(2, Int(height * ratio) / 2 * 2))
    }

    @MainActor func startDesktop() async throws {
        guard CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess() else {
            throw LiveError.screenPermission
        }
        try Task.checkCancellation()
        let list = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly:true)
        try Task.checkCancellation()
        guard !closed, let display = list.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
            throw LiveError.screen
        }
        // Exclude this app's preview, credential field, logs and native pointer panel.
        let own = list.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        guard !own.isEmpty else { throw LiveError.screen }
        let filter = SCContentFilter(display:display, excludingApplications:own, exceptingWindows:[])
        try await start(filter)
        target = ShareTarget(pid:0, id:display.displayID, app:tr("screen"))
    }

    @MainActor func start(_ filter: SCContentFilter) async throws {
        guard !closed, let (width, height) = Self.size(
            width: filter.contentRect.width * Double(filter.pointPixelScale),
            height: filter.contentRect.height * Double(filter.pointPixelScale)
        ) else { throw LiveError.screen }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.queueDepth = 3
        config.showsCursor = true
        config.ignoreShadowsSingleWindow = true
        config.capturesAudio = false
        if #available(macOS 15.2, *), filter.style == .window, filter.includedWindows.count == 1,
           let chosen = filter.includedWindows.first, let owner = chosen.owningApplication,
           owner.processID > 0, owner.processID != ProcessInfo.processInfo.processIdentifier {
            target = ShareTarget(pid: owner.processID, id: chosen.windowID, app: owner.applicationName)
        } else if #available(macOS 15.2, *), filter.style == .display, filter.includedDisplays.count == 1,
                  let display = filter.includedDisplays.first {
            let name = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
            }?.localizedName ?? NSLocalizedString("display", comment: "")
            target = ShareTarget(pid: 0, id: display.displayID, app: name)
        }
        dimensions = (width,height)
        let screen = SCStream(filter: filter, configuration: config, delegate: self)
        stream = screen
        try screen.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await screen.startCapture()
        if closed {
            try? await screen.stopCapture()
            throw CancellationError()
        }
    }

    @MainActor func startCamera() async throws {
        guard await AVCaptureDevice.requestAccess(for: .video), !closed,
              let device = RTCCameraVideoCapturer.captureDevices().first else { throw LiveError.camera }
        let formats = RTCCameraVideoCapturer.supportedFormats(for: device)
        let candidates = formats.filter { format in
            format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 24 && $0.maxFrameRate >= 24 }
        }
        func score(_ format: AVCaptureDevice.Format) -> Int {
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return abs(Int(size.width) - 1280) + abs(Int(size.height) - 720)
        }
        guard let format = (candidates.isEmpty ? formats : candidates).min(by: { score($0) < score($1) }),
              let range = format.videoSupportedFrameRateRanges.first else { throw LiveError.camera }
        let rate = Int(min(max(24, range.minFrameRate), range.maxFrameRate))
        let pixels = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        if let (width, height) = Self.size(width: Double(pixels.width), height: Double(pixels.height)) {
            rtc.adaptOutputFormat(toWidth: Int32(width), height: Int32(height), fps: Int32(rate))
        }
        let camera = RTCCameraVideoCapturer(delegate: rtc)
        self.device = camera
        NotificationCenter.default.addObserver(self, selector: #selector(cameraFailed),
            name: AVCaptureSession.runtimeErrorNotification, object: camera.captureSession)
        try await withCheckedThrowingContinuation { (resume: CheckedContinuation<Void, Error>) in
            camera.startCapture(with: device, format: format, fps: rate) { error in
                if let error { resume.resume(throwing: error) }
                else { resume.resume() }
            }
        }
        if closed {
            await camera.stopCapture()
            throw CancellationError()
        }
    }

    @objc private func cameraFailed() {
        DispatchQueue.main.async { [weak self] in self?.onFailure?(LiveError.camera) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in self?.onFailure?(error) }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, let state = SCFrameStatus(rawValue:raw), !stopped else { return }
        if state == .idle { return }
        guard state == .complete, let pixels = sample.imageBuffer,
              CVPixelBufferGetWidth(pixels) == dimensions.0, CVPixelBufferGetHeight(pixels) == dimensions.1 else {
            lastScreen = nil
            return
        }
        lastScreen = pixels
        drawScreen()
    }

    // Static windows do not emit frames for movements of a separately composited cursor.
    private func drawScreen(onlyIfMoved: Bool = false) {
        guard let pixels = lastScreen, !stopped else { return }
        let pointer = overlay.sample
        if onlyIfMoved, lastPointer?.x == pointer?.x, lastPointer?.y == pointer?.y,
           lastPointer?.down == pointer?.down { return }
        lastPointer = pointer
        push(overlay.video(pixels, cursor:pointer), at:CMClockGetTime(CMClockGetHostTimeClock()))
    }

    func refresh() {
        queue.async { [weak self] in self?.drawScreen() }
    }

    func bindControl(_ driver: InputDriver?) {
        overlay.bind(driver)
        let enabled = driver != nil
        queue.async { [weak self] in
            guard let self else { return }
            self.pointerTimer?.cancel()
            self.pointerTimer = nil
            self.drawScreen()
            guard enabled, !self.stopped else { return }
            let timer = DispatchSource.makeTimerSource(queue:self.queue)
            timer.schedule(deadline:.now(), repeating:.milliseconds(33), leeway:.milliseconds(3))
            timer.setEventHandler { [weak self] in self?.drawScreen(onlyIfMoved:true) }
            self.pointerTimer = timer
            timer.resume()
        }
    }

    func push(_ pixels: CVPixelBuffer, at timestamp: CMTime) {
        guard timestamp.isNumeric else { return }
        let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: pixels), rotation: ._0,
            timeStampNs: CMTimeConvertScale(timestamp, timescale: 1_000_000_000, method: .default).value)
        rtc.capturer(capturer, didCapture: frame)
    }

    // Retain the buffer only while the queue still owns this share. Encode outside
    // the capture queue so result delivery cannot hold up the next WebRTC frame.
    private var latestPixels: CVPixelBuffer? {
        queue.sync { stopped ? nil : lastScreen }
    }

    var hasFrame: Bool { latestPixels != nil }

    /// 工具回执与预览使用同一条视频轨的像素和坐标，不再发起单独的屏幕采集。
    func currentFrame() async throws -> (url: String, width: Int, height: Int, pointer: CGPoint?) {
        try Task.checkCancellation()
        guard let pixels = latestPixels, let (jpeg,point) = overlay.jpeg(pixels,cursor:overlay.sample) else {
            throw LiveError.screen
        }
        return ("data:image/jpeg;base64," + jpeg.base64EncodedString(),
                CVPixelBufferGetWidth(pixels),CVPixelBufferGetHeight(pixels),point)
    }

    func stop() {
        guard !closed else { return }
        closed = true
        overlay.bind(nil)
        queue.async { [weak self] in
            self?.stopped = true
            self?.pointerTimer?.cancel()
            self?.pointerTimer = nil
            self?.lastScreen = nil
        }
        track.isEnabled = false
        onFailure = nil
        NotificationCenter.default.removeObserver(self)
        device?.stopCapture()
        device = nil
        stream?.stopCapture(completionHandler: nil)
        stream = nil
    }
}
