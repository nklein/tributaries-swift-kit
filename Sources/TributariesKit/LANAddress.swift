import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One address on one network interface, as `getifaddrs` reports it.
public struct InterfaceAddress: Sendable, Hashable {
    public var interface: String
    public var address: String
    public var isIPv6: Bool
    public var isUp: Bool
    public var isLoopback: Bool

    public init(interface: String, address: String, isIPv6: Bool, isUp: Bool = true, isLoopback: Bool = false) {
        self.interface = interface
        self.address = address
        self.isIPv6 = isIPv6
        self.isUp = isUp
        self.isLoopback = isLoopback
    }
}

/// This device's address on the local network, for `ComponentHost(advertiseHost:)`
/// when the control plane runs on another machine, as it always does for an iPad.
/// Nil if there's no network.
public func primaryLANAddress() -> String? {
    chooseLANAddress(interfaceAddresses())
}

/// Picks the address the control plane is most likely to reach: an IPv4 address
/// on an interface that's up, not loopback, and not link-local (169.254.x.x),
/// preferring Ethernet and Wi-Fi (`en0`, `en1`, ...) in order. Failing that, a
/// global IPv6 address, chosen the same way. VPN tunnels (`utun`) come last.
public func chooseLANAddress(_ addresses: [InterfaceAddress]) -> String? {
    let usable = addresses.filter { $0.isUp && !$0.isLoopback }
    func rank(_ a: InterfaceAddress) -> (Int, Int, String) {
        // en0 before en1 before en10, then anything else, then tunnels.
        let name = a.interface
        if name.hasPrefix("en"), let n = Int(name.dropFirst(2)) { return (0, n, name) }
        if name.hasPrefix("utun") || name.hasPrefix("ipsec") { return (2, 0, name) }
        return (1, 0, name)
    }
    let v4 = usable.filter { !$0.isIPv6 && !$0.address.hasPrefix("169.254.") }
    if let best = v4.min(by: { rank($0) < rank($1) }) { return best.address }
    let v6 = usable.filter { a in
        a.isIPv6 && !a.address.lowercased().hasPrefix("fe80") && a.address != "::1"
    }
    return v6.min(by: { rank($0) < rank($1) }).map { "[\($0.address)]" }
}

/// Every IPv4 and IPv6 address on this device's interfaces.
public func interfaceAddresses() -> [InterfaceAddress] {
    var result: [InterfaceAddress] = []
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let first else { return [] }
    defer { freeifaddrs(first) }
    for pointer in sequence(first: first, next: { $0.pointee.ifa_next }) {
        let entry = pointer.pointee
        guard let sockaddr = entry.ifa_addr else { continue }
        let family = Int32(sockaddr.pointee.sa_family)
        guard family == AF_INET || family == AF_INET6 else { continue }
        let length = socklen_t(family == AF_INET ? MemoryLayout<sockaddr_in>.size : MemoryLayout<sockaddr_in6>.size)
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(sockaddr, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
        var address = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        // Drop a scope suffix such as "%en0".
        if let percent = address.firstIndex(of: "%") { address = String(address[..<percent]) }
        let flags = Int32(entry.ifa_flags)
        result.append(InterfaceAddress(
            interface: String(cString: entry.ifa_name),
            address: address,
            isIPv6: family == AF_INET6,
            isUp: flags & IFF_UP != 0 && flags & IFF_RUNNING != 0,
            isLoopback: flags & IFF_LOOPBACK != 0
        ))
    }
    return result
}
