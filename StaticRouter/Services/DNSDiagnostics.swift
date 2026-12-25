//
//  DNSDiagnostics.swift
//  StaticRouteHelper
//
//  DNS and kernel route snapshots only. No connection to the resolved hosts.
//

import Darwin
import Foundation
import os

@available(macOS 14, *)
enum DNSDiagnostics {
    struct Hop: Sendable, Equatable {
        let interface: String
        let gateway: String?   // Direct link and some tunnel routes have no IP next hop.
    }

    struct Answer: Sendable {
        let ipv4: [String]
        let ipv6: [String]
        let errorMessage: String?
        /// Usually one path. Different A and AAAA answers must not be joined
        /// into a fictitious chain between unrelated CDN nodes.
        let aliasPaths: [[String]]
        var aliases: [String] {
            var seen = Set<String>()
            return aliasPaths.flatMap { $0 }.filter { seen.insert($0).inserted }
        }

        init(ipv4: [String], ipv6: [String], errorMessage: String?, aliases: [String] = [],
             alternateAliases: [String]? = nil) {
            self.ipv4 = ipv4
            self.ipv6 = ipv6
            self.errorMessage = errorMessage
            self.aliasPaths = alternateAliases.map { [aliases, $0] } ?? [aliases]
        }

        static func unavailable(_ code: String) -> Self {
            Self(ipv4: [], ipv6: [], errorMessage: code)
        }
    }

    struct Report: Sendable {
        let system: Answer
        let direct: [Answer]   // One result per requested server, in request order.
        let routes: [String: Hop]
    }

    private static let limit = 12  // Per address family and resolver.
    private static let lookupSlots = DispatchSemaphore(value: 2)
    // Periodic checks and interactive comparisons share a single process budget.
    private static let directQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    static func compare(domain: String, servers: [String]) async -> Report {
        await compare(domain: domain, servers: servers, resolve: { host, server in
            if let server { return await direct(host, server, read: dig) }
            return await systemAnswer(host)
        }, route: { await nextHop($0) })
    }

    /// Check only the configured servers, without querying system DNS or inspecting routes.
    static func aliases(domain: String, servers: [String]) async -> [Answer] {
        await aliases(domain: domain, servers: servers, read: dig)
    }

    typealias DirectQuery = @Sendable (String, String, String) throws -> String

    static func aliases(domain: String, servers: [String], read: @escaping DirectQuery) async -> [Answer] {
        guard domain.utf8.count < 512, let host = DNSResolverConfiguration.canonicalDomain(domain),
              DNSResolverConfiguration(domains: [host], servers: servers).isValid else {
            return Array(repeating: .unavailable("INVALID_INPUT"), count: min(2, servers.count))
        }
        async let primary = direct(host, servers[0], read: read)
        guard servers.count == 2 else { return await [primary] }
        async let backup = direct(host, servers[1], read: read)
        return await [primary, backup]
    }

    static func routes(for servers: [String]) async -> [String: Hop] {
        await routes(for: servers, route: { await nextHop($0) })
    }

    // Expose only the two observations to offline fixtures.
    typealias Lookup = @Sendable (String, String?) async -> Answer
    typealias Route = @Sendable (String) async -> Hop?

    static func compare(domain: String, servers: [String], resolve: @escaping Lookup, route: @escaping Route) async -> Report {
        guard domain.utf8.count < 512, let host = DNSResolverConfiguration.canonicalDomain(domain),
              servers.count <= 2, servers.allSatisfy(RouteBatchRequest.isValidGateway) else {
            let invalid = Answer.unavailable("INVALID_INPUT")
            return Report(system: invalid, direct: Array(repeating: invalid, count: min(2, servers.count)), routes: [:])
        }
        let queries: [String?] = [nil] + servers.map(Optional.some)
        var answers = Array(repeating: Answer.unavailable("FAILED"), count: queries.count)
        await withTaskGroup(of: (Int, Answer).self) { group in
            for (index, server) in queries.enumerated() {
                group.addTask { (index, await resolve(host, server)) }
            }
            for await (index, answer) in group { answers[index] = answer }
        }
        let found = await routes(for: servers + answers.flatMap(\.ipv4), route: route)
        return Report(system: answers[0], direct: Array(answers.dropFirst()), routes: found)
    }

    private static func routes(for addresses: [String], route: @escaping Route) async -> [String: Hop] {
        var result: [String: Hop] = [:]
        var seen = Set<String>()
        let ips = addresses.prefix(2 + 3 * limit).filter { RouteBatchRequest.ipv4($0) != nil && seen.insert($0).inserted }
        // Cap process fan-out and stop scheduling if route(8) is unavailable or stuck.
        let deadline = DispatchTime.now() + .seconds(3)
        await withTaskGroup(of: (String, Hop?).self) { group in
            var remaining = ips.makeIterator()
            for _ in 0..<4 where !Task.isCancelled {
                if let ip = remaining.next() { group.addTask { (ip, await route(ip)) } }
            }
            for await (ip, hop) in group {
                result[ip] = hop
                if !Task.isCancelled, DispatchTime.now() < deadline, let next = remaining.next() {
                    group.addTask { (next, await route(next)) }
                }
            }
        }
        return result
    }

    // getaddrinfo follows macOS's scoped and supplemental resolvers. dig without
    // @server would use resolv.conf instead, which is not a system-resolution check.
    private static func systemAnswer(_ host: String) async -> Answer {
        await withCheckedContinuation { continuation in
            guard lookupSlots.wait(timeout: .now()) == .success else {
                return continuation.resume(returning: .unavailable("TIMEOUT"))
            }
            // libc's blocking lookup cannot be cancelled. Bound its concurrency
            // even when a network transition leaves a previous call outstanding.
            let pending = OSAllocatedUnfairLock(initialState: Optional(continuation))
            @Sendable func finish(_ answer: Answer) {
                pending.withLock { value in
                    defer { value = nil }
                    return value
                }?.resume(returning: answer)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { finish(.unavailable("TIMEOUT")) }
            DispatchQueue.global(qos: .utility).async {
                defer { lookupSlots.signal() }
                finish(resolveSystem(host))
            }
        }
    }

    private static func resolveSystem(_ host: String) -> Answer {
        var hints = addrinfo(), first: UnsafeMutablePointer<addrinfo>?
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        let code = getaddrinfo(host + ".", nil, &hints, &first)
        guard code == 0, let first else {
            return .unavailable(code == EAI_AGAIN ? "TIMEOUT" : code == EAI_NONAME ? "NOT_FOUND" : "FAILED")
        }
        defer { freeaddrinfo(first) }
        var current: UnsafeMutablePointer<addrinfo>? = first
        var v4: [String] = [], v6: [String] = []
        var truncated = false
        while let row = current?.pointee {
            current = row.ai_next
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(row.ai_addr, row.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let value = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if row.ai_family == AF_INET && !v4.contains(value) {
                if v4.count < limit { v4.append(value) } else { truncated = true }
            } else if row.ai_family == AF_INET6 && !v6.contains(value) {
                if v6.count < limit { v6.append(value) } else { truncated = true }
            }
        }
        return Answer(ipv4: v4, ipv6: v6, errorMessage: truncated ? "TRUNCATED" : v4.isEmpty && v6.isEmpty ? "NOT_FOUND" : nil)
    }

    private static let dig: DirectQuery = { host, server, type in
        try run("/usr/bin/dig", ["-4", "@\(server)", "-q", host + ".", "-t", type,
            "+time=2", "+tries=1", "+nosearch", "+noall", "+comments", "+answer"], timeout: 3)
    }

    private static func direct(_ host: String, _ server: String, read: @escaping DirectQuery) async -> Answer {
        async let a = query(host, server, type: "A", read: read)
        async let aaaa = query(host, server, type: "AAAA", read: read)
        return await combine(a, aaaa)
    }

    private static func query(_ host: String, _ server: String, type: String, read: @escaping DirectQuery) async -> Answer {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                directQueue.addOperation {
                    // A queued check can outlive its domain or interface selection.
                    guard !cancelled.withLock({ $0 }) else { return continuation.resume(returning: .unavailable("FAILED")) }
                    do {
                        let text = try read(host, server, type)
                        continuation.resume(returning: parse(text, host: host, type: type))
                    } catch {
                        continuation.resume(returning: .unavailable((error as? Failure)?.rawValue ?? "FAILED"))
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    // Accept only the answer for the requested name or its CNAME target.
    static func parse(_ text: String, host: String, type: String) -> Answer {
        let lines = text.split(whereSeparator: \.isNewline)
        let headers = lines.filter { $0.hasPrefix(";; ->>HEADER<<-") }
        guard headers.count == 1, let header = headers.first, type == "A" || type == "AAAA",
              let original = DNSResolverConfiguration.canonicalDomain(host) else { return .unavailable("FAILED") }
        if header.contains("status: NXDOMAIN,") { return .unavailable("NOT_FOUND") }
        guard header.contains("status: NOERROR,") else { return .unavailable("FAILED") }
        var targets: [String: String] = [:]
        var invalid = Set<String>(), dataOwners = Set<String>()
        var addresses: [(String, String)] = []
        var inAnswer = true
        for line in lines {
            if line.hasPrefix(";; "), line.hasSuffix(" SECTION:") { inAnswer = line == ";; ANSWER SECTION:" }
            guard inAnswer, line.first != ";" else { continue }
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.count >= 4, fields[2] == "IN",
                  let owner = DNSResolverConfiguration.canonicalDomain(String(fields[0])) else { continue }
            if fields[3] == "CNAME" {
                guard fields.count == 5, let next = DNSResolverConfiguration.canonicalDomain(String(fields[4])),
                      targets[owner] == nil || targets[owner] == next else {
                    invalid.insert(owner)
                    continue
                }
                targets[owner] = next
            } else if fields[3] == "A" || fields[3] == "AAAA" {
                dataOwners.insert(owner)
                if fields.count == 5, fields[3] == type { addresses.append((owner, String(fields[4]))) }
            }
        }
        // Follow the graph from the question, never the record order. An ambiguous
        // or cyclic chain invalidates the entire path, including any valid prefix.
        var target = original, aliases: [String] = []
        while let next = targets[target] {
            guard !invalid.contains(target), !dataOwners.contains(target), aliases.count < 16,
                  next != original, !aliases.contains(next) else { return .unavailable("FAILED") }
            aliases.append(next)
            target = next
        }
        guard !invalid.contains(target) else { return .unavailable("FAILED") }
        var values: [String] = []
        for (name, ip) in addresses where name == target && !values.contains(ip) {
            var addr = in6_addr()
            guard type == "A" ? RouteBatchRequest.ipv4(ip) != nil : inet_pton(AF_INET6, ip, &addr) == 1 else { continue }
            values.append(ip)
            if values.count > limit { break }
        }
        let result = Array(values.prefix(limit))
        return Answer(ipv4: type == "A" ? result : [], ipv6: type == "AAAA" ? result : [],
                      errorMessage: values.count > limit ? "TRUNCATED" : nil,
                      aliases: result.isEmpty ? [] : aliases)
    }

    static func combine(_ a: Answer, _ aaaa: Answer) -> Answer {
        let errors = [a.errorMessage, aaaa.errorMessage].compactMap { $0 }
        let empty = a.ipv4.isEmpty && aaaa.ipv6.isEmpty
        let message: String?
        if errors.contains("TRUNCATED") { message = "TRUNCATED" }
        else if empty { message = errors.first(where: { $0 != "NOT_FOUND" }) ?? "NOT_FOUND" }
        else { message = errors.isEmpty ? nil : "PARTIAL" }
        let different = !a.ipv4.isEmpty && !aaaa.ipv6.isEmpty && a.aliases != aaaa.aliases
        return Answer(ipv4: a.ipv4, ipv6: aaaa.ipv6, errorMessage: message,
                      aliases: a.ipv4.isEmpty ? aaaa.aliases : a.aliases,
                      alternateAliases: different ? aaaa.aliases : nil)
    }

    private static func nextHop(_ ip: String) async -> Hop? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let text = try? run("/sbin/route", ["-n", "get", "-inet", ip], timeout: 1)
                continuation.resume(returning: text.flatMap(parseHop))
            }
        }
    }

    static func parseHop(_ text: String) -> Hop? {
        var interface: String?, gateway: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count == 2 else { continue }
            switch fields[0] {
            case "interface": interface = fields[1]
            case "gateway": if RouteBatchRequest.ipv4(fields[1]) != nil { gateway = fields[1] }
            case "flags" where fields[1].contains("REJECT") || fields[1].contains("BLACKHOLE"): return nil
            default: break
            }
        }
        guard let interface, !interface.isEmpty else { return nil }
        return Hop(interface: interface, gateway: gateway)
    }

    private enum Failure: String, Error { case timeout = "TIMEOUT", tooLarge = "TRUNCATED", failed = "FAILED" }

    // Fixed executables, no shell, user .digrc, inherited terminal, or reverse lookups.
    // Drain the pipe before waiting for exit, under one wall-clock and byte budget.
    private static func run(_ path: String, _ args: [String], timeout: Int) throws -> String {
        let process = Process(), pipe = Pipe(), done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.environment = ["HOME": "/var/empty", "LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        defer { if process.isRunning { process.terminate() } }
        let deadline = DispatchTime.now() + .seconds(timeout)
        var reader = pollfd(fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 8192), data = Data()
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { throw Failure.timeout }
            let ms = Int32((deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000) + 1
            let ready = poll(&reader, 1, ms)
            if ready == -1 && errno == EINTR { continue }
            guard ready > 0 else { throw ready == 0 ? Failure.timeout : Failure.failed }
            let count = read(reader.fd, &buffer, buffer.count)
            if count == -1 && errno == EINTR { continue }
            guard count >= 0 else { throw Failure.failed }
            if count == 0 { break }
            guard data.count + count <= 128 * 1024 else { throw Failure.tooLarge }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard done.wait(timeout: deadline) == .success else { throw Failure.timeout }
        guard process.terminationStatus == 0 else { throw process.terminationStatus == 9 ? Failure.timeout : Failure.failed }
        return String(decoding: data, as: UTF8.self)
    }
}
