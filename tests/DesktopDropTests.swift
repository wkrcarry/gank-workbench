import AppKit
import Darwin
import Foundation

// Offscreen AppKit window and private drag pasteboard; no system clipboard or
// pointer events. All sources, including the sparse oversized file, are temporary.
private final class FixtureDrag: NSObject, NSDraggingInfo {
    var draggingLocation = CGPoint.zero
    var draggingPasteboard = NSPasteboard.withUniqueName()
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingDestinationWindow: NSWindow?
    var draggedImageLocation = CGPoint.zero
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight = .none
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

@main
private enum DesktopDropTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("gank-drop-" + UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: scratch) }
        let drops = scratch.appendingPathComponent("drops")
        try fm.createDirectory(at: drops, withIntermediateDirectories: false)
        let inputs = try ["a", "b"].map { folder -> URL in
            let dir = scratch.appendingPathComponent(folder)
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
            let file = dir.appendingPathComponent("资料 #1.png")
            try Data(folder.utf8).write(to: file)
            return file
        }
        let point = CGPoint(x: 0.25, y: 0.75)
        let frame = NSRect(x: 0, y: 0, width: 800, height: 800)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        let surface = DesktopDropSurface(frame: frame)
        window.contentView = surface
        surface.layout()
        let drag = FixtureDrag()
        defer { drag.draggingPasteboard.releaseGlobally() }
        drag.draggingDestinationWindow = window
        let items = inputs.map { source -> NSPasteboardItem in
            let item = NSPasteboardItem()
            precondition(item.setString(source.absoluteString, forType: .fileURL))
            return item
        }
        precondition(drag.draggingPasteboard.writeObjects(items))
        surface.acceptsDrop = { true }
        drag.draggingLocation = CGPoint(x: 200, y: 10)
        precondition(surface.draggingEntered(drag) == [] && !surface.performDragOperation(drag))
        drag.draggingLocation = CGPoint(x: 200, y: 275)
        precondition(surface.draggingUpdated(drag) == .copy)
        var received: DesktopDrop?
        surface.onDrop = { files, normalized in
            precondition(files.map(\.path) == inputs.map(\.path) && normalized == point)
            received = try? DesktopDrop(urls: files, location: normalized)
            return received != nil
        }
        precondition(surface.performDragOperation(drag))
        surface.acceptsDrop = { false }
        precondition(surface.draggingEntered(drag) == [])
        // A fast Finder drop finishes copying before AppKit activates the VM.
        let began = ProcessInfo.processInfo.systemUptime
        var focused = false, interrupted = false
        var delayed: Bool?, cancelled: Bool?, timedOut: Bool?
        DesktopWindow.resolveDropFocus(since: began, sample: { (focused, false) }) { delayed = $0 }
        DesktopWindow.resolveDropFocus(since: began, sample: { (focused, interrupted) }) { cancelled = $0 }
        DesktopWindow.resolveDropFocus(since: began, sample: { (false, false) }) { timedOut = $0 }
        precondition(delayed == nil && cancelled == nil && timedOut == nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) {
            focused = true
            interrupted = true
        }
        while timedOut == nil && ProcessInfo.processInfo.systemUptime - began < 2 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        precondition(delayed == true && cancelled == false && timedOut == false)
        let drop = received!
        let stage = try drop.stage(in: drops)
        let final = drops.appendingPathComponent(drop.id)
        precondition(!fm.fileExists(atPath: final.path))
        try drop.publish(stage, attach: false)
        let data = try Data(contentsOf: final.appendingPathComponent("manifest.json"))
        let manifest = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(manifest["x"] as? Double == 0.25 && manifest["y"] as? Double == 0.75)
        precondition(manifest["attach"] as? Bool == false)
        precondition(manifest["names"] as? [String] == inputs.map(\.lastPathComponent))
        precondition(!String(decoding: data, as: UTF8.self).contains(scratch.path))
        for (index, source) in inputs.enumerated() {
            let bytes = try Data(contentsOf: final.appendingPathComponent("files/\(index)"))
            let original = try Data(contentsOf: source)
            precondition(bytes == original)
        }
        try fm.removeItem(at: final)

        let symlink = scratch.appendingPathComponent("link")
        try fm.createSymbolicLink(at: symlink, withDestinationURL: inputs[0])
        let fifo = scratch.appendingPathComponent("fifo")
        precondition(mkfifo(fifo.path, 0o600) == 0)
        let large = scratch.appendingPathComponent("large")
        fm.createFile(atPath: large.path, contents: nil)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 101 * 1024 * 1024)
        try handle.close()
        for set in [[symlink], [fifo], [drops], [large], Array(repeating: inputs[0], count: 17)] {
            do {
                _ = try DesktopDrop(urls: set, location: point)
                fatalError("Unexpectedly accepted source")
            } catch is DesktopDropError { }
        }
        let modified = try DesktopDrop(urls: inputs, location: point)
        try Data("longer text".utf8).write(to: inputs[1])
        do {
            _ = try modified.stage(in: drops)
            fatalError("Published an inconsistent copy")
        } catch DesktopDropError.changed { }
        let files = try fm.contentsOfDirectory(atPath: drops.path)
        precondition(files.isEmpty)
        print("DesktopDropTests passed")
    }
}
