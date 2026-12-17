// Finds the phone's Wireless debugging on the Wi-Fi the way macOS finds AirPlay devices and printers: Bonjour.
// (adb can list these too, but only if its own discovery happens to work; this doesn't depend on it.)
import Foundation

final class Bonjour: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    static let shared = Bonjour()
    private var browsers: [NetServiceBrowser] = []
    private var pending: [String: NetService] = [:]        // found, being resolved
    private var found: [String: MDNSService] = [:]         // resolved: "type|name" -> service
    private let lock = NSLock()
    private let types: [(String, MDNSService.Kind)] = [("_adb-tls-connect._tcp.", .connect), ("_adb-tls-pairing._tcp.", .pairing)]

    // On the main thread (NetService works on a run loop).
    func start() {
        guard browsers.isEmpty else { return }
        for (type, _) in types {
            let b = NetServiceBrowser()
            b.delegate = self
            b.searchForServices(ofType: type, inDomain: "local.")
            browsers.append(b)
        }
    }

    func snapshot() -> [MDNSService] { lock.lock(); defer { lock.unlock() }; return Array(found.values) }

    private func key(_ s: NetService) -> String { s.type + "|" + s.name }
    private func kind(_ type: String) -> MDNSService.Kind? { types.first { $0.0 == type }?.1 }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        lock.lock(); pending[key(service)] = service; lock.unlock()
        service.delegate = self
        service.resolve(withTimeout: 6)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        lock.lock(); pending[key(service)] = nil; found[key(service)] = nil; lock.unlock()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let kind = kind(sender.type), sender.port > 0 else { return }
        for data in sender.addresses ?? [] {
            let ip: String? = data.withUnsafeBytes { raw -> String? in
                guard let sa = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self), sa.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var addr = raw.baseAddress!.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                return inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)).map { String(cString: $0) }
            }
            if let ip {
                lock.lock(); found[key(sender)] = MDNSService(name: sender.name, kind: kind, endpoint: "\(ip):\(sender.port)"); lock.unlock()
                return
            }
        }
    }
}
