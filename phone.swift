// Reading what the phone says back. Pure functions (no adb, no UI), so `./test.sh` can check them against
// output copied from real phones: makers and Android versions word these differently.
import Foundation

// When to light the phone's own screen on phones that must be unlocked with it on. Fed once a second.
struct LockedScreenPower {
    private var on = true          // lit when mirroring starts
    private var unlockedFor = 0

    // Returns the new screen state when it should change. nil lock state: can't tell, change nothing.
    mutating func update(locked: Bool?) -> Bool? {
        guard let locked else { return nil }
        unlockedFor = locked ? 0 : unlockedFor + 1
        let want = locked || (on && unlockedFor < 4)   // about 3 s after the unlock, to finish drawing
        guard want != on else { return nil }
        on = want
        return want
    }
}

enum PhoneOutput {
    // `dumpsys telephony.registry` has one block per SIM, so a dual-SIM phone reports two call states and the
    // call may be on either. Like Android itself: ringing wins over in a call, which wins over idle.
    static func call(_ registry: String) -> (state: Int, number: String) {
        var sims: [(state: Int, number: String)] = []
        for line in registry.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("mCallState=") {
                sims.append((Int(t.dropFirst("mCallState=".count)) ?? 0, ""))
            } else if t.hasPrefix("mCallIncomingNumber="), !sims.isEmpty {
                sims[sims.count - 1].number = String(t.dropFirst("mCallIncomingNumber=".count))
            }
        }
        return sims.first { $0.state == 1 } ?? sims.first { $0.state == 2 } ?? (0, "")
    }

    // `mPreciseCallState` (one per SIM): has the call been answered? Foreground call state 1 = active,
    // 3 = dialling, 4 = ringing at the other end. nil: can't tell (older phones), treat as answered.
    static func callConnected(_ registry: String) -> Bool? {
        var dialling = false
        for line in registry.split(separator: "\n") where line.contains("mPreciseCallState=") {
            guard let r = line.range(of: "Foreground call state: ") else { continue }
            let v = Int(line[r.upperBound...].prefix { $0.isNumber || $0 == "-" }) ?? -1
            if v == 1 { return true }
            if v == 3 || v == 4 { dialling = true }
        }
        return dialling ? false : nil
    }

    // Ongoing, foreground-service and group-summary notifications (downloads, VPN status, "app is running") aren't
    // news. Android 11 and 12 print the flags as a number (flags=0x62), newer versions by name.
    static func isBackgroundNotification(_ record: String) -> Bool {
        guard let r = record.range(of: "flags=") else { return false }
        let flags = record[r.upperBound...].prefix { $0 != " " && $0 != ")" }
        if flags.hasPrefix("0x") {
            // FLAG_ONGOING_EVENT 0x2, FLAG_FOREGROUND_SERVICE 0x40, FLAG_GROUP_SUMMARY 0x200
            return (Int(flags.dropFirst(2), radix: 16) ?? 0) & 0x242 != 0
        }
        return ["ONGOING_EVENT", "FOREGROUND_SERVICE", "GROUP_SUMMARY"].contains { flags.contains($0) }
    }

    // Output of `input keyevent 0 2>&1; echo done` (key 0 does nothing). nil: the phone didn't answer.
    // Xiaomi, OPPO and others refuse taps and keys from a computer until an extra developer switch is on.
    static func inputBlocked(_ output: String) -> Bool? {
        guard output.hasSuffix("done") else { return nil }
        return output.contains("INJECT_EVENTS")
    }

    // `dumpsys window policy`: is the lock screen up? nil: can't tell.
    static func lockScreenShowing(_ policy: String) -> Bool? {
        for line in policy.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "showing=true" { return true }
            if t == "showing=false" { return false }
        }
        return nil
    }

    // A PIN or password Paired can type: the characters a keyboard sends as key presses.
    static func validPIN(_ pin: String) -> Bool {
        (4 ... 32).contains(pin.count) && pin.unicodeScalars.allSatisfy { (32 ... 126).contains($0.value) }
    }

    // `dumpsys user`: the owner (listed first) has unlocked the phone since it restarted.
    static func unlockedSinceRestart(_ users: String) -> Bool {
        users.split(separator: "\n").first { $0.contains("State:") }?.contains("RUNNING_UNLOCKED") ?? false
    }

    // `mCurrentFocus=`: keys would go to the lock screen (named differently across Android versions), not to an app.
    // Phones with more than one display (e.g. while mirroring, which adds a virtual one) print a line per display,
    // so look at all of them: the lock screen must have focus on one, and no app may have it on any.
    static func lockScreenHasFocus(_ focus: String) -> Bool {
        let lines = focus.split(separator: "\n").filter { $0.contains("mCurrentFocus=") || $0.contains("mFocusedWindow=") }
        let lockScreen = lines.contains { l in ["NotificationShade", "StatusBar", "Keyguard", "Bouncer"].contains { l.contains(" \($0)}") } }
        let app = lines.contains { $0.contains("/") }   // app windows are named package/Activity
        return lockScreen && !app
    }

    // `uiautomator dump` of the lock screen: the PIN pad when it's one custom view that ignores typed keys
    // (realme / OPPO / OnePlus ColorOS: "pinColorNumericKeyboard"). Those must be tapped. nil: none showing.
    static func customKeypad(_ xml: String) -> (x: Double, y: Double, w: Double, h: Double)? {
        for node in xml.components(separatedBy: "<node ").dropFirst() {
            guard let r = node.range(of: "resource-id=\"") else { continue }
            let id = node[r.upperBound...].prefix { $0 != "\"" }.lowercased()
            guard id.contains("numerickeyboard") || id.contains("pinkeyboard") || id.hasSuffix("/keypad"),
                  let b = node.range(of: "bounds=\"[") else { continue }
            let n = node[b.upperBound...].prefix { $0 != "\"" }
                .replacingOccurrences(of: "][", with: ",").replacingOccurrences(of: "]", with: "")
                .split(separator: ",").compactMap { Double($0) }
            guard n.count == 4, n[2] > n[0], n[3] > n[1] else { continue }
            return (n[0], n[1], n[2] - n[0], n[3] - n[1])
        }
        return nil
    }

    // `uiautomator dump`: is a PIN or password entry ready to type into? ColorOS keeps its PIN view behind the lock
    // screen until you swipe up, so there it only counts once the keypad itself is in the tree.
    // ColorOS with face unlock: after the phone has slept, its PIN screen opens in face-scan mode with an
    // "Enter password" button and no number pad. Centre of that button, if it's showing and the pad isn't.
    static func passwordButtonCenter(_ xml: String) -> (x: Double, y: Double)? {
        guard customKeypad(xml) == nil else { return nil }
        for node in xml.components(separatedBy: "<node").dropFirst() where node.contains("/showPasswordButton\"") {
            guard let r = node.range(of: "bounds=\"[") else { continue }
            let nums = node[r.upperBound...].prefix { $0 != "\"" }
                .split(whereSeparator: { !$0.isNumber }).compactMap { Double($0) }
            guard nums.count == 4, nums[2] > nums[0], nums[3] > nums[1] else { continue }
            return ((nums[0] + nums[2]) / 2, (nums[1] + nums[3]) / 2)
        }
        return nil
    }

    static func passcodeScreenUp(_ xml: String) -> Bool {
        if customKeypad(xml) != nil { return true }
        if xml.contains("oplusos_kgd_security_pin") { return false }   // ColorOS PIN view, keypad still hidden
        return ["/pinEntry\"", "/passwordEntry\"", "/key1\""].contains { xml.contains($0) }
    }

    // SystemUI's `LockIconViewController` dump: "mIsBouncerShowing: true" while the PIN / password entry is up
    // (Android 12+). A fast, direct check; nil: this phone doesn't report it.
    static func bouncerShowing(_ dump: String) -> Bool? {
        guard let line = dump.split(separator: "\n").first(where: { $0.contains("mIsBouncerShowing") }) else { return nil }
        return line.contains("true")
    }

    // A remembered keypad: "x,y,w,h" for a custom one, "standard" for one that takes typed keys.
    static func encodeKeypad(_ pad: (x: Double, y: Double, w: Double, h: Double)?) -> String {
        guard let p = pad else { return "standard" }
        return [p.x, p.y, p.w, p.h].map { String(Int($0)) }.joined(separator: ",")
    }
    static func decodeKeypad(_ s: String) -> (known: Bool, pad: (x: Double, y: Double, w: Double, h: Double)?) {
        if s == "standard" { return (true, nil) }
        let n = s.split(separator: ",").compactMap { Double($0) }
        guard n.count == 4, n[2] > 0, n[3] > 0 else { return (false, nil) }
        return (true, (n[0], n[1], n[2], n[3]))
    }

    // `dumpsys lock_settings`: wrong PIN / password attempts for the owner (user 0) since the last unlock.
    // "FailedAttempts: {}" is none; "{0=2}" is two. nil: this phone doesn't report it.
    static func failedAttempts(_ dump: String) -> Int? {
        guard let line = dump.split(separator: "\n").first(where: { $0.contains("FailedAttempts:") }),
              let open = line.firstIndex(of: "{"), let close = line.lastIndex(of: "}"), open < close else { return nil }
        for entry in line[line.index(after: open) ..< close].split(separator: ",") {
            let kv = entry.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0] == "0" { return Int(kv[1]) ?? 0 }
        }
        return 0
    }

    // How many digits the PIN pad on screen takes, when it says (ColorOS: "..._pin_six_view"); 0 = any length.
    static func pinLength(_ xml: String) -> Int {
        if xml.contains("pin_six_view") { return 6 }
        if xml.contains("pin_four_view") { return 4 }
        return 0
    }

    // Centre of a digit on a phone keypad: 1 2 3 / 4 5 6 / 7 8 9 / _ 0 _.
    static func keypadCenter(_ digit: Int, in pad: (x: Double, y: Double, w: Double, h: Double)) -> (x: Double, y: Double)? {
        guard (0 ... 9).contains(digit) else { return nil }
        let (row, col) = digit == 0 ? (3, 1) : ((digit - 1) / 3, (digit - 1) % 3)
        return (pad.x + pad.w / 3 * (Double(col) + 0.5), pad.y + pad.h / 4 * (Double(row) + 0.5))
    }

    // `wm size`: "Physical size: 1080x2400" (an "Override size" line, if any, comes after and wins).
    static func screenSize(_ wm: String) -> (w: Double, h: Double)? {
        guard let line = wm.split(separator: "\n").last(where: { $0.contains("size:") }),
              let v = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces).split(separator: "x").compactMap({ Double($0) }),
              v.count == 2 else { return nil }
        return (v[0], v[1])
    }

    // One argument for the phone's shell, quoted so nothing in it is interpreted.
    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // The phone refused a `content query` (MIUI does this for contacts).
    static func accessDenied(_ output: String) -> Bool {
        output.contains("SecurityException") || output.contains("Permission Denial")
    }
}

// MARK: - Live Activities

struct LiveActivity: Equatable {
    var key, pkg, title, text: String
    var when: Double          // ms since 1970 (the notification's time; a timer's end, a stopwatch's start)
    var chronometer: Bool     // shows a running clock
    var countDown: Bool       // ...counting down to `when`
    var progress: Int, progressMax: Int

    // The short live text in the menu bar: a running clock, a percentage, or the start of its title.
        func status(now: Date = Date()) -> String {
            let a = self
            if a.chronometer, a.when > 0 {
                let secs = max(0, Int((a.countDown ? a.when / 1000 - now.timeIntervalSince1970 : now.timeIntervalSince1970 - a.when / 1000).rounded()))
                return secs >= 3600 ? String(format: "%d:%02d:%02d", secs / 3600, secs / 60 % 60, secs % 60)
                                    : String(format: "%d:%02d", secs / 60, secs % 60)
            }
            if a.progressMax > 0 { return "\(min(100, a.progress * 100 / a.progressMax))%" }
            let t = a.title.isEmpty ? a.text : a.title
            return t.count > 18 ? String(t.prefix(17)) + "…" : t
        }
}

extension PhoneOutput {
    // Is this notification (its dumpsys header and fields) a Live Activity? Ongoing and live (a running clock,
    // a progress bar, navigation), or promoted by Android 16 as a Live Update. Not media (Now Playing has those)
    // and not plain "app is running" background notices.
    static func liveActivity(head: String, lines: [String]) -> (chronometer: Bool, countDown: Bool, progress: Int, max: Int)? {
        func value(_ name: String) -> String? {
            for l in lines {
                let t = l.trimmingCharacters(in: .whitespaces)
                guard t.hasPrefix(name + "="), let open = t.firstIndex(of: "(") else { continue }
                return String(t[t.index(after: open)...].prefix { $0 != ")" })
            }
            return nil
        }
        let flags: String = head.range(of: "flags=").map { String(head[$0.upperBound...].prefix { $0 != " " && $0 != ")" }) } ?? ""
        let hex = flags.hasPrefix("0x") ? Int(flags.dropFirst(2), radix: 16) ?? 0 : 0
        let promoted = flags.contains("PROMOTED_ONGOING") || hex & 0x40000 != 0
        let ongoing = flags.contains("ONGOING_EVENT") || hex & 0x2 != 0
        guard promoted || ongoing else { return nil }
        if (value("android.template") ?? "").contains("MediaStyle") { return nil }
        let category: String = head.range(of: "category=").map { String(head[$0.upperBound...].prefix { $0 != " " && $0 != ")" }) } ?? ""
        let chrono = value("android.showChronometer") == "true"
        let down = value("android.chronometerCountDown") == "true"
        let progress = Int(value("android.progress") ?? "") ?? 0, max = Int(value("android.progressMax") ?? "") ?? 0
        let live = promoted || chrono || max > 0 || ["navigation", "progress", "stopwatch", "alarm"].contains(category)
        return live ? (chrono, down, progress, max) : nil
    }
}

extension PhoneOutput {
    // Timers set in a clock app, from `dumpsys alarm`: the app and seconds left. Clock apps such as ColorOS's keep
    // the countdown out of their notification ("Clock is running"), but its alarm says when it goes off:
    //   "... Alarm{7d8b878 type 2 ... com.coloros.alarmclock} uid ..."
    //   "  tag=*walarm*:oplus.intent.action.TIMER.ALERT"
    //   "  type=ELAPSED_WAKEUP origWhen=+9m57s811ms window=0 ..."
    static func clockTimers(_ dump: String) -> [(pkg: String, seconds: Double)] {
        let lines = dump.split(separator: "\n").map(String.init)
        var out: [(pkg: String, seconds: Double)] = []
        for (i, line) in lines.enumerated() where line.contains("tag=") && line.uppercased().contains("TIMER") {
            guard i > 0, i + 1 < lines.count else { continue }
            let alarm = lines[i - 1]
            guard let close = alarm.range(of: "} uid") else { continue }
            let pkg = String(alarm[..<close.lowerBound].split(separator: " ").last ?? "")
            guard pkg.lowercased().contains("clock") else { continue }   // a clock app's timer, not system timers
            guard let r = lines[i + 1].range(of: "origWhen=+") else { continue }
            let spec = lines[i + 1][r.upperBound...].prefix { $0 != " " }
            var total = 0.0, number = ""
            var rest = Substring(spec)
            while let c = rest.first {
                if c.isNumber { number.append(c); rest = rest.dropFirst(); continue }
                let unit: String
                if rest.hasPrefix("ms") { unit = "ms"; rest = rest.dropFirst(2) } else { unit = String(c); rest = rest.dropFirst() }
                let n = Double(number) ?? 0
                number = ""
                switch unit { case "d": total += n * 86400; case "h": total += n * 3600; case "m": total += n * 60
                              case "s": total += n; case "ms": total += n / 1000; default: break }
            }
            out.append((pkg, total))
        }
        return out.sorted { $0.seconds < $1.seconds }
    }
}

// MARK: - Connecting without a cable (Android's Wireless debugging) and spotting a phone on USB

struct MDNSService: Equatable {
    enum Kind { case connect, pairing }
    var name: String          // "adb-<hardware serial>-<random suffix>"
    var kind: Kind
    var endpoint: String      // "192.168.7.21:39421"
}

extension String {
    // adb lists a phone it found by itself over Wi-Fi under its service name, not an address
    // ("adb-<serial>-<suffix>._adb-tls-connect._tcp"): not a USB serial, and not an "ip:port" either.
    var isDiscoveredName: Bool { contains("._adb-tls-") }
    var isUSBSerial: Bool { !contains(":") && !isDiscoveredName }
}

extension PhoneOutput {
    // `adb mdns services`:
    //   List of discovered mdns services
    //   adb-ABCD1234EFGH5678-AbCdEf <tab> _adb-tls-connect._tcp. <tab> 192.168.7.21:39421
    //   adb-ABCD1234EFGH5678-AbCdEf <tab> _adb-tls-pairing._tcp. <tab> 192.168.7.21:41234
    static func mdnsServices(_ output: String) -> [MDNSService] {
        output.split(separator: "\n").compactMap { line in
            let f = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard f.count >= 3, let endpoint = f.last, isEndpoint(endpoint) else { return nil }
            let kind: MDNSService.Kind
            if f.contains(where: { $0.hasPrefix("_adb-tls-connect") }) { kind = .connect }
            else if f.contains(where: { $0.hasPrefix("_adb-tls-pairing") }) { kind = .pairing }
            else { return nil }
            return MDNSService(name: f[0], kind: kind, endpoint: endpoint)
        }
    }

    // "a.b.c.d:port", exactly.
    static func isEndpoint(_ s: String) -> Bool {
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let port = Int(parts[1]), (1 ... 65535).contains(port) else { return false }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        return octets.count == 4 && octets.allSatisfy { (0 ... 255).contains($0) } && parts[0].split(separator: ".").count == 4
    }

    // Only addresses on this Mac's own side of a router (home/office networks, Tailscale, link-local): a typo or a
    // hostile advertisement can't point Paired at a stranger's machine on the internet.
    static func isPrivateEndpoint(_ s: String) -> Bool {
        guard isEndpoint(s) else { return false }
        let o = s.split(separator: ":")[0].split(separator: ".").compactMap { Int($0) }
        return o[0] == 10 || (o[0] == 172 && (16 ... 31).contains(o[1])) || (o[0] == 192 && o[1] == 168)
            || (o[0] == 100 && (64 ... 127).contains(o[1])) || (o[0] == 169 && o[1] == 254)
    }

    // paired://open, unlock, lock, connect, settings, recents. Anything else is ignored.
    static func pairedAction(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == "paired" else { return nil }
        let name = (url.host ?? url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))).lowercased()
        return ["open", "unlock", "lock", "connect", "settings", "recents"].contains(name) ? name : nil
    }

    // An advertisement from this Mac itself (a test, or another tool on it) is never the phone.
    static func isOwnEndpoint(_ endpoint: String, ownAddresses: Set<String>) -> Bool {
        guard let ip = endpoint.split(separator: ":").first else { return false }
        return ownAddresses.contains(String(ip)) || ip.hasPrefix("127.")
    }

    static func isPairingCode(_ s: String) -> Bool { s.count == 6 && s.allSatisfy { $0.isASCII && $0.isNumber } }

    // `adb pair`: "Successfully paired to 192.168.7.21:41234 [guid=adb-ABCD1234EFGH5678-AbCdEf]" or
    // "Failed: Wrong password or connection was dropped." / "error: ...".
    static func pairOutcome(_ output: String) -> (ok: Bool, serial: String?, message: String) {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("Successfully paired") {
            var serial: String?
            if let r = text.range(of: "guid="), let end = text[r.upperBound...].firstIndex(of: "]") {
                serial = serialFromServiceName(String(text[r.upperBound ..< end]))
            }
            return (true, serial, "Paired")
        }
        let lower = text.lowercased()
        if lower.contains("wrong password") { return (false, nil, "That code didn't work. Check the 6 digits on your phone; the code changes each time the pairing screen opens.") }
        if lower.contains("timed out") || lower.contains("connection refused") || lower.contains("unable to connect") || lower.contains("cannot connect") {
            return (false, nil, "Couldn't reach the phone. Keep the \"Pair device with pairing code\" screen open on it, on the same Wi-Fi as this Mac.")
        }
        return (false, nil, "Pairing didn't work. Open the \"Pair device with pairing code\" screen on your phone and try again.")
    }

    // "adb-ABCD1234EFGH5678-AbCdEf" -> "ABCD1234EFGH5678" (the phone's hardware serial, then a random suffix).
    static func serialFromServiceName(_ name: String) -> String? {
        guard name.hasPrefix("adb-"), let last = name.lastIndex(of: "-"), last > name.index(name.startIndex, offsetBy: 4) else { return nil }
        let serial = String(name[name.index(name.startIndex, offsetBy: 4) ..< last])
        return serial.isEmpty ? nil : serial
    }

    // A phone plugged in by USB, from `ioreg -p IOUSB -l -w0`: its name if it's from a known Android maker.
    // Used to tell "no cable" from "cable in, but USB debugging is off".
    static func androidUSBPhone(_ ioreg: String) -> String? {
        let vendors: Set<Int> = [0x22d9, 0x2a70, 0x18d1, 0x04e8, 0x2717, 0x12d1, 0x2d95, 0x0e8d, 0x1004, 0x22b8, 0x0fce, 0x0b05,
                                 0x1782, 0x1bbb, 0x2ae5, 0x19d2, 0x0bb4, 0x05c6, 0x2916, 0x1949, 0x0489, 0x1ebf, 0x2e17]
        for block in ioreg.components(separatedBy: "+-o ").dropFirst() {
            guard let v = block.range(of: "\"idVendor\" = "),
                  let id = Int(block[v.upperBound...].prefix { $0.isNumber }), vendors.contains(id) else { continue }
            if let n = block.range(of: "\"USB Product Name\" = \""), let end = block[n.upperBound...].firstIndex(of: "\"") {
                return String(block[n.upperBound ..< end])
            }
            return "Phone"
        }
        return nil
    }
}
