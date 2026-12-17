// Paired: an iPhone Mirroring-style window for an Android phone, plus Continuity-style features.
// Talks to the scrcpy server (installed by Homebrew) directly, so the window can be
// borderless with rounded corners. Protocol: scrcpy doc/develop.md, matching server version.
import SwiftUI
import AppKit
import Carbon
import CryptoKit
import AVFoundation
import CoreMedia
import QuartzCore
import UserNotifications
import Combine

// Homebrew lives in /opt/homebrew on Apple silicon and /usr/local on Intel Macs.
let BREW = ["/opt/homebrew", "/usr/local"].first { FileManager.default.isExecutableFile(atPath: $0 + "/bin/adb") } ?? "/opt/homebrew"
let ADB = BREW + "/bin/adb"
let SERVER_JAR = BREW + "/share/scrcpy/scrcpy-server"

// MARK: - Shared state for the SwiftUI parts

final class Model: ObservableObject {
    @Published var name = UserDefaults.standard.string(forKey: "name") ?? "Phone"
    @Published var status = "Looking for your phone…"
    @Published var shown = false
    @Published var toolbar = false
    @Published var controlBlocked = false
    @Published var wallpaper: NSImage? = Wallpaper.cached()
    @Published var drift = false   // the wallpaper's slow drift on "Connecting to…"
    @Published var needsSetup = false   // the phone can't be found: offer the Connect Your Phone window
    @Published var inUse = false        // you picked the phone up: mirroring waits until it's locked again
    var openSetup: (() -> Void)?   // the phone's own, for "Connecting to…"
}

// The phone's wallpaper (lock screen's if it has its own), kept in Paired's cache folder and refreshed on connect.
enum Wallpaper {
    private static var file: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("io.github.mr-robot6967.paired", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d.appendingPathComponent("wallpaper.png")
    }
    static func cached() -> NSImage? { NSImage(contentsOf: file) }
    static func fetch(serial: String) -> NSImage? {
        guard Session.ensureHelpers(serial) else { return nil }
        let out = Session.adb(["-s", serial, "shell", "CLASSPATH=\(Session.helpersPath) app_process / PairedIcon 540 wallpaper"], timeout: 20)
        guard let line = out.split(separator: "\n").first(where: { $0.hasPrefix("wallpaper ") }),
              let data = Data(base64Encoded: String(line.dropFirst(10)).trimmingCharacters(in: .whitespaces)),
              data.count > 1000, let image = NSImage(data: data) else { return nil }
        try? data.write(to: file, options: .atomic)
        return image
    }
}

// Over the mirror while the phone refuses input, so ignored clicks aren't a mystery.
struct ControlBanner: View {
    var help: () -> Void
    var body: some View {
        Button(action: help) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                Text("Your phone is blocking clicks").font(.system(size: 12, weight: .medium))
                Text("How to fix").font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentColor)
            }
            .padding(.horizontal, 12).frame(height: 32)
            .background(.regularMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

// MARK: - "Connecting to…" (like iPhone Mirroring's)
// The phone window's own shape and place, filled with the phone's wallpaper, blurred and slowly drifting, with
// "Connecting to <phone>" on it. The live screen then fades in exactly where it is.

struct Splash: View {
    @ObservedObject var model: Model
    var bar: CGFloat
    private var connecting: Bool { model.status.hasPrefix("Connecting") || model.status.hasPrefix("Looking") }
    var body: some View {
        GeometryReader { g in
            let w = g.size.width, h = max(1, g.size.height - bar)
            VStack(spacing: 0) {
                Color.clear.frame(height: bar)
                ZStack {
                    background(width: w, height: h)
                    LinearGradient(colors: [.black.opacity(0.10), .black.opacity(0.38)], startPoint: .top, endPoint: .bottom)
                    VStack(spacing: 5) {
                        if connecting {
                            Text("Connecting to").font(.system(size: 15, weight: .medium)).foregroundStyle(.white.opacity(0.78))
                            Text(model.name).font(.system(size: 27, weight: .semibold)).foregroundStyle(.white)
                        } else if model.inUse {
                            Text("\(model.name) is in use").font(.system(size: 21, weight: .semibold)).foregroundStyle(.white)
                            Text(model.status).font(.system(size: 14)).foregroundStyle(.white.opacity(0.85))
                        } else if model.needsSetup {
                            Text("Unable to connect to your phone").font(.system(size: 21, weight: .semibold)).foregroundStyle(.white)
                            Text(model.status).font(.system(size: 14)).foregroundStyle(.white.opacity(0.85))
                        } else {
                            Text(model.name).font(.system(size: 24, weight: .semibold)).foregroundStyle(.white)
                            Text(model.status).font(.system(size: 14)).foregroundStyle(.white.opacity(0.8))
                        }
                    }
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 26)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 1)
                    .animation(.easeInOut(duration: 0.25), value: model.status)
                    if model.needsSetup {
                        Button { model.openSetup?() } label: {
                            Text("Connect Your Phone…").font(.system(size: 13, weight: .medium)).foregroundStyle(.white)
                                .padding(.horizontal, 16).frame(height: 32)
                                .background(.white.opacity(0.22), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 150)
                    }
                }
                .frame(width: w, height: h)
                .clipShape(RoundedRectangle(cornerRadius: w * 0.115, style: .continuous))
            }
        }
        .scaleEffect(model.shown ? 1 : 0.9)
        .opacity(model.shown ? 1 : 0)
        .animation(.spring(response: 0.5, dampingFraction: 0.84), value: model.shown)
        .onAppear {
            DispatchQueue.main.async { model.shown = true }
            // Reduce Motion: the wallpaper holds still (Apple's guidance: no automatic, repeating animation).
            if !model.drift, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                withAnimation(.easeInOut(duration: 7).repeatForever(autoreverses: true)) { model.drift = true }
            }
        }
    }

    @ViewBuilder private func background(width w: CGFloat, height h: CGFloat) -> some View {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            // Reduce Transparency: no blurred picture behind the text, a plain system surface.
            Color(nsColor: .windowBackgroundColor).frame(width: w, height: h)
        } else if let image = model.wallpaper {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                .frame(width: w, height: h)
                .blur(radius: 26)
                .scaleEffect(model.drift ? 1.22 : 1.12)
                .offset(x: model.drift ? w * 0.04 : -w * 0.04, y: model.drift ? -h * 0.03 : h * 0.03)
                .saturation(1.15)
        } else {   // before the first wallpaper arrives: a deep blue like Apple's
            LinearGradient(colors: [Color(nsColor: .systemIndigo).opacity(0.8), Color(nsColor: .systemBlue), Color(nsColor: .systemIndigo).opacity(0.55)],
                           startPoint: model.drift ? .topLeading : .top, endPoint: model.drift ? .bottomTrailing : .bottom)
        }
    }
}

// MARK: - Hover title bar (like iPhone Mirroring's)

struct TitleBar: View {
    @ObservedObject var model: Model
    var close: () -> Void
    var home: () -> Void
    var recents: () -> Void
    var apps: () -> Void
    var notifications: () -> Void
    var recentFiles: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: 50, height: 1)   // the window's own red, yellow and green buttons sit here
            Spacer(minLength: 0)
            Text(model.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Spacer(minLength: 0)
            Button(action: recentFiles) { Image(systemName: "photo.on.rectangle.angled").accessibilityLabel("Recent photos and files") }.help("Recent photos & files: drag them to your Mac")
            Button(action: notifications) { Image(systemName: "bell").accessibilityLabel("Notifications") }.help("Notifications  ⌘5")
            Button(action: home) { Image(systemName: "circle").accessibilityLabel("Home") }.help("Home  ⌘1")
            Button(action: apps) { Image(systemName: "square.grid.2x2").accessibilityLabel("All apps") }.help("All apps  ⌘3")
            Button(action: recents) { Image(systemName: "square.on.square").accessibilityLabel("Recent apps") }.help("Recent apps  ⌘2")
        }
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background(.regularMaterial, in: Capsule())
        .opacity(model.toolbar ? 1 : 0)
        .animation(.easeOut(duration: 0.2), value: model.toolbar)
    }
}

// MARK: - Sockets

final class Conn {
    let fd: Int32
    init?(port: UInt16, host: String = "127.0.0.1") {
        fd = socket(AF_INET, SOCK_STREAM, 0)
        if fd < 0 { return nil }
        var one: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        let r = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if r != 0 { close(fd); return nil }
    }
    func read(_ n: Int) -> Data? {
        var buf = Data(count: n)
        var got = 0
        let ok = buf.withUnsafeMutableBytes { p -> Bool in
            while got < n {
                let r = recv(fd, p.baseAddress! + got, n - got, 0)
                if r <= 0 { return false }
                got += r
            }
            return true
        }
        return ok ? buf : nil
    }
    func write(_ d: Data) {
        d.withUnsafeBytes { p in
            var sent = 0
            while sent < d.count {
                let r = send(fd, p.baseAddress! + sent, d.count - sent, 0)
                if r <= 0 { return }
                sent += r
            }
        }
    }
    func shut() { shutdown(fd, SHUT_RDWR); close(fd) }
}

extension Data {
    func u32(_ o: Int) -> UInt32 { self[startIndex + o ..< startIndex + o + 4].reduce(0) { $0 << 8 | UInt32($1) } }
    func u64(_ o: Int) -> UInt64 { self[startIndex + o ..< startIndex + o + 8].reduce(0) { $0 << 8 | UInt64($1) } }
    mutating func put<T: FixedWidthInteger>(_ v: T) { Swift.withUnsafeBytes(of: v.bigEndian) { append(contentsOf: $0) } }
}

// MARK: - Video: H.264 Annex B -> AVSampleBufferDisplayLayer

final class Video {
    let layer = AVSampleBufferDisplayLayer()
    private var format: CMVideoFormatDescription?
    private var sps = Data(), pps = Data()

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
    }

    static func nals(_ d: Data) -> [Data] {
        let b = [UInt8](d)
        var starts: [(Int, Int)] = []   // (start code index, payload index)
        var i = 0
        while i + 3 <= b.count {
            if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
                let s = (i > 0 && b[i - 1] == 0) ? i - 1 : i
                starts.append((s, i + 3)); i += 3
            } else { i += 1 }
        }
        if starts.isEmpty { return d.isEmpty ? [] : [d] }
        return starts.enumerated().map { k, s in
            let end = k + 1 < starts.count ? starts[k + 1].0 : b.count
            return Data(b[s.1 ..< end])
        }
    }

    func packet(_ data: Data, config: Bool) {
        var avcc = Data()
        for n in Video.nals(data) where !n.isEmpty {
            switch n[n.startIndex] & 0x1f {
            case 7: sps = n
            case 8: pps = n
            default:
                avcc.put(UInt32(n.count)); avcc.append(n)
            }
        }
        if !sps.isEmpty && !pps.isEmpty {
            var f: CMVideoFormatDescription?
            sps.withUnsafeBytes { s in pps.withUnsafeBytes { p in
                let ptrs = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                _ = CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                    parameterSetPointers: ptrs, parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &f)
            } }
            if let f { format = f }
            sps = Data(); pps = Data()
        }
        guard !config, !avcc.isEmpty, let format else { return }
        var block: CMBlockBuffer?
        let len = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: len, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: len, flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &block) == noErr, let block else { return }
        avcc.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: len) }
        var sample: CMSampleBuffer?
        var size = len
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size,
                sampleBufferOut: &sample) == noErr, let sample else { return }
        if let att = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(att) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(att, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        DispatchQueue.main.async {
            if self.layer.status == .failed { self.layer.flush() }
            self.layer.enqueue(sample)
        }
    }
}

// MARK: - Audio: raw 48 kHz stereo s16 -> AVAudioEngine

final class Audio {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private var queued = 0
    private let lock = NSLock()
    private(set) var heard = false   // any non-silent audio received (some phones only give silence for calls)
    // Over wireless the phone sends AAC (~128 kbit/s) instead of raw PCM (~1.5 Mbit/s), leaving the link to video.
    private let aacFormat: AVAudioFormat? = {
        var d = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
                                            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        return AVAudioFormat(streamDescription: &d)
    }()
    private var aac: AVAudioConverter?
    private var boostEnabled = Audio.boostOn
    private var gain: Float = 4, envelope: Float = 0
    static var boostOn: Bool {
        get { UserDefaults.standard.object(forKey: "soundBoost") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "soundBoost") }
    }
    func setBoost(_ on: Bool) { boostEnabled = on }
    // Phone sound on the Mac at all (Settings → Calls & Sound). Off: the phone's sound isn't requested or played.
    static var soundOn: Bool {
        get { UserDefaults.standard.object(forKey: "phoneSound") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "phoneSound") }
    }
    private var stopped = false
    private var observer: NSObjectProtocol?
    private static let queue = DispatchQueue(label: "audio-engine", qos: .userInitiated)

    init() {
        engine.attach(player)
        // A limiter after the level boost below, so loud parts never distort.
        let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
            componentType: kAudioUnitType_Effect, componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0))
        engine.attach(limiter)
        engine.connect(player, to: limiter, format: format)
        engine.connect(limiter, to: engine.mainMixerNode, format: format)
        let started = Date()
        do { try engine.start() } catch { clog("audio: the engine didn't start (\(error.localizedDescription))") }
        player.play()
        let took = Date().timeIntervalSince(started)
        if took > 2 { clog(String(format: "audio: the Mac's audio service took %.1f s to start the engine", took)) }
        // The Mac's sound output changed (AirPods in or out, a display's speakers): the engine stops itself, so start it again.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            Audio.queue.asyncAfter(deadline: .now() + 0.4) {
                guard let self, !self.stopped, !self.engine.isRunning else { return }
                do { try self.engine.start(); self.player.play(); clog("audio: restarted after the sound output changed") }
                catch { clog("audio: couldn't restart after the sound output changed (\(error.localizedDescription))") }
            }
        }
    }

    // AAC: the config packet carries the AudioSpecificConfig.
    func aacConfig(_ asc: Data) {
        guard let f = aacFormat, let c = AVAudioConverter(from: f, to: format) else { return }
        c.magicCookie = asc
        aac = c
    }

    func aacPacket(_ d: Data) {
        guard let c = aac, let f = aacFormat, !d.isEmpty else { return }
        lock.lock(); let backlog = queued; lock.unlock()
        if backlog > 8 { return }
        let input = AVAudioCompressedBuffer(format: f, packetCapacity: 1, maximumPacketSize: d.count)
        d.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: d.count) }
        input.byteLength = UInt32(d.count)
        input.packetCount = 1
        input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(d.count))
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2048) else { return }
        var given = false, err: NSError?
        c.convert(to: out, error: &err) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true; status.pointee = .haveData; return input
        }
        guard out.frameLength > 0 else { return }
        if !heard, let l = out.floatChannelData?[0], (0 ..< Int(out.frameLength)).contains(where: { abs(l[$0]) > 0.0003 }) { heard = true; clog("audio: AAC decoding, sound received") }
        schedule(out)
    }

    // Android hands over phone audio far quieter than it plays (about 28 dB down in testing, whatever the phone's
    // volume). Level it automatically: raise quiet sound towards a normal level (at most +32 dB), back off at once
    // when it gets loud, and never pump up silence. The limiter in the engine catches anything left over.
    private func level(_ buf: AVAudioPCMBuffer) {
        guard boostEnabled, let ch = buf.floatChannelData else { return }
        let n = Int(buf.frameLength), channels = Int(buf.format.channelCount)
        var peak: Float = 0
        for c in 0 ..< channels { for i in 0 ..< n { peak = max(peak, abs(ch[c][i])) } }
        envelope = max(peak, envelope * 0.997)                       // slow release, instant attack
        if envelope > 0.003 {                                        // not silence
            let target = min(40, 0.6 / envelope)                     // aim for peaks around 60 %, max +32 dB
            gain = target < gain ? target : gain + (target - gain) * 0.02
        } else {
            gain += (4 - gain) * 0.05                                // in silence, settle back so hiss isn't boosted
        }
        for c in 0 ..< channels { for i in 0 ..< n { ch[c][i] *= gain } }
    }

    private func schedule(_ buf: AVAudioPCMBuffer) {
        level(buf)
        lock.lock(); queued += 1; lock.unlock()
        player.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.queued -= 1; self.lock.unlock()
        }
    }

    func packet(_ d: Data) {
        let frames = d.count / 4
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        lock.lock(); let backlog = queued; lock.unlock()
        if backlog > 8 { return }  // keep latency low: drop if the Mac falls behind
        buf.frameLength = AVAudioFrameCount(frames)
        let l = buf.floatChannelData![0], r = buf.floatChannelData![1]
        d.withUnsafeBytes { p in
            let s = p.bindMemory(to: Int16.self)
            if !heard, s.contains(where: { abs(Int32(Int16(littleEndian: $0))) > 8 }) { heard = true }
            for i in 0 ..< frames {
                l[i] = Float(Int16(littleEndian: s[2 * i])) / 32768
                r[i] = Float(Int16(littleEndian: s[2 * i + 1])) / 32768
            }
        }
        schedule(buf)
    }
    // Off the calling thread: stopping talks to the audio service, and that can be slow.
    func stop() {
        stopped = true
        if let o = observer { NotificationCenter.default.removeObserver(o); observer = nil }
        let player = self.player, engine = self.engine
        Audio.queue.async { player.stop(); engine.stop() }
    }
}

// MARK: - Phone session (server + sockets + control)

final class Session {
    let serial: String
    let video = Video()
    var audio: Audio?
    private var videoConn: Conn?, audioConn: Conn?, controlConn: Conn?
    var phoneLocked: Bool?   // the phone's lock screen is showing (checked every second while the window is open)
    private(set) var lateSound: Session?   // Android 11: sound started separately, once the phone is unlocked
    private var server: Process?
    private let port = UInt16.random(in: 27200 ... 27999)
    private let scid = UInt32.random(in: 1 ... 0x7fff_ffff)
    private let controlQueue = DispatchQueue(label: "control")
    var size = CGSize(width: 1080, height: 2400)
    var onSize: ((CGSize) -> Void)?
    var onFirstFrame: (() -> Void)?
    var onEnd: (() -> Void)?
    var onClipboard: ((String) -> Void)?
    private var ended = false
    private(set) var frames = 0
    private(set) var screenOnWhileLocked = false

    let wireless: Bool
    let controlOnly: Bool
    let audioSource: String?   // audio-only session: "voice-call-downlink" for calls, "output" for phone sound
    init(serial: String, wireless: Bool, controlOnly: Bool = false, audioSource: String? = nil) {
        self.serial = serial; self.wireless = wireless; self.controlOnly = controlOnly; self.audioSource = audioSource
    }

    // Every phone command gets a time limit: if the phone drops off mid-command, adb can otherwise hang
    // forever and silently stall notifications, calls or reconnecting.
    static func adb(_ args: [String], timeout: TimeInterval = 20) -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = args
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let kill = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: kill)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        kill.cancel()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Round trip to the phone: tells the same Wi-Fi apart from a link across the internet.
    static func slowLink(_ serial: String) -> Bool {
        let host = serial.split(separator: ":").first.map(String.init) ?? serial
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/sbin/ping")
        p.arguments = ["-c", "5", "-i", "0.2", "-t", "3", host]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        // "round-trip min/avg/max/stddev = 2.7/24.9/121.1/34.4 ms"
        guard let stats = s.split(separator: "\n").last(where: { $0.contains("min/avg") }),
              let nums = stats.split(separator: "=").last?.split(separator: "/"), nums.count > 1,
              let best = Double(nums[0].trimmingCharacters(in: .whitespaces)) else { return false }
        // The fastest ping, not the average: an idle phone's Wi-Fi power saving inflates the average even on the
        // same network (~5-10 ms best), while across the internet even the best is 30 ms+.
        return best > 25
    }

    // Your own online Android devices on Tailscale (same account as this Mac), for when the phone's
    // Tailscale address changes. Callers must still check the hardware serial before trusting one.
    static func tailscalePhones() -> [String] {
        let cli = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
        guard FileManager.default.isExecutableFile(atPath: cli) else { return [] }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = ["status", "--json"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let me = (j["Self"] as? [String: Any])?["UserID"] as? NSNumber,
              let peers = j["Peer"] as? [String: [String: Any]] else { return [] }
        return peers.values.compactMap { peer in
            guard (peer["OS"] as? String) == "android", (peer["Online"] as? Bool) == true,
                  (peer["UserID"] as? NSNumber) == me, let ip = (peer["TailscaleIPs"] as? [String])?.first(where: { $0.hasPrefix("100.") })
            else { return nil }
            return ip
        }
    }

    // Phones listening for adb on this Mac's own network: for people without Tailscale, and for when the phone's
    // Wi-Fi address changed (or the Mac is on the phone's hotspot). Callers must still check the serial.
    private static var lastScan = Date.distantPast
    private static let scanLock = NSLock()
    static var rejected = Set<String>()          // hosts that weren't our phone: never try them again (guarded by scanLock)
    static func netKey(_ addr: UInt32, _ mask: UInt32) -> String { "\(addr & mask)/\(mask)" }
    static func lanPhones() -> [String] {
        // Only on networks where the phone has been seen (no adb-connecting to strangers' TVs on other Wi-Fi),
        // only one scan at a time, at most every 20 s.
        guard let net = Companion.macSubnet() else { return [] }
        guard (UserDefaults.standard.stringArray(forKey: "phoneNets") ?? []).contains(netKey(net.addr, net.mask)) else {
            if Date().timeIntervalSince(lastScan) > 300 {   // say so now and then, not every few seconds
                lastScan = Date()
                clog("not searching this Wi-Fi: the phone hasn't been connected on it before (connect once by USB or adb connect)")
            }
            return []
        }
        guard scanLock.try() else { return [] }
        defer { scanLock.unlock() }
        guard Date().timeIntervalSince(lastScan) > 20 else { return [] }
        lastScan = Date()
        let mask = net.mask | 0xFFFF_FC00            // at most a /22 (about 1,000 addresses)
        let base = net.addr & mask, size = Int(~mask)
        guard size > 1 else { return [] }
        let hosts = (1 ..< size).map { base + UInt32($0) }.filter { $0 != net.addr }
        var open: [String] = []
        // Fastest: the phone's Wi-Fi hardware address in the Mac's ARP table (learned while connected). An idle
        // phone's Wi-Fi power saving can make it answer too slowly for a quick port scan, but ARP still knows it.
        var found = arpPhones()
        if found.isEmpty {
            // 1.2 s per address: a phone in Wi-Fi power saving can take over half a second to answer.
            for start in stride(from: 0, to: hosts.count, by: 64) {   // 64 sockets at a time: well under the fd limit
                open += probe(Array(hosts[start ..< min(start + 64, hosts.count)]), port: 5555, timeoutMs: 1200)
            }
            usleep(500_000)                                           // late ARP replies from the scan land here
            found = arpPhones() + open
            clog("searched this Wi-Fi for the phone (\(hosts.count) addresses): \(open.isEmpty ? "nothing answered" : "\(open.count) answered")")
        }
        var seen = Set<String>()
        return found.filter { !rejected.contains($0) && seen.insert($0).inserted }
    }

    // IPs in the Mac's ARP table whose hardware address is one we've seen the phone use.
    static func arpPhones() -> [String] {
        let macs = Set(UserDefaults.standard.stringArray(forKey: "phoneMACs") ?? [])
        guard !macs.isEmpty else { return [] }
        return arpTable().filter { macs.contains($0.mac) }.map(\.ip)
    }
    static func arpTable() -> [(ip: String, mac: String)] {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/arp")
        p.arguments = ["-an"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return [] }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        // "? (192.0.2.42) at 00:00:5e:00:53:01 on en0 ifscope [ethernet]"
        return text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ")
            guard f.count > 3, f[2] == "at", f[1].hasPrefix("("), f[3].contains(":") else { return nil }
            let ip = String(f[1].dropFirst().dropLast())
            let mac = f[3].split(separator: ":").map { $0.count == 1 ? "0" + $0 : String($0) }.joined(separator: ":")
            return (ip, mac)
        }
    }
    // Remember the phone's Wi-Fi hardware address on this network (Android keeps one per network).
    static func learnMAC(ip: String) {
        _ = adbPing(ip)
        guard let mac = arpTable().first(where: { $0.ip == ip })?.mac, mac != "ff:ff:ff:ff:ff:ff" else { return }
        var macs = UserDefaults.standard.stringArray(forKey: "phoneMACs") ?? []
        if !macs.contains(mac) { macs = Array(([mac] + macs).prefix(8)); UserDefaults.standard.set(macs, forKey: "phoneMACs") }
    }
    private static func adbPing(_ ip: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/sbin/ping")
        p.arguments = ["-c", "1", "-t", "2", ip]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    // Non-blocking connect to many hosts at once; returns those that accept within the timeout.
    private static func probe(_ hosts: [UInt32], port: UInt16, timeoutMs: Int32) -> [String] {
        var fds: [pollfd] = [], addrs: [UInt32] = []
        for h in hosts {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { continue }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            a.sin_addr.s_addr = h.bigEndian
            let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            if r == 0 || errno == EINPROGRESS {
                fds.append(pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)); addrs.append(h)
            } else { close(fd) }
        }
        defer { for f in fds { close(f.fd) } }
        var open: [UInt32] = []
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while fds.contains(where: { $0.events != 0 }) {
            let left = Int32(deadline.timeIntervalSinceNow * 1000)
            if left <= 0 { break }
            for i in fds.indices { fds[i].revents = 0 }
            guard poll(&fds, nfds_t(fds.count), left) > 0 else { break }
            for i in fds.indices where fds[i].events != 0 && fds[i].revents != 0 {
                var err: Int32 = 0
                var len = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fds[i].fd, SOL_SOCKET, SO_ERROR, &err, &len)
                if err == 0 { open.append(addrs[i]) }
                fds[i].events = 0           // done with this one (poll ignores fds with no events)
            }
        }
        return open.map { h in [24, 16, 8, 0].map { String((h >> UInt32($0)) & 0xff) }.joined(separator: ".") }
    }


    // Connect to a wireless address and make sure it's the same phone we've paired with before.
    static func connectVerified(_ ip: String, port: Int = 5555, known: [String]) -> String? {
        let serial = "\(ip):\(port)"
        // adb connect waits ~75 s on an address that's gone; check the port answers within 3 s first.
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        probe.arguments = ["-z", "-G", "3", ip, String(port)]   // 3 s: an idle phone's Wi-Fi can be slow to answer
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        guard (try? probe.run()) != nil else { return nil }
        probe.waitUntilExit()
        guard probe.terminationStatus == 0 else { return nil }
        // A dropped Wi-Fi link leaves adb showing the phone "offline": drop it and connect afresh.
        if adb(["-s", serial, "get-state"], timeout: 5) == "offline" { _ = adb(["disconnect", serial]) }
        guard adb(["connect", serial]).contains("connected to") else { return nil }
        let state = adb(["-s", serial, "get-state"], timeout: 8)
        guard state == "device" else {
            _ = adb(["disconnect", serial])
            if state.contains("unauthorized") { reject(ip) }   // someone else's device: don't keep asking it
            return nil
        }
        guard verifyIdentity(serial) else { _ = adb(["disconnect", serial]); reject(ip); return nil }
        return serial
    }

    private static func reject(_ ip: String) { scanLock.lock(); rejected.insert(ip); scanLock.unlock() }

    // Is this our phone? A random secret is written to a shell-only file on the phone while it's plugged in
    // (the serial number alone isn't secret). Phones paired before this existed fall back to the serial once
    // and get a secret then.
    static let tokenPath = "/data/local/tmp/.paired-id"
    static func verifyIdentity(_ serial: String) -> Bool {
        let onPhone = adb(["-s", serial, "shell", "cat \(tokenPath) 2>/dev/null"])
        if let saved = UserDefaults.standard.string(forKey: "phoneToken") { return !onPhone.isEmpty && onPhone == saved }
        let id = adb(["-s", serial, "shell", "getprop", "ro.serialno"])
        guard let known = UserDefaults.standard.string(forKey: "phoneSerial"), !id.isEmpty, id == known else { return false }
        establishToken(serial)
        return true
    }
    // This phone, learned the moment you set it up yourself (plugged in, or paired with the code on its screen).
    static func rememberPhone(_ s: String) {
        let id = adb(["-s", s, "shell", "getprop", "ro.serialno"])
        if !id.isEmpty { UserDefaults.standard.set(id, forKey: "phoneSerial") }
        establishToken(s)
    }

    // MARK: Android's Wireless debugging (Android 11+): no cable, found by the phone advertising itself on Wi-Fi

    // Bonjour first (built in), then whatever adb's own discovery lists.
    static func mdnsServices() -> [MDNSService] {
        var all = Bonjour.shared.snapshot()
        for s in PhoneOutput.mdnsServices(adb(["mdns", "services"], timeout: 8)) where !all.contains(s) { all.append(s) }
        let own = ownAddresses()
        return all.filter { !PhoneOutput.isOwnEndpoint($0.endpoint, ownAddresses: own) }
    }

    // Every IPv4 address of this Mac.
    static func ownAddresses() -> Set<String> {
        var out = Set<String>()
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return out }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let a = p.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET) else { continue }
            var addr = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if let s = inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) { out.insert(String(cString: s)) }
        }
        return out
    }

    // Our own phone only (its hardware serial is in the service name), and only addresses on a private network.
    // adb itself refuses a phone that was never paired with this Mac.
    static func wirelessPhones() -> [String] {
        guard let serial = UserDefaults.standard.string(forKey: "phoneSerial"), !serial.isEmpty else { return [] }
        return mdnsServices().filter { $0.kind == .connect && $0.name.hasPrefix("adb-\(serial)-") && PhoneOutput.isPrivateEndpoint($0.endpoint) }.map(\.endpoint)
    }

    // `adb pair`. The code goes in on stdin, not the command line, where other programs could read it.
    static func pair(endpoint: String, code: String) -> (ok: Bool, serial: String?, message: String) {
        guard PhoneOutput.isPrivateEndpoint(endpoint) else { return (false, nil, "That address isn't on your own network. Use the address shown on the phone's pairing screen.") }
        guard PhoneOutput.isPairingCode(code) else { return (false, nil, "The pairing code is 6 digits.") }
        // adb waits half a minute on an address nobody answers: check the pairing screen is really there first.
        let parts = endpoint.split(separator: ":")
        let probe = Process()
        probe.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        probe.arguments = ["-z", "-G", "3", String(parts[0]), String(parts.last ?? "")]
        probe.standardOutput = FileHandle.nullDevice
        probe.standardError = FileHandle.nullDevice
        if (try? probe.run()) != nil {
            probe.waitUntilExit()
            if probe.terminationStatus != 0 {
                clog("pairing: the phone's pairing screen didn't answer")
                return (false, nil, "Unable to reach your phone. Keep the pairing screen open on it, on the same Wi-Fi network as this Mac.")
            }
        }
        let p = Process(), input = Pipe(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = ["pair", endpoint]
        p.standardInput = input
        p.standardOutput = out
        p.standardError = out
        guard (try? p.run()) != nil else { return (false, nil, "Couldn't start adb.") }
        input.fileHandleForWriting.write(Data((code + "\n").utf8))
        try? input.fileHandleForWriting.close()
        let kill = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 30, execute: kill)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        kill.cancel()
        let outcome = PhoneOutput.pairOutcome(String(decoding: data, as: UTF8.self))
        let raw = String(decoding: data, as: UTF8.self).lowercased()
        clog(outcome.ok ? "pairing: succeeded"
             : raw.contains("wrong password") ? "pairing: the phone refused the code (wrong or expired)"
             : "pairing: failed (\(raw.split(separator: "\n").last.map { String($0.prefix(60)) } ?? "no answer"))")
        return outcome
    }

    static func establishToken(_ serial: String) {
        var t = adb(["-s", serial, "shell", "cat \(tokenPath) 2>/dev/null"])
        if t.count < 32 {
            t = UUID().uuidString + UUID().uuidString
            _ = adb(["-s", serial, "shell", "umask 077; echo \(t) > \(tokenPath)"])
            guard adb(["-s", serial, "shell", "cat \(tokenPath) 2>/dev/null"]) == t else { return }
        }
        UserDefaults.standard.set(t, forKey: "phoneToken")
    }

    static func md5(_ path: String) -> String {
        guard let d = FileManager.default.contents(atPath: path) else { return "" }
        return Insecure.MD5.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: direct Wi-Fi channel (see relay/PairedRelay.java)
    // Over Wi-Fi, adb waits for an acknowledgement after every packet, so each hiccup stalls the picture. The relay
    // lets the Mac connect straight to the phone; adb only starts things. Falls back to adb if anything fails.
    private var relayHost: String?
    private var relayPort: UInt16 = 0
    private var relaySecret = ""
    private var relayProcess: Process?
    static var relayChecked = Set<String>()

    // The phone-side helpers (relay/: direct Wi-Fi channel, app icons), copied over when missing or changed.
    static let helpersPath = "/data/local/tmp/paired-relay.dex"
    @discardableResult static func ensureHelpers(_ serial: String) -> Bool {
        guard let dex = Bundle.main.path(forResource: "paired-relay", ofType: "dex") else { return false }
        let remote = helpersPath
        serverLock.lock(); var checked = relayChecked.contains(serial); serverLock.unlock()
        if checked, adb(["-s", serial, "shell", "[ -f \(remote) ] && echo ok"], timeout: 10) != "ok" { checked = false }
        if !checked {
            let remoteSum = adb(["-s", serial, "shell", "md5sum \(remote) 2>/dev/null"]).split(separator: " ").first.map(String.init) ?? ""
            if remoteSum != md5(dex) { _ = adb(["-s", serial, "push", dex, remote], timeout: 60) }
            serverLock.lock(); relayChecked.insert(serial); serverLock.unlock()
        }
        return true
    }

    private func startRelay(socketName: String, connections: Int) {
        guard let host = serial.split(separator: ":").first.map(String.init), Session.ipv4OK(host),
              Session.ensureHelpers(serial) else { return }
        let remote = Session.helpersPath
        let port = UInt16.random(in: 30000 ... 39999)
        let secret = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = ["-s", serial, "shell", "CLASSPATH=\(remote) app_process / PairedRelay \(port) \(secret) \(socketName) \(connections)"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let ready = DispatchSemaphore(value: 0)
        out.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            if String(decoding: d, as: UTF8.self).contains("READY") { ready.signal() }
        }
        guard (try? p.run()) != nil else { return }
        relayProcess = p
        guard ready.wait(timeout: .now() + 4) == .success else { clog("direct Wi-Fi channel unavailable; using adb"); return }
        relayHost = host; relayPort = port; relaySecret = secret
        clog("direct Wi-Fi channel: on")
    }

    // One connection to the phone's server: direct (with this session's secret) when the relay is up, else via adb.
    private func stream() -> Conn? {
        guard let host = relayHost else { return Conn(port: port) }
        guard let c = Conn(port: relayPort, host: host) else { return nil }
        c.write(Data((relaySecret + "\n").utf8))
        return c
    }

    static func ipv4OK(_ s: String) -> Bool { s.split(separator: ".").count == 4 && s.split(separator: ".").allSatisfy { UInt8($0) != nil } }

    static var serverChecked = Set<String>()
    static let serverLock = NSLock()
    private static var cachedVersion = ""
    static func serverVersion() -> String {
        if !cachedVersion.isEmpty { return cachedVersion }
        cachedVersion = readServerVersion()
        return cachedVersion
    }
    private static func readServerVersion() -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: BREW + "/bin/scrcpy")
        p.arguments = ["--version"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return "" }
        let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return s.split(separator: " ").dropFirst().first.map(String.init) ?? ""
    }

    func start() throws {
        let version = Session.serverVersion()
        guard !version.isEmpty, FileManager.default.fileExists(atPath: SERVER_JAR) else {
            throw NSError(domain: "Paired", code: 1, userInfo: [NSLocalizedDescriptionKey: "scrcpy is not installed.\nRun: brew install scrcpy"])
        }
        let remote = "/data/local/tmp/paired-server.jar"
        // We raise the screen timeout while mirroring (see below) and the server restores it afterwards. If a quick
        // restart ever found our 30 minutes still set, put the user's own value back first.
        if !controlOnly && audioSource == nil {
            let cur = Session.adb(["-s", serial, "shell", "settings", "get", "system", "screen_off_timeout"])
            if cur == "1800000", let saved = UserDefaults.standard.string(forKey: "phoneScreenTimeout") {
                _ = Session.adb(["-s", serial, "shell", "settings", "put", "system", "screen_off_timeout", saved])
            } else if Int(cur) != nil {
                UserDefaults.standard.set(cur, forKey: "phoneScreenTimeout")
            }
        }
        // Only upload the phone-side server when it changed (saves seconds on slow links).
        // Checksum checked once per phone per run (calls need to start fast), but some phones (e.g. Android 10)
        // remove the file after use, so always make sure it's still there.
        if Session.serverChecked.contains(serial),
           Session.adb(["-s", serial, "shell", "[ -f \(remote) ] && echo ok"], timeout: 10) != "ok" {
            Session.serverLock.lock(); Session.serverChecked.remove(serial); Session.serverLock.unlock()
        }
        if !Session.serverChecked.contains(serial) {
            let localSum = Session.md5(SERVER_JAR)
            let remoteSum = Session.adb(["-s", serial, "shell", "md5sum \(remote) 2>/dev/null"]).split(separator: " ").first.map(String.init) ?? ""
            if localSum.isEmpty || localSum != remoteSum {
                _ = Session.adb(["-s", serial, "push", SERVER_JAR, remote], timeout: 180)
            }
            Session.serverLock.lock(); Session.serverChecked.insert(serial); Session.serverLock.unlock()
        }
        if !controlOnly && audioSource == nil {
            screenOnWhileLocked = Session.adb(["-s", serial, "shell", "getprop", "ro.product.manufacturer"], timeout: 10)
                .caseInsensitiveCompare("Xiaomi") == .orderedSame
        }
        let socketName = String(format: "scrcpy_%08x", scid)
        _ = Session.adb(["-s", serial, "forward", "tcp:\(port)", "localabstract:\(socketName)"])
        if wireless { startRelay(socketName: socketName, connections: audioSource != nil || controlOnly ? 1 : 3) }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: ADB)
        var args = ["-s", serial, "shell", "CLASSPATH=\(remote)", "app_process", "/", "com.genymobile.scrcpy.Server", version,
                    String(format: "scid=%08x", scid), "log_level=info", "tunnel_forward=true", "clipboard_autosync=true"]
        if let src = audioSource {
            args += ["video=false", "control=false", "audio=true", "audio_codec=\(src == "output" && wireless ? "aac" : "raw")", "audio_source=\(src)", "power_on=false", "cleanup=false"]
        } else if controlOnly {
            // Just the control channel: no screen capture, and never wake the phone.
            args += ["video=false", "audio=false", "power_on=false", "cleanup=false"]
        } else {
            // Cable: full quality. Same Wi-Fi: lighter. Over the internet (e.g. phone on mobile data): lightest,
            // so frames stay small enough to arrive on time instead of piling up.
            let slow = wireless && Session.slowLink(serial)
            let (size, rate, fps) = !wireless ? (1920, 8_000_000, 60) : slow ? (960, 1_500_000, 30) : (1280, 4_000_000, 60)
            if slow { clog("slow link to phone: using the light stream") }
            args += ["video_codec=h264", "max_size=\(size)", "max_fps=\(fps)", "video_bit_rate=\(rate)", "audio=true",
                     wireless ? "audio_codec=aac" : "audio_codec=raw", "stay_awake=true",
                     // Unlocked, the phone would sleep (and lock) after its screen timeout while you watch something
                     // here. Raise it while mirroring; the server puts your setting back when mirroring ends.
                     "screen_off_timeout=1800000"]
        }
        p.arguments = args
        let logName = audioSource == "output" ? "Paired-sound.log" : audioSource != nil ? "Paired-call.log" : controlOnly ? "Paired-link.log" : "Paired.log"
        let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/" + logName)
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try? FileHandle(forWritingTo: logURL)
        p.standardOutput = log ?? FileHandle.nullDevice
        p.standardError = log ?? FileHandle.nullDevice
        p.terminationHandler = { [weak self] _ in self?.end() }
        try p.run()
        server = p

        // The server needs a moment to listen; a forward tunnel accepts before that, so wait for the dummy byte.
        var first: Conn?
        for _ in 0 ..< 100 {
            if let c = stream(), c.read(1) != nil { first = c; break }
            usleep(100_000)
        }
        guard let v = first else { throw NSError(domain: "Paired", code: 2, userInfo: [NSLocalizedDescriptionKey: "Couldn't start mirroring.\nUnplug and replug your phone."]) }
        if audioSource != nil {
            guard v.read(64) != nil, let codec = v.read(4)?.u32(0) else { throw NSError(domain: "Paired", code: 3) }
            let aac = codec == 0x0061_6163
            guard codec == 0x0072_6177 || aac else {
                throw NSError(domain: "Paired", code: 5, userInfo: [NSLocalizedDescriptionKey: "Your phone doesn't allow call audio to be captured."])
            }
            audioConn = v
            audio = Audio()
            Thread { [weak self] in self?.audioLoop(v, aac: aac); self?.end() }.start()
            return
        }
        if controlOnly {
            guard v.read(64) != nil else { throw NSError(domain: "Paired", code: 3) }
            controlConn = v
            Thread { [weak self] in self?.deviceLoop(v); self?.end() }.start()
            return
        }
        videoConn = v
        audioConn = stream()
        controlConn = stream()
        guard let meta = v.read(64) else { throw NSError(domain: "Paired", code: 3) }
        _ = meta
        guard let codec = v.read(4)?.u32(0), codec > 1 else {
            throw NSError(domain: "Paired", code: 4, userInfo: [NSLocalizedDescriptionKey: "Your phone refused screen capture."])
        }
        Thread { [weak self] in self?.videoLoop(v) }.start()
        if let c = controlConn { Thread { [weak self] in self?.deviceLoop(c) }.start() }
        // Audio needs Android 11+. On older phones the server switches it off (codec 0); either way, never let
        // waiting for audio hold up the picture.
        if let a = audioConn {
            Thread { [weak self] in
                guard let ac = a.read(4)?.u32(0) else { return }   // connection closed: the session is ending
                guard ac == 0x0072_6177 || ac == 0x0061_6163 else {   // "raw" / "aac"
                    self?.startSoundWhenUnlocked()
                    return
                }
                // Phone sound switched off: read and drop it, so the phone isn't left waiting.
                guard Audio.soundOn else { self?.audioLoop(a, aac: ac == 0x0061_6163, into: nil); return }
                // Build the player here, off the main thread: when the system's audio service is slow this can take
                // a long time, and the whole app froze while it did. Only hand it over on the main thread.
                let au = Audio()
                let player: Audio? = DispatchQueue.main.sync {
                    guard let self, !self.stopped else { return nil }
                    self.audio = au; return au
                }
                guard let player else { return }
                self?.audioLoop(a, aac: ac == 0x0061_6163, into: player)
            }.start()
        }
    }

    // Android 11 only lets sound be captured while the phone is unlocked, and mirroring often starts on the lock
    // screen. Wait for the unlock, then start sound on its own.
    private func startSoundWhenUnlocked() {
        guard Audio.soundOn else { return }
        guard Session.adb(["-s", serial, "shell", "getprop", "ro.build.version.sdk"]) == "30" else {
            clog("phone sound not available (needs Android 11 or later)"); return
        }
        clog("phone sound off: Android 11 shares it only while unlocked; waiting for the unlock")
        var attempts = 0, unreadable = 0
        var wait: UInt32 = 2
        while !stopped && attempts < 3 && unreadable < 5 {
            sleep(wait)
            wait = min(wait + 1, 10)   // check less often the longer the phone stays locked
            let policy = Session.adb(["-s", serial, "shell", "dumpsys window policy | grep -E '^ *showing='"], timeout: 8)
            let locked = PhoneOutput.lockScreenShowing(policy)
            unreadable = locked == nil ? unreadable + 1 : 0
            guard !stopped, locked == false else { continue }
            attempts += 1
            wait = 2
            let sound = Session(serial: serial, wireless: wireless, audioSource: "output")
            do { try sound.start() } catch { sound.stop(); continue }
            DispatchQueue.main.async {
                if self.stopped { sound.stop(); return }
                sound.onEnd = { [weak self] in self?.lateSound = nil; clog("phone sound ended") }
                self.lateSound = sound
                clog("phone sound: on")
            }
            return
        }
        if !stopped { clog("phone sound: gave up (couldn't read the lock screen, or the phone refused)") }
    }

    private func videoLoop(_ c: Conn) {
        var first = true
        while let h = c.read(12) {
            if h[h.startIndex] & 0x80 != 0 {
                let s = CGSize(width: Int(h.u32(4)), height: Int(h.u32(8)))
                size = s
                DispatchQueue.main.async { self.onSize?(s) }
                continue
            }
            let flags = h.u64(0)
            let len = Int(h.u32(8))
            guard let payload = c.read(len) else { break }
            let config = flags & (1 << 62) != 0
            video.packet(payload, config: config)
            if !config { frames += 1 }
            if first && !config {
                first = false
                DispatchQueue.main.async { self.onFirstFrame?() }
            }
        }
        end()
    }

    private func audioLoop(_ c: Conn, aac: Bool = false, into given: Audio? = nil) {
        while let h = c.read(12) {
            let len = Int(h.u32(8))
            guard let payload = c.read(len) else { break }
            let config = h.u64(0) & (1 << 62) != 0
            guard let out = given ?? audio else { continue }
            if aac {
                if config { out.aacConfig(payload) } else { out.aacPacket(payload) }
            } else if !config {
                out.packet(payload)
            }
        }
    }

    private func deviceLoop(_ c: Conn) {
        while let t = c.read(1) {
            switch t[t.startIndex] {
            case 0:
                guard let n = c.read(4)?.u32(0), let text = c.read(Int(n)) else { return }
                let s = String(decoding: text, as: UTF8.self)
                DispatchQueue.main.async { self.onClipboard?(s) }
            case 1: guard c.read(8) != nil else { return }
            case 2:
                guard c.read(2) != nil, let n = c.read(2) else { return }
                let len = Int(n[n.startIndex]) << 8 | Int(n[n.startIndex + 1])
                guard c.read(len) != nil else { return }
            default: return
            }
        }
    }

    private func end() {
        DispatchQueue.main.async {
            if self.ended { return }
            self.ended = true
            self.stop()
            self.onEnd?()
        }
    }

    private(set) var stopped = false
    func stop() {
        stopped = true
        lateSound?.stop(); lateSound = nil
        relayProcess?.terminate()   // the phone side exits by itself once the server's connections close
        videoConn?.shut(); audioConn?.shut(); controlConn?.shut()
        videoConn = nil; audioConn = nil; controlConn = nil
        audio?.stop(); audio = nil
        if let s = server, s.isRunning { s.terminationHandler = nil; s.interrupt() }
        let serial = self.serial, port = self.port
        DispatchQueue.global().async { _ = Session.adb(["-s", serial, "forward", "--remove", "tcp:\(port)"]) }
    }

    // MARK: control messages (client -> phone)

    private func send(_ d: Data) { let c = controlConn; controlQueue.async { c?.write(d) } }

    private func position(_ p: CGPoint, into d: inout Data) {
        d.put(Int32(p.x.rounded())); d.put(Int32(p.y.rounded()))
        d.put(UInt16(size.width)); d.put(UInt16(size.height))
    }

    // action: 0 down, 1 up, 2 move.
    // id: UInt64.max is scrcpy's mouse pointer (a left click becomes a finger);
    // any other id is a plain finger, used for trackpad swipes and pinches.
    func touch(_ action: UInt8, at p: CGPoint, id: UInt64 = .max) {
        let mouse = id == .max
        var d = Data([2, action])
        d.put(id)
        position(p, into: &d)
        d.put(UInt16(action == 1 ? 0 : 0xffff))
        d.put(Int32(mouse && action != 2 ? 1 : 0))   // action button: primary
        d.put(Int32(mouse && action != 1 ? 1 : 0))   // buttons held
        send(d)
    }

    func scroll(at p: CGPoint, dx: CGFloat, dy: CGFloat) {
        func fixed(_ v: CGFloat) -> Int16 { Int16(max(-1, min(1, v / 16)) * 32767) }
        var d = Data([3])
        position(p, into: &d)
        d.put(fixed(dx)); d.put(fixed(dy))
        d.put(Int32(0))
        send(d)
    }

    func key(_ code: Int32, meta: Int32 = 0) {
        for action: UInt8 in [0, 1] {
            var d = Data([0, action])
            d.put(code); d.put(Int32(0)); d.put(meta)
            send(d)
        }
    }

    func text(_ s: String) {
        let b = Data(s.utf8)
        guard !b.isEmpty, b.count <= 300 else { return }
        var d = Data([1]); d.put(UInt32(b.count)); d.append(b)
        send(d)
    }

    func paste(_ s: String) { setClipboard(s, paste: true) }

    func setClipboard(_ s: String, paste: Bool) {
        let b = Data(s.utf8)
        guard b.count < 200_000 else { return }
        var d = Data([9]); d.put(UInt64(0)); d.append(paste ? 1 : 0); d.put(UInt32(b.count)); d.append(b)
        send(d)
    }

    func scanFile(_ path: String) {
        let b = Data(path.utf8)
        var d = Data([22]); d.put(UInt32(b.count)); d.append(b)
        send(d)
    }

    func startApp(_ package: String) {
        let b = Data(package.utf8)
        guard b.count < 256 else { return }
        var d = Data([16, UInt8(b.count)]); d.append(b)
        send(d)
    }

    func displayPower(_ on: Bool) { send(Data([10, on ? 1 : 0])) }

    func notifications() { send(Data([5])) }
    func quickSettings() { send(Data([6])) }

    // A real finger swipe, played out over `duration` seconds.
    func swipe(from a: CGPoint, to b: CGPoint, duration: Double = 0.22) {
        let id: UInt64 = 3, steps = 14
        DispatchQueue.global(qos: .userInteractive).async {
            self.touch(0, at: a, id: id)
            for i in 1 ... steps {
                usleep(useconds_t(duration / Double(steps) * 1_000_000))
                let t = CGFloat(i) / CGFloat(steps)
                self.touch(2, at: CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), id: id)
            }
            self.touch(1, at: b, id: id)
        }
    }

    // Home, then swipe up from mid-screen: opens the app list.
    func allApps() {
        key(3)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
            let w = self.size.width, h = self.size.height
            self.swipe(from: CGPoint(x: w / 2, y: h * 0.70), to: CGPoint(x: w / 2, y: h * 0.25), duration: 0.3)
        }
    }
}

// MARK: - The mirror view (rounded phone screen) and window

final class ScreenView: NSView {
    var session: Session?
    var onSwipeUpWhileLocked: (() -> Void)?   // swiping up on the phone's lock screen: unlock with Touch ID
    static var lastInput = Date()            // your last click, key or scroll in the window (auto-pause)
    private var down = false
    private var downAt = CGPoint.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    var onDrop: (([URL]) -> Void)?
    override func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        let urls = s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if urls.isEmpty { return false }
        onDrop?(urls)
        return true
    }

    func attach(_ s: Session) {
        session = s
        s.video.layer.frame = bounds
        s.video.layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        layer?.addSublayer(s.video.layer)
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.width * 0.115
        session?.video.layer.frame = bounds
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func phonePoint(_ e: NSEvent) -> CGPoint {
        let p = convert(e.locationInWindow, from: nil)
        let s = session?.size ?? .zero
        let x = max(0, min(bounds.width, p.x)) / bounds.width * s.width
        let y = (bounds.height - max(0, min(bounds.height, p.y))) / bounds.height * s.height
        return CGPoint(x: x, y: y)
    }

    override func mouseDown(with e: NSEvent) {
        ScreenView.lastInput = Date()
        // Control-click: touch and hold (app menus, editing the home screen), like iPhone Mirroring.
        if e.modifierFlags.contains(.control) {
            let p = phonePoint(e), s = session
            s?.touch(0, at: p)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { s?.touch(1, at: p) }
            return
        }
        down = true; downAt = phonePoint(e); session?.touch(0, at: downAt)
    }
    override func mouseDragged(with e: NSEvent) { if down { session?.touch(2, at: phonePoint(e)) } }
    override func mouseUp(with e: NSEvent) {
        guard down else { return }
        down = false
        let p = phonePoint(e)
        session?.touch(1, at: p)
        if session?.phoneLocked == true, downAt.y - p.y > (session?.size.height ?? 0) * 0.12 { onSwipeUpWhileLocked?() }
    }
    override func rightMouseDown(with e: NSEvent) { session?.key(4) }   // back

    // Trackpad: two-finger scroll is sent as a real finger swipe, so content follows your
    // fingers and Android adds its own fling. A mouse wheel stays a wheel.
    private var swipe: CGPoint?
    private var swipeStart = CGPoint.zero
    private let swipeID: UInt64 = 2
    private var pinch: (center: CGPoint, gap: CGFloat)?
    private let pinchIDs: (UInt64, UInt64) = (10, 11)

    private var scale: CGFloat { (session?.size.height ?? bounds.height) / max(bounds.height, 1) }

    private var lockedSwipe: CGFloat = 0
    override func scrollWheel(with e: NSEvent) {
        guard let s = session else { return }
        ScreenView.lastInput = Date()
        // Two-finger swipe up on the locked phone (trackpad): unlock with Touch ID, once per swipe.
        if s.phoneLocked == true, e.hasPreciseScrollingDeltas {
            if e.phase == .began { lockedSwipe = 0 }
            if lockedSwipe >= 0 {
                lockedSwipe -= abs(e.scrollingDeltaY)   // any clear vertical swipe; the lock screen has nothing to scroll
                if lockedSwipe < -60 { lockedSwipe = 1; onSwipeUpWhileLocked?() }
            }
            return
        }
        if !e.hasPreciseScrollingDeltas {
            // Android: positive vscroll = content moves down; positive hscroll = content moves left.
            // Shift turns a mouse wheel sideways (macOS usually does this itself; not every mouse driver does).
            var dx = e.scrollingDeltaX, dy = e.scrollingDeltaY
            if e.modifierFlags.contains(.shift), dx == 0 { dx = dy; dy = 0 }
            s.scroll(at: phonePoint(e), dx: -dx, dy: dy)
            return
        }
        if !e.momentumPhase.isEmpty { return }   // the phone does its own momentum
        if e.phase.contains(.began) || (swipe == nil && e.phase.contains(.changed)) {
            if let p = swipe { s.touch(1, at: p, id: swipeID) }
            swipeStart = phonePoint(e)
            swipe = swipeStart
            s.touch(0, at: swipeStart, id: swipeID)
        }
        if e.phase.contains(.changed), var p = swipe {
            // macOS deltas already follow the user's scroll-direction setting:
            // positive = content moves down/right, which is a finger moving down/right.
            p.x += e.scrollingDeltaX * scale
            p.y += e.scrollingDeltaY * scale
            let size = s.size
            if p.x < 1 || p.y < 1 || p.x > size.width - 1 || p.y > size.height - 1 {
                // Ran off the screen: lift and put the finger back down to keep going.
                s.touch(1, at: swipe!, id: swipeID)
                p = swipeStart
                s.touch(0, at: p, id: swipeID)
            } else {
                s.touch(2, at: p, id: swipeID)
            }
            swipe = p
        }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled), let p = swipe {
            s.touch(1, at: p, id: swipeID)
            swipe = nil
        }
    }

    // Trackpad pinch: two fingers spreading or closing around the pointer.
    private func pinchPoints() -> (CGPoint, CGPoint)? {
        guard let p = pinch else { return nil }
        return (CGPoint(x: p.center.x - p.gap, y: p.center.y), CGPoint(x: p.center.x + p.gap, y: p.center.y))
    }

    override func magnify(with e: NSEvent) {
        guard let s = session else { return }
        let w = s.size.width
        if e.phase.contains(.began) {
            var c = phonePoint(e)
            let gap = w * 0.12
            c.x = max(gap + 2, min(w - gap - 2, c.x))
            pinch = (c, gap)
            if let (a, b) = pinchPoints() { s.touch(0, at: a, id: pinchIDs.0); s.touch(0, at: b, id: pinchIDs.1) }
        } else if e.phase.contains(.changed), var p = pinch {
            p.gap = max(8, min(min(p.center.x, w - p.center.x) - 2, p.gap * (1 + e.magnification)))
            pinch = p
            if let (a, b) = pinchPoints() { s.touch(2, at: a, id: pinchIDs.0); s.touch(2, at: b, id: pinchIDs.1) }
        }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled), let (a, b) = pinchPoints() {
            s.touch(1, at: b, id: pinchIDs.1); s.touch(1, at: a, id: pinchIDs.0)
            pinch = nil
        }
    }

    // Two-finger double-tap (smart zoom) = double-tap on the phone.
    override func smartMagnify(with e: NSEvent) {
        guard let s = session else { return }
        let p = phonePoint(e)
        s.touch(0, at: p); s.touch(1, at: p)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { s.touch(0, at: p); s.touch(1, at: p) }
    }

    override func keyDown(with e: NSEvent) {
        guard let s = session else { return }
        ScreenView.lastInput = Date()
        let cmd = e.modifierFlags.contains(.command)
        let chars = e.charactersIgnoringModifiers?.lowercased() ?? ""
        if cmd {
            switch chars {
            case "1": s.key(3)          // home
            case "2": s.key(187)        // recent apps
            case "3": s.allApps()
            case "4": s.quickSettings()     // like iPhone Mirroring's ⌘4 (Control Center)
            case "5": s.notifications()
            case "v": if let t = NSPasteboard.general.string(forType: .string) { s.paste(t) }
            case "c": s.key(31, meta: 0x1000 | 0x2000)  // ctrl+c on the phone
            case "a": s.key(29, meta: 0x1000 | 0x2000)  // ctrl+a
            case "x": s.key(52, meta: 0x1000 | 0x2000)  // ctrl+x
            default: super.keyDown(with: e)
            }
            return
        }
        let special: [UInt16: Int32] = [36: 66, 76: 66, 51: 67, 117: 112, 48: 61, 53: 4,
                                        123: 21, 124: 22, 125: 20, 126: 19, 115: 122, 119: 123]
        if let k = special[e.keyCode] { s.key(k); return }
        if let t = e.characters, !t.isEmpty { s.text(t) }
    }
}

final class MirrorWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// Transparent area above the phone; holds the hover title bar and drags the window.
final class Chrome: NSView {
    var onHover: ((Bool) -> Void)?
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with e: NSEvent) { onHover?(true) }
    override func mouseExited(with e: NSEvent) { onHover?(false) }
}

final class DragArea: NSView {
    override func mouseDown(with e: NSEvent) { window?.performDrag(with: e) }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = Model()
    var splash: NSWindow!
    var mirror: MirrorWindow?
    var screen: ScreenView?
    var blockedWatch: AnyCancellable?
    var session: Session?
    var signals: [DispatchSourceSignal] = []
    let started = Date()
    let barHeight: CGFloat = 40
    var wantMirror = true
    var pendingApp: String?
    let companion = Companion()
    var clipTimer: Timer?
    var useWatcher: Process?
    var watcherSerial: String?
    var inUseWait = false
    var keepAwake: DispatchSourceTimer?
    var unlockWatch: DispatchSourceTimer?
    var lastClipCount = NSPasteboard.general.changeCount
    var lastPhoneClip = ""

    func applicationDidFinishLaunching(_ n: Notification) {
        // One Paired at a time. The login item, the Dock and `open` can all start another copy; a second copy would add a
        // second menu bar icon and fight the first over the phone. Wait a moment first: during an update the old copy
        // is just on its way out.
        let me = NSRunningApplication.current
        func others() -> [NSRunningApplication] {
            NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "").filter { $0 != me && !$0.isTerminated }
        }
        for _ in 0 ..< 15 where !others().isEmpty { usleep(200_000) }
        if let other = others().first {
            clog("Paired is already running: this copy quits")
            other.activate(options: [])
            exit(0)
        }
        // Like iPhone Mirroring: locking the Mac (or its screen sleeping) ends mirroring, so the phone is free to
        // time out and lock itself instead of being kept awake for an empty desk.
        let stopForLock: (Notification) -> Void = { [weak self] _ in
            guard let self, self.session != nil || self.splash.isVisible else { return }
            clog("Mac locked or asleep: closing the mirror")
            self.closeMirror()
        }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: stopForLock)
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screensaver.didstart"), object: nil, queue: .main, using: stopForLock)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main, using: stopForLock)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: stopForLock)
        let menu = NSMenu(), item = NSMenuItem(), sub = NSMenu()
        sub.addItem(withTitle: "About Paired", action: #selector(showAbout), keyEquivalent: "").target = self
        sub.addItem(.separator())
        sub.addItem(withTitle: "Settings…", action: #selector(showSettings), keyEquivalent: ",").target = self
        sub.addItem(.separator())
        sub.addItem(withTitle: "Hide Paired", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthers = sub.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        sub.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        sub.addItem(.separator())
        sub.addItem(withTitle: "Quit Paired", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = sub; menu.addItem(item)
        let phoneItem = NSMenuItem(), phoneMenu = NSMenu(title: "Phone")
        phoneMenu.addItem(withTitle: "Phone (Contacts & Keypad)…", action: #selector(goDialer), keyEquivalent: "k").target = self
        phoneMenu.addItem(withTitle: "Unlock Phone", action: #selector(goUnlock), keyEquivalent: "u").target = self
        phoneMenu.addItem(withTitle: "Lock Phone", action: #selector(goLock), keyEquivalent: "l").target = self
        // Also here: on a crowded or notched menu bar the Paired icon can be hidden.
        phoneMenu.addItem(withTitle: "Set Up Touch ID Unlock…", action: #selector(goUnlockSetUp), keyEquivalent: "").target = self
        phoneMenu.addItem(withTitle: "Forget Saved Phone PIN", action: #selector(goUnlockForget), keyEquivalent: "").target = self
        phoneMenu.addItem(withTitle: "Recent Photos & Files…", action: #selector(showRecents), keyEquivalent: "").target = self
        phoneMenu.addItem(.separator())
        for (title, key, sel) in [("Home", "1", #selector(goHome)), ("Recent Apps", "2", #selector(goRecents)),
                                  ("All Apps", "3", #selector(goApps)), ("Quick Settings", "4", #selector(goQuickSettings)),
                                  ("Notifications", "5", #selector(goNotifications))] {
            phoneMenu.addItem(withTitle: title, action: sel, keyEquivalent: key).target = self
        }
        phoneItem.submenu = phoneMenu; menu.addItem(phoneItem)
        // Window sizes, like iPhone Mirroring's View menu.
        let viewItem = NSMenuItem(), viewMenu = NSMenu(title: "View")
        viewMenu.addItem(withTitle: "Larger", action: #selector(sizeLarger), keyEquivalent: "+").target = self
        let larger2 = viewMenu.addItem(withTitle: "Larger", action: #selector(sizeLarger), keyEquivalent: "=")
        larger2.target = self; larger2.isHidden = true; larger2.allowsKeyEquivalentWhenHidden = true   // ⌘= too, no Shift needed
        viewMenu.addItem(withTitle: "Smaller", action: #selector(sizeSmaller), keyEquivalent: "-").target = self
        viewMenu.addItem(withTitle: "Actual Size", action: #selector(sizeActual), keyEquivalent: "0").target = self
        viewMenu.addItem(withTitle: "Phone Size", action: #selector(sizePhone), keyEquivalent: "9").target = self
        viewItem.submenu = viewMenu; menu.addItem(viewItem)
        // Edit: so ⌘C, ⌘V and ⌘A work in text fields (the pairing code, an address, the PIN).
        let editItem = NSMenuItem(), editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        menu.insertItem(editItem, at: 1)
        // Window and Help, like every Mac app.
        let windowItem = NSMenuItem(), windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close Window", action: #selector(closeWindowAction), keyEquivalent: "w").target = self
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Bring All to Front", action: #selector(NSApplication.arrangeInFront(_:)), keyEquivalent: "")
        windowItem.submenu = windowMenu; menu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu
        let helpItem = NSMenuItem(), helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(withTitle: "Paired Help", action: #selector(openHelp), keyEquivalent: "?").target = self
        helpMenu.addItem(withTitle: "Report an Issue…", action: #selector(openIssues), keyEquivalent: "").target = self
        helpItem.submenu = helpMenu; menu.addItem(helpItem)
        NSApp.helpMenu = helpMenu
        NSApp.mainMenu = menu

        splash = MirrorWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 650), styleMask: .borderless, backing: .buffered, defer: false)
        splash.isOpaque = false
        splash.backgroundColor = .clear
        splash.hasShadow = true
        splash.isMovableByWindowBackground = true
        splash.contentView = NSHostingView(rootView: Splash(model: model, bar: barHeight))
        Bonjour.shared.start()
        model.openSetup = { [weak self] in self?.showConnectSetup() }
        placeSplash()
        splash.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signals.append(src)
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53, self?.mirror?.isVisible != true { self?.closeMirror(); return nil }
            return e
        }
        companion.app = self
        companion.start()
        hotKeys.register(kVK_ANSI_U, 1) { [weak self] in self?.companion.unlockPhone() }   // ⌥⌘U anywhere
        hotKeys.register(kVK_ANSI_L, 2) { [weak self] in self?.companion.lockPhone() }     // ⌥⌘L anywhere
        hotKeys.register(kVK_ANSI_P, 3) { [weak self] in self?.openMirror() }              // ⌥⌘P anywhere
        hotKeys.start()
        hangWatch.start()
        startClipboardSync()
        companion.migrateLoginItem()
        if OnboardingWindow.needed && !CommandLine.arguments.contains("--test-call") {
            // First run: welcome and setup first, then the phone.
            wantMirror = false
            splash.orderOut(nil)
            showOnboarding()
        } else if CommandLine.arguments.contains("--background") {
            wantMirror = false
            splash.orderOut(nil)
            NSApp.setActivationPolicy(.accessory)
        } else {
            poll()
        }
    }

    let onboarding = OnboardingWindow()
    @objc func showAbout() {
        let credits = NSMutableAttributedString(string: "Use your Android phone from your Mac.\n\nIncludes work by Dinesh Yerra (@dinokage).")
        let style = NSMutableParagraphStyle(); style.alignment = .center
        credits.addAttributes([.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style],
                              range: NSRange(location: 0, length: credits.length))
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    }
    @objc func openHelp() { NSWorkspace.shared.open(URL(string: "https://github.com/mr-robot6967/paired#readme")!) }
    @objc func openIssues() { NSWorkspace.shared.open(URL(string: "https://github.com/mr-robot6967/paired/issues")!) }

    let settingsWindow = SettingsWindow()
    @objc func showSettings() { settingsWindow.show(app: self, companion: companion) }
    let setupWindow = SetupWindow()
    func showConnectSetup() { setupWindow.show(app: self) }

    func showOnboarding() {
        onboarding.onFinish = { [weak self] in self?.openMirror() }
        onboarding.show(app: self, companion: companion)
    }

    // Right-clicking Paired in the Dock: the main actions, like a first-party app.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let m = NSMenu()
        let locked = session?.phoneLocked ?? companion.phoneLocked
        m.addItem(withTitle: "Open Phone", action: #selector(openPhoneFromDock), keyEquivalent: "").target = self
        if companion.serial != nil {
            m.addItem(withTitle: locked == false ? "Lock Phone" : "Unlock Phone",
                      action: locked == false ? #selector(goLock) : #selector(goUnlock), keyEquivalent: "").target = self
            m.addItem(withTitle: "Recent Photos & Files…", action: #selector(showRecents), keyEquivalent: "").target = self
        } else {
            m.addItem(withTitle: "Connect Your Phone…", action: #selector(connectFromDock), keyEquivalent: "").target = self
        }
        return m
    }
    @objc func openPhoneFromDock() { openMirror() }
    @objc func connectFromDock() { showConnectSetup() }

    // Opening the app (Dock, Spotlight, `phone`) while it runs in the menu bar.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        openMirror(); return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func openMirror(app package: String? = nil) {
        if let package { pendingApp = package }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if !wantMirror || session == nil {
            let connecting = wantMirror && session == nil && splash.isVisible
            wantMirror = true
            if session == nil {
                model.status = "Looking for your phone…"
                if !splash.isVisible { placeSplash(); model.shown = false; DispatchQueue.main.async { self.model.shown = true } }
                splash.alphaValue = 1
                splash.makeKeyAndOrderFront(nil)
                if !connecting { poll() }
                return
            }
        }
        mirror?.makeKeyAndOrderFront(nil)
        if let p = pendingApp { pendingApp = nil; session?.startApp(p) }
    }

    // The phone left Bluetooth range: close the window like iPhone Mirroring does.
    func phoneWentAway() {
        guard session != nil || splash.isVisible else { return }
        closeMirror()
    }

    func closeMirror() {
        wantMirror = false
        model.inUse = false
        pictureRetries = 0
        inUseWait = false
        stopUseWatcher()
        if let s = session {
            s.onEnd = nil
            s.displayPower(true)
            // The phone stays locked once the Mac is done with it, like iPhone Mirroring (real screen, see phoneInUse).
            let serial = s.serial
            DispatchQueue.global(qos: .userInitiated).async {
                _ = Session.adb(["-s", serial, "shell", "input keyevent 223"])
                DispatchQueue.main.async { s.stop() }
            }
            endInUseNotice(s.serial)
        }
        session = nil
        mirror?.orderOut(nil)
        splash.orderOut(nil)
        NSApp.setActivationPolicy(.accessory)
    }

    // Addresses the phone was last seen at (saved while it's plugged in).
    var addresses: [String] {
        get { UserDefaults.standard.stringArray(forKey: "addresses") ?? [] }
        // Newest first; only the last few, since each dead address costs a couple of seconds when reconnecting.
        set { UserDefaults.standard.set(((NSOrderedSet(array: newValue).array as? [String]) ?? []).prefix(4).map { $0 }, forKey: "addresses") }
    }

    @objc func closeWindowAction() { closeMirror() }
    @objc func goDialer() { companion.openDialer() }
    @objc func goUnlock() { companion.unlockPhone() }
    @objc func goLock() { companion.lockPhone() }
    @objc func goUnlockSetUp() { companion.setUpUnlock() }
    @objc func goUnlockForget() { companion.forgetUnlock() }
    @objc func goHome() { session?.key(3) }
    @objc func goRecents() { session?.key(187) }
    @objc func goApps() { session?.allApps() }
    @objc func goNotifications() { session?.notifications() }
    @objc func goQuickSettings() { session?.quickSettings() }

    func poll() {
        DispatchQueue.global().async {
            let all = Session.adb(["devices", "-l"]).split(separator: "\n").map(String.init).dropFirst()
            func ready(_ l: String) -> Bool { l.split(separator: " ").dropFirst().first == "device" }
            // (Hidden test switch `ignoreUSB`: behave as if unplugged, to test wireless with the cable in.)
            let usb = UserDefaults.standard.bool(forKey: "ignoreUSB") ? nil : all.first { $0.contains("usb:") && ready($0) }
            var serial = usb?.split(separator: " ").first.map(String.init)
            var wireless = false
            if let s = serial {
                // Plugged in: remember where to find the phone, and keep wireless access switched on.
                let ips = Session.adb(["-s", s, "shell", "ip -4 -o addr show | grep -E 'wlan|tun' | awk '{print $4}' | cut -d/ -f1"])
                    .split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                let tailscale = ips.filter { $0.hasPrefix("100.") }, lan = ips.filter { !$0.hasPrefix("100.") }
                DispatchQueue.main.async { self.addresses = tailscale + lan + self.addresses }
                if Session.adb(["-s", s, "shell", "getprop", "service.adb.tcp.port"]) != "5555" {
                    _ = Session.adb(["-s", s, "tcpip", "5555"])
                    sleep(3)
                }
            } else if let tcp = all.first(where: { !$0.contains("usb:") && !$0.contains("._adb-tls-") && ready($0) }) {
                serial = tcp.split(separator: " ").first.map(String.init); wireless = true
            } else {
                // Saved addresses first, then your own Tailscale phones (its Tailscale address can change).
                let known = DispatchQueue.main.sync(execute: { self.addresses })
                let lan = Session.lanPhones().filter { !known.contains($0) }
                let found = lan + Session.tailscalePhones().filter { !known.contains($0) && !lan.contains($0) }
                for ip in known + found {
                    if let s = Session.connectVerified(ip, known: known) {
                        serial = s; wireless = true
                        if found.contains(ip) { DispatchQueue.main.async { self.addresses = [ip] + self.addresses } }
                        break
                    }
                }
                // Not at a saved address: the phone's own Wireless debugging announces itself on this Wi-Fi.
                if serial == nil {
                    for ep in Session.wirelessPhones() {
                        let parts = ep.split(separator: ":")
                        if let ip = parts.first.map(String.init), let port = parts.last.flatMap({ Int($0) }),
                           let s = Session.connectVerified(ip, port: port, known: known) { serial = s; wireless = true; break }
                    }
                }
            }
            // Remember this phone's hardware serial, so a new address is only trusted if it's the same phone.
            if let s = serial, !s.contains(":") {   // plugged in: the one place we trust without checking
                Session.rememberPhone(s)
            }
            let unauthorized = all.contains { $0.contains("unauthorized") }
            let name = serial.map { Session.adb(["-s", $0, "shell", "settings", "get", "global", "device_name"]) } ?? ""
            DispatchQueue.main.async {
                guard self.wantMirror else { return }
                if self.companion.requireBluetooth && !self.companion.nearby {
                    self.model.status = self.companion.btStatus.isEmpty ? "Checking Bluetooth…" : self.companion.btStatus
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { if self.wantMirror && self.session == nil { self.poll() } }
                    return
                }
                guard let serial else {
                    self.model.needsSetup = true
                    self.model.status = unauthorized ? "Tap Allow on your phone to let this Mac connect."
                        : "Make sure it's unlocked and on the same Wi-Fi network as this Mac."
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.poll() }
                    return
                }
                if !name.isEmpty && name != "null" {
                    self.model.name = name
                    UserDefaults.standard.set(name, forKey: "name")
                }
                self.model.needsSetup = false
                self.model.status = wireless ? "Connecting wirelessly…" : "Connecting…"
                self.connect(serial, wireless: wireless)
            }
        }
    }

    func connect(_ serial: String, wireless: Bool) {
        let s = Session(serial: serial, wireless: wireless)
        session = s
        s.onSize = { [weak self] size in self?.fit(size) }
        s.onFirstFrame = { [weak self] in
            guard let self else { return }
            let wait = max(0, 1.4 - Date().timeIntervalSince(self.started))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { self.reveal() }
        }
        s.onEnd = { [weak self] in self?.lost() }
        s.onClipboard = { [weak self] text in self?.phoneClipboard(text) }
        DispatchQueue.global().async {
            do {
                try s.start()
                DispatchQueue.main.async { if self.session === s { self.startKeepAwake(); self.watchForPicture(s, serial: serial, wireless: wireless) } }
            } catch {
                DispatchQueue.main.async {
                    s.stop()
                    self.model.status = (error as NSError).localizedDescription
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        guard self.wantMirror else { return }
                        self.model.status = "Retrying…"; self.poll()
                    }
                }
            }
        }
    }

    // If no picture arrives (the phone dozed while the server started), start over instead of waiting forever.
    var pictureRetries = 0
    func watchForPicture(_ s: Session, serial: String, wireless: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            guard self.session === s, self.wantMirror, s.frames == 0 else { return }
            self.pictureRetries += 1
            clog("no picture after 8 s: restarting the mirror (try \(self.pictureRetries))")
            s.onEnd = nil
            s.stop()
            self.session = nil
            self.keepAwake?.cancel(); self.keepAwake = nil
            let gaveUp = self.pictureRetries > 3
            if gaveUp { self.pictureRetries = 0 }
            self.model.status = gaveUp ? "Your phone isn't sending its screen.\nUnlock it; Paired keeps trying." : "Connecting…"
            DispatchQueue.global().async {
                _ = Session.adb(["-s", serial, "shell", "input keyevent 224"], timeout: 5)
                // Through poll(), so the Bluetooth-only setting and device checks still apply.
                DispatchQueue.main.asyncAfter(deadline: .now() + (gaveUp ? 10 : 0)) {
                    if self.wantMirror && self.session == nil { self.poll() }
                }
            }
        }
    }

    func buildMirror() {
        let w = MirrorWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 900), styleMask: [.borderless, .resizable], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.delegate = self
        w.title = model.name
        w.collectionBehavior = [.fullScreenNone]

        let root = Chrome()
        let sv = ScreenView()
        let drag = DragArea()
        let bar = NSHostingView(rootView: TitleBar(model: model,
            close: { [weak self] in self?.closeMirror() },
            home: { [weak self] in self?.session?.key(3) },
            recents: { [weak self] in self?.session?.key(187) },
            apps: { [weak self] in self?.session?.allApps() },
            notifications: { [weak self] in self?.session?.notifications() },
            recentFiles: { [weak self] in self?.showRecents() }))
        root.addSubview(drag)
        root.addSubview(sv)
        root.addSubview(bar)
        titleBar = bar
        let banner = NSHostingView(rootView: ControlBanner { [weak self] in self?.companion.showControlHelp() })
        root.addSubview(banner)
        blockedWatch = model.$controlBlocked.sink { banner.isHidden = !$0 }
        for v in [drag, sv, bar, banner] { v.translatesAutoresizingMaskIntoConstraints = false }
        NSLayoutConstraint.activate([
            drag.topAnchor.constraint(equalTo: root.topAnchor),
            drag.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            drag.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            drag.heightAnchor.constraint(equalToConstant: barHeight),
            sv.topAnchor.constraint(equalTo: root.topAnchor, constant: barHeight),
            sv.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sv.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sv.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bar.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            bar.widthAnchor.constraint(equalTo: root.widthAnchor, multiplier: 0.95),
            banner.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            banner.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -28),
        ])
        // The system's own window buttons (not drawn copies): close, minimise, and zoom (off: the shape is the phone's).
        let close = NSWindow.standardWindowButton(.closeButton, for: .titled)!
        close.target = self; close.action = #selector(closeWindowAction)
        let mini = NSWindow.standardWindowButton(.miniaturizeButton, for: .titled)!
        mini.target = w; mini.action = #selector(NSWindow.miniaturize(_:))
        let zoom = NSWindow.standardWindowButton(.zoomButton, for: .titled)!
        zoom.isEnabled = false
        let lights = [close, mini, zoom]
        for (i, b) in lights.enumerated() {
            b.translatesAutoresizingMaskIntoConstraints = false
            b.alphaValue = 0
            root.addSubview(b)
            NSLayoutConstraint.activate([
                b.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 14 + CGFloat(i) * 20),
                b.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            ])
        }
        root.onHover = { [weak self] on in
            self?.model.toolbar = on
            NSAnimationContext.runAnimationGroup { c in
                c.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
                for b in lights { b.animator().alphaValue = on ? 1 : 0 }
            }
        }
        sv.onDrop = { [weak self] urls in self?.companion.send(urls) }
        sv.onSwipeUpWhileLocked = { [weak self] in self?.companion.unlockPhone() }
        w.contentView = root
        mirror = w
        screen = sv
    }

    // The phone window's frame for a phone screen of this size, centred (or kept where it is).
    func phoneFrame(_ size: CGSize, screen: NSScreen?, center: NSPoint?) -> NSRect {
        let vf = (screen ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        var h = min(vf.height * 0.86, 920.0)
        var wd = h * size.width / size.height
        if wd > vf.width * 0.8 { wd = vf.width * 0.8; h = wd * size.height / size.width }
        let c = center ?? NSPoint(x: vf.midX, y: vf.midY)
        let total = NSSize(width: wd, height: h + barHeight)
        return NSRect(x: c.x - total.width / 2, y: c.y - total.height / 2, width: total.width, height: total.height)
    }

    // "Connecting to…" takes the phone window's exact shape and place, so the live screen fades in right there.
    func placeSplash() {
        let d = UserDefaults.standard
        let size = CGSize(width: max(1, d.double(forKey: "phoneW")), height: max(1, d.double(forKey: "phoneH")))
        let known = size.width > 1 && size.height > 1
        let visible = mirror?.isVisible == true
        let f = phoneFrame(known ? size : CGSize(width: 1080, height: 2400), screen: mirror?.screen,
                           center: visible ? mirror.map { NSPoint(x: $0.frame.midX, y: $0.frame.midY) } : savedMirrorCenter())
        splash.setFrame(f, display: true)
    }

    // MARK: sizes (View menu)

    // Scale the window by `factor`, keeping its shape and centre, within the screen.
    private func resizeMirror(to height: CGFloat) {
        guard let w = mirror, w.isVisible, let s = session, s.size.width > 0 else { return }
        let vf = (w.screen ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        let h = min(max(height, 360), vf.height)
        let wd = h * s.size.width / s.size.height
        let c = NSPoint(x: w.frame.midX, y: w.frame.midY)
        var f = NSRect(x: c.x - wd / 2, y: c.y - (h + barHeight) / 2, width: wd, height: h + barHeight)
        if f.maxY > vf.maxY { f.origin.y = vf.maxY - f.height }
        if f.minY < vf.minY { f.origin.y = vf.minY }
        w.animator().setFrame(f, display: true)
    }
    private var screenHeight: CGFloat { (mirror?.frame.height ?? 0) - barHeight }
    @objc func sizeLarger() { resizeMirror(to: screenHeight * 1.15) }
    @objc func sizeSmaller() { resizeMirror(to: screenHeight / 1.15) }
    @objc func sizeActual() {   // one phone pixel per screen pixel
        guard let s = session else { return }
        resizeMirror(to: s.size.height / (mirror?.backingScaleFactor ?? 2))
    }
    @objc func sizePhone() { if let s = session { fit(s.size) } }

    // Where the phone window was last, if that's still on a screen.
    func savedMirrorCenter() -> NSPoint? {
        guard let a = UserDefaults.standard.array(forKey: "mirrorCenter") as? [Double], a.count == 2 else { return nil }
        let p = NSPoint(x: a[0], y: a[1])
        return NSScreen.screens.contains { $0.visibleFrame.contains(p) } ? p : nil
    }
    func windowDidMove(_ n: Notification) {
        guard let w = n.object as? NSWindow, w === mirror, w.isVisible else { return }
        UserDefaults.standard.set([Double(w.frame.midX), Double(w.frame.midY)], forKey: "mirrorCenter")
    }

    func fit(_ size: CGSize) {
        guard let w = mirror, size.width > 0, size.height > 0 else { return }
        UserDefaults.standard.set(Double(size.width), forKey: "phoneW")
        UserDefaults.standard.set(Double(size.height), forKey: "phoneH")
        let vf = (w.screen ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        var h = min(vf.height * 0.86, 920.0)
        var wd = h * size.width / size.height
        if wd > vf.width * 0.8 { wd = vf.width * 0.8; h = wd * size.height / size.width }
        let frame = w.frame
        let center = w.isVisible ? NSPoint(x: frame.midX, y: frame.midY) : (savedMirrorCenter() ?? NSPoint(x: vf.midX, y: vf.midY))
        let total = NSSize(width: wd, height: h + barHeight)
        w.contentAspectRatio = total
        w.setFrame(NSRect(x: center.x - total.width / 2, y: center.y - total.height / 2, width: total.width, height: total.height), display: true)
        w.invalidateShadow()
    }

    let hotKeys = HotKeys()
    let recents = RecentsPanel()
    var titleBar: NSView?
    @objc func showRecents() {
        guard let serial = session?.serial ?? companion.serial else { clog("recents: phone not connected"); return }
        // After the menu (if that's where this came from) has closed, or the panel closes with it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if let bar = self.titleBar, self.mirror?.isVisible == true { self.recents.show(relativeTo: bar, serial: serial) }
            else if let content = self.splash.contentView, self.splash.isVisible { self.recents.show(relativeTo: content, serial: serial) }
            else { clog("recents: open the phone window first"); return }
            clog("recents: shown")
        }
    }

    // MARK: the phone says it's in use from the Mac (like an iPhone in iPhone Mirroring)

    private var inUseSince: Date?
    static let macName = Host.current().localizedName ?? "your Mac"
    func startInUseNotice(_ serial: String) {
        guard inUseSince == nil else { return }
        inUseSince = Date()
        let title = PhoneOutput.shellQuote("In use from \(App.macName)")
        let text = PhoneOutput.shellQuote("Paired is using this phone from your Mac. Unlock it here to take it back.")
        DispatchQueue.global(qos: .utility).async {
            _ = Session.adb(["-s", serial, "shell", "cmd notification post -S bigtext -t \(title) paired_inuse \(text)"])
        }
    }
    func endInUseNotice(_ serial: String) {
        guard let since = inUseSince else { return }
        inUseSince = nil
        let minutes = max(1, Int(Date().timeIntervalSince(since) / 60 + 0.5))
        let title = PhoneOutput.shellQuote("Used from \(App.macName)")
        let text = PhoneOutput.shellQuote("This phone was used from your Mac for \(minutes) minute\(minutes == 1 ? "" : "s").")
        DispatchQueue.global(qos: .utility).async {
            // There's no "cancel" for shell notifications: snooze the old one for a year.
            let key = Session.adb(["-s", serial, "shell", "cmd notification list | grep -m1 '|paired_inuse|'"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { _ = Session.adb(["-s", serial, "shell", "cmd notification snooze --for 31536000000 \(PhoneOutput.shellQuote(key))"]) }
            _ = Session.adb(["-s", serial, "shell", "cmd notification post -S bigtext -t \(title) paired_used \(text)"])
        }
    }

    // MARK: auto-pause, like iPhone Mirroring: after 10 minutes without a click, key or scroll in the window

    private var idleWatch: Timer?
    static let idleLimit: TimeInterval = 600
    func startIdleWatch() {
        idleWatch?.invalidate()
        idleWatch = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] t in
            guard let self, self.session != nil, self.mirror?.isVisible == true else { t.invalidate(); return }
            if Date().timeIntervalSince(ScreenView.lastInput) > App.idleLimit {
                clog("paused: no use for 10 minutes")
                t.invalidate()
                self.closeMirror()
            }
        }
    }

    let hangWatch = HangWatch()
    var openedOnConnect = false

    func reveal() {
        guard wantMirror, let s = session else { return }
        pictureRetries = 0
        if mirror == nil { buildMirror() }
        guard let w = mirror, let sv = screen else { return }
        sv.attach(s)
        fit(s.size)
        // The phone's screen stays dark while you use it here (Xiaomi: once it's unlocked, see startScreenWatch).
        s.displayPower(s.screenOnWhileLocked)
        w.alphaValue = 0
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(sv)
        NSApp.activate(ignoringOtherApps: true)
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.35
            splash.animator().alphaValue = 0
            w.animator().alphaValue = 1
        } completionHandler: {
            self.splash.orderOut(nil)
            self.splash.alphaValue = 1
            w.invalidateShadow()
        }
        if let p = pendingApp { pendingApp = nil; s.startApp(p) }
        startInUseNotice(s.serial)
        ScreenView.lastInput = Date()
        startIdleWatch()
        startUseWatcher(s.serial)
        startScreenWatch(s)   // every phone: the window needs to know when it's locked (swipe up to unlock)
        // Opened because the phone just connected: unlock it with Touch ID right away, like iPhone Mirroring.
        if openedOnConnect {
            openedOnConnect = false
            if companion.unlockOnOpen && companion.unlockSaved { companion.unlockPhone() }
        }
    }

    // Xiaomi phones: the home screen only reveals its icons if the phone's screen is on at the moment of unlocking.
    // Otherwise the mirror shows just the wallpaper, though taps still open the hidden apps. So keep the screen lit
    // while the phone is locked, and darken it once it has stayed unlocked long enough to finish drawing.
    func startScreenWatch(_ s: Session) {
        var screen = LockedScreenPower()
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "screenwatch"))
        t.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in
            let policy = Session.adb(["-s", s.serial, "shell", "dumpsys window policy | grep -E '^ *showing='"], timeout: 8)
            let locked = PhoneOutput.lockScreenShowing(policy)
            DispatchQueue.main.async { s.phoneLocked = locked }
            guard s.screenOnWhileLocked else { return }   // Xiaomi only: keep its screen lit while locked
            guard let on = screen.update(locked: locked) else { return }
            DispatchQueue.main.async {
                guard let self, self.session === s else { return }
                clog(on ? "phone locked: leaving its screen on until it is unlocked" : "phone unlocked: darkening its screen")
                s.displayPower(on)
            }
        }
        t.resume()
        unlockWatch = t
    }

    // MARK: one place at a time, like iPhone Mirroring
    // Real touches, the power button or the fingerprint sensor on the phone mean you've picked it up:
    // hand it back to you and pause here until you lock it. (Taps from the Mac never show up here.)
    func startUseWatcher(_ serial: String) {
        stopUseWatcher()
        let script = """
        pkill -x getevent
        echo "DEVS $(getevent -pl 2>/dev/null | awk '/^add device/{d=$4} /ABS_MT_POSITION_X|KEY_POWER/{print d} /name:/{ if (tolower($0) ~ /touch|fingerprint|fp_input|goodix_fp|fpc/) print d }' | sort -u | tr '\\n' ' ')"
        exec getevent -l
        """
        // getevent takes a single device, so watch them all and keep only the hand-operated ones: any touchscreen
        // (multi-touch) or power-button device, plus fingerprint sensors, chosen by capability so it works on any brand.
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = ["-s", serial, "shell", script]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let armed = Date().addingTimeInterval(1.5)
        var devs: Set<String> = [], pending = ""
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            pending += String(decoding: data, as: UTF8.self)
            var lines = pending.components(separatedBy: "\n")
            pending = lines.removeLast()
            var hands = false
            for raw in lines {
                let l = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if l.hasPrefix("DEVS ") { devs = Set(l.dropFirst(5).split(separator: " ").map(String.init)); continue }
                guard Date() > armed, let colon = l.firstIndex(of: ":"), devs.contains(String(l[..<colon])) else { continue }
                if l.contains("ABS_MT_") || l.contains("BTN_TOUCH") || (l.contains("EV_KEY") && !l.contains("KEY_VOLUME")) { hands = true }
            }
            if hands { DispatchQueue.main.async { self?.phoneInUse() } }
        }
        p.terminationHandler = { p in clog("phone-use watcher ended (\(p.terminationStatus))") }
        try? p.run()
        useWatcher = p; watcherSerial = serial
        clog("phone-use watcher started")
        startKeepAwake()
    }

    // Over wireless Android won't keep the phone awake for us (stay-awake only works while charging): it dozes
    // after the lock-screen timeout (~10 s) and the mirror goes black, or never sends a first picture at all.
    // Nudge it from the moment we connect and every 1.5 s (the server keeps its own screen dark). These are
    // software key events, so the touch watcher ignores them.
    func startKeepAwake() {
        keepAwake?.cancel()
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.3, repeating: 1.5, leeway: .milliseconds(200))
        t.setEventHandler { [weak self] in
            guard let self, let s = self.session, s.wireless, !self.inUseWait else { return }
            s.key(224)                // WAKEUP: no-op when awake; wakes it at once if it starts to doze
        }
        t.resume()
        keepAwake = t
    }

    func stopUseWatcher() {
        keepAwake?.cancel(); keepAwake = nil
        unlockWatch?.cancel(); unlockWatch = nil
        guard let p = useWatcher else { return }
        useWatcher = nil
        if p.isRunning { p.terminate() }
        // adb doesn't end the phone side when we hang up, so stop it there too.
        if let serial = watcherSerial {
            DispatchQueue.global().async { _ = Session.adb(["-s", serial, "shell", "pkill -x getevent"]) }
        }
    }

    func phoneInUse() {
        guard let s = session, !inUseWait else { return }
        stopUseWatcher()
        inUseWait = true
        clog("phone picked up: pausing mirroring and locking it")
        companion.unlockCancelled = true          // an unlock from the Mac in progress stops before typing anything
        companion.unlockPrompt?.invalidate()
        s.onEnd = nil
        // Like an iPhone in iPhone Mirroring, the phone stays locked: whoever picked it up sees the lock screen,
        // and you unlock it with your own fingerprint or PIN to take it back.
        s.displayPower(true)                     // its own screen back on
        // Locked on the phone's real screen (display 0): on Android 15+ the mirror is a separate virtual
        // display, and a SLEEP key sent through it doesn't lock the phone.
        let serial = s.serial
        DispatchQueue.global(qos: .userInitiated).async {
            _ = Session.adb(["-s", serial, "shell", "input keyevent 223; sleep 0.4; input keyevent 224"])   // lock, then show the lock screen
            DispatchQueue.main.async { s.stop() }
        }
        endInUseNotice(s.serial)
        session = nil
        mirror?.orderOut(nil)
        model.inUse = true
        model.status = "Lock it to continue here."
        splash.alphaValue = 1
        splash.makeKeyAndOrderFront(nil)
        waitForLock(s.serial)
    }

    // Resume once the phone is locked again (screen off).
    func waitForLock(_ serial: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard self.inUseWait, self.wantMirror else { self.inUseWait = false; return }
            DispatchQueue.global().async {
                let w = Session.adb(["-s", serial, "shell", "dumpsys power | grep -m1 mWakefulness="])
                DispatchQueue.main.async {
                    if w.contains("Asleep") || w.contains("Dozing") {
                        self.inUseWait = false
                        clog("phone locked: resuming mirroring")
                        self.model.inUse = false
                        self.model.status = "Connecting…"
                        self.poll()
                    } else {
                        self.waitForLock(serial)
                    }
                }
            }
        }
    }

    // Universal Clipboard. Phone -> Mac arrives from the server; Mac -> phone is checked twice a second.
    // Runs all the time over the background link, not only while the window is open.
    func phoneClipboard(_ text: String) {
        guard text != lastPhoneClip else { return }
        lastPhoneClip = text
        if NSPasteboard.general.string(forType: .string) == text { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        lastClipCount = NSPasteboard.general.changeCount
    }

    func startClipboardSync() {
        lastClipCount = NSPasteboard.general.changeCount
        clipTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let pb = NSPasteboard.general
            guard pb.changeCount != self.lastClipCount else { return }
            self.lastClipCount = pb.changeCount
            guard let t = pb.string(forType: .string), t != self.lastPhoneClip else { return }
            self.lastPhoneClip = t
            (self.companion.link ?? self.session)?.setClipboard(t, paste: false)
        }
    }

    // tel: and sms: links clicked anywhere on the Mac (Safari, Contacts, Mail…).
    func application(_ application: NSApplication, open urls: [URL]) {
        for u in urls {
            let target = u.absoluteString.split(separator: ":", maxSplits: 1).last.map(String.init)?.removingPercentEncoding ?? ""
            switch u.scheme?.lowercased() {
            case "tel", "telprompt": companion.call(target)
            case "sms", "imessage": companion.text(target)
            case "paired":
                // Link actions (Shortcuts → Open URL, a launcher, a script). A web page can open links too, so an unlock
                // from a link always asks for Touch ID, even with "Unlock without asking for Touch ID" on.
                switch PhoneOutput.pairedAction(u) {
                case "open": openMirror()
                case "unlock": companion.startUnlock(requireTouchID: true)
                case "lock": companion.lockPhone()
                case "connect": showConnectSetup()
                case "settings": showSettings()
                case "recents": showRecents()
                default: break
                }
            default: break
            }
        }
    }

    func lost() {
        clog("mirror connection ended (\(session?.frames ?? 0) frames)")
        stopUseWatcher()
        session = nil
        mirror?.orderOut(nil)
        guard wantMirror else { return }
        model.status = "Disconnected. Reconnecting…"
        splash.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { if self.wantMirror && self.session == nil { self.poll() } }
    }

    func windowDidResize(_ n: Notification) { mirror?.invalidateShadow() }

    func applicationWillTerminate(_ n: Notification) {
        session?.onEnd = nil
        session?.displayPower(true)
        usleep(150_000)
        session?.stop()
        useWatcher?.terminate()
        if let serial = watcherSerial { _ = Session.adb(["-s", serial, "shell", "pkill -x getevent"]) }
        companion.shutdown()
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()

