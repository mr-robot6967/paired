// Unlock the phone with the Mac's Touch ID.
//
// The phone's passcode is saved in the Mac's Keychain (login keychain). Every unlock asks for Touch ID (or the
// Mac's password) first; then Paired wakes the phone, brings up its passcode screen and enters the passcode: typed
// over its control connection, or, on phones whose PIN pad ignores typed keys, tapped on the keypad (through the
// mirror's touch channel, or as plain adb taps when the mirror isn't open). The passcode itself never goes into a
// log or onto the clipboard.
//
// iCloud Keychain sync isn't possible here: macOS only lets apps signed with a paid Apple developer identity
// store synced Keychain items (errSecMissingEntitlement for this ad-hoc signed app).
import Foundation
import AppKit
import LocalAuthentication
import Security

enum PhoneUnlock {
    private static let service = "io.github.mr-robot6967.paired.phone-passcode"
    private static var account: String { UserDefaults.standard.string(forKey: "phoneSerial") ?? "phone" }

    private static func baseQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static var hasPasscode: Bool {
        var q = baseQuery()
        q[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    @discardableResult static func save(_ code: String) -> Bool {
        remove()
        var q = baseQuery()
        q[kSecValueData as String] = Data(code.utf8)
        q[kSecAttrLabel as String] = "Paired: phone passcode"
        q[kSecAttrDescription as String] = "Used to unlock your phone after Touch ID"
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func remove() { SecItemDelete(baseQuery() as CFDictionary) }

    private static func read() -> String? {
        var q = baseQuery()
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static var automatic: Bool {
        get { UserDefaults.standard.object(forKey: "autoUnlock") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoUnlock") }
    }

    static func isLocked(_ serial: String) -> Bool {
        Session.adb(["-s", serial, "shell", "dumpsys window | grep -m1 -E 'isKeyguardShowing|mShowingLockscreen'"], timeout: 8)
            .contains("true")
    }

    private static var busy = false

    /// Touch ID, then type the passcode on the lock screen. `done(nil)` on success, or a message to show.
    static func unlock(serial: String, phoneName: String, typer: @escaping () -> Session?, done: @escaping (String?) -> Void) {
        guard !busy else { return }
        guard hasPasscode else { done("Add your phone's passcode first, in Settings → Unlock Phone with Touch ID."); return }
        busy = true
        DispatchQueue.global().async {
            guard isLocked(serial) else { busy = false; DispatchQueue.main.async { done(nil) }; return }
            DispatchQueue.main.async {
                let ctx = LAContext()
                ctx.localizedFallbackTitle = "Use Password"
                ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "unlock \(phoneName)") { ok, _ in
                    guard ok else { busy = false; DispatchQueue.main.async { done("Touch ID was cancelled, so your phone stays locked.") }; return }
                    DispatchQueue.global().async {
                        defer { busy = false }
                        guard let code = read() else { DispatchQueue.main.async { done("Couldn't read the saved passcode.") }; return }
                        guard let t = DispatchQueue.main.sync(execute: typer) else {
                            DispatchQueue.main.async { done("Your phone isn't connected.") }; return
                        }
                        // Wake it and bring up the passcode screen.
                        DispatchQueue.main.async { t.key(224) }                       // WAKEUP
                        usleep(400_000)
                        _ = Session.adb(["-s", serial, "shell", "wm dismiss-keyguard"], timeout: 8)
                        usleep(600_000)
                        if code.allSatisfy(\.isNumber), let pad = waitForKeypad(serial) {
                            // Some makers (realme/OPPO ColorOS, others) draw the PIN pad as one custom view that
                            // ignores typed keys, so tap the digits on its 3 x 4 grid like a finger would.
                            tapDigits(code, on: pad, serial: serial, session: t)
                        } else {
                            DispatchQueue.main.async { t.text(code); t.key(66) }     // standard keyguard: type, ENTER
                        }
                        var unlocked = false
                        for _ in 0 ..< 6 where !unlocked {
                            usleep(500_000)
                            unlocked = !isLocked(serial)
                        }
                        clog(unlocked ? "phone unlocked with Touch ID" : "phone unlock: passcode didn't unlock it")
                        DispatchQueue.main.async {
                            done(unlocked ? nil : "The saved passcode didn't unlock your phone. Update it in Settings → Unlock Phone with Touch ID.")
                        }
                    }
                }
            }
        }
    }

    // The lock screen's numeric keypad, if it's a single custom view (found by its id, e.g. "pinColorNumericKeyboard").
    private static func keypad(_ serial: String) -> CGRect? {
        let xml = Session.adb(["-s", serial, "shell", "uiautomator dump /sdcard/.paired-kg.xml >/dev/null 2>&1; cat /sdcard/.paired-kg.xml; rm -f /sdcard/.paired-kg.xml"], timeout: 10)
        for node in xml.components(separatedBy: "<node ").dropFirst() {
            guard let id = node.range(of: "resource-id=\"").map({ node[$0.upperBound...].prefix { $0 != "\"" } }),
                  id.lowercased().contains("numerickeyboard") || id.lowercased().hasSuffix("keypad") || id.lowercased().contains("pinkeyboard"),
                  let b = node.range(of: "bounds=\"[").map({ node[$0.upperBound...].prefix { $0 != "\"" } }) else { continue }
            let n = b.replacingOccurrences(of: "][", with: ",").replacingOccurrences(of: "]", with: "").split(separator: ",").compactMap { Double($0) }
            guard n.count == 4, n[2] > n[0], n[3] > n[1] else { continue }
            return CGRect(x: n[0], y: n[1], width: n[2] - n[0], height: n[3] - n[1])
        }
        return nil
    }

    // The PIN pad may not be up yet: face unlock can be scanning first. Look for it for a few seconds, swiping up
    // from the bottom (like a finger) if it doesn't appear.
    private static func waitForKeypad(_ serial: String) -> CGRect? {
        let size = Session.adb(["-s", serial, "shell", "wm size"], timeout: 8)
            .components(separatedBy: ":").last?.trimmingCharacters(in: .whitespaces).split(separator: "x").compactMap { Int($0) } ?? []
        for attempt in 0 ..< 7 {
            if let pad = keypad(serial) { return pad }
            if attempt >= 1, size.count == 2 {
                let x = size[0] / 2
                _ = Session.adb(["-s", serial, "shell", "input swipe \(x) \(size[1] * 85 / 100) \(x) \(size[1] * 35 / 100) 180"], timeout: 8)
            }
            usleep(700_000)
        }
        return nil
    }

    // Phone keypad layout: 1 2 3 / 4 5 6 / 7 8 9 / _ 0 _.
    private static func tapDigits(_ code: String, on pad: CGRect, serial: String, session: Session) {
        let cw = pad.width / 3, ch = pad.height / 4
        func center(_ d: Int) -> CGPoint {
            let (row, col) = d == 0 ? (3, 1) : ((d - 1) / 3, (d - 1) % 3)
            return CGPoint(x: pad.minX + cw * (CGFloat(col) + 0.5), y: pad.minY + ch * (CGFloat(row) + 0.5))
        }
        // Through the mirror's touch channel when it's open; otherwise adb taps (just coordinates, one at a time).
        let screen = Session.adb(["-s", serial, "shell", "wm size"], timeout: 8)
            .components(separatedBy: ":").last?.trimmingCharacters(in: .whitespaces).split(separator: "x").compactMap { Double($0) } ?? []
        let mirror = !session.controlOnly && screen.count == 2
        for c in code {
            guard let d = Int(String(c)) else { continue }
            let p = center(d)
            if mirror {
                let v = CGPoint(x: p.x * session.size.width / screen[0], y: p.y * session.size.height / screen[1])
                DispatchQueue.main.async { session.touch(0, at: v, id: 1); session.touch(1, at: v, id: 1) }
            } else {
                _ = Session.adb(["-s", serial, "shell", "input tap \(Int(p.x)) \(Int(p.y))"], timeout: 8)
            }
            usleep(140_000)
        }
    }

    // Settings → Unlock Phone with Touch ID…: save, change or remove the passcode.
    static func showSetup(phoneName: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Unlock \(phoneName) with Touch ID"
        a.informativeText = "Enter your phone's passcode. Paired keeps it in this Mac's Keychain and only uses it after Touch ID, "
            + "to unlock your phone when you open it here."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = hasPasscode ? "New passcode" : "Phone passcode"
        a.accessoryView = field
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        if hasPasscode { a.addButton(withTitle: "Remove Passcode") }
        a.window.initialFirstResponder = field
        switch a.runModal() {
        case .alertFirstButtonReturn:
            let code = field.stringValue
            guard !code.isEmpty else { return }
            if !save(code) { info("Couldn't save the passcode", "Your Mac's Keychain didn't accept it.") }
        case .alertThirdButtonReturn:
            remove()
        default: break
        }
        field.stringValue = ""
    }

    static func info(_ title: String, _ text: String) {
        let a = NSAlert(); a.messageText = title; a.informativeText = text
        NSApp.activate(ignoringOtherApps: true); a.runModal()
    }
}
