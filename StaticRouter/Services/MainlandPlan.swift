//
//  MainlandPlan.swift
//  StaticRouteHelper
//

import Foundation

/// Only a positive RTM_ADD acknowledgement gives this policy ownership.
/// Routes are kernel state. Never carry deletion rights across a reboot.
struct MainlandJournal: Codable, Equatable {
    let boot: String
    var owned: [String: String] = [:] // CIDR -> next hop
    var interface: String?           // nil for a manually supplied gateway
    var gateway: String?
    var synchronized = false       // only a completed enable may follow network or list changes

    static func currentBoot() throws -> String {
        var buffer = [CChar](repeating: 0, count: 64)
        var size = buffer.count
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0,
              let id = UUID(uuidString: String(cString: buffer)) else {
            throw MainlandError.storage
        }
        return id.uuidString
    }

    static func load(at url: URL, boot: String) throws -> Self {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return Self(boot: boot)
        }
        let saved = try JSONDecoder().decode(Self.self, from: data)
        guard saved.boot == boot else { return Self(boot: boot) }
        guard saved.owned.allSatisfy({ RouteBatchRequest.isPublicCIDR($0.key) && RouteBatchRequest.isValidGateway($0.value) })
        else { throw MainlandError.storage }
        return saved
    }

    func save(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    /// Discard stale entries, including routes replaced by other software.
    mutating func reconcile(_ routes: [SystemRouteEntry]) {
        var present: [String: String] = [:]
        for route in routes where route.isStatic && route.isGateway && !route.isScoped {
            if let cidr = route.cidr, owned[cidr] == route.gateway {
                present[cidr] = route.gateway
            }
        }
        owned = present
    }

    mutating func record(_ request: RouteBatchRequest, reply: RouteBatchReply) throws -> [String] {
        guard reply.results.count == request.cidrs.count else { throw MainlandError.reply }
        var updated = owned
        var failed: [String] = []
        for (cidr, result) in zip(request.cidrs, reply.results) {
            switch (request.add, result.status) {
            case (true, .added):
                updated[cidr] = request.gateway
            case (false, .removed), (false, .notFound):
                if updated[cidr] == request.gateway { updated[cidr] = nil }
            case (true, .alreadyExists), (_, .failed):
                failed.append(cidr + (result.errorMessage.map { " — " + $0 } ?? ""))
            default:
                throw MainlandError.reply
            }
        }
        owned = updated
        return failed
    }
}

enum MainlandError: LocalizedError {
    case storage, reply, unavailable, changed
    var errorDescription: String? {
        switch self {
        case .storage: return String(localized: "mainland.error.storage")
        case .reply: return String(localized: "mainland.error.reply")
        case .unavailable: return String(localized: "mainland.error.unavailable")
        case .changed: return String(localized: "mainland.error.changed")
        }
    }
}

/// Pure planning: no socket writes, no SwiftData objects, no dependency on the selected group.
struct MainlandPlan: Equatable {
    let gateway: String?
    let interface: String?
    var add: [String] = []
    var remove: [String: String] = [:]
    var skipped: [String] = []
    var kept = 0
    var sharedWithManualRules = Set<String>()

    var changes: Int { add.count + remove.count }

    init(cidrs: [String], gateway: String?, interface: String?, journal: MainlandJournal,
         routes: [SystemRouteEntry], custom: [String], activeManual: Set<String> = []) {
        self.gateway = gateway
        self.interface = interface
        // The journal has already been intersected with a fresh route snapshot.
        remove = journal.owned
        // A rule activated after this policy can now rely on the exact same route.
        // Relinquish ownership on confirmation without deleting the shared route.
        sharedWithManualRules = activeManual.intersection(journal.owned.keys)
        for cidr in sharedWithManualRules { remove[cidr] = nil }
        guard let gateway else { return }
        let existing = Set(routes.compactMap(\.cidr))
        let protected = ProtectedNetworks(custom)
        let nextHop = IPv4Prefix(gateway + "/32")
        for cidr in cidrs {
            guard let prefix = IPv4Prefix(cidr), !protected.covers(prefix),
                  !prefix.contains(nextHop) else {
                skipped.append(cidr)
                continue
            }
            if let owner = journal.owned[cidr] {
                if owner == gateway {
                    remove[cidr] = nil
                    kept += 1
                } else {
                    // A gateway change is a delete followed by an add, never a replace.
                    add.append(cidr)
                }
            } else if existing.contains(cidr) {
                // Even a route already pointing to our gateway belongs to its creator.
                skipped.append(cidr)
            } else {
                add.append(cidr)
            }
        }
    }

    var batches: [RouteBatchRequest] {
        var requests: [RouteBatchRequest] = []
        func append(_ cidrs: [String], _ gateway: String, _ adding: Bool) {
            let size = RouteBatchRequest.maxCount
            for start in stride(from: 0, to: cidrs.count, by: size) {
                let end = min(start + size, cidrs.count)
                requests.append(RouteBatchRequest(cidrs: Array(cidrs[start..<end]), gateway: gateway, add: adding))
            }
        }
        for (gateway, entries) in Dictionary(grouping: remove, by: \.value) {
            append(entries.map(\.key).sorted(), gateway, false)
        }
        if let gateway { append(add, gateway, true) }
        return requests
    }
}

private struct IPv4Prefix {
    let network: UInt32
    let length: Int
    var mask: UInt32 { UInt32.max << (32 - length) }

    init?(_ cidr: String) {
        let parts = cidr.split(separator: "/")
        var addr = in_addr()
        guard parts.count == 2, let bits = Int(parts[1]), (0...32).contains(bits),
              inet_pton(AF_INET, String(parts[0]), &addr) == 1 else { return nil }
        network = UInt32(bigEndian: addr.s_addr) & (UInt32.max << (32 - bits))
        length = bits
    }

    func contains(_ other: IPv4Prefix?) -> Bool {
        guard let other else { return false }
        return length <= other.length && network == (other.network & mask)
    }
}

/// A broader manual rule would lose to a more specific CN prefix. Reserve it too.
/// Narrower manual rules already take precedence in the kernel.
private struct ProtectedNetworks {
    private var byMask: [UInt32: Set<UInt32>] = [:]
    init(_ cidrs: [String]) {
        for cidr in cidrs {
            if let prefix = IPv4Prefix(cidr), prefix.length > 0 {
                byMask[prefix.mask, default: []].insert(prefix.network)
            }
        }
    }
    func covers(_ candidate: IPv4Prefix) -> Bool {
        byMask.contains { mask, networks in
            mask <= candidate.mask && networks.contains(candidate.network & mask)
        }
    }
}
