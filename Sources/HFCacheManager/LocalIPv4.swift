import Darwin
import Network

struct LocalIPv4: Equatable {
    let address: UInt32
    let netmask: UInt32

    static func interfaces() -> [Self] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [] }
        defer { freeifaddrs(head) }

        var interfaces: [Self] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = head
        while let entry = cursor {
            let interface = entry.pointee
            cursor = interface.ifa_next

            let flags = interface.ifa_flags
            guard flags & UInt32(IFF_UP) != 0, flags & UInt32(IFF_RUNNING) != 0,
                  flags & UInt32(IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let address = interface.ifa_addr, address.pointee.sa_family == AF_INET,
                  let netmask = interface.ifa_netmask, netmask.pointee.sa_family == AF_INET else { continue }

            let value = number(at: address)
            guard isUsable(value) else { continue }
            interfaces.append(Self(address: value, netmask: number(at: netmask)))
        }

        // Prefer a configured address over a self-assigned link-local address.
        return interfaces.sorted { lhs, rhs in
            let lhsLinkLocal = lhs.address >> 16 == 0xA9FE
            let rhsLinkLocal = rhs.address >> 16 == 0xA9FE
            if lhsLinkLocal != rhsLinkLocal { return !lhsLinkLocal }
            return (lhs.address, lhs.netmask) < (rhs.address, rhs.netmask)
        }
    }

    static func parse(_ texts: [String]) -> [UInt32] {
        texts.prefix(8).compactMap { text in
            guard text.utf8.count <= 15, let address = IPv4Address(text) else { return nil }
            let number = address.rawValue.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            return isUsable(number) ? number : nil
        }
    }

    static func preferred(_ addresses: [UInt32], on interfaces: [Self]) -> String? {
        let sameSubnet = addresses.first { candidate in
            interfaces.contains { $0.netmask != 0 && ($0.address & $0.netmask) == (candidate & $0.netmask) }
        }
        return (sameSubnet ?? addresses.first).map(text)
    }

    static func text(_ address: UInt32) -> String {
        [24, 16, 8, 0].map { String((address >> $0) & 255) }.joined(separator: ".")
    }

    private static func isUsable(_ address: UInt32) -> Bool {
        let firstOctet = address >> 24
        return firstOctet > 0 && firstOctet != 127 && firstOctet < 224
    }

    private static func number(at address: UnsafeMutablePointer<sockaddr>) -> UInt32 {
        address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
        }
    }
}
