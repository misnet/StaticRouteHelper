//
//  MainlandGateway.swift
//  StaticRouteHelper
//

import Darwin
import Foundation
import SystemConfiguration

/// 不发送探测包。只允许当前局域网的直连下一跳，自动模式始终绑定用户选定的网卡。
enum MainlandGateway {
    struct Choice: Identifiable, Hashable, Sendable {
        let interface: String
        let gateway: String
        var id: String { interface }
    }

    enum GatewayError: LocalizedError {
        case invalid, offLink, ambiguous, unavailable

        var errorDescription: String? {
            switch self {
            case .invalid: return String(localized: "mainland.gateway.invalid")
            case .offLink: return String(localized: "mainland.gateway.offlink")
            case .ambiguous: return String(localized: "mainland.gateway.ambiguous")
            case .unavailable: return String(localized: "mainland.gateway.unavailable")
            }
        }
    }

    static func automaticChoices(routes: [SystemRouteEntry]) -> [Choice] {
        automaticChoices(routes: routes, links: connectedLinks(), services: serviceGateways())
    }

    static func automaticChoices(routes: [SystemRouteEntry], links: [Link], services: [Choice]) -> [Choice] {
        var candidates = Set(services)
        for route in routes where route.prefixLength == 0 && route.isGateway &&
            route.flags.contains("U") && !route.flags.contains("R") && !route.flags.contains("B") {
            candidates.insert(Choice(interface: route.networkInterface, gateway: route.gateway))
        }
        let valid = candidates.filter { candidate in
            (try? directGateway(candidate.gateway, links: links)) == candidate
        }
        // 同一接口有多个不同的网关时不猜测下一跳，仍可手动指定。
        return Dictionary(grouping: valid, by: \.interface).values
            .compactMap { $0.count == 1 ? $0.first : nil }
            .sorted { $0.interface.localizedStandardCompare($1.interface) == .orderedAscending }
    }

    // VPN 可能替换全局默认路由。保留各网络服务自己的 Router，绝不借用另一网卡的网关。
    private static func serviceGateways() -> [Choice] {
        guard let store = SCDynamicStoreCreate(nil, "Static Router" as CFString, nil, nil),
              let entries = SCDynamicStoreCopyMultiple(store, nil, ["State:/Network/Service/[^/]+/IPv4"] as CFArray)
                  as? [String: [String: Any]] else { return [] }
        return entries.values.compactMap { entry in
            guard let name = entry[kSCPropInterfaceName as String] as? String,
                  let gateway = entry[kSCPropNetIPv4Router as String] as? String else { return nil }
            return Choice(interface: name, gateway: gateway)
        }
    }

    static func resolve(manual: String, interface: String?, routes: [SystemRouteEntry]) throws -> Choice {
        if let interface {
            guard let choice = automaticChoices(routes: routes).first(where: { $0.interface == interface }) else {
                throw GatewayError.unavailable
            }
            return choice
        }
        return try directGateway(manual.trimmingCharacters(in: .whitespacesAndNewlines), links: connectedLinks())
    }

    struct Link {
        let interface: String
        let address: UInt32
        let mask: UInt32
    }

    static func directGateway(_ gateway: String, links: [Link]) throws -> Choice {
        guard RouteBatchRequest.isValidGateway(gateway), let ip = RouteBatchRequest.ipv4(gateway) else {
            throw GatewayError.invalid
        }
        guard !links.contains(where: { $0.address == ip }) else { throw GatewayError.offLink }

        var interfaces = Set<String>()
        for link in links {
            let hostMask = ~link.mask
            guard link.mask != 0, hostMask & (hostMask &+ 1) == 0,
                  link.address & link.mask == ip & link.mask else { continue }
            let host = ip & hostMask
            // /31 两端均可用，其余局域网不得填网络地址或广播地址。
            guard hostMask == 1 || (host != 0 && host != hostMask) else { continue }
            interfaces.insert(link.interface)
        }
        guard let name = interfaces.first else { throw GatewayError.offLink }
        guard interfaces.count == 1 else { throw GatewayError.ambiguous }
        return Choice(interface: name, gateway: gateway)
    }

    private static func connectedLinks() -> [Link] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }

        var links: [Link] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let item = cursor?.pointee {
            cursor = item.ifa_next
            let flags = Int32(item.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_BROADCAST != 0,
                  flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let addr = item.ifa_addr, addr.pointee.sa_family == AF_INET,
                  let mask = item.ifa_netmask, let name = item.ifa_name else { continue }
            let interface = String(cString: name)
            guard !interface.hasPrefix("utun"), !interface.hasPrefix("tun"), !interface.hasPrefix("tap") else { continue }
            let address = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let netmask = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            links.append(Link(interface: interface, address: UInt32(bigEndian: address), mask: UInt32(bigEndian: netmask)))
        }
        return links
    }
}
