// Live Activities, like iPhone ones on a Mac: the phone's ongoing timers, stopwatches, progress (downloads,
// uploads) and Android 16 "Live Updates" (deliveries, rides, navigation) appear in the menu bar with the app's
// icon and a short live status. Click one for details or to open the app in Paired's window.
import AppKit

final class LiveActivities {
    var open: ((String) -> Void)?            // the app's package
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "liveActivities") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "liveActivities") }
    }
    private var shown: [LiveActivity] = []
    private var items: [NSStatusItem] = []
    private var hidden = Set<String>()       // "Hide" until that activity changes
    private var clock: Timer?

    // On the main thread. At most two, newest first, like a crowded menu bar would allow.
    func update(_ list: [LiveActivity]) {
        let visible = LiveActivities.enabled ? Array(list.filter { !hidden.contains($0.key + $0.title + $0.text) }
            .sorted { $0.when > $1.when }.prefix(2)) : []
        hidden = hidden.filter { h in list.contains { $0.key + $0.title + $0.text == h } }
        guard visible != shown else { return }
        let before = Set(shown.map(\.key)), after = Set(visible.map(\.key))
        for a in after.subtracting(before) { if let v = visible.first(where: { $0.key == a }) { clog("live activity: \(Companion.appName(v.pkg))") } }
        shown = visible
        while items.count > shown.count { NSStatusBar.system.removeStatusItem(items.removeLast()) }
        while items.count < shown.count { items.append(NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)) }
        for (i, a) in shown.enumerated() { configure(items[i], a) }
        clock?.invalidate(); clock = nil
        if shown.contains(where: \.chronometer) {
            clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        }
    }

    private func tick() { for (i, a) in shown.enumerated() where a.chronometer && i < items.count { items[i].button?.title = " " + a.status() } }

    private func configure(_ item: NSStatusItem, _ a: LiveActivity) {
        guard let b = item.button else { return }
        b.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        b.imagePosition = .imageLeading
        if let url = AppIcons.cached(a.pkg), let icon = NSImage(contentsOf: url) {
            icon.size = NSSize(width: 16, height: 16)
            b.image = icon
        } else {
            b.image = NSImage(systemSymbolName: "smartphone", accessibilityDescription: nil)
        }
        b.title = " " + a.status()
        b.toolTip = [a.title, a.text].filter { !$0.isEmpty }.joined(separator: "\n")
        b.setAccessibilityLabel("\(Companion.appName(a.pkg)), \(a.status())")
        let menu = NSMenu()
        let head = NSMenuItem(title: Companion.appName(a.pkg), action: nil, keyEquivalent: "")
        head.isEnabled = false
        menu.addItem(head)
        for line in [a.title, a.text] where !line.isEmpty {
            let m = NSMenuItem(title: line.count > 60 ? String(line.prefix(59)) + "…" : line, action: nil, keyEquivalent: "")
            m.isEnabled = false
            menu.addItem(m)
        }
        menu.addItem(.separator())
        let openItem = NSMenuItem(title: "Open on Phone", action: #selector(openApp(_:)), keyEquivalent: "")
        openItem.target = self; openItem.representedObject = a.pkg
        menu.addItem(openItem)
        let hide = NSMenuItem(title: "Hide", action: #selector(hideActivity(_:)), keyEquivalent: "")
        hide.target = self; hide.representedObject = a.key + a.title + a.text
        menu.addItem(hide)
        item.menu = menu
    }

    @objc private func openApp(_ sender: NSMenuItem) { if let pkg = sender.representedObject as? String { open?(pkg) } }
    @objc private func hideActivity(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        hidden.insert(id)
        update(shown)
    }
}
