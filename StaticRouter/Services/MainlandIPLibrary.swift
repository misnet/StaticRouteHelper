//
//  MainlandIPLibrary.swift
//  StaticRouteHelper
//

import CryptoKit
import Foundation

/// APNIC's CN allocations are a registry-based approximation of mainland IPv4 coverage.
/// Updating this list never applies routes. Keep the last valid snapshot for offline use.
@available(macOS 14, *)
struct MainlandIPLibrary: Sendable {
    static let sourceURL = URL(string: "https://ftp.apnic.net/apnic/stats/apnic/delegated-apnic-latest")!
    private static let cacheURL = StoreLocation.appStoreDirectory.appendingPathComponent("MainlandIPv4.txt")
    private static let maxBytes = 12 * 1024 * 1024

    let cidrs: [String]
    let date: Date
    private let serial: String

    /// The validated snapshot is sorted and disjoint. A list match is
    /// independent of which route the kernel actually selects.
    func matchingCIDR(_ ip: String) -> String? {
        guard let address = RouteBatchRequest.ipv4(ip) else { return nil }
        var low = 0, high = cidrs.count
        while low < high {
            let index = (low + high) / 2
            let parts = cidrs[index].split(separator: "/")
            guard parts.count == 2, let base = RouteBatchRequest.ipv4(String(parts[0])),
                  let prefix = Int(parts[1]) else { return nil }
            if address < base { high = index }
            else if address & (UInt32.max << (32 - prefix)) == base { return cidrs[index] }
            else { low = index + 1 }
        }
        return nil
    }

    private enum LibraryError: LocalizedError {
        case invalid, outdated, download

        var errorDescription: String? {
            switch self {
            case .invalid: return String(localized: "mainland.library.invalid")
            case .outdated: return String(localized: "mainland.library.outdated")
            case .download: return String(localized: "mainland.library.fetch_failed")
            }
        }
    }

    static func load() throws -> Self {
        try load(bundled: Bundle.main.url(forResource: "MainlandIPv4", withExtension: "txt"), cache: cacheURL)
    }

    static func load(bundled: URL?, cache: URL) throws -> Self {
        let copies = [bundled, cache].compactMap { url -> Self? in
            guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
            return try? Self(snapshot: data)
        }
        guard let newest = copies.max(by: { $0.date < $1.date }) else { throw LibraryError.invalid }
        return newest
    }

    static func update() async throws -> Self {
        var request = URLRequest(url: sourceURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        request.httpShouldHandleCookies = false
        let (stream, response) = try await URLSession.shared.bytes(for: request)
        defer { stream.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == sourceURL, http.expectedContentLength <= maxBytes else { throw LibraryError.download }
        var data = Data()
        for try await byte in stream {
            guard data.count < maxBytes else { throw LibraryError.download }
            data.append(byte)
        }
        try Task.checkCancellation()
        let next = try Self(apnic: data)
        try Task.checkCancellation()
        return try next.save(bundled: Bundle.main.url(forResource: "MainlandIPv4", withExtension: "txt"), cache: cacheURL)
    }

    func save(bundled: URL?, cache: URL) throws -> Self {
        if let current = try? Self.load(bundled: bundled, cache: cache), date < current.date {
            throw LibraryError.outdated
        }
        try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        try snapshot.write(to: cache, options: .atomic)
        return self
    }

    /// Keep attribution and a content digest in both bundled and downloaded snapshots.
    var snapshot: Data {
        let body = cidrs.joined(separator: "\n") + "\n"
        let digest = SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
        let header = """
        # APNIC CN IPv4 \(serial)
        # Source: \(Self.sourceURL.absoluteString)
        # Allocated and assigned CN IPv4 ranges, merged without expanding their coverage.
        # Allocation is not proof of physical location. APNIC does not guarantee accuracy
        # and accepts no liability for any loss or damage from use of this information.
        # Conditions: https://ftp.apnic.net/apnic/stats/apnic/README.TXT
        # SHA256 \(digest)
        """
        return Data((header + "\n" + body).utf8)
    }

    init(snapshot: Data) throws {
        guard snapshot.count < 512 * 1024, let text = String(data: snapshot, encoding: .utf8),
              let header = text.split(separator: "\n").first, let serial = header.split(separator: " ").last
        else { throw LibraryError.invalid }
        let cidrs = text.split(separator: "\n").filter { !$0.hasPrefix("#") }.map(String.init)
        try self.init(serial: String(serial), cidrs: cidrs)
        guard self.snapshot == snapshot else { throw LibraryError.invalid }
    }

    private init(serial: String, cidrs: [String]) throws {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        guard serial.count == 8, let date = formatter.date(from: serial),
              formatter.string(from: date) == serial, date <= Date().addingTimeInterval(86400),
              (2000...20000).contains(cidrs.count) else { throw LibraryError.invalid }

        // Reject malformed, non-public, overlapping or implausibly small/large lists.
        var end = 0
        var total = 0
        for cidr in cidrs {
            let parts = cidr.split(separator: "/")
            guard RouteBatchRequest.isPublicCIDR(cidr), let ip = RouteBatchRequest.ipv4(String(parts[0])),
                  let prefix = Int(parts[1]), Int(ip) >= end else { throw LibraryError.invalid }
            let count = 1 << (32 - prefix)
            total += count
            end = Int(ip) + count
        }
        guard (200_000_000...500_000_000).contains(total) else { throw LibraryError.invalid }
        self.serial = serial
        self.date = date
        self.cidrs = cidrs
    }

    /// RIR statistics exchange v2. Check record counts for all resource types so a
    /// truncated file cannot silently remove the tail of the currently loaded list.
    init(apnic data: Data) throws {
        guard data.count <= Self.maxBytes, let text = String(data: data, encoding: .utf8) else {
            throw LibraryError.invalid
        }
        var lines = text.split(whereSeparator: \.isNewline).lazy.filter { !$0.hasPrefix("#") }.makeIterator()
        guard let header = lines.next()?.split(separator: "|"), header.count == 7,
              header[0] == "2", header[1] == "apnic", let expected = Int(header[3]) else {
            throw LibraryError.invalid
        }

        var remaining: [Substring: Int] = [:]
        for _ in 0..<3 {
            guard let summary = lines.next()?.split(separator: "|"), summary.count == 6,
                  summary[0] == "apnic", summary[1] == "*", summary[3] == "*", summary[5] == "summary",
                  ["asn", "ipv4", "ipv6"].contains(summary[2]), remaining[summary[2]] == nil,
                  let count = Int(summary[4]), (1...250000).contains(count) else { throw LibraryError.invalid }
            remaining[summary[2]] = count
        }
        guard remaining.values.reduce(0, +) == expected else { throw LibraryError.invalid }

        var ranges: [Range<Int>] = []
        while let line = lines.next() {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false)
            guard fields.count == 7, fields[0] == "apnic",
                  let left = remaining[fields[2]], left > 0 else { throw LibraryError.invalid }
            remaining[fields[2]] = left - 1
            guard fields[1] == "CN", fields[2] == "ipv4" else { continue }
            guard fields[6] == "allocated" || fields[6] == "assigned",
                  let start = RouteBatchRequest.ipv4(String(fields[3])),
                  let count = UInt32(fields[4]), count > 0,
                  Int(start) + Int(count) <= (1 << 32) else { throw LibraryError.invalid }
            ranges.append(Int(start)..<(Int(start) + Int(count)))
        }
        guard remaining.values.allSatisfy({ $0 == 0 }) else { throw LibraryError.invalid }
        try self.init(serial: String(header[2]), cidrs: Self.aggregate(ranges))
    }

    /// Join adjacent allocations, then cover each interval exactly with aligned CIDRs.
    static func aggregate(_ ranges: [Range<Int>]) throws -> [String] {
        var merged: [Range<Int>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = merged.last {
                guard last.upperBound <= range.lowerBound else { throw LibraryError.invalid }
                if last.upperBound == range.lowerBound {
                    merged[merged.count - 1] = last.lowerBound..<range.upperBound
                    continue
                }
            }
            merged.append(range)
        }
        var cidrs: [String] = []
        for range in merged {
            var start = range.lowerBound
            while start < range.upperBound {
                let availableBits = Int.bitWidth - 1 - (range.upperBound - start).leadingZeroBitCount
                let bits = min(start.trailingZeroBitCount, availableBits)
                let ip = "\(start >> 24).\((start >> 16) & 255).\((start >> 8) & 255).\(start & 255)"
                cidrs.append("\(ip)/\(32 - bits)")
                start += 1 << bits
            }
        }
        return cidrs
    }
}
