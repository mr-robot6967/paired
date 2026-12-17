// System-wide shortcuts that work from any app (macOS's global hot keys: no extra permissions needed).
// Plain ⌘U / ⌘L stay inside Paired's own window: other apps already use them (underline, a browser's address bar).
//   ⌥⌘U  unlock the phone with Touch ID      ⌥⌘L  lock the phone      ⌥⌘P  show the phone's window
import Carbon
import AppKit

final class HotKeys {
    private var refs: [EventHotKeyRef?] = []
    private var actions: [UInt32: () -> Void] = [:]
    private var handler: EventHandlerRef?

    func register(_ keyCode: Int, _ id: UInt32, _ action: @escaping () -> Void) {
        actions[id] = action
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x5061_6972), id: id)   // 'Pair'
        RegisterEventHotKey(UInt32(keyCode), UInt32(cmdKey | optionKey), hotKeyID, GetApplicationEventTarget(), 0, &ref)
        refs.append(ref)
    }

    func start() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let event, let data else { return noErr }
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let me = Unmanaged<HotKeys>.fromOpaque(data).takeUnretainedValue()
            DispatchQueue.main.async { me.actions[id.id]?() }
            return noErr
        }, 1, &spec, me, &handler)
    }
}

// Notices when Paired's main thread stops responding (the window or menus freezing) and records what it was
// stuck on: a 3-second sample of the app, saved next to the log, so a rare hang can be diagnosed afterwards.
final class HangWatch {
    private var pending = false, since = Date.distantPast, sampled = false
    private let lock = NSLock()

    func start() {
        let t = Thread {
            while true {
                Thread.sleep(forTimeInterval: 0.5)
                self.lock.lock()
                let waiting = self.pending, started = self.since
                if !waiting { self.pending = true; self.since = Date() }
                self.lock.unlock()
                if !waiting {
                    DispatchQueue.main.async {
                        self.lock.lock()
                        let stuck = Date().timeIntervalSince(self.since)
                        self.pending = false
                        let wasSampled = self.sampled
                        self.sampled = false
                        self.lock.unlock()
                        if stuck > 1.5 { clog(String(format: "hang: the app didn't respond for %.1f s%@", stuck, wasSampled ? " (sample saved)" : "")) }
                    }
                } else if Date().timeIntervalSince(started) > 1.5 {
                    // Not a freeze: a menu is open or a dialog is up (the app is waiting for you, in its own nested loop).
                    let mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain()).map { $0.rawValue as String }
                    if mode == "NSEventTrackingRunLoopMode" || mode == "NSModalPanelRunLoopMode" {
                        self.lock.lock(); self.since = Date(); self.lock.unlock()
                        continue
                    }
                    self.lock.lock(); let already = self.sampled; self.sampled = true; self.lock.unlock()
                    if !already { HangWatch.sample() }
                }
            }
        }
        t.name = "hang watch"
        t.qualityOfService = .utility
        t.start()
    }

    private static func sample() {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmmss"
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Paired-hang-\(f.string(from: Date())).txt")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        p.arguments = [String(ProcessInfo.processInfo.processIdentifier), "3", "-file", url.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        // Keep only the five newest samples.
        let dir = url.deletingLastPathComponent()
        let old = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix("Paired-hang-") }.sorted().dropLast(5)
        for name in old { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
    }
}
