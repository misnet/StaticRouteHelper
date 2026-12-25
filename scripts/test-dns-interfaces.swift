// xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macos14.0" Shared/RouterCommand.swift \
//   StaticRouter/Services/DNSInterfaces.swift scripts/test-dns-interfaces.swift -o /tmp/test-dns-interfaces
// /tmp/test-dns-interfaces [--read-local]
// Synthetic snapshots by default. The optional smoke test reads SystemConfiguration only.

import Foundation

@main
struct DNSInterfaceTests {
    typealias Snapshot = [String: [String: Any]]
    typealias Choice = DNSInterfaces.Choice

    static func service(_ id: String, _ name: String, servers: [String]) -> Snapshot {
        let path = "/Network/Service/\(id)"
        return [
            "Setup:\(path)/Interface": ["DeviceName": name, "Type": "Ethernet"],
            "State:\(path)/IPv4": ["InterfaceName": name, "Addresses": ["192.0.2.12"], "Router": "192.0.2.1"],
            "State:\(path)/DNS": ["ServerAddresses": servers]
        ]
    }

    static func main() {
        let first = "192.0.2.53", second = "192.0.2.54", third = "192.0.2.55"
        let wired = service("wired", "en10", servers: ["2001:db8::1", first, first, second, third])
        let wifi = service("wifi", "en2", servers: [third])
        let expected = Choice(interface: "en10", servers: [first, second])
        let wifiChoice = Choice(interface: "en2", servers: [third])
        var snapshot = wired.merging(wifi) { _, other in other }
        snapshot["State:/Network/Global/DNS"] = ["ServerAddresses": ["10.0.0.1"]]
        snapshot.merge(service("vpn", "utun4", servers: ["10.0.0.1"])) { _, other in other }
        snapshot["Setup:/Network/Service/vpn/Interface"]?["Type"] = "VPN"
        precondition(DNSInterfaces.choices(in: snapshot) == [wifiChoice, expected])
        snapshot["State:/Network/Interface/en10/Link"] = ["Active": false]
        precondition(DNSInterfaces.choices(in: snapshot) == [wifiChoice])
        snapshot["State:/Network/Interface/en10/Link"] = ["Active": true]
        snapshot["State:/Network/Service/wifi/DNS"] = nil
        precondition(DNSInterfaces.choices(in: snapshot) == [expected])
        print("PASS paired services, ordered IPv4 DNS, VPN exclusion, link changes and missing DNS")

        let setup = "Setup:/Network/Service/wired/DNS", state = "State:/Network/Service/wired/DNS"
        snapshot = wired
        snapshot[setup] = ["ServerAddresses": [third, first]]
        precondition(DNSInterfaces.choices(in: snapshot) == [Choice(interface: "en10", servers: [third, first])])
        snapshot[setup] = ["ServerAddresses": ["2001:db8::1"]]
        precondition(DNSInterfaces.choices(in: snapshot).isEmpty)
        snapshot[setup] = ["ServerAddresses": first]
        precondition(DNSInterfaces.choices(in: snapshot).isEmpty)
        snapshot[setup] = ["ServerAddresses": [String]()]
        precondition(DNSInterfaces.choices(in: snapshot) == [expected])
        snapshot[setup] = ["SearchDomains": ["example.org"]]
        precondition(DNSInterfaces.choices(in: snapshot) == [expected])
        snapshot[state] = ["ServerAddresses": ["127.0.0.1", "0.0.0.0", "224.0.0.1", "192.0.2.01", ""]]
        precondition(DNSInterfaces.choices(in: snapshot).isEmpty)
        print("PASS manual override, no fallback to DHCP for explicit IPv6, invalid DNS filtering")

        let unsupported: [[String: Any]] = [
            ["SupplementalMatchDomains": ["example.org"]], ["InterfaceName": "utun4"], ["ServerPort": 5353]
        ]
        for field in unsupported {
            snapshot = wired
            snapshot[state]?.merge(field) { _, other in other }
            precondition(DNSInterfaces.choices(in: snapshot).isEmpty)
        }
        precondition(DNSInterfaces.choices(in: service("tap", "tap0", servers: [first])).isEmpty)
        snapshot = wired.merging(service("copy", "en10", servers: [first, second])) { _, other in other }
        precondition(DNSInterfaces.choices(in: snapshot) == [expected])
        snapshot["State:/Network/Service/copy/DNS"] = ["ServerAddresses": [second, first]]
        precondition(DNSInterfaces.choices(in: snapshot).isEmpty)
        print("PASS resolver scope, interface mismatches, custom port and ambiguous service rejection")

        if CommandLine.arguments.contains("--read-local") {
            let monitor = DNSChangeMonitor { precondition(Thread.isMainThread) }
            precondition(monitor.isMonitoring)
            for choice in DNSInterfaces.choices() {
                print(choice.interface, choice.servers.joined(separator: ", "))
            }
            print("PASS local store subscription")
        }
    }
}
