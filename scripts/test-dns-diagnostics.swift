// xcrun swiftc -swift-version 5 -target arm64-apple-macos14.0 Shared/RouterCommand.swift \
//   Shared/DNSResolver.swift StaticRouter/Services/DNSDiagnostics.swift \
//   scripts/test-dns-diagnostics.swift -o /tmp/test-dns-diagnostics
// /tmp/test-dns-diagnostics
//
// Offline fixtures only. No resolver, routing socket or network access.
import Foundation
import os

@available(macOS 14, *)
@main
struct DNSDiagnosticsTests {
    typealias DNS = DNSDiagnostics
    static let host = "img.example.com"
    static let ok = ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 16344\n"

    static func testChain() {
        let start = "\(host). 20 IN CNAME edge.example.org.\n"
        let end = "target.example.net. 20 IN A 192.0.2.9"
        let records = """
        ;; ANSWER SECTION:
        edge.example.org. 90 IN CNAME TARGET.example.net.
        \(end)
        unrelated.example.org. 60 IN CNAME ignored.example.org.
        ignored.example.org. 50 IN A 192.0.2.99
        unrelated.example.org. 60 IN CNAME invalid.local.
        \(start)\(start)
        ;; ADDITIONAL SECTION:
        target.example.net. 10 IN CNAME unrelated.example.org.
        """
        let a = DNS.parse(ok + records, host: host, type: "A")
        precondition(a.aliases == ["edge.example.org", "target.example.net"] && a.ipv4 == ["192.0.2.9"])
        let aaaa = DNS.parse(ok + start + """
        edge.example.org. 20 IN CNAME v6.example.net.
        v6.example.net. 20 IN AAAA 2001:db8::8
        """, host: host, type: "AAAA")
        precondition(DNS.combine(a, aaaa).aliases == ["edge.example.org", "target.example.net", "v6.example.net"])
        precondition(DNS.combine(a, aaaa).aliasPaths == [a.aliases, aaaa.aliases])
        precondition(DNS.parse(ok + start + end, host: host, type: "A").aliases.isEmpty)
        precondition(DNS.parse(ok + records, host: host, type: "AAAA").aliases.isEmpty)
        precondition(DNS.parse(ok + end, host: "target.example.net", type: "A").aliases.isEmpty)
        for tail in [
            "edge.example.org. 20 IN CNAME edge.example.org.",
            "edge.example.org. 20 IN CNAME IMG.EXAMPLE.com.",
            "edge.example.org. 20 IN CNAME target.example.net.\nedge.example.org. 20 IN CNAME other.example.net.",
            "edge.example.org. 20 IN CNAME target.example.net.\nedge.example.org. 20 IN A 192.0.2.20",
            "edge.example.org. 20 IN CNAME target.example.net.\nedge.example.org. 20 IN CNAME evil.local.",
            "edge.example.org. 20 IN CNAME 192.0.2.1.",
            "edge.example.org. 20 IN CNAME *.example.net.",
            "edge.example.org. 20 IN CNAME ../hosts.",
            "edge.example.org. 20 IN CNAME bad.example.org. extra"
        ] {
            let rejected = DNS.parse(ok + start + tail + "\n" + end, host: host, type: "A")
            precondition(rejected.aliases.isEmpty && rejected.errorMessage == "FAILED")
        }
        let long = (0..<17).map { "hop\($0).example.org. 20 IN CNAME hop\($0 + 1).example.org." }.joined(separator: "\n")
        let tooMany = DNS.parse(ok + long + "\nhop17.example.org. 20 IN A 192.0.2.3", host: "hop0.example.org", type: "A")
        precondition(tooMany.errorMessage == "FAILED" && tooMany.aliases.isEmpty)
        print("PASS validated CNAME targets, ordered merging, unlinked, malformed, ambiguous and overlong paths")
    }

    static func testDirectOnly() async {
        let servers = ["192.0.2.53", "198.51.100.53"]
        let count = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0, total: 0))
        let read: DNS.DirectQuery = { name, server, type in
            precondition(name == host && servers.contains(server) && ["A", "AAAA"].contains(type))
            count.withLock {
                $0.active += 1
                $0.total += 1
                $0.peak = max($0.peak, $0.active)
            }
            defer { count.withLock { $0.active -= 1 } }
            Thread.sleep(forTimeInterval: 0.01)
            let target = server == servers[0] ? "one.example.org" : "two.example.org"
            let address = type == "A" ? "192.0.2.44" : "2001:db8::44"
            return ok + "\(name). 20 IN CNAME \(target).\n\(target). 20 IN \(type) \(address)"
        }
        await withTaskGroup(of: [DNS.Answer].self) { group in
            for _ in 0..<6 {
                group.addTask { await DNS.aliases(domain: " IMG.Example.com. ", servers: servers, read: read) }
            }
            for await answers in group {
                precondition(answers.map(\.aliases) == [["one.example.org"], ["two.example.org"]])
                precondition(answers.allSatisfy { $0.ipv4 == ["192.0.2.44"] && $0.ipv6 == ["2001:db8::44"] })
            }
        }
        let single = await DNS.aliases(domain: host, servers: [servers[1]], read: read)
        precondition(single.count == 1 && single[0].aliases == ["two.example.org"])
        for (name, list) in [("bad domain", servers), (host, []), (host, servers + ["192.0.2.55"]),
                             (host, ["1.2.3.4", "1.2.3.4"]), (host, ["@invalid"])] {
            let invalid = await DNS.aliases(domain: name, servers: list, read: read)
            precondition(invalid.allSatisfy { $0.errorMessage == "INVALID_INPUT" && $0.aliases.isEmpty })
        }
        precondition(count.withLock { $0.active == 0 && $0.peak <= 4 && $0.total == 26 })
        print("PASS direct-only A/AAAA, per-server order, shared concurrency budget and invalid input")
    }

    static func main() async {
        testChain()
        await testDirectOnly()
        let records = """
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 5, AUTHORITY: 0, ADDITIONAL: 0
        ;; ANSWER SECTION:
        IMG.example.com. 300 IN CNAME edge.example.net.
        v4.example.net.    5 IN A 192.0.2.19
        edge.example.net. 90 IN CNAME V4.Example.net.
        v4.example.net.    5 IN A 192.0.2.19
        v4.example.net.    5 IN A 192.0.2.20
        v4.example.net.    5 IN AAAA 2001:db8::1
        other.example.net. 5 IN A 192.0.2.1
        v4.example.net.    5 IN A 192.0.2.1;invalid
        v4.example.net.    5 IN AAAA invalid
        """
        let a = DNS.parse(ok + records, host: host, type: "A")
        let v6 = DNS.parse(ok + records, host: host, type: "AAAA")
        precondition(a.ipv4 == ["192.0.2.19", "192.0.2.20"] && a.ipv6.isEmpty)
        precondition(v6.ipv6 == ["2001:db8::1"] && v6.ipv4.isEmpty)
        precondition(DNS.combine(a, v6).errorMessage == nil)
        let loop = ok + "img.example.com. 120 IN CNAME alias.example.net.\nalias.example.net. 120 IN CNAME img.example.com."
        precondition(DNS.parse(loop, host: host, type: "A").errorMessage == "FAILED")
        print("PASS dual-stack CNAME chain, record ownership, deduplication and cycles")

        let missing = DNS.parse(ok, host: host, type: "AAAA")
        let nx = DNS.parse(ok.replacingOccurrences(of: "NOERROR", with: "NXDOMAIN"), host: host, type: "A")
        let failed = DNS.parse(ok.replacingOccurrences(of: "NOERROR", with: "SERVFAIL"), host: host, type: "AAAA")
        precondition(nx.errorMessage == "NOT_FOUND" && failed.errorMessage == "FAILED")
        precondition(DNS.combine(a, missing).errorMessage == nil)
        precondition(DNS.combine(missing, missing).errorMessage == "NOT_FOUND")
        precondition(DNS.combine(a, failed).errorMessage == "PARTIAL")
        precondition(DNS.combine(missing, .unavailable("TIMEOUT")).errorMessage == "TIMEOUT")
        precondition(DNS.parse("", host: host, type: "A").errorMessage == "FAILED")
        let many = (1...100).map { "\(host). 90 IN A 192.0.2.\($0)" }.joined(separator: "\n")
        let bounded = DNS.parse(ok + many, host: host, type: "A")
        precondition(bounded.ipv4.count == 12 && DNS.combine(bounded, missing).errorMessage == "TRUNCATED")
        print("PASS partial, timeout, NXDOMAIN, empty and bounded answers")

        let via = DNS.Hop(interface: "en7", gateway: "192.0.2.1")
        let tunnel = DNS.Hop(interface: "utun4", gateway: nil)
        precondition(DNS.parseHop("    gateway: 192.0.2.1\n  interface: en7\n flags: <UP,GATEWAY,DONE>") == via)
        precondition(DNS.parseHop("interface: utun4\n flags: <UP,DONE>") == tunnel)
        precondition(DNS.parseHop("gateway: link#25\ninterface: utun4") == tunnel)
        precondition(DNS.parseHop("interface: en7\nflags: <UP,REJECT>") == nil)
        precondition(DNS.parseHop("interface: lo0\nflags: <UP,BLACKHOLE>") == nil)
        precondition(DNS.parseHop("route: writing to routing socket: not in table") == nil)
        print("PASS IPv4 next hop, direct interface, tunnel and unusable routes")

        let servers = ["192.0.2.53", "198.51.100.53"]
        let report = await DNS.compare(domain: " IMG.Example.com. ", servers: servers) { name, server in
            precondition(name == host)
            if server == servers[0] {
                try? await Task.sleep(for: .milliseconds(30))
                return DNS.combine(a, v6)
            }
            if server != nil { return .unavailable("TIMEOUT") }
            return DNS.Answer(ipv4: ["198.51.100.5", "192.0.2.19"], ipv6: [], errorMessage: nil)
        } route: { address in
            precondition(RouteBatchRequest.ipv4(address) != nil)
            if address == "192.0.2.20" { return nil }
            return address.hasPrefix("198.") ? tunnel : via
        }
        precondition(report.system.ipv4.count == 2 && report.direct.count == 2)
        precondition(report.system.aliases.isEmpty && report.direct[0].aliases == ["edge.example.net", "v4.example.net"])
        precondition(report.direct[0].ipv4 == a.ipv4 && report.direct[1].errorMessage == "TIMEOUT")
        precondition(report.routes == [servers[0]: via, servers[1]: tunnel, "198.51.100.5": tunnel, "192.0.2.19": via])
        for (domain, addresses) in [("foo.example; echo 1", servers), ("-bad.example", servers),
                                     (host, ["garbage"]), (host, servers + ["192.0.2.12"])] {
            let invalid = await DNS.compare(domain: domain, servers: addresses) { _, _ in
                preconditionFailure("invalid input must not launch a DNS query")
            } route: { _ in preconditionFailure("invalid input must not launch a route lookup") }
            precondition(invalid.system.errorMessage == "INVALID_INPUT" && invalid.routes.isEmpty)
        }
        print("PASS domain validation, resolver order, DNS paths, route coverage and IPv6 exclusion")
    }
}
