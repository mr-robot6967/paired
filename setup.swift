// "Connect your phone": a short setup flow, one idea per screen, that advances by itself when Paired sees the phone.
// Wi-Fi without a cable (Android's Wireless debugging, paired once with a 6-digit code), or a USB cable.
// Laid out like Apple's own setup windows: icon, title, subtitle, content, and a footer with Back on the leading
// side and the one default button on the trailing side.
import AppKit
import SwiftUI

enum SetupStep: Int { case intro, developer, wireless, code, usbDebugging, usbPlug, done }
enum SetupMethod { case wifi, usb }

final class SetupModel: ObservableObject {
    enum Link: Equatable { case searching, connected(String), unauthorized, usbOff(String) }
    @Published var step: SetupStep = .intro
    @Published var method: SetupMethod = .wifi
    @Published var forward = true
    @Published var link: Link = .searching
    @Published var pairingEndpoint: String?      // the phone's "Pair device with pairing code" screen, found on Wi-Fi
    @Published var code = ""
    @Published var manualAddress = ""
    @Published var manual = false
    @Published var busy = false
    @Published var error: String?
    @Published var failures = 0                  // each wrong code, so the view can react
    @Published var phoneName = "your phone"
    weak var app: App?
    private var timer: DispatchSourceTimer?
    private var checking = false
    private var connectedAtStart: Bool?          // was a phone already connected when the window opened?

    var flow: [SetupStep] { method == .wifi ? [.intro, .developer, .wireless, .code, .done] : [.intro, .usbDebugging, .usbPlug, .done] }
    var position: Int { flow.firstIndex(of: step) ?? 0 }

    func start() {
        stop()
        step = .intro; method = .wifi; forward = true; connectedAtStart = nil
        code = ""; error = nil; busy = false; manual = false; manualAddress = ""
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "setup-check"))
        t.schedule(deadline: .now(), repeating: 2.5, leeway: .milliseconds(300))
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }
    func stop() { timer?.cancel(); timer = nil }

    func go(_ s: SetupStep, forward f: Bool = true) { forward = f; step = s }
    func next() {
        guard let i = flow.firstIndex(of: step), i + 1 < flow.count else { return }
        go(flow[i + 1])
    }
    func back() {
        guard let i = flow.firstIndex(of: step), i > 0 else { return }
        error = nil; code = ""
        go(flow[i - 1], forward: false)
    }
    func choose(_ m: SetupMethod) { method = m; next() }

    var connected: Bool { if case .connected = link { return true } else { return false } }

    // The address the pairing code goes to: the one found on Wi-Fi, or what was typed in.
    var endpoint: String? {
        if manual { let m = manualAddress.trimmingCharacters(in: .whitespaces); return PhoneOutput.isEndpoint(m) ? m : nil }
        return pairingEndpoint
    }
    var canPair: Bool { !busy && endpoint != nil && PhoneOutput.isPairingCode(code) }

    private func check() {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        let lines = Session.adb(["devices", "-l"], timeout: 8).split(separator: "\n").dropFirst().map(String.init)
        let ready = lines.first { $0.split(separator: " ").dropFirst().first == "device" }?.split(separator: " ").first.map(String.init)
        let unauthorized = lines.contains { $0.contains("unauthorized") }
        let found = Session.mdnsServices().first { $0.kind == .pairing && PhoneOutput.isPrivateEndpoint($0.endpoint) }?.endpoint
        var usbName: String?
        if ready == nil, !unauthorized { usbName = PhoneOutput.androidUSBPhone(Self.run("/usr/sbin/ioreg", ["-p", "IOUSB", "-l", "-w0"])) }
        var link: Link = .searching
        if let s = ready {
            let n = Session.adb(["-s", s, "shell", "settings", "get", "global", "device_name"], timeout: 8)
            link = .connected(n.isEmpty || n == "null" ? "your phone" : n)
        } else if unauthorized { link = .unauthorized }
        else if let u = usbName { link = .usbOff(u) }
        DispatchQueue.main.async {
            if self.link != link { self.link = link }
            if self.pairingEndpoint != found { self.pairingEndpoint = found }
            if case .connected(let n) = link { self.phoneName = n }
            if self.connectedAtStart == nil { self.connectedAtStart = self.connected }
            // Advance by itself when the phone shows up, like Apple's setup cards. (A phone that was already connected
            // when the window opened doesn't count: "Set Up Again" must be able to walk through the steps.)
            if self.step == .wireless, found != nil { self.go(.code) }
            if self.connected, self.connectedAtStart == false, [.developer, .wireless, .code, .usbDebugging, .usbPlug].contains(self.step), !self.busy { self.go(.done) }
        }
    }

    func pair() {
        guard canPair, let ep = endpoint else { return }
        busy = true; error = nil
        let code = self.code
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Session.pair(endpoint: ep, code: code)
            guard r.ok else { return self.failed(r.message) }
            // Paired. The phone now lists a second service for connecting (a different port): find it and connect.
            let ip = String(ep.split(separator: ":")[0])
            var target: String?
            for _ in 0 ..< 8 {
                let services = Session.mdnsServices().filter { $0.kind == .connect && PhoneOutput.isPrivateEndpoint($0.endpoint) }
                let prefix = r.serial.map { "adb-\($0)-" }
                target = services.first { svc in prefix.map { svc.name.hasPrefix($0) } ?? false }?.endpoint
                    ?? services.first { svc in svc.endpoint.hasPrefix(ip + ":") }?.endpoint
                if target != nil { break }
                sleep(1)
            }
            guard let connectTo = target, Session.adb(["connect", connectTo], timeout: 20).contains("connected to"),
                  Session.adb(["-s", connectTo, "get-state"], timeout: 8) == "device" else {
                return self.failed("Paired, but unable to connect. Make sure Wireless debugging is still on, then try again.", keepCode: true)
            }
            // You set this phone up yourself, right now, with the code on its screen: this is the phone.
            Session.rememberPhone(connectTo)
            let n = Session.adb(["-s", connectTo, "shell", "settings", "get", "global", "device_name"], timeout: 8)
            let name = n.isEmpty || n == "null" ? "your phone" : n
            if name != "your phone" {
                UserDefaults.standard.set(name, forKey: "name")
                DispatchQueue.main.async { self.app?.model.name = name }
            }
            // Wireless debugging's port changes whenever it's switched off and on. Also open the fixed port (5555) that
            // Paired remembers, which works on any network (and through Tailscale); keep the other if that fails.
            _ = Session.adb(["-s", connectTo, "tcpip", "5555"], timeout: 15)
            sleep(3)
            if Session.adb(["connect", "\(ip):5555"], timeout: 15).contains("connected to"),
               Session.adb(["-s", "\(ip):5555", "get-state"], timeout: 8) == "device" {
                _ = Session.adb(["disconnect", connectTo])
                DispatchQueue.main.async { self.app?.addresses = [ip] + (self.app?.addresses ?? []) }
            } else {
                _ = Session.adb(["connect", connectTo], timeout: 20)   // back to the first link
            }
            clog("phone paired over Wi-Fi")
            DispatchQueue.main.async {
                self.busy = false; self.phoneName = name; self.code = ""; self.error = nil
                self.go(.done)
                self.app?.poll()
            }
        }
    }

    private func failed(_ message: String, keepCode: Bool = false) {
        DispatchQueue.main.async {
            self.busy = false; self.error = message; self.failures += 1
            if !keepCode { self.code = "" }
        }
    }

    static func run(_ path: String, _ args: [String]) -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Views

struct SetupView: View {
    @ObservedObject var model: SetupModel
    var close: () -> Void
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                screen
                    .id(model.step)
                    .transition(reduceMotion ? .opacity
                        : .asymmetric(insertion: .opacity.combined(with: .offset(x: model.forward ? 24 : -24, y: 0)),
                                      removal: .opacity.combined(with: .offset(x: model.forward ? -24 : 24, y: 0))))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            footer
        }
        .padding(.horizontal, 40)
        .frame(width: 520, height: 520)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 1), value: model.step)
    }

    // MARK: footer: Back (or Cancel) on the leading side, the one default button on the trailing side

    private var footer: some View {
        HStack(alignment: .center) {
            Group {
                switch model.step {
                case .done: Color.clear
                case .intro:
                    if model.connected { Color.clear } else { Button("Cancel", action: close).keyboardShortcut(.cancelAction) }
                default: Button("Back") { model.back() }.keyboardShortcut(.cancelAction)
                }
            }
            .frame(minWidth: 90, alignment: .leading)
            Spacer()
            if model.step != .done, !(model.step == .intro && model.connected) {
                HStack(spacing: 7) {
                    ForEach(0 ..< model.flow.count - 1, id: \.self) { i in
                        Circle().fill(Color.primary.opacity(i == model.position ? 0.55 : 0.16)).frame(width: 6, height: 6)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Step \(model.position + 1) of \(model.flow.count - 1)")
            }
            Spacer()
            primaryButton.frame(minWidth: 90, alignment: .trailing)
        }
        .controlSize(.large)
        .padding(.top, 12).padding(.bottom, 24)
    }

    @ViewBuilder private var primaryButton: some View {
        switch model.step {
        case .intro:
            if model.connected { Button("Done", action: close).keyboardShortcut(.defaultAction).modifier(GlassButton(prominent: true)) }
            else { Button("Continue") { model.choose(.wifi) }.keyboardShortcut(.defaultAction).modifier(GlassButton(prominent: true)) }
        case .developer, .wireless, .usbDebugging:
            Button("Continue") { model.next() }.keyboardShortcut(.defaultAction).modifier(GlassButton(prominent: true))
        case .code:
            Button("Continue") { model.pair() }.keyboardShortcut(.defaultAction).disabled(!model.canPair).modifier(GlassButton(prominent: true))
        case .usbPlug:
            Button("Continue") { model.next() }.keyboardShortcut(.defaultAction).disabled(!model.connected).modifier(GlassButton(prominent: true))
        case .done:
            Button("Done", action: close).keyboardShortcut(.defaultAction).modifier(GlassButton(prominent: true))
        }
    }

    // MARK: screens, one idea each

    @ViewBuilder private var screen: some View {
        switch model.step {
        case .intro: intro
        case .developer:
            page("hammer.fill", "Turn on Developer options",
                 "Developer options lets your Mac talk to your phone. It stays hidden until you turn it on.") {
                steps(["Open Settings, then About device.", "Tap Version.", "Tap Build number seven times, then enter your PIN."],
                      note: "Menu names differ between phone makers.")
            }
        case .wireless:
            page("wifi", "Turn on Wireless debugging",
                 "This lets your Mac connect over Wi-Fi, with no cable.") {
                VStack(spacing: 16) {
                    steps(["Open Settings, then Additional settings, then Developer options.",
                           "Turn on Wireless debugging. Allow it on this Wi-Fi network if asked.",
                           "Tap Pair device with pairing code."],
                          note: "Your phone and this Mac need to be on the same Wi-Fi network.")
                    waiting("Looking for your phone")
                }
            }
        case .code: code
        case .usbDebugging:
            page("ladybug.fill", "Turn on USB debugging",
                 "This lets your Mac control your phone over the cable. Turn on Developer options first if you haven't.") {
                steps(["Open Settings, then Additional settings, then Developer options.", "Turn on USB debugging.",
                       "On OPPO, realme and Xiaomi phones, also turn on the security switch next to it, so clicks from your Mac work."])
            }
        case .usbPlug: usbPlug
        case .done: done
        }
    }

    private var intro: some View {
        page("iphone.radiowaves.left.and.right", model.connected ? "Your phone is connected" : "Connect your phone",
             model.connected ? "\(model.phoneName) is ready to use from this Mac."
                             : "Paired needs Developer options turned on, once. After that it connects by itself.") {
            VStack(spacing: 22) {
                if model.connected {
                    Button("Set Up Again") { model.choose(.wifi) }.buttonStyle(.link)
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        need("iphone", "An Android phone with Android 11 or later")
                        need("wifi", "The phone and this Mac on the same Wi-Fi network")
                        need("clock", "About two minutes")
                    }
                    Button("Use a USB Cable Instead") { model.choose(.usb) }.buttonStyle(.link)
                }
            }
        }
    }

    private var code: some View {
        page(model.endpoint == nil ? "iphone.radiowaves.left.and.right" : "number.square.fill",
             model.endpoint == nil ? "Looking for your phone" : "Enter the pairing code",
             model.endpoint == nil ? "Keep the pairing screen open on your phone, and keep it on the same Wi-Fi network as this Mac."
                                   : "Type the 6-digit pairing code shown on your phone.") {
            VStack(spacing: 18) {
                if model.endpoint == nil && !model.manual { waiting(nil) }
                if model.manual {
                    TextField("Address and port, as shown on the phone", text: $model.manualAddress)
                        .textFieldStyle(.roundedBorder).frame(width: 300).multilineTextAlignment(.center)
                }
                if model.endpoint != nil {
                    CodeField(code: $model.code, failures: model.failures, busy: model.busy, submit: { model.pair() })
                    if model.busy { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Pairing").font(.system(size: 13)).foregroundStyle(.secondary) } }
                }
                if let e = model.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                        .labelStyle(StatusLabelStyle(tint: .orange))
                        .frame(maxWidth: 380)
                }
                if model.pairingEndpoint == nil {
                    Button(model.manual ? "Search Automatically" : "Enter the Address Instead") { model.manual.toggle() }.buttonStyle(.link)
                }
            }
        }
    }

    private var usbPlug: some View {
        switch model.link {
        case .unauthorized:
            return AnyView(page("hand.tap.fill", "Allow USB debugging on your phone",
                                "Tap Allow on your phone. Choose Always allow from this computer to skip this next time.") { waiting(nil) })
        case .usbOff(let name):
            return AnyView(page("exclamationmark.triangle.fill", "USB debugging is off",
                                "Paired can see \(name) on the cable, but USB debugging is off. Turn it on in Developer options.") {
                Button("Back") { model.back() }.buttonStyle(.link)
            })
        default:
            return AnyView(page("cable.connector", "Plug in your phone",
                                "Use a data cable, not a charge-only one, and unlock your phone.") { waiting("Looking for your phone") })
        }
    }

    private var done: some View {
        SuccessPage(title: "Connected to \(model.phoneName)",
                    subtitle: model.method == .wifi ? "You can use your phone from this Mac. You don't need a cable."
                                                    : "You can unplug the cable. Paired switches to Wi-Fi by itself.")
    }

    // MARK: pieces

    private func page<Content: View>(_ symbol: String, _ title: String, _ subtitle: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0) {
            Image(systemName: symbol).symbolRenderingMode(.hierarchical)
                .font(.system(size: 50, weight: .regular)).foregroundStyle(Color.accentColor)
                .frame(height: 56).padding(.bottom, 18)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 22, weight: .bold)).multilineTextAlignment(.center)
            if let subtitle {
                Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .frame(maxWidth: 400).fixedSize(horizontal: false, vertical: true).padding(.top, 8)
            }
            content().padding(.top, 24)
            Spacer(minLength: 0)
        }
        .padding(.top, 36)
    }

    private func steps(_ items: [String], note: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, text in
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text("\(i + 1)").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 22, height: 22).background(Color.primary.opacity(0.08), in: Circle())
                    Text(text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let note {
                Text(note).font(.system(size: 11)).foregroundStyle(.secondary).padding(.leading, 34).padding(.top, 2)
            }
        }
        .frame(maxWidth: 400, alignment: .leading)
    }

    private func need(_ symbol: String, _ text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).symbolRenderingMode(.hierarchical).font(.system(size: 15)).foregroundStyle(Color.accentColor).frame(width: 24)
            Text(text).font(.system(size: 13))
        }
    }

    // A spinner with its status text beside it (Apple: put the status near the spinner, not on it).
    @ViewBuilder private func waiting(_ text: String?) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            if let text { Text(text).font(.system(size: 13)).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text ?? "Waiting")
    }
}

private struct StatusLabelStyle: LabelStyle {
    var tint: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            configuration.icon.foregroundStyle(tint)
            configuration.title.fixedSize(horizontal: false, vertical: true)
        }
    }
}

// The confirmation: a checkmark that settles in. Reduce Motion: a plain fade.
private final class FlagModel: ObservableObject { @Published var on = false }
private final class NumberModel: ObservableObject { @Published var value: CGFloat = 0 }

private struct SuccessPage: View {
    var title: String, subtitle: String
    @StateObject private var flag = FlagModel()
    private var shown: Bool { flag.on }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                .font(.system(size: 64, weight: .regular)).foregroundStyle(Color.white, Color.green)
                .scaleEffect(shown || reduceMotion ? 1 : 0.8).opacity(shown ? 1 : 0)
                .frame(height: 72).padding(.bottom, 18)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 22, weight: .bold)).multilineTextAlignment(.center)
            Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .frame(maxWidth: 400).fixedSize(horizontal: false, vertical: true).padding(.top, 8)
            Spacer(minLength: 0)
        }
        .padding(.top, 36)
        .onAppear {
            withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.35, dampingFraction: 0.7)) { flag.on = true }
        }
        .accessibilityElement(children: .combine)
    }
}

// Six cells over one real text field: paste, autofill, selection and VoiceOver all work. Submits on the sixth digit.
private struct CodeField: View {
    @Binding var code: String
    var failures: Int
    var busy: Bool
    var submit: () -> Void
    @FocusState private var focused: Bool
    @StateObject private var shaker = NumberModel()
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    var body: some View {
        ZStack {
            HStack(spacing: 8) {
                ForEach(0 ..< 6, id: \.self) { i in
                    let chars = Array(code)
                    let active = focused && i == min(chars.count, 5)
                    Text(i < chars.count ? String(chars[i]) : "")
                        .font(.system(size: 26, weight: .medium, design: .monospaced))
                        .frame(width: 44, height: 54)
                        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(active ? Color.accentColor : Color.clear, lineWidth: 2))
                }
            }
            .accessibilityHidden(true)
            TextField("", text: $code)
                .textFieldStyle(.plain)
                .focused($focused)
                .opacity(0.01)
                .disabled(busy)
                .accessibilityLabel("6-digit pairing code")
                .onChange(of: code) { v in
                    let digits = String(v.filter { $0.isASCII && $0.isNumber }.prefix(6))
                    if digits != v { code = digits; return }
                    if digits.count == 6 { submit() }
                }
        }
        .frame(width: 6 * 44 + 5 * 8, height: 54)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .modifier(ShakeEffect(amount: 6, animatableData: shaker.value))
        .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true } }
        .onChange(of: failures) { _ in
            focused = true
            if !reduceMotion { withAnimation(.linear(duration: 0.3)) { shaker.value += 1 } }
        }
    }
}

private struct ShakeEffect: GeometryEffect {
    var amount: CGFloat
    var animatableData: CGFloat
    func effectValue(size: CGSize) -> ProjectionTransform {
        ProjectionTransform(CGAffineTransform(translationX: amount * sin(animatableData * .pi * 4), y: 0))
    }
}

final class SetupWindow: NSObject, NSWindowDelegate {
    let model = SetupModel()
    private var window: NSWindow?

    func show(app: App) {
        model.app = app
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 520),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            w.standardWindowButton(.zoomButton)?.isEnabled = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: SetupView(model: model, close: { [weak self] in self?.window?.close() }))
            w.setContentSize(NSSize(width: 520, height: 520))
            w.center()
            window = w
        }
        model.start()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { model.stop() }
}
