//
//  DNSAliases.swift
//  StaticRouteHelper · misnet
//

import Foundation

@available(macOS 14, *)
extension DNSDraft {
    /// A generated rule cannot authorize further aliases, including via a cycle.
    func coversSource(_ host: String) -> Bool {
        guard let host = DNSResolverConfiguration.canonicalDomain(host) else { return false }
        return rules.contains { $0.sources == nil && $0.enabled && DNSRule.matches(host, suffix: $0.name) }
    }

    func isEnabled(_ rule: DNSRule) -> Bool {
        guard rule.enabled else { return false }
        guard let sources = rule.sources else { return true }
        return sources.contains(where: coversSource)
    }

    /// Record only the selected full CNAME targets. Stage edits so a bad target
    /// cannot leave behind new rules or partial changes to shared ownership.
    mutating func supplement(host: String, aliases: [String]) throws {
        guard let host = DNSResolverConfiguration.canonicalDomain(host), coversSource(host) else {
            throw DNSIssue.changed
        }
        let activeAliases = rules.filter { $0.sources != nil && isEnabled($0) }
        var next = rules
        for input in aliases {
            guard let alias = DNSResolverConfiguration.canonicalDomain(input) else {
                throw DNSIssue.domain(String(input.prefix(80)))
            }
            let index = next.firstIndex { $0.name == alias }
            if let index, !next[index].enabled { throw DNSIssue.duplicate }
            if coversSource(alias) { continue }
            // Expanding img.example.org to example.org would affect unrelated siblings.
            guard !DNSRule.matches(host, suffix: alias) else { throw DNSIssue.domain(alias) }
            if let index {
                guard var owners = next[index].sources, !owners.contains(host) else { continue }
                guard owners.count < DNSResolverConfiguration.maxDomains else { throw DNSIssue.limit }
                owners.append(host)
                next[index].sources = owners
            } else {
                // An existing parent covers the target. Do not claim the broader
                // parent on behalf of a host that selected only this child.
                if activeAliases.contains(where: { DNSRule.matches(alias, suffix: $0.name) }) { continue }
                guard next.count < DNSResolverConfiguration.maxDomains else { throw DNSIssue.limit }
                next.append(DNSRule(name: alias, sources: [host]))
            }
        }
        rules = next
    }

    /// Disabled ordinary rules still own their aliases. Only deleting or
    /// renaming the last covering rule should forget the source permanently.
    mutating func pruneAliases() -> [String] {
        let ordinary = rules.filter { $0.sources == nil }
        var removed: [String] = []
        rules = rules.compactMap { rule in
            guard let owners = rule.sources else { return rule }
            let remaining = owners.filter { host in
                ordinary.contains { DNSRule.matches(host, suffix: $0.name) }
            }
            guard !remaining.isEmpty else {
                removed.append(rule.name)
                return nil
            }
            var retained = rule
            retained.sources = remaining
            return retained
        }
        return removed
    }
}
