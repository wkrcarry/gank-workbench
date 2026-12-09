import AppKit

// Companion to browser_smoke.py. Exercise the same drawing dimensions and
// input handlers as the app using an offscreen window and a synthetic form.
@main
private struct SurfaceProbe {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let client = BrowserClient(stateDirectory: URL(fileURLWithPath: CommandLine.arguments[1]))
        let frame = try client.frame()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 450),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        let screen = BrowserSurface.Display(frame: NSRect(x: 0, y: 0, width: 700, height: 450))
        window.contentView = screen
        screen.frameData = frame
        if CommandLine.arguments.count == 5 {
            // The synthetic page has a blue rectangle. Verify AppKit really drew
            // these pixels, including redraws when page loading is still underway.
            func showsForm() -> Bool {
                guard let bitmap = screen.bitmapImageRepForCachingDisplay(in: screen.bounds) else { return false }
                screen.cacheDisplay(in: screen.bounds, to: bitmap)
                for y in stride(from: 0, to: bitmap.pixelsHigh, by: 9) {
                    for x in stride(from: 0, to: bitmap.pixelsWide, by: 9) {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                        if color.blueComponent > 0.8 && color.redComponent < 0.15 && color.greenComponent < 0.5 {
                            return true
                        }
                    }
                }
                return false
            }
            let deadline = Date().addingTimeInterval(4)
            while !showsForm() {
                guard Date() < deadline else { throw BrowserChannelError("未绘制测试表单") }
                Thread.sleep(forTimeInterval: 0.18)
                screen.frameData = try client.frame()
            }
        }
        var actions: [[String: Any]] = []
        screen.send = { actions.append($0) }
        let x = CGFloat(Int(CommandLine.arguments[2])!), y = CGFloat(Int(CommandLine.arguments[3])!)
        let scale = min(screen.bounds.width / CGFloat(frame.width), screen.bounds.height / CGFloat(frame.height))
        let click = NSPoint(x: (screen.bounds.width - CGFloat(frame.width) * scale) / 2 + (x + 0.5) * scale,
                            y: (screen.bounds.height - CGFloat(frame.height) * scale) / 2 + (y + 0.5) * scale)
        let pos = screen.convert(click, to: nil)
        screen.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: pos, modifierFlags: [],
                         timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1,
                         clickCount: 1, pressure: 1)!)
        precondition(window.firstResponder === screen)
        func key(_ text: String, _ code: UInt16) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: pos, modifierFlags: [], timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: text,
                             charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!
        }
        screen.keyDown(with: key(CommandLine.arguments[4], 0))
        screen.keyDown(with: key("\r", 36))
        precondition(actions.count == 3 && actions[0]["x"] as? Int == Int(x) && actions[0]["y"] as? Int == Int(y))
        for action in actions { _ = try client.call(action) }
        if CommandLine.arguments.count > 5 { _ = try client.call(["op":"close"]) }
        print("NATIVE-SURFACE-PASSED width=\(frame.width) height=\(frame.height) origin=\(frame.origin)")
    }
}
