import Foundation

/// Finds Android devices that announce wireless debugging on the network.
final class Discovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    enum Kind: String, CaseIterable {
        case plain = "_adb._tcp."
        case secure = "_adb-tls-connect._tcp."
        case pairing = "_adb-tls-pairing._tcp."
    }

    struct Found: Identifiable, Hashable {
        let name: String
        let kind: Kind
        let host: String
        let port: Int
        var id: String { kind.rawValue + name }
    }

    @Published private(set) var found: [Found] = []
    private var browsers: [NetServiceBrowser] = []
    private var services: Set<NetService> = []

    func start() {
        guard browsers.isEmpty else { return }
        for kind in Kind.allCases {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browser.searchForServices(ofType: kind.rawValue, inDomain: "local.")
            browsers.append(browser)
        }
    }

    func stop() {
        browsers.forEach { $0.stop() }
        browsers = []
        services.forEach { $0.stop() }
        services = []
        found = []
    }

    func restart() {
        stop()
        start()
    }

    var pairing: [Found] { found.filter { $0.kind == .pairing } }
    var connectable: [Found] { found.filter { $0.kind != .pairing } }

    /// The current address of a saved device. Wireless debugging changes its port often.
    func match(for device: Device) -> Found? {
        guard let guid = device.guid, !guid.isEmpty else { return nil }
        return found.first { $0.kind == .secure && $0.name.hasPrefix(guid) }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.insert(service)
        service.delegate = self
        service.resolve(withTimeout: 8)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        services.remove(service)
        found.removeAll { $0.name == service.name && $0.kind.rawValue == service.type }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let kind = Kind(rawValue: sender.type), let host = Self.address(of: sender) else { return }
        let item = Found(name: sender.name, kind: kind, host: host, port: sender.port)
        found.removeAll { $0.id == item.id }
        found.append(item)
    }

    private static func address(of service: NetService) -> String? {
        for data in service.addresses ?? [] {
            let text: String? = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, raw.count >= MemoryLayout<sockaddr_in>.size,
                      base.assumingMemoryBound(to: sockaddr.self).pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var address = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
                return String(cString: buffer)
            }
            if let text { return text }
        }
        return nil
    }
}
