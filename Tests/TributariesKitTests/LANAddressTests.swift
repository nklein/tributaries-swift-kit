import Testing

@testable import TributariesKit

struct LANAddressTests {
    private func v4(_ interface: String, _ address: String, up: Bool = true, loopback: Bool = false) -> InterfaceAddress {
        InterfaceAddress(interface: interface, address: address, isIPv6: false, isUp: up, isLoopback: loopback)
    }

    private func v6(_ interface: String, _ address: String) -> InterfaceAddress {
        InterfaceAddress(interface: interface, address: address, isIPv6: true)
    }

    @Test func prefersEn0IPv4() {
        let addresses = [
            v4("lo0", "127.0.0.1", loopback: true),
            v6("en0", "fe80::1"),
            v4("utun3", "10.8.0.2"),
            v4("en1", "192.168.1.30"),
            v4("en0", "192.168.1.20"),
        ]
        #expect(chooseLANAddress(addresses) == "192.168.1.20")
    }

    @Test func skipsDownLoopbackAndLinkLocal() {
        let addresses = [
            v4("lo0", "127.0.0.1", loopback: true),
            v4("en0", "192.168.1.20", up: false),
            v4("en1", "169.254.3.4"),
            v4("bridge0", "10.0.0.5"),
        ]
        #expect(chooseLANAddress(addresses) == "10.0.0.5")
    }

    @Test func ordersInterfacesNumerically() {
        #expect(chooseLANAddress([v4("en10", "10.0.0.10"), v4("en2", "10.0.0.2")]) == "10.0.0.2")
    }

    @Test func tunnelsComeLast() {
        #expect(chooseLANAddress([v4("utun0", "10.8.0.2"), v4("awdl0", "10.0.0.9")]) == "10.0.0.9")
        #expect(chooseLANAddress([v4("utun0", "10.8.0.2")]) == "10.8.0.2")
    }

    @Test func fallsBackToGlobalIPv6InBrackets() {
        let addresses = [v6("en0", "fe80::1"), v6("lo0", "::1"), v6("en0", "2001:db8::5")]
        #expect(chooseLANAddress(addresses) == "[2001:db8::5]")
    }

    @Test func nilWithNoNetwork() {
        #expect(chooseLANAddress([v4("lo0", "127.0.0.1", loopback: true)]) == nil)
        #expect(chooseLANAddress([]) == nil)
    }

    @Test func readsThisMachinesInterfaces() {
        // Every machine has a loopback address.
        #expect(interfaceAddresses().contains { $0.isLoopback && $0.address == "127.0.0.1" })
    }
}
