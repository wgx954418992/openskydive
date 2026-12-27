import AppKit
import ScreenCaptureKit
import WebRTC

private final class Pad: NSView {
    var clicked = false
    var dragged = false
    var released = false
    var scrolled = false
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        clicked = clicked || NSPointInRect(p, bounds)
    }
    override func mouseDragged(with event: NSEvent) { dragged = dragged || abs(event.locationInWindow.x - 460) < 1 }
    override func mouseUp(with event: NSEvent) { released = true }
    override func scrollWheel(with event: NSEvent) { scrolled = event.scrollingDeltaY < 0 }
}

@main
struct WindowTest {
    @MainActor static func fixture(_ folder: URL) {
        let w = NSWindow(contentRect: NSRect(x:0,y:0,width:580,height:360),styleMask:[.titled],backing:.buffered,defer:false)
        w.title = "OpenSkydive · Input test"
        let pad = Pad(frame: NSRect(x:24,y:20,width:532,height:236))
        pad.wantsLayer = true
        pad.layer?.backgroundColor = NSColor.lightGray.cgColor
        w.contentView?.addSubview(pad)
        let field = NSTextField(frame: NSRect(x:30,y:286,width:520,height:40))
        field.font = .systemFont(ofSize:20)
        w.contentView?.addSubview(field)
        let password = NSSecureTextField(frame:NSRect(x:30,y:260,width:520,height:22))
        w.contentView?.addSubview(password)
        field.nextKeyView = password
        w.animationBehavior = .none
        w.center()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(field)
        // 浮层与主窗口同进程、同层级，只遮住一小块非操作区。
        let hint = NSPanel(contentRect: NSRect(x:w.frame.minX,y:w.frame.minY,width:70,height:18),
                           styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        hint.level = .normal
        hint.backgroundColor = .systemBlue
        w.addChildWindow(hint,ordered:.above)
        hint.orderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let id = w.windowNumber
        try! String(id).write(to:folder.appendingPathComponent("id"),atomically:true,encoding:.utf8)
        Timer.scheduledTimer(withTimeInterval:0.1,repeats:true) { _ in
            DispatchQueue.main.async {
                let report = [field.stringValue == "OpenSkydive 世界",pad.clicked,pad.dragged,pad.released,pad.scrolled]
                try? JSONEncoder().encode(report).write(to:folder.appendingPathComponent("result"),options:.atomic)
                if !w.isVisible || getppid() == 1 { exit(0) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline:.now()+20) { exit(1) }
        NSApp.run()
    }

    /// Send ordinary activity only through the test application's event loop.
    /// The display driver receives waits, never an input targeting a personal window.
    @MainActor static func priority() async throws {
        let target = ShareTarget(pid:0,id:CGMainDisplayID(),app:"Test")
        let driver = try InputDriver(target,speed:1)
        defer { driver.cancel() }
        for _ in 0..<80 where driver.status == 0 { try await Task.sleep(for:.milliseconds(25)) }
        try driver.checkGrant()
        func key(_ code: UInt16) throws -> NSEvent {
            let text = code == 53 ? "\u{1b}" : "a"
            guard let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],
                    timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:0,context:nil,characters:text,
                    charactersIgnoringModifiers:text,isARepeat:false,keyCode:code) else { throw LiveError.control }
            return event
        }
        func batch(_ name:String) throws -> Data {
            let payload: Object = ["id":name,"width":640,"height":360,"age":0,
                                   "actions":Array(repeating:["type":"wait"],count:6)]
            return try JSONSerialization.data(withJSONObject:payload)
        }
        let payload = try batch("priority")
        let inFlight = Task { try await driver.execute(payload) }
        for index in 0..<16 {
            try await Task.sleep(for:.milliseconds(35))
            let kind: NSEvent.EventType = [.mouseMoved,.leftMouseDown,.leftMouseUp,.mouseMoved][index % 4]
            guard let mouse = NSEvent.mouseEvent(with:kind,location:.zero,modifierFlags:[],
                    timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:0,context:nil,
                    eventNumber:0,clickCount:1,pressure:0) else { throw LiveError.control }
            NSApp.postEvent(mouse,atStart:false)
            NSApp.postEvent(try key(0),atStart:false)
            try driver.checkGrant()
        }
        try await inFlight.value
        try driver.checkGrant()
        guard driver.pointer != nil else { throw LiveError.control }
        print("PASS active display batch and cursor survived 32 ordinary mouse and keyboard events")

        let stopping = try batch("escape")
        let interrupted = Task { try await driver.execute(stopping) }
        try await Task.sleep(for:.milliseconds(120))
        NSApp.postEvent(try key(53),atStart:true)
        do {
            try await interrupted.value
            throw LiveError.control
        } catch LiveError.interrupted {
            print("PASS Esc interrupts a running batch")
        }
    }

    @MainActor static func run() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        let child = Process()
        child.executableURL = Bundle.main.executableURL
        child.arguments = [folder.path]
        let previous = NSWorkspace.shared.frontmostApplication
        try child.run()
        defer {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier {
                _ = previous?.activate(options:[])
            }
            if child.isRunning { child.terminate() }
            try? FileManager.default.removeItem(at:folder)
        }
        let path = folder.appendingPathComponent("id")
        for _ in 0..<60 {
            if FileManager.default.fileExists(atPath:path.path),
                NSWorkspace.shared.frontmostApplication?.processIdentifier == child.processIdentifier { break }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        guard let id = UInt32(try String(contentsOf:path,encoding:.utf8)), child.isRunning else { throw LiveError.stale }
        var found: SCWindow?
        for _ in 0..<15 where found == nil {
            try await Task.sleep(nanoseconds:150_000_000)
            let listing = try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
            found = listing.windows.first { $0.windowID == id && $0.owningApplication?.processID == child.processIdentifier }
        }
        guard let window = found else { throw LiveError.screen }
        try await Task.sleep(nanoseconds:300_000_000)
        let source = Video(.screen)
        defer { source.stop() }
        try await source.start(SCContentFilter(desktopIndependentWindow:window))
        guard let target = source.target, target.id == id, target.pid == child.processIdentifier, target.pid > 0 else { throw LiveError.stale }
        for _ in 0..<40 where !source.hasFrame { try await Task.sleep(for:.milliseconds(25)) }
        let shot = try await source.currentFrame()
        guard shot.width == source.dimensions.0, shot.height == source.dimensions.1 else { throw LiveError.screen }
        print("Window capture",shot.width,shot.height)
        guard let app = NSRunningApplication(processIdentifier:child.processIdentifier) else { throw LiveError.stale }
        if !app.isActive {
            _ = app.activate(options:[])
            try await Task.sleep(nanoseconds:250_000_000)
        }
        let driver = try InputDriver(target,speed:1)
        defer { driver.cancel() }
        source.bindControl(driver)
        for _ in 0..<80 where driver.status == 0 { try await Task.sleep(nanoseconds:25_000_000) }
        print("Binding", driver.status)
        try InputDriver.check(driver.status)
        guard let initial = driver.pointer, initial.visible else { throw LiveError.control }
        let physical = CGEvent(source:nil)?.location
        let movement: Object = ["id":"motion","width":shot.width,"height":shot.height,"age":0,
                               "actions":[["type":"move","x":shot.width/5,"y":shot.height/2]]]
        let moving = Task { try await driver.execute(JSONSerialization.data(withJSONObject:movement)) }
        var samples = Set<Int>()
        for _ in 0..<23 {
            try await Task.sleep(for:.milliseconds(9))
            if let pointer = driver.pointer { samples.insert(Int(pointer.x * 1000)) }
        }
        try await moving.value
        guard samples.count >= 4, physical == CGEvent(source:nil)?.location else { throw LiveError.control }
        print("PASS independent cursor, motion samples",samples.count)
        NotificationCenter.default.post(name:NSApplication.didChangeScreenParametersNotification, object:NSApp)
        try await Task.sleep(for:.milliseconds(100))
        try InputDriver.check(driver.status)
        print("PASS same-level panel and unchanged display geometry")
        let sx = Double(shot.width)/window.frame.width
        let sy = Double(shot.height)/window.frame.height
        func x(_ x:Double) -> Int { Int(x*sx) }
        func y(_ y:Double) -> Int { Int((window.frame.height-y)*sy) }
        // A bad final action must reject even the first input. The same worker must accept the next call.
        let invalid: [Object] = [
            ["type":"keypress","keys":["COMMAND","TAB"]],
            ["type":"click","button":"left","x":shot.width,"y":0],
            ["type":"type","text":"invalid\ntext"]
        ]
        for (index, action) in invalid.enumerated() {
            let rejected: Object = ["id":"reject-\(index)","width":shot.width,"height":shot.height,"age":0,
                                    "actions":[["type":"type","text":"BAD"],action]]
            do {
                try await driver.execute(JSONSerialization.data(withJSONObject:rejected))
                throw LiveError.control
            } catch LiveError.invalidAction {}
            try InputDriver.check(driver.status)
        }
        print("PASS rejected batches kept the original driver alive")
        let actions: [Object] = [
            ["type":"click","button":"left","x":x(90),"y":y(301),"keys":[]],
            ["type":"type","text":"OpenSkydive 世界"],
            ["type":"click","button":"left","x":x(300),"y":y(200)],
            ["type":"drag","path":[["x":x(100),"y":y(124)],["x":x(460),"y":y(124)]]],
            ["type":"scroll","scroll_x":0,"scroll_y":80,"x":x(330),"y":y(80)]
        ]
        let batch: Object = ["id":"local-test","width":shot.width,"height":shot.height,"age":0,"actions":actions]
        guard child.isRunning else { throw LiveError.stale }
        do { try await driver.execute(JSONSerialization.data(withJSONObject:batch)) }
        catch {
            try await Task.sleep(nanoseconds:150_000_000)
            let data = try? Data(contentsOf:folder.appendingPathComponent("result"))
            print("Partial result",data.map { String(decoding:$0,as:UTF8.self) } ?? "none")
            throw error
        }
        try await Task.sleep(nanoseconds:300_000_000)
        let after = try await source.currentFrame()
        guard let tip = after.pointer, abs(tip.x - CGFloat(x(330))) <= 2, abs(tip.y - CGFloat(y(80))) <= 2,
              let encoded = after.url.split(separator:",").last,
              let jpeg = Data(base64Encoded:String(encoded)), let bitmap = NSBitmapImageRep(data:jpeg),
              let pixel = bitmap.colorAt(x:Int(tip.x)+5,y:Int(tip.y)+5)?.usingColorSpace(.sRGB),
              max(pixel.redComponent,pixel.greenComponent,pixel.blueComponent) < 0.2 else {
            throw LiveError.screen
        }
        print("PASS JPEG pointer and hotspot",tip,"image",after.width,after.height)
        let out = try Data(contentsOf:folder.appendingPathComponent("result"))
        let result = try JSONDecoder().decode([Bool].self,from:out)
        print("Text, click, drag, release, scroll",result)
        guard result == Array(repeating:true,count:5) else { throw LiveError.control }

        let focus: Object = ["id":"select-field","width":shot.width,"height":shot.height,"age":0,
                             "actions":[["type":"click","button":"left","x":x(90),"y":y(301)],
                                        ["type":"keypress","keys":["TAB"]]]]
        try await driver.execute(JSONSerialization.data(withJSONObject:focus))
        try await Task.sleep(for:.milliseconds(250))
        let blocked: Object = ["id":"protected","width":shot.width,"height":shot.height,"age":0,
                               "actions":[["type":"type","text":"X"]]]
        do {
            try await driver.execute(JSONSerialization.data(withJSONObject:blocked))
            throw LiveError.control
        } catch LiveError.review {
            print("PASS secure input stopped with a manual review request")
        }
    }

    @MainActor static func main() {
        let app = NSApplication.shared
        if CommandLine.arguments.count == 2 {
            app.setActivationPolicy(.regular)
            fixture(URL(fileURLWithPath:CommandLine.arguments[1]))
            return
        }
        guard AXIsProcessTrusted(), CGPreflightListenEventAccess(), CGPreflightPostEventAccess(), CGPreflightScreenCaptureAccess() else {
            print("SKIP: system permissions unavailable")
            exit(77)
        }
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await priority()
                try await run()
                print("PASS isolated cross-process test")
                exit(0)
            } catch {
                print("FAIL test window",error)
                exit(1)
            }
        }
        app.run()
    }
}
