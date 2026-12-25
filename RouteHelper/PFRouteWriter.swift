//
//  Modified by misnet for the StaticRouteHelper 2.4.1 fork.
//  PFRouteWriter.swift
//  cn.magicdian.staticrouter.helper
//

import Foundation
import Darwin

// MARK: - PFRouteWriter

/// Writes IPv4 routes directly to the kernel via PF_ROUTE socket (RTM_ADD / RTM_DELETE).
/// Requires the process to be running as root.
enum PFRouteWriter {

    // SecureXPC can dispatch multiple handlers concurrently. Serialize single writes and
    // batch snapshot + writes so they cannot invalidate each other's preconditions.
    private static let writeLock = NSLock()

    // Monotonic sequence counter for rt_msghdr.rtm_seq
    private static var _seq: Int32 = 0
    private static func nextSeq() -> Int32 {
        _seq = _seq &+ 1
        return _seq
    }

    /// Add or remove an IPv4 route by writing an RTM_ADD / RTM_DELETE message to the PF_ROUTE socket.
    /// - Parameter request: The structured route write request.
    /// - Returns: A `RouteWriteReply` indicating success or describing the failure.
    static func write(request: RouteWriteRequest) -> RouteWriteReply {
        writeLock.lock()
        defer { writeLock.unlock() }
        NSLog("PFRouteWriter: %@ %@ via %@ (%@)",
              request.add ? "ADD" : "DELETE",
              request.network,
              request.gateway,
              request.gatewayType == .interface ? "iface" : "ip")

        // Open PF_ROUTE raw socket (requires root)
        let sock = socket(PF_ROUTE, SOCK_RAW, AF_UNSPEC)
        guard sock >= 0 else {
            let msg = "Failed to open PF_ROUTE socket: \(String(cString: strerror(errno)))"
            NSLog("PFRouteWriter: %@", msg)
            return RouteWriteReply(success: false, errorMessage: msg)
        }
        defer { close(sock) }

        let rtmType: UInt8 = request.add ? UInt8(RTM_ADD) : UInt8(RTM_DELETE)

        let result: RouteBatchResult
        switch request.gatewayType {
        case .ipAddress:
            result = writeIPGatewayRoute(sock: sock,
                                       rtmType: rtmType,
                                       network: request.network,
                                       mask: request.mask,
                                       gateway: request.gateway)
        case .interface:
            result = writeInterfaceRoute(sock: sock,
                                       rtmType: rtmType,
                                       network: request.network,
                                       mask: request.mask,
                                       ifaceName: request.gateway)
        }
        // Preserve the original single-route idempotent contract for EEXIST and ESRCH.
        return RouteWriteReply(success: result.status != .failed, errorMessage: result.errorMessage)
    }

    // MARK: - Batched IP gateway routes

    static func writeBatch(request: RouteBatchRequest) -> RouteBatchReply {
        writeLock.lock()
        defer { writeLock.unlock() }
        var sock: Int32 = -1
        defer { if sock >= 0 { close(sock) } }
        return processBatch(request, snapshot: SystemRouteReader.readVerifiedRoutes) { network, mask in
            if sock < 0 { sock = socket(PF_ROUTE, SOCK_RAW, AF_UNSPEC) }
            guard sock >= 0 else {
                return RouteBatchResult(status: .failed, errorMessage: "PF_ROUTE: \(String(cString: strerror(errno)))")
            }
            return writeIPGatewayRoute(sock: sock,
                                       rtmType: UInt8(request.add ? RTM_ADD : RTM_DELETE),
                                       network: network,
                                       mask: mask,
                                       gateway: request.gateway)
        }
    }

    /// Keep snapshot and socket I/O injectable so the batch policy can be tested without root.
    static func processBatch(
        _ request: RouteBatchRequest,
        snapshot: () throws -> [SystemRouteEntry],
        write: (String, String) -> RouteBatchResult
    ) -> RouteBatchReply {
        let cidrs = request.cidrs
        guard (1...RouteBatchRequest.maxCount).contains(cidrs.count) else {
            return RouteBatchReply(results: [])
        }
        func failAll(_ message: String) -> RouteBatchReply {
            let error = RouteBatchResult(status: .failed, errorMessage: message)
            return RouteBatchReply(results: Array(repeating: error, count: cidrs.count))
        }
        guard RouteBatchRequest.isValidGateway(request.gateway) else {
            return failAll("Invalid IPv4 gateway")
        }
        // Avoid routing the gateway to itself on add. Cleanup uses the recorded
        // gateway and the exact on-system match below, even after a network change.
        let networks = cidrs.compactMap {
            RouteBatchRequest.publicNetwork($0, excluding: request.add ? request.gateway : nil)
        }
        guard networks.count == cidrs.count else {
            return failAll("Invalid IPv4 prefix or destination contains the gateway")
        }
        let targets = Set(cidrs)
        guard targets.count == cidrs.count else { return failAll("Duplicate IPv4 prefix") }

        var existing = [String: [SystemRouteEntry]]()
        do {
            // Only index entries in this batch, once per batch rather than per route.
            for entry in try snapshot() {
                guard let key = entry.cidr, targets.contains(key) else { continue }
                existing[key, default: []].append(entry)
            }
        } catch {
            return failAll("Cannot verify system routes: \(error.localizedDescription)")
        }

        let results = zip(cidrs, networks).map { cidr, network -> RouteBatchResult in
            if request.add {
                if existing[cidr] != nil { return RouteBatchResult(status: .alreadyExists) }
            } else {
                guard let matches = existing[cidr] else { return RouteBatchResult(status: .notFound) }
                // A route may have been replaced since the app recorded its ownership.
                guard matches.count == 1, let entry = matches.first,
                      entry.isStatic, entry.isGateway, !entry.isScoped, entry.gateway == request.gateway else {
                    return RouteBatchResult(status: .failed, errorMessage: "Route changed or is ambiguous")
                }
            }
            return write(network.network, network.mask)
        }
        return RouteBatchReply(results: results)
    }

    // MARK: - IP Gateway Path

    /// Build and send RTM_ADD/RTM_DELETE with RTA_DST | RTA_GATEWAY | RTA_NETMASK.
    private static func writeIPGatewayRoute(sock: Int32,
                                            rtmType: UInt8,
                                            network: String,
                                            mask: String,
                                            gateway: String) -> RouteBatchResult {
        guard let dstSin = makeSockaddrIn(ip: network),
              let gwSin  = makeSockaddrIn(ip: gateway),
              let nmSin  = makeSockaddrIn(ip: mask) else {
            return RouteBatchResult(status: .failed,
                                    errorMessage: "Invalid IPv4 address in request (dst=\(network) gw=\(gateway) mask=\(mask))")
        }

        // Layout: rt_msghdr | sockaddr_in (dst) | sockaddr_in (gateway) | sockaddr_in (netmask)
        let hdrSize  = MemoryLayout<rt_msghdr>.size
        let sinSize  = MemoryLayout<sockaddr_in>.size
        let totalLen = hdrSize + sinSize * 3

        var buf = Data(count: totalLen)
        buf.withUnsafeMutableBytes { raw in
            // --- rt_msghdr ---
            var hdr = rt_msghdr()
            hdr.rtm_version = UInt8(RTM_VERSION)
            hdr.rtm_type    = rtmType
            hdr.rtm_msglen  = UInt16(totalLen)
            hdr.rtm_addrs   = Int32(RTA_DST | RTA_GATEWAY | RTA_NETMASK)
            hdr.rtm_flags   = Int32(RTF_UP | RTF_GATEWAY | RTF_STATIC)
            hdr.rtm_seq     = nextSeq()
            hdr.rtm_pid     = getpid()
            raw.storeBytes(of: hdr, toByteOffset: 0, as: rt_msghdr.self)

            // --- RTA_DST ---
            raw.storeBytes(of: dstSin, toByteOffset: hdrSize, as: sockaddr_in.self)
            // --- RTA_GATEWAY ---
            raw.storeBytes(of: gwSin,  toByteOffset: hdrSize + sinSize, as: sockaddr_in.self)
            // --- RTA_NETMASK ---
            raw.storeBytes(of: nmSin,  toByteOffset: hdrSize + sinSize * 2, as: sockaddr_in.self)
        }

        return sendBuffer(sock: sock, buf: buf, isAdd: rtmType == UInt8(RTM_ADD))
    }

    // MARK: - Interface Gateway Path

    /// Build and send RTM_ADD/RTM_DELETE with RTA_DST | RTA_GATEWAY(AF_LINK) | RTA_NETMASK.
    ///
    /// 即 `route add -net <dst>/<mask> -interface <if>` 的等价报文：
    /// 网关位置放一个携带接口索引（sdl_index）的 sockaddr_dl，内核据此选定出接口。
    /// 历史教训：旧实现用 RTA_IFP 且只填 sdl_index 不填接口名，内核校验
    /// RTA_IFP 要求 sdl_data 携带接口名字符串，缺失即返回 EINVAL（errno 22）
    /// ——接口型路由在旧版本中从未生效过。
    private static func writeInterfaceRoute(sock: Int32,
                                            rtmType: UInt8,
                                            network: String,
                                            mask: String,
                                            ifaceName: String) -> RouteBatchResult {
        // Resolve interface index
        let ifIndex = ifaceName.withCString { if_nametoindex($0) }
        guard ifIndex != 0 else {
            let msg = "Interface not found: \(ifaceName)"
            NSLog("PFRouteWriter: %@", msg)
            return RouteBatchResult(status: .failed, errorMessage: msg)
        }

        guard let dstSin = makeSockaddrIn(ip: network),
              let nmSin  = makeSockaddrIn(ip: mask) else {
            return RouteBatchResult(status: .failed,
                                    errorMessage: "Invalid IPv4 address in request (dst=\(network) mask=\(mask))")
        }

        // Build sockaddr_dl for the interface gateway
        var sdl = sockaddr_dl()
        sdl.sdl_len    = UInt8(MemoryLayout<sockaddr_dl>.size)
        sdl.sdl_family = UInt8(AF_LINK)
        sdl.sdl_index  = UInt16(ifIndex)

        // sockaddr 顺序必须与 RTA 位序一致：RTA_DST(0) | RTA_GATEWAY(1) | RTA_NETMASK(2)
        // Layout: rt_msghdr | sockaddr_in (dst) | sockaddr_dl (gateway) | sockaddr_in (netmask)
        let hdrSize  = MemoryLayout<rt_msghdr>.size
        let sinSize  = MemoryLayout<sockaddr_in>.size
        let sdlSize  = MemoryLayout<sockaddr_dl>.size
        let totalLen = hdrSize + sinSize + sdlSize + sinSize

        var buf = Data(count: totalLen)
        buf.withUnsafeMutableBytes { raw in
            // --- rt_msghdr ---
            var hdr = rt_msghdr()
            hdr.rtm_version = UInt8(RTM_VERSION)
            hdr.rtm_type    = rtmType
            hdr.rtm_msglen  = UInt16(totalLen)
            hdr.rtm_addrs   = Int32(RTA_DST | RTA_GATEWAY | RTA_NETMASK)
            hdr.rtm_flags   = Int32(RTF_UP | RTF_STATIC)
            hdr.rtm_seq     = nextSeq()
            hdr.rtm_pid     = getpid()
            raw.storeBytes(of: hdr, toByteOffset: 0, as: rt_msghdr.self)

            // --- RTA_DST ---
            raw.storeBytes(of: dstSin, toByteOffset: hdrSize, as: sockaddr_in.self)
            // --- RTA_GATEWAY（AF_LINK + 接口索引，即 -interface 语义）---
            raw.storeBytes(of: sdl,    toByteOffset: hdrSize + sinSize, as: sockaddr_dl.self)
            // --- RTA_NETMASK ---
            raw.storeBytes(of: nmSin,  toByteOffset: hdrSize + sinSize + sdlSize, as: sockaddr_in.self)
        }

        return sendBuffer(sock: sock, buf: buf, isAdd: rtmType == UInt8(RTM_ADD))
    }

    // MARK: - Helpers

    private static func sendBuffer(sock: Int32, buf: Data, isAdd: Bool) -> RouteBatchResult {
        let n = buf.withUnsafeBytes { ptr in
            Darwin.write(sock, ptr.baseAddress!, buf.count)
        }
        if n == buf.count {
            return RouteBatchResult(status: isAdd ? .added : .removed)
        }
        let err = n < 0 ? errno : EIO
        let result = writeFailure(errno: err, isAdd: isAdd)
        if let message = result.errorMessage {
            NSLog("PFRouteWriter: write failed errno=%d — %@", err, message)
        }
        return result
    }

    /// A race after the snapshot must never turn EEXIST into ownership of a pre-existing route.
    static func writeFailure(errno err: Int32, isAdd: Bool) -> RouteBatchResult {
        switch err {
        case EEXIST where isAdd:
            return RouteBatchResult(status: .alreadyExists)
        case ESRCH where !isAdd:
            return RouteBatchResult(status: .notFound)
        default:
            let msg: String
            switch err {
            case EEXIST:
                msg = "A different route to this destination already exists"
            case ESRCH:
                msg = "Route not found"
            default:
                msg = "Route operation failed: \(String(cString: strerror(err)))"
            }
            return RouteBatchResult(status: .failed, errorMessage: msg)
        }
    }

    /// Construct a `sockaddr_in` from a dotted-decimal IPv4 string.
    private static func makeSockaddrIn(ip: String) -> sockaddr_in? {
        var sin = sockaddr_in()
        sin.sin_len    = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        let result = ip.withCString { inet_pton(AF_INET, $0, &sin.sin_addr) }
        guard result == 1 else { return nil }
        return sin
    }
}
