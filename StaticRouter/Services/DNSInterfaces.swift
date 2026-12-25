//
//  DNSInterfaces.swift
//  StaticRouteHelper
//

import Foundation
import SystemConfiguration

/// Use a single service snapshot. The global resolver may belong to a VPN.
@available(macOS 14, *)
enum DNSInterfaces {
    struct Choice: Identifiable, Equatable, Sendable {
        let interface: String
        let servers: [String]
        var id: String { interface }
    }

    fileprivate static let patterns = [
        "^State:/Network/Service/[^/]+/(IPv4|DNS)$",
        "^Setup:/Network/Service/[^/]+/(Interface|DNS)$",
        "^State:/Network/Interface/[^/]+/Link$"
    ]

    static func choices() -> [Choice] {
        guard let store = SCDynamicStoreCreate(nil, "Static Router DNS" as CFString, nil, nil),
              let entries = SCDynamicStoreCopyMultiple(store, nil, patterns as CFArray)
                as? [String: [String: Any]] else { return [] }
        return choices(in: entries)
    }

    static func choices(in entries: [String: [String: Any]]) -> [Choice] {
        var candidates: [String: Set<[String]>] = [:]
        for (key, ipv4) in entries where key.hasPrefix("State:/Network/Service/") && key.hasSuffix("/IPv4") {
            let service = key.dropFirst("State:".count).dropLast("/IPv4".count)
            guard let name = ipv4["InterfaceName"] as? String, !name.isEmpty,
                  !["utun", "tun", "tap", "ppp", "ipsec"].contains(where: name.hasPrefix),
                  let addresses = ipv4["Addresses"] as? [String],
                  addresses.contains(where: RouteBatchRequest.isValidGateway),
                  let device = entries["Setup:\(service)/Interface"],
                  device["Type"] as? String == "Ethernet", device["DeviceName"] as? String == name,
                  entries["State:/Network/Interface/\(name)/Link"]?["Active"] as? Bool != false else { continue }

            // An explicit server list replaces DHCP, even if it contains only IPv6 servers.
            // Never substitute Router or a DNS address from a different service.
            let manual = entries["Setup:\(service)/DNS"]
            let configured = manual?["ServerAddresses"] as? [String]
            guard manual?["ServerAddresses"] == nil || configured != nil else { continue }
            let useManual = configured?.isEmpty == false
            guard let dns = useManual ? manual : entries["State:\(service)/DNS"],
                  dns["InterfaceName"] == nil || dns["InterfaceName"] as? String == name,
                  dns["SupplementalMatchDomains"] == nil,
                  dns["ServerPort"] == nil || dns["ServerPort"] as? Int == 53,
                  let servers = dns["ServerAddresses"] as? [String] else { continue }

            var selected: [String] = []
            for server in servers where RouteBatchRequest.isValidGateway(server) && !selected.contains(server) {
                selected.append(server)
                if selected.count == 2 { break }
            }
            if !selected.isEmpty { candidates[name, default: []].insert(selected) }
        }
        // Two different DNS configurations on one interface cannot be followed unambiguously.
        return candidates.compactMap { name, sets in
            guard sets.count == 1, let servers = sets.first else { return nil }
            return Choice(interface: name, servers: servers)
        }.sorted { $0.interface.localizedStandardCompare($1.interface) == .orderedAscending }
    }
}

/// DNS-only changes do not necessarily cause a network path change.
@available(macOS 14, *)
final class DNSChangeMonitor {
    private final class Callback: Sendable {
        let invoke: @MainActor @Sendable () -> Void
        init(_ invoke: @escaping @MainActor @Sendable () -> Void) { self.invoke = invoke }
    }

    private let store: SCDynamicStore?
    var isMonitoring: Bool { store != nil }

    init(onChange: @escaping @MainActor @Sendable () -> Void) {
        // Let the store retain the callback, not the monitor that owns the store.
        let callback = Callback(onChange)
        var context = SCDynamicStoreContext(
            version: 0, info: Unmanaged.passUnretained(callback).toOpaque(),
            retain: { pointer in
                _ = Unmanaged<Callback>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { Unmanaged<Callback>.fromOpaque($0).release() },
            copyDescription: nil
        )
        let session = withExtendedLifetime(callback) {
            SCDynamicStoreCreate(nil, "Static Router DNS monitor" as CFString, { _, _, info in
                guard let info else { return }
                let listener = Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
                MainActor.assumeIsolated { listener.invoke() }
            }, &context)
        }
        let watched = DNSInterfaces.patterns + [
            "^State:/Network/Global/(DNS|IPv4|IPv6)$",
            "^State:/Network/Service/[^/]+/(IPv6|VPN|PPP|IPSec)$"
        ]
        guard let session,
              SCDynamicStoreSetNotificationKeys(session, nil, watched as CFArray),
              SCDynamicStoreSetDispatchQueue(session, .main) else {
            store = nil
            return
        }
        store = session
    }

    deinit {
        if let store { SCDynamicStoreSetDispatchQueue(store, nil) }
    }
}
