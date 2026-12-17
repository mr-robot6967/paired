// Recents: the phone's newest photos, videos, screenshots and downloads, to drag onto the Mac (Finder, Mail,
// Messages...) like dragging out of iPhone Mirroring. Paired only sees the picture of the phone's screen, not
// which item the cursor is on, so the files come from this shelf instead. A tile becomes a real file when you
// drop it (a file promise: copied off the phone then). Double-click saves to Downloads.
import AppKit
import UniformTypeIdentifiers

struct PhoneFile { let path: String; let size: Int; let modified: Date; var name: String { (path as NSString).lastPathComponent } }

enum PhoneRecents {
    static func list(_ serial: String, limit: Int = 12) -> [PhoneFile] {
        let out = Session.adb(["-s", serial, "shell",
            "find /sdcard/DCIM /sdcard/Pictures /sdcard/Download /sdcard/Movies -type f -mtime -90 ! -name '.*' -exec stat -c '%Y|%s|%n' {} + 2>/dev/null | sort -rn | head -\(limit)"], timeout: 20)
        return out.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "|", maxSplits: 2).map(String.init)
            guard parts.count == 3, let t = Double(parts[0]), let size = Int(parts[1]), parts[2].hasPrefix("/sdcard/") else { return nil }
            return PhoneFile(path: parts[2], size: size, modified: Date(timeIntervalSince1970: t))
        }
    }

    static func thumbnails(_ serial: String, _ files: [PhoneFile]) -> [String: NSImage] {
        let pictures = files.filter { isVisual($0.name) }
        guard !pictures.isEmpty, Session.ensureHelpers(serial) else { return [:] }
        let args = pictures.map { Data($0.path.utf8).base64EncodedString() }
        let out = Session.adb(["-s", serial, "shell", "CLASSPATH=\(Session.helpersPath) app_process / PairedIcon 240 thumbs " + args.joined(separator: " ")], timeout: 30)
        var result: [String: NSImage] = [:]
        for line in out.split(separator: "\n") {
            let p = line.split(separator: " ")
            guard p.count == 2, let pathData = Data(base64Encoded: String(p[0])), let path = String(data: pathData, encoding: .utf8),
                  let jpeg = Data(base64Encoded: String(p[1])), let image = NSImage(data: jpeg) else { continue }
            result[path] = image
        }
        return result
    }

    static func isVisual(_ name: String) -> Bool {
        ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "mp4", "mov", "3gp", "mkv", "webm"].contains((name as NSString).pathExtension.lowercased())
    }
    static func isVideo(_ name: String) -> Bool { ["mp4", "mov", "3gp", "mkv", "webm"].contains((name as NSString).pathExtension.lowercased()) }

    // Copy a file off the phone to `destination` (a full file path).
    @discardableResult static func pull(_ serial: String, _ file: PhoneFile, to destination: URL) -> Bool {
        let out = Session.adb(["-s", serial, "pull", file.path, destination.path], timeout: 600)
        return FileManager.default.fileExists(atPath: destination.path) && !out.lowercased().contains("error")
    }
}

final class RecentsPanel: NSObject {
    private let popover = NSPopover()
    private let grid = RecentsGrid()

    override init() {
        super.init()
        let vc = NSViewController()
        vc.view = grid
        popover.contentViewController = vc
        popover.behavior = .semitransient
        popover.contentSize = grid.frame.size
    }

    func show(relativeTo view: NSView, serial: String) {
        grid.load(serial)
        let anchor = view.bounds.isEmpty ? NSRect(x: 0, y: 0, width: 1, height: 1) : view.bounds
        popover.show(relativeTo: anchor, of: view, preferredEdge: .minY)
        clog("recents: anchor \(Int(anchor.width))x\(Int(anchor.height)) in a \(view.window == nil ? "missing" : "real") window, shown \(popover.isShown)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { clog("recents: still open after 1 s: \(self.popover.isShown)") }
    }
}

final class RecentsGrid: NSView {
    static let columns = 3, tile: CGFloat = 104, gap: CGFloat = 8, inset: CGFloat = 14, header: CGFloat = 34
    private let title = NSTextField(labelWithString: "Recent on Phone")
    private let note = NSTextField(labelWithString: "Loading…")
    private var tiles: [RecentTile] = []
    private var loading: String?

    override var isFlipped: Bool { true }

    init() {
        let w = RecentsGrid.inset * 2 + CGFloat(RecentsGrid.columns) * RecentsGrid.tile + CGFloat(RecentsGrid.columns - 1) * RecentsGrid.gap
        let h = RecentsGrid.header + RecentsGrid.inset + 4 * RecentsGrid.tile + 3 * RecentsGrid.gap + 6
        super.init(frame: NSRect(x: 0, y: 0, width: w, height: h))
        title.font = .systemFont(ofSize: 13, weight: .semibold)
        title.frame = NSRect(x: RecentsGrid.inset, y: 12, width: w - 2 * RecentsGrid.inset, height: 18)
        note.font = .systemFont(ofSize: 12)
        note.textColor = .secondaryLabelColor
        note.alignment = .center
        note.frame = NSRect(x: 0, y: h / 2 - 9, width: w, height: 18)
        addSubview(title)
        addSubview(note)
    }
    required init?(coder: NSCoder) { fatalError() }

    func load(_ serial: String) {
        guard loading == nil else { return }
        loading = serial
        note.stringValue = "Loading…"; note.isHidden = false
        DispatchQueue.global(qos: .userInitiated).async {
            let files = PhoneRecents.list(serial)
            DispatchQueue.main.async {
                self.show(files, serial: serial)
                if files.isEmpty { self.note.stringValue = "No recent photos or files"; self.loading = nil; return }
                self.note.isHidden = true
                DispatchQueue.global(qos: .userInitiated).async {
                    let thumbs = PhoneRecents.thumbnails(serial, files)
                    DispatchQueue.main.async {
                        for t in self.tiles { if let img = thumbs[t.file.path] { t.thumbnail = img } }
                        self.loading = nil
                    }
                }
            }
        }
    }

    private func show(_ files: [PhoneFile], serial: String) {
        tiles.forEach { $0.removeFromSuperview() }
        tiles = files.enumerated().map { i, f in
            let col = i % RecentsGrid.columns, row = i / RecentsGrid.columns
            let t = RecentTile(file: f, serial: serial)
            t.frame = NSRect(x: RecentsGrid.inset + CGFloat(col) * (RecentsGrid.tile + RecentsGrid.gap),
                             y: RecentsGrid.header + CGFloat(row) * (RecentsGrid.tile + RecentsGrid.gap),
                             width: RecentsGrid.tile, height: RecentsGrid.tile)
            addSubview(t)
            return t
        }
    }
}

final class RecentTile: NSView, NSDraggingSource, NSFilePromiseProviderDelegate {
    let file: PhoneFile
    let serial: String
    private let image = NSImageView()
    private var downAt: NSPoint?
    var thumbnail: NSImage? { didSet { if let t = thumbnail { image.image = t; image.imageScaling = .scaleProportionallyUpOrDown; layoutThumb() } } }

    init(file: PhoneFile, serial: String) {
        self.file = file; self.serial = serial
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        let ext = (file.name as NSString).pathExtension
        image.image = NSWorkspace.shared.icon(for: UTType(filenameExtension: ext) ?? .data)
        image.imageScaling = .scaleProportionallyDown
        addSubview(image)
        setAccessibilityRole(.button)
        setAccessibilityLabel(file.name)
        setAccessibilityHelp("Drag to your Mac, or double-click to save to Downloads")
        toolTip = "\(file.name)\n\(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)) · drag to your Mac, or double-click to save to Downloads"
        if PhoneRecents.isVideo(file.name) {
            let play = NSImageView(image: NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: "Video") ?? NSImage())
            play.contentTintColor = .white
            play.symbolConfiguration = .init(pointSize: 22, weight: .regular)
            play.frame = NSRect(x: 6, y: 6, width: 26, height: 26)
            addSubview(play, positioned: .above, relativeTo: image)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() { super.layout(); layoutThumb() }
    private func layoutThumb() {
        if thumbnail != nil {
            // Fill the tile (crop), like Photos' grid.
            let s = thumbnail!.size, scale = max(bounds.width / max(1, s.width), bounds.height / max(1, s.height))
            let w = s.width * scale, h = s.height * scale
            image.frame = NSRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        } else {
            image.frame = bounds.insetBy(dx: 22, dy: 22)
        }
    }

    // Drag out: a file promise, filled by copying the file off the phone when it's dropped.
    override func mouseDown(with e: NSEvent) {
        downAt = e.locationInWindow
        if e.clickCount == 2 { saveToDownloads() }
    }
    override func mouseDragged(with e: NSEvent) {
        guard let start = downAt, hypot(e.locationInWindow.x - start.x, e.locationInWindow.y - start.y) > 4 else { return }
        downAt = nil
        let type = UTType(filenameExtension: (file.name as NSString).pathExtension) ?? .data
        let provider = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
        let item = NSDraggingItem(pasteboardWriter: provider)
        item.setDraggingFrame(bounds, contents: thumbnail ?? image.image)
        beginDraggingSession(with: [item], event: e, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }

    func filePromiseProvider(_ p: NSFilePromiseProvider, fileNameForType fileType: String) -> String { file.name }
    func filePromiseProvider(_ p: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        let ok = PhoneRecents.pull(serial, file, to: url)
        clog(ok ? "dragged \((file.name as NSString).pathExtension) file from the phone to the Mac" : "drag from phone: copy failed")
        completionHandler(ok ? nil : NSError(domain: "Paired", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't copy \(file.name) from the phone."]))
    }
    private static let pullQueue: OperationQueue = { let q = OperationQueue(); q.qualityOfService = .userInitiated; return q }()
    func operationQueue(for p: NSFilePromiseProvider) -> OperationQueue { RecentTile.pullQueue }

    private func saveToDownloads() {
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        var dest = downloads.appendingPathComponent(file.name)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) {
            let base = (file.name as NSString).deletingPathExtension, ext = (file.name as NSString).pathExtension
            dest = downloads.appendingPathComponent("\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)")); n += 1
        }
        let file = self.file, serial = self.serial, target = dest
        DispatchQueue.global(qos: .userInitiated).async {
            if PhoneRecents.pull(serial, file, to: target) {
                DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([target]) }
            }
        }
    }
}
