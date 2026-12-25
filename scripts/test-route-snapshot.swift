// xcrun swiftc Shared/RouterCommand.swift StaticRouter/Services/SystemRouteReader.swift \
//   StaticRouter/Services/MainlandGateway.swift scripts/test-route-snapshot.swift -o /tmp/test-route-snapshot
// /tmp/test-route-snapshot
//
// Synthetic Darwin route messages and links only. No live routing or network calls.
import Darwin
import Foundation

@main
struct RouteSnapshotTests {
    static func main() throws {
        let rows = (0...32).map { row(mask: mask($0)) } + [row(mask: [], host: true)]
        let bytes = rows.flatMap { $0 }
        let entries = try SystemRouteReader.parseRouteBuffer(bytes, size: bytes.count)
        precondition(entries.count == rows.count)
        for (index, entry) in entries.enumerated() {
            precondition(entry.cidr == "0.0.0.0/\(min(index, 32))")
            precondition(entry.isGateway && entry.isStatic && entry.isScoped)
            precondition(entry.gateway == "192.0.2.1" && entry.networkInterface == "en4")
        }
        for size in [0, 1, bytes.count - 1, bytes.count + 1] {
            precondition((try? SystemRouteReader.parseRouteBuffer(bytes, size: size)) == nil)
        }
        let invalid = row(mask: [8, 0, 0, 0, 255, 0, 255, 0])
        precondition((try? SystemRouteReader.parseRouteBuffer(invalid, size: invalid.count)) == nil)
        print("PASS all IPv4 prefix lengths, host routes, alignment and malformed snapshots")

        let link = MainlandGateway.Link(interface: "en4", address: 0xc0000264, mask: 0xffffff00)
        let sameSubnet = MainlandGateway.Link(interface: "en5", address: 0xc000027f, mask: 0xffffff00)
        let expected = MainlandGateway.Choice(interface: "en4", gateway: "192.0.2.1")
        let result = try MainlandGateway.directGateway("192.0.2.1", links: [link])
        precondition(result == expected)
        for ip in ["192.0.2.0", "192.0.2.255", "192.0.3.1", "192.0.2.100", "192.0.2.01", "127.0.0.1",
                   "0.0.0.0", "255.255.255.255", "224.0.0.1", ""] {
            precondition((try? MainlandGateway.directGateway(ip, links: [link])) == nil)
        }
        precondition((try? MainlandGateway.directGateway("192.0.2.1", links: [link, sameSubnet])) == nil)
        print("PASS manual gateway checks for self, broadcast, network, off-link and ambiguous addresses")

        let vpn = SystemRouteEntry(destination: "0.0.0.0", gateway: "192.0.2.2", flags: "UGS",
                                   networkInterface: "utun0", expire: "", prefixLength: 0)
        let other = MainlandGateway.Choice(interface: "en4", gateway: "192.0.2.3")
        func choices(_ routes: [SystemRouteEntry], _ services: [MainlandGateway.Choice]) -> [MainlandGateway.Choice] {
            MainlandGateway.automaticChoices(routes: routes, links: [link], services: services)
        }
        precondition(choices([vpn, entries[0]], []) == [expected])
        precondition(choices([vpn, entries[1]], []).isEmpty)
        precondition(choices([vpn], [expected]) == [expected])
        precondition(choices([entries[0]], [expected]) == [expected])
        precondition(choices([entries[0]], [other]).isEmpty)
        print("PASS scoped defaults, VPN exclusion, service fallback and gateway conflicts")
    }

    // Darwin strips trailing zero bytes, then aligns the next sockaddr to a 4-byte boundary.
    static func mask(_ prefix: Int) -> [UInt8] {
        if prefix == 0 { return [0, 0, 0, 0] }
        let length = 4 + (prefix + 7) / 8
        let value = UInt32.max << (32 - prefix)
        var bytes: [UInt8] = [UInt8(length), 0, 0, 0, 0, 0, 0, 0]
        for index in 4..<length {
            bytes[index] = UInt8(truncatingIfNeeded: value >> ((7 - index) * 8))
        }
        return bytes
    }

    static func row(mask: [UInt8], host: Bool = false) -> [UInt8] {
        let destination: [UInt8] = [16, UInt8(AF_INET)] + Array(repeating: 0, count: 14)
        let gateway: [UInt8] = [16, UInt8(AF_INET), 0, 0, 192, 0, 2, 1] + Array(repeating: 0, count: 8)
        let interface: [UInt8] = [11, UInt8(AF_LINK), 0, 0, 0, 3, 0, 0] + Array("en4".utf8) + [0]
        let payload = destination + gateway + mask + interface
        var header = rt_msghdr()
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_type = UInt8(RTM_GET)
        header.rtm_flags = RTF_GATEWAY | RTF_STATIC | RTF_IFSCOPE | RTF_UP | (host ? RTF_HOST : 0)
        header.rtm_addrs = RTA_DST | RTA_GATEWAY | RTA_IFP | (host ? 0 : RTA_NETMASK)
        header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + payload.count)
        return withUnsafeBytes(of: &header) { Array($0) } + payload
    }
}
