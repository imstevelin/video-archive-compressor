import AppKit

enum RemoteHostPermissions {
    static func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) {
            NSWorkspace.shared.open(url)
        }
    }

    // Apple TN3179 recommends connecting a UDP socket to a link-local
    // destination to bring forward the prompt without transmitting a packet.
    static func prepareLocalNetwork() {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return }
        defer { freeifaddrs(interfaces) }
        for item in sequence(first: interfaces, next: { $0.pointee.ifa_next }) {
            let interface = item.pointee
            guard interface.ifa_flags & UInt32(IFF_UP | IFF_BROADCAST) == UInt32(IFF_UP | IFF_BROADCAST),
                  let addr = interface.ifa_addr, addr.pointee.sa_family == AF_INET6,
                  addr.pointee.sa_len >= MemoryLayout<sockaddr_in6>.size else { continue }
            var destination = UnsafeRawPointer(addr).load(as: sockaddr_in6.self)
            let prefix = withUnsafeBytes(of: destination.sin6_addr) { ($0[0], $0[1]) }
            guard prefix.0 == 0xfe, prefix.1 & 0xc0 == 0x80 else { continue }
            destination.sin6_port = UInt16(9).bigEndian
            destination.sin6_scope_id = if_nametoindex(interface.ifa_name)
            withUnsafeMutableBytes(of: &destination.sin6_addr) { bytes in
                for offset in 8..<16 { bytes[offset] = UInt8.random(in: .min ... .max) }
            }
            let descriptor = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
            guard descriptor >= 0 else { continue }
            withUnsafePointer(to: &destination) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    _ = connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
            close(descriptor)
        }
    }
}
