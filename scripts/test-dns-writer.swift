// Compile with Shared/{RouterCommand,DNSResolver}.swift and RouteHelper/DNSResolverWriter.swift.
// Every operation is confined to a unique, unprivileged fixture directory.

import Darwin
import Foundation

@main
enum DNSWriterTests {
    typealias Config = DNSResolverConfiguration

    static func main() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("dns-writer-\(UUID().uuidString)")
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        let root = temp.appendingPathComponent("resolver")
        func file(_ name: String) -> URL { root.appendingPathComponent(name) }
        func run(_ action: DNSResolverAction, _ old: Config = .empty, _ new: Config = .empty,
                 beforeMove: (Int) throws -> Void = { _ in }) -> DNSResolverReply {
            let request = DNSResolverRequest(action: action, expected: old, desired: new)
            return DNSResolverWriter.process(request, directory: root.path, beforeMove: beforeMove)
        }
        func contents(_ name: String) -> String {
            try! String(contentsOf: file(name), encoding: .utf8)
        }
        func names() -> [String] { try! fm.contentsOfDirectory(atPath: root.path).sorted() }

        let first = "a.example.com", second = "img.example.com", third = "other.example"
        let initial = Config(domains: [first, second], servers: ["192.0.2.53", "192.0.2.54"])
        let changed = Config(domains: [second, third], servers: ["1.1.1.1"])
        precondition(Config.canonicalDomain(" IMG.Example.com. ") == second)
        precondition(Config.canonicalDomain("xn--fiqs8s.xn--fiqs8s") != nil)
        for bad in ["foo", "bad.local", "z.localhost", "127.0.0.1", "0x7f.0x1", ".test", "foo..com",
                    "../hosts", "/etc/resolver", "foo.com\noptions", "*.example", "x.io..", "foo.com:33",
                    "foo.bar\0", "x-.foo", "-x.foo", "x.org;ls", String(repeating: "a", count: 64) + ".io"] {
            precondition(Config.canonicalDomain(bad) == nil, bad)
        }
        for list in [[second, first], [second, second], ["../hosts"], ["foo.example."], ["IMG.foo"],
                     (0...256).map({ "a\($0).example.com" }).sorted()] {
            precondition(run(.apply, .empty, Config(domains: list, servers: initial.servers)).errorMessage != nil)
        }
        for ips in [[], ["1.1.1.1\nport 1"], ["1.01.1.1"], ["255.255.255.255"], ["127.0.0.1"],
                    ["1.1.1.1", "1.1.1.1"], ["1.1.1.1","2.2.2.2","3.3.3.3"]] {
            precondition(!Config(domains: [first], servers: ips).isValid)
        }
        precondition(!Config(domains: [], servers: ["1.1.1.1"]).isValid)
        precondition(run(.inspect).current == .empty && run(.preview, .empty, initial).errorMessage == nil)
        precondition(run(.apply, initial, changed).errorMessage != nil)
        precondition(!fm.fileExists(atPath: root.path))
        let created = run(.apply, .empty, initial)
        precondition(created.current == initial, String(describing: created))
        precondition(names() == initial.domains)
        precondition(contents(second).hasSuffix("nameserver 192.0.2.53\nnameserver 192.0.2.54\n"))
        precondition(run(.inspect).current == initial && run(.preview, initial, changed).current == initial)
        precondition(run(.apply, .empty, changed).errorMessage != nil)
        precondition(run(.apply, initial, initial).current == initial)
        precondition(names() == initial.domains)

        // Any failing step rolls the entire update back, including a partially installed set.
        for index in 0..<4 {
            let failure = run(.apply, initial, changed) { if $0 == index { throw POSIXError(.ENOSPC) } }
            precondition(failure.errorMessage != nil && failure.current == initial)
            precondition(run(.inspect).current == initial && names() == initial.domains)
        }
        try fm.copyItem(at: file(second), to: file(third))
        precondition(run(.preview, initial, changed).conflicts == [third])
        precondition(run(.apply, initial, changed).conflicts == [third])
        precondition(names() == [first, second, third])
        try fm.removeItem(at: file(third))

        let outside = temp.appendingPathComponent("unmanaged")
        try "foreign".write(to: outside, atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: file(third), withDestinationURL: outside)
        precondition(run(.apply, initial, changed).conflicts == [third])
        let outsideValue = try String(contentsOf: outside, encoding: .utf8)
        precondition(outsideValue == "foreign" && run(.inspect).current == initial)
        try fm.removeItem(at: file(third))
        try fm.linkItem(at: file(first), to: file(third))
        precondition(run(.apply, initial, .empty).errorMessage != nil && names() == [first, second, third])
        try fm.removeItem(at: file(third))

        let raced = run(.apply, initial, changed) { index in
            if index == 3 { try "external".write(to: file(third), atomically: false, encoding: .utf8) }
        }
        precondition(raced.errorMessage != nil && raced.current == initial && contents(third) == "external")
        try fm.removeItem(at: file(third))
        precondition(run(.apply, initial, changed).current == changed)
        precondition(names() == changed.domains)
        let alter = contents(second).replacingOccurrences(of: "1.1.1.1", with: "9.9.9.9")
        let edit = try FileHandle(forWritingTo: file(second))
        try edit.write(contentsOf: Data(alter.utf8))
        try edit.close()
        let subset = Config(domains: [third], servers: changed.servers)
        precondition(run(.inspect).current == subset)
        precondition(run(.apply, changed, .empty).errorMessage != nil)
        precondition(run(.apply, subset, changed).conflicts == [second])
        precondition(run(.apply, subset, .empty).current == .empty && names() == [second])
        precondition(contents(second) == alter)
        try fm.removeItem(at: file(second))

        let full = Config(domains: (0..<Config.maxDomains).map { "item-\($0).example" }.sorted(), servers: initial.servers)
        precondition(run(.apply, .empty, full).current == full)
        precondition(run(.apply, full, .empty).current == .empty && names().isEmpty)

        // Preserve edits through a descriptor held open during the transaction.
        precondition(run(.apply, .empty, initial).current == initial)
        let held = try FileHandle(forWritingTo: file(first))
        let concurrent = run(.apply, initial, changed) { index in
            if index == 1 { try held.write(contentsOf: Data("manual".utf8)) }
        }
        try held.close()
        let remaining = Config(domains: [second], servers: initial.servers)
        precondition(concurrent.errorMessage != nil && concurrent.current == remaining)
        precondition(contents(first).hasPrefix("manual") && names() == initial.domains)
        precondition(run(.apply, remaining, .empty).current == .empty && names() == [first])
        try fm.removeItem(at: file(first))

        precondition(chmod(root.path, 0o777) == 0)
        precondition(run(.apply, .empty, initial).errorMessage != nil && names().isEmpty)
        try fm.removeItem(at: root)
        try fm.createSymbolicLink(at: root, withDestinationURL: temp)
        precondition(run(.apply, .empty, initial).errorMessage != nil)
        precondition(!fm.fileExists(atPath: temp.appendingPathComponent(first).path))
        print("DNS writer passed: validation, preview, apply, rollback, ownership, stale state, conflicts, 256 rules, disable")
    }
}
