import Foundation
// Run with ./test.sh. Samples are shaped like real phone output, with made-up numbers and apps.
var failed = 0, total = 0
func check(_ ok: Bool, _ what: String) {
    total += 1
    if !ok { failed += 1; print("FAIL: \(what)") }
}

// Dual SIM (Redmi Note 8 Pro, Android 11): the call is on the second SIM.
func registry(_ a: Int, _ b: Int, _ na: String = "", _ nb: String = "") -> String {
    """
      Phone Id=0
        mCallState=\(a)
        mCallIncomingNumber=\(na)
      Phone Id=1
        mCallState=\(b)
        mCallIncomingNumber=\(nb)
    """
}
check(PhoneOutput.call(registry(0, 0)).state == 0, "both SIMs idle")
check(PhoneOutput.call(registry(0, 1, "", "+15550100")) == (1, "+15550100"), "ringing on SIM 2")
check(PhoneOutput.call(registry(1, 0, "+15550101", "")) == (1, "+15550101"), "ringing on SIM 1")
check(PhoneOutput.call(registry(0, 2)).state == 2, "in a call on SIM 2")
check(PhoneOutput.call(registry(2, 1, "", "+15550102")) == (1, "+15550102"), "second call rings during a call")
check(PhoneOutput.call("    mCallState=1\n    mCallIncomingNumber=+15550103") == (1, "+15550103"), "single SIM")
check(PhoneOutput.call("") == (0, ""), "no answer from the phone")

// Notification flags, hex (Android 11) and by name (newer).
func record(_ flags: String) -> String { "0x1: pkg=com.example user=UserHandle{0}: Notification(channel=c flags=\(flags) color=0x00000000 vis=PRIVATE))" }
for f in ["0x62", "0x2", "0x40", "0x200", "ONGOING_EVENT|NO_CLEAR", "FOREGROUND_SERVICE", "GROUP_SUMMARY"] {
    check(PhoneOutput.isBackgroundNotification(record(f)), "background: \(f)")
}
for f in ["0x0", "0x10", "0x11", "AUTO_CANCEL"] {
    check(!PhoneOutput.isBackgroundNotification(record(f)), "a real notification: \(f)")
}
check(!PhoneOutput.isBackgroundNotification("no flags here"), "no flags")

// Input injection.
check(PhoneOutput.inputBlocked("java.lang.SecurityException: Injecting to another application requires INJECT_EVENTS permission\n\tat x\ndone") == true, "MIUI blocks input")
check(PhoneOutput.inputBlocked("done") == false, "input allowed")
check(PhoneOutput.inputBlocked("") == nil, "phone gone")

check(PhoneOutput.lockScreenShowing("  KeyguardServiceDelegate\n      showing=false\n      inputRestricted=false") == false, "unlocked")
check(PhoneOutput.lockScreenShowing("      showing=true") == true, "locked")
check(PhoneOutput.lockScreenShowing("") == nil, "unknown lock state")

check(PhoneOutput.accessDenied("Error while accessing provider:com.android.contacts\njava.lang.SecurityException: Permission Denial: opening provider"), "contacts refused")
check(!PhoneOutput.accessDenied("Row: 0 display_name=Asha Rao, data1=+15550100"), "contacts allowed")

// The phone's screen: lit while locked, dark once it has stayed unlocked.
func run(_ readings: [Bool?]) -> [Bool?] {
    var screen = LockedScreenPower()
    return readings.map { screen.update(locked: $0) }
}
check(run([true, true, true]) == [nil, nil, nil], "stays lit while locked")
check(run([true, false, false, false, false, false]) == [nil, nil, nil, nil, false, nil], "darkens a few seconds after unlock")
check(run([false, false, false, false]) == [nil, nil, nil, false], "mirroring starts unlocked")
check(run([false, false, false, false, true]).last! == true, "relocking lights it again")
check(run([false, false, true, false, false, false]) == [nil, nil, nil, nil, nil, nil], "a relock restarts the wait")
check(run([nil, nil, nil, nil, nil]) == [nil, nil, nil, nil, nil], "unknown lock state changes nothing")

// Unlocking from the Mac.
check(PhoneOutput.validPIN("1234") && PhoneOutput.validPIN("correct horse 9!"), "PIN and password")
for bad in ["", "123", "pässword", "12\n34", String(repeating: "1", count: 33)] {
    check(!PhoneOutput.validPIN(bad), "rejected: \(bad.debugDescription)")
}
check(!PhoneOutput.unlockedSinceRestart("    State: RUNNING_LOCKED"), "restarted, not yet unlocked")
check(PhoneOutput.unlockedSinceRestart("    State: RUNNING_UNLOCKED"), "unlocked since restart")
check(!PhoneOutput.unlockedSinceRestart(""), "unknown user state")
check(PhoneOutput.lockScreenHasFocus("  mCurrentFocus=Window{1a2 u0 NotificationShade}"), "lock screen (Android 11)")
check(PhoneOutput.lockScreenHasFocus("  mCurrentFocus=Window{1a2 u0 StatusBar}"), "lock screen (Android 10)")
check(!PhoneOutput.lockScreenHasFocus("  mCurrentFocus=Window{1a2 u0 com.example/com.example.StatusBarActivity}"), "an app")
check(!PhoneOutput.lockScreenHasFocus("  mCurrentFocus=null"), "nothing focused")
// realme, Android 16, while mirroring (scrcpy adds a display): the first line is the extra display's.
check(PhoneOutput.lockScreenHasFocus("  mCurrentFocus=null\n  mCurrentFocus=Window{9fd121a u0 NotificationShade}\n    mFocusedWindow=Window{9fd121a u0 NotificationShade}"),
      "lock screen focused on the main display while mirroring")
check(!PhoneOutput.lockScreenHasFocus("  mCurrentFocus=Window{1a u0 com.example/com.example.Main}\n  mCurrentFocus=Window{2b u0 NotificationShade}"),
      "an app focused on another display: don't type")

// ColorOS (realme, Android 16): the PIN pad is one custom view; its bounds come from `uiautomator dump`.
let colorOS = """
<node index="0" text="" resource-id="com.android.systemui:id/oplusos_kgd_security_pin_six_view" class="android.widget.RelativeLayout" bounds="[0,0][1080,2400]" /><node index="3" text="" resource-id="com.android.systemui:id/pinColorNumericKeyboard" class="android.view.View" bounds="[168,1029][912,2007]" />
"""
if let pad = PhoneOutput.customKeypad(colorOS) {
    check(pad.x == 168 && pad.y == 1029 && pad.w == 744 && pad.h == 978, "ColorOS keypad bounds")
    let one = PhoneOutput.keypadCenter(1, in: pad)!, zero = PhoneOutput.keypadCenter(0, in: pad)!, nine = PhoneOutput.keypadCenter(9, in: pad)!
    check(one.x == 292 && abs(one.y - 1151.25) < 0.01, "digit 1: top left")
    check(nine.x == 788 && abs(nine.y - 1640.25) < 0.01, "digit 9: third row, right")
    check(zero.x == 540 && abs(zero.y - 1884.75) < 0.01, "digit 0: bottom middle")
} else { check(false, "ColorOS keypad found") }
check(PhoneOutput.customKeypad("<node resource-id=\"com.android.systemui:id/key1\" bounds=\"[0,0][100,100]\" />") == nil,
      "standard Android keypad (separate keys) isn't a custom one")
check(PhoneOutput.customKeypad("") == nil, "no lock screen dump")
check(PhoneOutput.passcodeScreenUp(colorOS), "ColorOS PIN screen up")
check(!PhoneOutput.passcodeScreenUp("<node resource-id=\"com.android.systemui:id/oplusos_kgd_security_pin_six_view\" />"),
      "ColorOS PIN view still behind the lock screen (no keypad yet): not ready")
check(PhoneOutput.passcodeScreenUp("<node resource-id=\"com.android.systemui:id/pinEntry\" />"), "standard PIN screen up")
check(!PhoneOutput.passcodeScreenUp("<node content-desc=\"Scanning face\" /><node content-desc=\"Device locked\" />"),
      "face unlock still scanning: no PIN pad yet")
check(PhoneOutput.keypadCenter(10, in: (0, 0, 300, 400)) == nil, "not a digit")
check(PhoneOutput.screenSize("Physical size: 1080x2400")! == (1080, 2400), "screen size")
check(PhoneOutput.screenSize("Physical size: 1440x3200\nOverride size: 1080x2400")! == (1080, 2400), "override size wins")
check(PhoneOutput.screenSize("") == nil, "no screen size")

check(PhoneOutput.shellQuote("a") == "'a'", "quote a letter")
check(PhoneOutput.shellQuote("$x") == "'$x'", "quote a dollar sign")
check(PhoneOutput.shellQuote("'") == "''\\'''", "quote a single quote")

check(PhoneOutput.bouncerShowing("     mIsBouncerShowing: true") == true, "PIN screen up (SystemUI)")
check(PhoneOutput.bouncerShowing("     mIsBouncerShowing: false") == false, "PIN screen not up (SystemUI)")
check(PhoneOutput.bouncerShowing("Lock Icon View Parameters:") == nil, "phone doesn't report it")
check(PhoneOutput.encodeKeypad((168, 1029, 744, 978)) == "168,1029,744,978", "remember a custom keypad")
check(PhoneOutput.decodeKeypad("168,1029,744,978").pad! == (168, 1029, 744, 978), "read back a custom keypad")
check(PhoneOutput.decodeKeypad("standard").known && PhoneOutput.decodeKeypad("standard").pad == nil, "standard keypad")
check(!PhoneOutput.decodeKeypad("junk").known, "nothing remembered")

func precise(_ fg: Int, _ fg2: Int = -1) -> String {
    "    mPreciseCallState=Ringing call state: 0, Foreground call state: \(fg), Background call state: 0, Disconnect cause: -1\n" +
    "    mPreciseCallState=Ringing call state: -1, Foreground call state: \(fg2), Background call state: -1, Disconnect cause: -1"
}
check(PhoneOutput.callConnected(precise(3)) == false, "outgoing call dialling: not answered yet")
check(PhoneOutput.callConnected(precise(4)) == false, "outgoing call ringing at the other end: not answered yet")
check(PhoneOutput.callConnected(precise(1)) == true, "call answered")
check(PhoneOutput.callConnected(precise(-1, 1)) == true, "answered on the second SIM")
check(PhoneOutput.callConnected(precise(0)) == nil, "no call")
check(PhoneOutput.callConnected("    mCallState=2") == nil, "phone without precise state")

check(PhoneOutput.failedAttempts("  FailedAttempts: {}") == 0, "no wrong attempts")
check(PhoneOutput.failedAttempts("  FailedAttempts: {0=2}") == 2, "two wrong attempts")
check(PhoneOutput.failedAttempts("  FailedAttempts: {10=1, 0=3}") == 3, "owner's count among other users")
check(PhoneOutput.failedAttempts("  FailedAttempts: {10=1}") == 0, "only another user's attempts")
check(PhoneOutput.failedAttempts("") == nil, "phone doesn't report attempts")

check(PhoneOutput.pinLength("resource-id=\"com.android.systemui:id/oplusos_kgd_security_pin_six_view\"") == 6, "ColorOS 6-digit PIN pad")
check(PhoneOutput.pinLength("resource-id=\"com.android.systemui:id/pinEntry\"") == 0, "PIN pad of any length")

let faceMode = """
<node resource-id="com.android.systemui:id/oplusos_kgd_security_pin_six_view" bounds="[0,0][1080,2400]"/><node text="Enter password" resource-id="com.android.systemui:id/showPasswordButton" class="android.widget.Button" bounds="[350,1662][730,1746]"/>
"""
let fc = PhoneOutput.passwordButtonCenter(faceMode)
check(fc != nil && fc!.x == 540 && fc!.y == 1704, "face-scan mode: Enter password button found")
check(PhoneOutput.passcodeScreenUp(faceMode) == false, "face-scan mode: pad not up yet")
check(PhoneOutput.passwordButtonCenter("<node resource-id=\"com.android.systemui:id/pinEntry\" bounds=\"[0,0][10,10]\"/>") == nil, "no Enter password button")


// Live Activities
let timerHead = "0x1: pkg=com.google.android.deskclock key=0|x|1|null|1: Notification(channel=Timers flags=ONGOING_EVENT|NO_CLEAR|FOREGROUND_SERVICE category=alarm)"
let timerLines = ["  android.template=String (android.app.Notification$DecoratedCustomViewStyle)", "  android.showChronometer=Boolean (true)",
                  "  android.chronometerCountDown=Boolean (true)", "  android.progress=Integer (0)", "  android.progressMax=Integer (0)"]
let timer = PhoneOutput.liveActivity(head: timerHead, lines: timerLines)
check(timer?.chronometer == true && timer?.countDown == true, "running timer is a Live Activity")
check(PhoneOutput.liveActivity(head: "flags=ONGOING_EVENT|FOREGROUND_SERVICE", lines: ["android.template=String (android.app.Notification$BigTextStyle)",
      "android.showChronometer=Boolean (false)", "android.progress=Integer (0)"]) == nil, "background service notice isn't")
check(PhoneOutput.liveActivity(head: "flags=ONGOING_EVENT|FOREGROUND_SERVICE", lines: ["android.template=String (android.app.Notification$MediaStyle)",
      "android.showChronometer=Boolean (true)"]) == nil, "media isn't (Now Playing has it)")
check(PhoneOutput.liveActivity(head: "flags=ONGOING_EVENT", lines: ["android.progress=Integer (40)", "android.progressMax=Integer (100)"])?.progress == 40, "download progress is")
check(PhoneOutput.liveActivity(head: "flags=ONGOING_EVENT|PROMOTED_ONGOING", lines: []) != nil, "Android 16 Live Update is")
check(PhoneOutput.liveActivity(head: "flags=AUTO_CANCEL", lines: ["android.showChronometer=Boolean (true)"]) == nil, "not ongoing isn't")
let t0 = Date(timeIntervalSince1970: 1000)
check(LiveActivity(key: "", pkg: "", title: "", text: "", when: 1_065_000, chronometer: true, countDown: true, progress: 0, progressMax: 0).status(now: t0) == "1:05", "countdown shows 1:05")
check(LiveActivity(key: "", pkg: "", title: "", text: "", when: 10_000_000 - 3_725_000, chronometer: true, countDown: false, progress: 0, progressMax: 0).status(now: Date(timeIntervalSince1970: 10_000)) == "1:02:05", "stopwatch shows 1:02:05")
check(LiveActivity(key: "", pkg: "", title: "", text: "", when: 0, chronometer: false, countDown: false, progress: 3, progressMax: 4).status() == "75%", "progress shows 75%")

let alarmDump = """
    ELAPSED_WAKEUP #30: Alarm{7d8b878 type 2 origWhen 191400913 whenElapsed 191400913 com.coloros.alarmclock} uid 10195 whenElapsed 191400913
      tag=*walarm*:oplus.intent.action.TIMER.ALERT
      type=ELAPSED_WAKEUP origWhen=+9m57s811ms window=0 exactAllowReason=policy_permission
    RTC_WAKEUP #119: Alarm{f43ecfb type 0 origWhen 1796906490335 whenElapsed 261572811 com.oplus.nas} uid 1000 whenElapsed 261572811
      tag=*walarm*:android.intent.action.ALARM_MT_CALL_COUNT_TIMER
      type=RTC_WAKEUP origWhen=2026-12-10 18:11:30.335 window=0
    ELAPSED_WAKEUP #31: Alarm{aa type 2 origWhen 1 whenElapsed 1 com.google.android.deskclock} uid 10100 whenElapsed 1
      tag=*walarm*:com.android.deskclock.action.TIMER_EXPIRED
      type=ELAPSED_WAKEUP origWhen=+1h2m3s window=0
"""
let timers = PhoneOutput.clockTimers(alarmDump)
check(timers.count == 2, "two clock timers, not the system's call timer")
check(timers.first?.pkg == "com.coloros.alarmclock" && abs((timers.first?.seconds ?? 0) - 597.811) < 0.01, "ColorOS timer: 9m57.8s left")
check(timers.last.map { $0.seconds == 3723 } == true, "Google Clock timer: 1h2m3s left")

// Connecting without a cable
let mdns = """
List of discovered mdns services
adb-ABCD1234EFGH5678-AbCdEf\t_adb-tls-connect._tcp.\t192.168.7.21:39421
adb-ABCD1234EFGH5678-AbCdEf\t_adb-tls-pairing._tcp.\t192.168.7.21:41234
adb-OTHER-xyz\t_adb._tcp.\t192.168.7.50:5555
"""
let services = PhoneOutput.mdnsServices(mdns)
check(services.count == 2, "two Wi-Fi debugging services found, classic _adb ignored")
check(services.first == MDNSService(name: "adb-ABCD1234EFGH5678-AbCdEf", kind: .connect, endpoint: "192.168.7.21:39421"), "connect service parsed")
check(services.last?.kind == .pairing && services.last?.endpoint == "192.168.7.21:41234", "pairing service parsed")
check(PhoneOutput.mdnsServices("List of discovered mdns services\n").isEmpty, "nothing advertised")
check(PhoneOutput.isEndpoint("192.168.7.21:5555") && !PhoneOutput.isEndpoint("192.168.7.21") && !PhoneOutput.isEndpoint("192.168.7.300:5555")
      && !PhoneOutput.isEndpoint("host.example.com:5555") && !PhoneOutput.isEndpoint("1.2.3:5555") && !PhoneOutput.isEndpoint("1.2.3.4:0"), "endpoint format")
check(PhoneOutput.isPrivateEndpoint("192.168.9.5:3000") && PhoneOutput.isPrivateEndpoint("10.0.0.2:3000") && PhoneOutput.isPrivateEndpoint("172.20.1.1:3000")
      && PhoneOutput.isPrivateEndpoint("100.72.1.1:5555") && PhoneOutput.isPrivateEndpoint("169.254.3.3:1234"), "home, office, Tailscale addresses are allowed")
check(!PhoneOutput.isPrivateEndpoint("8.8.8.8:5555") && !PhoneOutput.isPrivateEndpoint("172.32.0.1:5555") && !PhoneOutput.isPrivateEndpoint("100.63.0.1:5555")
      && !PhoneOutput.isPrivateEndpoint("203.0.113.9:5555"), "public addresses are refused")
check(PhoneOutput.isPairingCode("012345") && !PhoneOutput.isPairingCode("12345") && !PhoneOutput.isPairingCode("1234567") && !PhoneOutput.isPairingCode("12a456"), "6-digit pairing code")
let ok = PhoneOutput.pairOutcome("Successfully paired to 192.168.7.21:41234 [guid=adb-ABCD1234EFGH5678-AbCdEf]")
check(ok.ok && ok.serial == "ABCD1234EFGH5678", "pairing success gives the phone's serial")
check(!PhoneOutput.pairOutcome("Failed: Wrong password or connection was dropped.").ok, "wrong code fails")
check(PhoneOutput.pairOutcome("error: protocol fault (couldn't read status): connection reset").message.contains("try again"), "other failure has advice")
check(PhoneOutput.serialFromServiceName("adb-ABC-123-xyz") == "ABC-123" && PhoneOutput.serialFromServiceName("nope") == nil, "serial from service name")
check("adb-ABCD1234EFGH5678-AbCdEf._adb-tls-connect._tcp".isDiscoveredName && !"adb-ABCD1234EFGH5678-AbCdEf._adb-tls-connect._tcp".isUSBSerial
      && "ABCD1234EFGH5678".isUSBSerial && !"192.168.7.2:5555".isUSBSerial, "discovered names are neither USB nor addresses")
let usb = """
+-o Root  <class IORegistryEntry>
  +-o AppleT8112USBXHCI@00000000  <class AppleUSBXHCI>
    +-o RMX3869@01100000  <class IOUSBHostDevice>
      | {
      |   "idVendor" = 8921
      |   "USB Product Name" = "RMX3869"
      | }
    +-o Magic Keyboard@01200000  <class IOUSBHostDevice>
      | {
      |   "idVendor" = 1452
      |   "USB Product Name" = "Magic Keyboard"
      | }
"""
check(PhoneOutput.androidUSBPhone(usb) == "RMX3869", "phone on USB spotted by its maker")
check(PhoneOutput.androidUSBPhone("+-o Mouse@1 <class IOUSBHostDevice>\n  \"idVendor\" = 1452\n") == nil, "an Apple keyboard isn't a phone")

check(PhoneOutput.isOwnEndpoint("192.168.7.10:41234", ownAddresses: ["192.168.7.10", "10.0.0.2"]), "an advertisement from this Mac itself is ignored")
check(PhoneOutput.isOwnEndpoint("127.0.0.1:41234", ownAddresses: []), "loopback is ignored")
check(!PhoneOutput.isOwnEndpoint("192.168.7.22:41234", ownAddresses: ["192.168.7.10"]), "the phone is not ignored")

check(PhoneOutput.pairedAction(URL(string: "paired://unlock")!) == "unlock" && PhoneOutput.pairedAction(URL(string: "paired://open")!) == "open", "paired:// links: open and unlock")
check(PhoneOutput.pairedAction(URL(string: "PAIRED://Lock")!) == "lock", "paired:// is not case sensitive")
check(PhoneOutput.pairedAction(URL(string: "paired://format-disk")!) == nil && PhoneOutput.pairedAction(URL(string: "https://example.com")!) == nil, "other links are ignored")

print("\(total - failed)/\(total) checks passed")
exit(failed == 0 ? 0 : 1)
