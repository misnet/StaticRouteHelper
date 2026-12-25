//
//  Modified by misnet for the StaticRouteHelper 2.4.1 fork.
//  RouterCommand.swift
//  StaticRouteHelper
//
//  Created by 经典 on 11/1/2023.
//

import Foundation

// MARK: - GatewayType

/// Describes how the gateway for a route is specified.
enum GatewayType: String, Codable, CaseIterable {
    /// The gateway is an IPv4 address (e.g. "192.168.1.1").
    case ipAddress
    /// The gateway is a network interface name (e.g. "en0").
    case interface
}

// MARK: - RouteWriteRequest

/// XPC message sent from the main app to the Helper to add or remove a route via PF_ROUTE socket.
struct RouteWriteRequest: Codable {
    let network: String
    let mask: String
    let gateway: String
    let gatewayType: GatewayType
    let add: Bool
}

// MARK: - RouteWriteReply

/// XPC reply returned by the Helper after a PF_ROUTE socket write attempt.
struct RouteWriteReply: Codable {
    let success: Bool
    let errorMessage: String?
}

// MARK: - Batch IPv4 routes

/// A bounded batch for one gateway. An empty batch probes protocol support without writing.
struct RouteBatchRequest: Codable {
    static let maxCount = 64
    let cidrs: [String]
    let gateway: String
    let add: Bool

    static func isValidGateway(_ ip: String) -> Bool {
        guard let value = ipv4(ip) else { return false }
        let first = value >> 24
        return first != 0 && first != 127 && first < 224
    }

    static func isPublicCIDR(_ cidr: String) -> Bool {
        publicNetwork(cidr) != nil
    }

    /// Reject noncanonical prefixes, host bits and ranges that even partially overlap
    /// private, special-purpose or reserved addresses. A bad list cannot set a default route.
    static func publicNetwork(_ cidr: String, excluding gateway: String? = nil) -> (network: String, mask: String)? {
        guard cidr.utf8.count <= 18, let slash = cidr.firstIndex(of: "/") else { return nil }
        let network = String(cidr[..<slash])
        let suffix = cidr[cidr.index(after: slash)...]
        guard let prefix = Int(suffix), (8...32).contains(prefix), String(prefix) == suffix,
              let start = ipv4(network) else { return nil }
        let mask = UInt32.max << (32 - prefix)
        guard start & mask == start else { return nil }
        let block = start...(start | ~mask)
        guard !reserved.contains(where: { $0.overlaps(block) }) else { return nil }
        if let gateway {
            guard let ip = ipv4(gateway), !block.contains(ip) else { return nil }
        }
        let maskString = "\(mask >> 24).\((mask >> 16) & 255).\((mask >> 8) & 255).\(mask & 255)"
        return (network, maskString)
    }

    static func ipv4(_ ip: String) -> UInt32? {
        guard (7...15).contains(ip.utf8.count) else { return nil }
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard let byte = UInt8(part), String(byte) == part else { return nil }
            value = (value << 8) | UInt32(byte)
        }
        return value
    }

    private static let reserved: [ClosedRange<UInt32>] = [
        0x00000000...0x00ffffff, // 0.0.0.0/8
        0x0a000000...0x0affffff, // 10.0.0.0/8
        0x64400000...0x647fffff, // 100.64.0.0/10
        0x7f000000...0x7fffffff, // 127.0.0.0/8
        0xa9fe0000...0xa9feffff, // 169.254.0.0/16
        0xac100000...0xac1fffff, // 172.16.0.0/12
        0xc0000000...0xc00000ff, // 192.0.0.0/24
        0xc0000200...0xc00002ff, // 192.0.2.0/24
        0xc0586300...0xc05863ff, // 192.88.99.0/24
        0xc0a80000...0xc0a8ffff, // 192.168.0.0/16
        0xc6120000...0xc613ffff, // 198.18.0.0/15
        0xc6336400...0xc63364ff, // 198.51.100.0/24
        0xcb007100...0xcb0071ff, // 203.0.113.0/24
        0xe0000000...0xffffffff  // Multicast, reserved and limited broadcast
    ]
}

enum RouteBatchStatus: String, Codable {
    case added, removed, alreadyExists, notFound, failed
}

struct RouteBatchResult: Codable {
    let status: RouteBatchStatus
    let errorMessage: String?

    init(status: RouteBatchStatus, errorMessage: String? = nil) {
        self.status = status
        self.errorMessage = errorMessage
    }
}

struct RouteBatchReply: Codable {
    /// In request order. Only .added denotes a route created by this operation.
    let results: [RouteBatchResult]
}

// MARK: - RouterCommand (legacy — netstat path only)

struct RouterCommand: Encodable, Decodable {
    let commandType: RouterCommandType
    let commandArgs: [String]

    @available(*, deprecated, message: "Use SystemRouteReader.readRoutes() instead. BuildPrintRouteCommand() will be removed in v1.3.0.")
    static func BuildPrintRouteCommand() -> RouterCommand {
        return RouterCommand(commandType: .netstat, commandArgs: ["-nr", "-f", "inet"])
    }
}

enum RouterCommandType: Codable, CaseIterable {
    case netstat

    var launchPath: String {
        switch self {
        case .netstat:
            return "/usr/sbin/netstat"
        }
    }
}

// MARK: - RouterCommandError (DEBUG)

//DEBUG useless
enum RouterCommandError: Error, Codable {
    case authorizationFaild
    case authorizationNotRequested
}
