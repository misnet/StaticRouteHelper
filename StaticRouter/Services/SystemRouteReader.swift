//
//  Modified by misnet for the StaticRouteHelper 2.4.1 fork.
//  SystemRouteReader.swift
//  StaticRouteHelper
//
//  通过 PF_ROUTE raw socket + sysctl(NET_RT_DUMP) 读取内核 IPv4 路由表，
//  替换旧的 netstat 文本解析方案。无需 root 权限。
//

import Foundation
import Darwin

/// 完整 IPv4 路由身份由网络、前缀、网关和作用域共同决定。
struct SystemRouteEntry: Identifiable, Sendable {
    let id = UUID()
    let destination: String
    let gateway: String
    let flags: String
    let networkInterface: String
    let expire: String
    let prefixLength: Int?
    let isScoped: Bool
    let isStatic: Bool
    let isGateway: Bool

    var cidr: String? { prefixLength.map { "\(destination)/\($0)" } }

    init(destination: String, gateway: String, flags: String, networkInterface: String,
         expire: String, prefixLength: Int? = nil, isScoped: Bool? = nil,
         isStatic: Bool? = nil, isGateway: Bool? = nil) {
        self.destination = destination
        self.gateway = gateway
        self.flags = flags
        self.networkInterface = networkInterface
        self.expire = expire
        self.prefixLength = prefixLength
        self.isScoped = isScoped ?? flags.contains("I")
        self.isStatic = isStatic ?? flags.contains("S")
        self.isGateway = isGateway ?? flags.contains("G")
    }
}

enum SystemRouteReader {
    private enum ReadError: LocalizedError {
        case incomplete

        var errorDescription: String? {
            String(localized: "mainland.snapshot.invalid", defaultValue: "Could not read the full IPv4 route table. Try again.")
        }
    }

    /// 供旧界面使用。涉及增删决策的调用方必须使用 readVerifiedRoutes()。
    static func readRoutes() -> [SystemRouteEntry] {
        do {
            return try readVerifiedRoutes()
        } catch {
            print("[SystemRouteReader] \(error.localizedDescription)")
            return []
        }
    }

    /// 路由表可能在两次 sysctl 之间增长。重试 ENOMEM，拒绝空表和截断的消息。
    static func readVerifiedRoutes() throws -> [SystemRouteEntry] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        for _ in 0..<3 {
            var size = 0
            guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else {
                throw ReadError.incomplete
            }
            var buffer = [UInt8](repeating: 0, count: size)
            if sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 {
                return try parseRouteBuffer(buffer, size: size)
            }
            if errno != ENOMEM { break }
        }
        throw ReadError.incomplete
    }

    /// 当前拥有 IPv4 地址且已启用的接口名集合。
    ///
    /// 接口拔线后内核会移除其 IPv4 地址（media/status 变为 inactive，但 IFF_RUNNING
    /// 标志并不可靠），因此"接口是否有 IPv4 地址"是判断接口型路由是否实际可用的
    /// 可靠代理信号。
    static func interfaceNamesWithIPv4() -> Set<String> {
        var names: Set<String> = []
        var ifap: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifap) == 0, let first = ifap else { return names }
        defer { freeifaddrs(first) }

        var cursor = first
        while true {
            let ifa = cursor.pointee
            if let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) {
                let flags = Int32(ifa.ifa_flags)
                if flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 {
                    names.insert(String(cString: ifa.ifa_name))
                }
            }
            guard let next = ifa.ifa_next else { break }
            cursor = next
        }
        return names
    }

    /// NET_RT_DUMP 消息按 4 字节对齐，掩码可能不足一个完整的 sockaddr。
    static func parseRouteBuffer(_ buffer: [UInt8], size: Int) throws -> [SystemRouteEntry] {
        guard size > 0, size <= buffer.count else { throw ReadError.incomplete }
        let headerSize = MemoryLayout<rt_msghdr>.size
        var entries: [SystemRouteEntry] = []
        var interfaces: [UInt32: String] = [:]
        var offset = 0
        while offset < size {
            guard offset + headerSize <= size else { throw ReadError.incomplete }
            let header = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: rt_msghdr.self) }
            let end = offset + Int(header.rtm_msglen)
            guard header.rtm_version == RTM_VERSION,
                  header.rtm_type == RTM_GET || header.rtm_type == RTM_ADD,
                  end >= offset + headerSize, end <= size else { throw ReadError.incomplete }
            var destination: String?
            var gateway = ""
            var prefix: Int? = header.rtm_flags & RTF_HOST != 0 ? 32 : nil
            var interface = interfaceName(UInt32(header.rtm_index), cache: &interfaces)
            var cursor = offset + headerSize
            for bit in 0..<Int(RTAX_MAX) where header.rtm_addrs & (1 << bit) != 0 {
                guard cursor + 2 <= end else { throw ReadError.incomplete }
                let length = Int(buffer[cursor])
                let next = cursor + max(4, (length + 3) & ~3)
                guard next <= end else { throw ReadError.incomplete }
                let family = Int32(buffer[cursor + 1])
                switch Int32(bit) {
                case RTAX_DST:
                    guard family == AF_INET, length >= 8 else { throw ReadError.incomplete }
                    destination = ipv4(buffer, at: cursor + 4)
                case RTAX_GATEWAY:
                    if family == AF_INET {
                        guard length >= 8 else { throw ReadError.incomplete }
                        gateway = ipv4(buffer, at: cursor + 4)
                    } else if family == AF_LINK {
                        gateway = try linkName(buffer, at: cursor, length: length, cache: &interfaces)
                    }
                case RTAX_NETMASK:
                    if header.rtm_flags & RTF_HOST == 0 {
                        // Darwin 会裁掉掩码末尾的 0 字节，/0 甚至只有 4 字节填充。
                        var mask: UInt32 = 0
                        for index in 4..<min(max(length, 4), 8) {
                            mask |= UInt32(buffer[cursor + index]) << ((7 - index) * 8)
                        }
                        let inverse = ~mask
                        guard inverse & (inverse &+ 1) == 0 else { throw ReadError.incomplete }
                        prefix = mask.nonzeroBitCount
                    }
                case RTAX_IFP:
                    if family == AF_LINK, interface.isEmpty {
                        interface = try linkName(buffer, at: cursor, length: length, cache: &interfaces)
                    }
                default:
                    break
                }
                cursor = next
            }
            guard let destination, let prefix else { throw ReadError.incomplete }
            let flags = header.rtm_flags
            entries.append(SystemRouteEntry(
                destination: destination, gateway: gateway, flags: formatRtmFlags(flags),
                networkInterface: interface, expire: "", prefixLength: prefix,
                isScoped: flags & RTF_IFSCOPE != 0, isStatic: flags & RTF_STATIC != 0,
                isGateway: flags & RTF_GATEWAY != 0
            ))
            offset = end
        }
        return entries
    }

    private static func ipv4(_ buffer: [UInt8], at offset: Int) -> String {
        "\(buffer[offset]).\(buffer[offset + 1]).\(buffer[offset + 2]).\(buffer[offset + 3])"
    }

    /// 每次快照按接口缓存，避免数千条网段重复调用 if_indextoname。
    private static func interfaceName(_ index: UInt32, cache: inout [UInt32: String]) -> String {
        guard index != 0 else { return "" }
        if let name = cache[index] { return name }
        var bytes = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        let name = if_indextoname(index, &bytes) == nil ? "" : String(cString: bytes)
        cache[index] = name
        return name
    }

    private static func linkName(_ buffer: [UInt8], at offset: Int, length: Int,
                                 cache: inout [UInt32: String]) throws -> String {
        guard length >= 8 else { throw ReadError.incomplete }
        let index = buffer.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset + 2, as: UInt16.self) }
        let name = interfaceName(UInt32(index), cache: &cache)
        if !name.isEmpty { return name }
        let count = Int(buffer[offset + 5])
        guard 8 + count <= length else { throw ReadError.incomplete }
        return String(decoding: buffer[(offset + 8)..<(offset + 8 + count)], as: UTF8.self)
    }

    /// 将 rtm_flags 整数转换为类似 netstat 的标志字符串（如 "UGSc"）。
    private static func formatRtmFlags(_ flags: Int32) -> String {
        var result = ""
        // 常见标志位（与 netstat 输出对应）
        if flags & RTF_UP        != 0 { result += "U" }
        if flags & RTF_GATEWAY   != 0 { result += "G" }
        if flags & RTF_STATIC    != 0 { result += "S" }
        if flags & RTF_HOST      != 0 { result += "H" }
        if flags & RTF_REJECT    != 0 { result += "R" }
        if flags & RTF_DYNAMIC   != 0 { result += "D" }
        if flags & RTF_MODIFIED  != 0 { result += "M" }
        if flags & RTF_MULTICAST != 0 { result += "m" }
        if flags & RTF_CLONING   != 0 { result += "C" }
        if flags & RTF_PRCLONING != 0 { result += "c" }
        if flags & RTF_LLINFO    != 0 { result += "L" }
        if flags & RTF_BLACKHOLE != 0 { result += "B" }
        if flags & RTF_IFSCOPE   != 0 { result += "I" }
        return result.isEmpty ? "U" : result
    }
}
