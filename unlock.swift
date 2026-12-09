// Unlock the phone with the Mac's Touch ID.
//
// The phone's passcode is saved in the Mac's Keychain (login keychain). Every unlock asks for Touch ID (or the
// Mac's password) first; then Paired wakes the phone, brings up its passcode screen and types the passcode over
// its own control connection. The passcode never goes on a command line, into a log or onto the clipboard.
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
                        // Wake it, bring up the passcode screen, type, confirm.
                        DispatchQueue.main.async { t.key(224) }                       // WAKEUP
                        usleep(400_000)
                        _ = Session.adb(["-s", serial, "shell", "wm dismiss-keyguard"], timeout: 8)
                        usleep(700_000)
                        DispatchQueue.main.async { t.text(code); t.key(66) }         // passcode, ENTER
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
