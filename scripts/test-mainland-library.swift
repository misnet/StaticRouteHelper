// From the project root on macOS 14+:
// xcrun swiftc Shared/RouterCommand.swift StaticRouter/Persistence/Store/StoreLocation.swift \
//   StaticRouter/Services/MainlandIPLibrary.swift scripts/test-mainland-library.swift -o /tmp/test-mainland-library
// /tmp/test-mainland-library
//
// Refresh the bundled snapshot with a previously downloaded APNIC report:
// curl -fLSs https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest -o /tmp/delegated-apnic-latest
// /tmp/test-mainland-library --generate /tmp/delegated-apnic-latest
import Foundation

@main
struct MainlandLibraryTests {
    static func main() throws {
        guard #available(macOS 14, *) else { exit(1) }
        typealias Library = MainlandIPLibrary
        let bundled = URL(fileURLWithPath: "Resources/MainlandIPv4.txt")
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--generate" {
            let input = URL(fileURLWithPath: CommandLine.arguments[2])
            let next = try Library(apnic: Data(contentsOf: input))
            _ = try next.save(bundled: nil, cache: bundled)
            print("Generated \(next.cidrs.count) CIDRs for \(next.date)")
        }

        // Tests use only a temporary cache. Never instantiate the privileged helper.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cache = dir.appendingPathComponent("test.txt")
        defer { try? fm.removeItem(at: dir) }
        let source = try Library.load(bundled: bundled, cache: cache)
        for cidr in source.cidrs {
            let ip = String(cidr.prefix(while: { $0 != "/" }))
            precondition(source.matchingCIDR(ip) == cidr)
        }
        precondition(source.matchingCIDR("192.168.1.1") == nil)
        precondition(source.matchingCIDR("not-an-address") == nil)
        let merged = try Library.aggregate([256..<512, 0..<256, 513..<519])
        precondition(merged == ["0.0.0.0/23", "0.0.2.1/32", "0.0.2.2/31", "0.0.2.4/31", "0.0.2.6/32"])
        precondition((try? Library.aggregate([1..<4, 2..<5])) == nil)

        // Recreate an equivalent report from the snapshot. Verify filtering, counts and format.
        let rows = source.cidrs.map { cidr -> String in
            let parts = cidr.split(separator: "/")
            let size = 1 << (32 - Int(parts[1])!)
            return "apnic|CN|ipv4|\(parts[0])|\(size)|20150101|assigned"
        }
        let report = """
        # APNIC test report
        2|apnic|20200101|\(rows.count + 5)|19830613|20191231|+1000
        apnic|*|asn|*|1|summary
        apnic|*|ipv4|*|\(rows.count + 3)|summary
        apnic|*|ipv6|*|1|summary
        apnic|CN|asn|13335|1|20150101|allocated
        apnic|HK|ipv4|8.8.8.0|256|20150101|allocated
        apnic|MO|ipv4|8.8.4.0|256|20150101|allocated
        apnic|TW|ipv4|8.8.5.0|256|20150101|allocated
        \(rows.reversed().joined(separator: "\n"))
        apnic|CN|ipv6|2400::|32|20150101|allocated
        """
        let old = try Library(apnic: Data(report.utf8))
        precondition(old.cidrs == source.cidrs)
        for invalid in [
            String(report.dropLast(20)),
            report.replacingOccurrences(of: rows[0], with: rows[1]),
            report.replacingOccurrences(of: rows[0], with: "apnic|CN|ipv4|10.0.0.0|256|20150101|allocated"),
            report.replacingOccurrences(of: rows[0], with: "apnic|CN|ipv4|0.0.0.0|4294967296|20150101|assigned"),
            report.replacingOccurrences(of: "20200101", with: "20200231")
        ] {
            precondition((try? Library(apnic: Data(invalid.utf8))) == nil)
        }

        _ = try old.save(bundled: nil, cache: cache)
        let newest = try Library.load(bundled: bundled, cache: cache)
        precondition(newest.date == source.date)
        _ = try source.save(bundled: nil, cache: cache)
        precondition((try? old.save(bundled: nil, cache: cache)) == nil)
        let original = try Data(contentsOf: cache)
        precondition(original == source.snapshot)
        try original.dropLast(32).write(to: cache)
        precondition((try? Library.load(bundled: nil, cache: cache)) == nil)
        let fallback = try Library.load(bundled: bundled, cache: cache)
        precondition(fallback.snapshot == original)
        print("PASS mainland IP library, \(source.cidrs.count) prefixes, exact merge, filtering, validation, update and fallback")
    }
}
