//
//  DNSResolver.swift
//  StaticRouteHelper · misnet
//

import Foundation
import Darwin

/// The same constraints apply to the editor, saved data and untrusted XPC input.
struct DNSResolverConfiguration: Codable, Equatable, Sendable {
    static let maxDomains = 256
    static let empty = Self(domains: [], servers: [])

    var domains: [String]
    var servers: [String]

    /// Resolver files use ASCII domain suffixes. An IDN can be supplied as Punycode.
    static func canonicalDomain(_ input: String) -> String? {
        var name = input.trimmingCharacters(in: .whitespaces)
        if name.hasSuffix(".") { name.removeLast() }
        guard (3...253).contains(name.utf8.count), name.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        name = name.lowercased()
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let suffix = labels.last, suffix != "local", suffix != "localhost",
              suffix.utf8.contains(where: { (97...122).contains($0) }) else { return nil }
        for label in labels {
            guard (1...63).contains(label.utf8.count), label.first != "-", label.last != "-",
                  label.utf8.allSatisfy({ $0 == 45 || (48...57).contains($0) || (97...122).contains($0) })
            else { return nil }
        }
        var address = in_addr()
        guard inet_aton(name, &address) == 0 else { return nil }
        return name
    }

    var isValid: Bool {
        if domains.isEmpty { return servers.isEmpty }
        guard domains.count <= Self.maxDomains, (1...2).contains(servers.count),
              servers.allSatisfy(RouteBatchRequest.isValidGateway), Set(servers).count == servers.count
        else { return false }
        var last = ""
        for name in domains {
            guard name.utf8.count <= 253, Self.canonicalDomain(name) == name, last < name else { return false }
            last = name
        }
        return true
    }
}

enum DNSResolverAction: String, Codable, Sendable {
    case inspect, preview, apply
}

struct DNSResolverRequest: Codable, Sendable {
    let action: DNSResolverAction
    let expected: DNSResolverConfiguration
    let desired: DNSResolverConfiguration
}

struct DNSResolverReply: Codable, Sendable {
    let current: DNSResolverConfiguration
    let conflicts: [String]
    let errorMessage: String?
}
