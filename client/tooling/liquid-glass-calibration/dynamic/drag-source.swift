import AppKit
import Foundation

// Minimal non-activating floating drag pads that initiate a genuine macOS NSDraggingSession
// carrying a harmless temporary .app bundle URL. Releases outside Dock leave system Dock untouched.
final class DragPadView: NSView, NSDraggingSource {
    let appURL: URL
    let logPath: String
    let padName: String

    init(frame: NSRect, appURL: URL, logPath: String, padName: String) {
        self.appURL = appURL
        self.logPath = logPath
        self.padName = padName
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(red: 0.16, green: 0.56, blue: 0.96, alpha: 0.92).cgColor
        layer?.cornerRadius = 10
    }
    required init?(coder: NSCoder) { fatalError() }

    private func logEvent(_ type: String, screenPoint: NSPoint, extra: String = "") {
        let screenH = NSScreen.screens.first?.frame.height ?? 982.0
        let topY = screenH - screenPoint.y
        let unixMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let line = String(format: "%lld %@ %@ %.2f %.2f%@\n",
                          unixMs, padName, type, screenPoint.x, topY, extra.isEmpty ? "" : " " + extra)
        if let fh = FileHandle(forWritingAtPath: logPath) {
            fh.seekToEndOfFile()
            fh.write(Data(line.utf8))
            fh.closeFile()
        } else {
            try? line.write(toFile: logPath, atomically: true, encoding: .utf8)
        }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        let iconImg = NSWorkspace.shared.icon(forFile: appURL.path)
        iconImg.size = NSSize(width: 56, height: 56)
        let local = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: local.x - 28, y: local.y - 28, width: 56, height: 56), contents: iconImg)
        let screenPt = window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
        logEvent("MOUSEDOWN", screenPoint: screenPt)
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .copy
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        logEvent("BEGIN", screenPoint: screenPoint)
    }

    func draggingSession(_ session: NSDraggingSession, movedTo screenPoint: NSPoint) {
        logEvent("MOVE", screenPoint: screenPoint)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        logEvent("END", screenPoint: screenPoint, extra: "op=\(operation.rawValue)")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let appURL: URL
    let logPath: String
    var panels: [NSPanel] = []

    init(appURL: URL, logPath: String) {
        self.appURL = appURL
        self.logPath = logPath
    }

    private func makePanel(centerX: CGFloat, centerTopY: CGFloat, size: CGFloat, name: String) -> NSPanel {
        let screenH = NSScreen.screens.first?.frame.height ?? 982.0
        let frame = NSRect(x: centerX - size / 2, y: screenH - centerTopY - size / 2, width: size, height: size)
        let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = DragPadView(frame: NSRect(origin: .zero, size: frame.size), appURL: appURL, logPath: logPath, padName: name)
        p.orderFrontRegardless()
        return p
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        panels = [
            makePanel(centerX: 340, centerTopY: 760, size: 44, name: "PAD_TOP"),
            makePanel(centerX: 22,  centerTopY: 926, size: 36, name: "PAD_LEFT"),
        ]
        print("DRAG_PADS_READY")
        fflush(stdout)
    }
}

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: drag-source <appPath> <logPath>\n", stderr)
    exit(1)
}
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate(appURL: URL(fileURLWithPath: CommandLine.arguments[1]), logPath: CommandLine.arguments[2])
app.delegate = delegate
app.run()
