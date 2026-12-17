// Settings, the way Apple's own apps do it: one window with toolbar panes (General, Notifications, Calls & Sound,
// Unlock), opened with ⌘, and reopened on the pane you used last. Every switch drives the same code as before.
import AppKit
import SwiftUI

final class SettingsModel: ObservableObject {
    @Published var version = 0                 // bumped to make every switch re-read its value
    weak var companion: Companion?
    weak var app: App?
    func refresh() { DispatchQueue.main.async { self.version += 1 } }
    func refreshSoon() { refresh(); for d in [1.5, 5.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self.refresh() } } }
}

// A switch with an optional one-line explanation underneath, in the System Settings style.
private struct Switch: View {
    var title: String
    var detail: String? = nil
    var get: () -> Bool
    var change: () -> Void
    @ObservedObject var model: SettingsModel
    var body: some View {
        let _ = model.version
        Toggle(isOn: Binding(get: get, set: { v in if v != get() { change(); model.refresh() } })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }
}

private struct GroupedForm<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        if #available(macOS 13.0, *) { Form { content() }.formStyle(.grouped) }
        else { Form { content() }.padding(20) }
    }
}

private struct GeneralPane: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        let _ = model.version
        if let c = model.companion {
            GroupedForm {
                Section {
                    Switch(title: "Open at login", get: { c.loginEnabled }, change: { c.toggleLogin() }, model: model)
                    Switch(title: "Open when your phone connects", detail: "The phone's window opens by itself, like iPhone Mirroring.",
                           get: { c.openOnConnect }, change: { c.toggleOpenOnConnect() }, model: model)
                    Switch(title: "Only when connected by Bluetooth", detail: "Paired works while your phone is in Bluetooth range of this Mac.",
                           get: { c.requireBluetooth }, change: { c.toggleBluetooth() }, model: model)
                    Switch(title: "Check for updates automatically", get: { c.updater.automatic }, change: { c.toggleAutoUpdate() }, model: model)
                }
                Section {
                    HStack {
                        Text("Phone")
                        Spacer()
                        Button("Connect Your Phone…") { model.app?.showConnectSetup() }
                        Button("Forget This Phone…") { c.forgetPhone() }.disabled(c.unlockID == nil)
                    }
                    HStack {
                        Text("Welcome")
                        Spacer()
                        Button("Welcome to Paired…") { model.app?.showOnboarding() }
                    }
                }
            }
        }
    }
}

private struct NotificationsPane: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        let _ = model.version
        if let c = model.companion {
            GroupedForm {
                Section {
                    Switch(title: "Show phone notifications", get: { c.notify }, change: { c.toggleNotify() }, model: model)
                    Switch(title: "Show message previews", detail: "Off shows only that a notification arrived. Previews are always hidden while this Mac is locked.",
                           get: { c.previews }, change: { c.togglePreviews() }, model: model)
                    Switch(title: "Show notifications as the phone app", detail: "Each one carries that app's icon and name instead of Paired's.",
                           get: { Notifiers.enabled }, change: { c.toggleNotifiers() }, model: model)
                    Switch(title: "Show Live Activities in the menu bar", detail: "Timers, downloads, navigation and deliveries.",
                           get: { LiveActivities.enabled }, change: { c.toggleLiveActivities() }, model: model)
                }
                let apps = AppIcons.knownApps()
                if !apps.isEmpty {
                    Section(header: Text("Show Notifications From")) {
                        ForEach(apps, id: \.pkg) { a in
                            Toggle(isOn: Binding(get: { !c.mutedApps.contains(a.pkg) }, set: { on in
                                var m = c.mutedApps
                                if on { m.remove(a.pkg) } else { m.insert(a.pkg) }
                                c.mutedApps = m
                                model.refresh()
                            })) {
                                HStack(spacing: 8) {
                                    if let url = AppIcons.cached(a.pkg), let icon = NSImage(contentsOf: url) {
                                        Image(nsImage: icon).resizable().frame(width: 18, height: 18)
                                    }
                                    Text(a.name)
                                }
                            }
                        }
                        Text("An app you turn off still notifies on your phone.").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct CallsPane: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        let _ = model.version
        if let c = model.companion {
            GroupedForm {
                Section {
                    Switch(title: "Play phone sound on this Mac", detail: "Music, videos and games from the phone play through this Mac. Applies the next time the phone's window opens.",
                           get: { Audio.soundOn }, change: { Audio.soundOn.toggle() }, model: model)
                    Switch(title: "Play call audio on this Mac", detail: "You hear the caller on the Mac, and the phone stays quiet.",
                           get: { c.callAudioOn }, change: { c.toggleCallAudio() }, model: model)
                    Switch(title: "Silence the phone when this Mac rings", detail: "The phone doesn't ring or vibrate while the Mac does.",
                           get: { c.silencePhone }, change: { c.toggleSilencePhone() }, model: model)
                    Switch(title: "Louder phone sound", detail: "Raises phone audio played on the Mac to a normal volume.",
                           get: { Audio.boostOn }, change: { c.toggleSoundBoost() }, model: model)
                }
            }
        }
    }
}

private struct UnlockPane: View {
    @ObservedObject var model: SettingsModel
    var body: some View {
        let _ = model.version
        if let c = model.companion {
            GroupedForm {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Touch ID unlock")
                            Text(c.unlockSaved ? "Your phone's PIN is saved on this Mac." : "Save your phone's PIN to unlock it with Touch ID.")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(c.unlockSaved ? "Change PIN…" : "Set Up…") { c.setUpUnlock(); model.refreshSoon() }.disabled(c.unlockID == nil)
                        if c.unlockSaved { Button("Forget PIN") { c.forgetUnlock(); model.refresh() } }
                    }
                }
                Section {
                    Switch(title: "Unlock without asking for Touch ID", detail: "Your phone unlocks whenever this Mac is unlocked. Turning this on needs your Touch ID.",
                           get: { UnlockStore.authenticateAutomatically }, change: { c.toggleAuthenticateAutomatically(); model.refreshSoon() }, model: model)
                    Switch(title: "Unlock when the phone's window opens", get: { c.unlockOnOpen }, change: { c.toggleUnlockOnOpen() }, model: model)
                }
            }
        }
    }
}

// Toolbar panes, remembered between launches.
private final class SettingsTabs: NSTabViewController {
    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        UserDefaults.standard.set(selectedTabViewItemIndex, forKey: "settingsPane")
        view.window?.title = tabViewItem?.label ?? "Settings"   // the window is named after the pane, like System Settings
    }
}

final class SettingsWindow: NSObject, NSWindowDelegate {
    let model = SettingsModel()
    private var window: NSWindow?

    func show(app: App, companion: Companion) {
        model.app = app; model.companion = companion
        if window == nil {
            let tabs = SettingsTabs()
            tabs.tabStyle = .toolbar
            func pane<V: View>(_ title: String, _ symbol: String, _ height: CGFloat, _ view: V) {
                let host = NSHostingController(rootView: view.frame(width: 520, height: height))
                host.preferredContentSize = NSSize(width: 520, height: height)
                host.title = title   // the window takes its title from the selected pane, like System Settings
                let item = NSTabViewItem(viewController: host)
                item.label = title
                item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
                tabs.addTabViewItem(item)
            }
            pane("General", "gearshape", 390, GeneralPane(model: model))
            pane("Notifications", "bell.badge", 520, NotificationsPane(model: model))
            pane("Calls & Sound", "phone.and.waveform", 360, CallsPane(model: model))
            pane("Unlock", "touchid", 330, UnlockPane(model: model))
            let saved = UserDefaults.standard.integer(forKey: "settingsPane")
            tabs.selectedTabViewItemIndex = (0 ..< 4).contains(saved) ? saved : 0
            let w = NSWindow(contentViewController: tabs)
            w.styleMask = [.titled, .closable]
            w.title = tabs.tabViewItems[tabs.selectedTabViewItemIndex].label
            w.isReleasedWhenClosed = false
            w.standardWindowButton(.zoomButton)?.isEnabled = false
            w.delegate = self
            w.center()
            window = w
        }
        model.refresh()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
