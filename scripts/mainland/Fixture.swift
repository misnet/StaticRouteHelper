import Foundation

// All controller settings and routes are in memory. The only persisted state is in a per-run temporary directory.
enum StoreLocation {
    static let appStoreDirectory = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        .appendingPathComponent("scratch-\(UUID().uuidString)", isDirectory: true)
}

final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
}

struct SystemRouteEntry: Equatable {
    let cidr: String?
    let gateway: String
    var isStatic = true
    var isGateway = true
    var isScoped = false
}

enum SimFailure: Error {
    case snapshot, helper, disconnected
}

@MainActor
enum SystemRouteReader {
    static var table: [String: SystemRouteEntry] = [:]
    static var unreadable = false
    static var uplink: String? = "192.0.2.1"
    static func readVerifiedRoutes() throws -> [SystemRouteEntry] {
        if unreadable { throw SimFailure.snapshot }
        var result = Array(table.values)
        if let uplink { result.append(.init(cidr: "0.0.0.0/0", gateway: uplink)) }
        return result
    }
}

@MainActor
enum MainlandGateway {
    struct Choice: Equatable {
        var interface: String
        var gateway: String
    }
    static func automaticChoices(routes: [SystemRouteEntry]) -> [Choice] {
        routes.filter { $0.cidr == "0.0.0.0/0" }.map { .init(interface: "en0", gateway: $0.gateway) }
    }
    static func resolve(manual: String, interface: String?, routes: [SystemRouteEntry]) throws -> Choice {
        if let interface {
            guard let choice = automaticChoices(routes: routes).first(where: { $0.interface == interface }) else {
                throw SimFailure.disconnected
            }
            return choice
        }
        guard RouteBatchRequest.isValidGateway(manual) else { throw SimFailure.disconnected }
        return .init(interface: "en0", gateway: manual)
    }
}

@MainActor
final class RouterService {
    var systemRoutes: [SystemRouteEntry] = []
    var canChangeRoutes = true
    private(set) var inProgress = false
    private(set) var starts = 0
    private(set) var ends = 0
    var probes = 0
    var writes: [RouteBatchRequest] = []
    var reject: Set<String> = []
    var rejectProbe = false
    var throwAt: Int?
    var after: ((Int) -> Void)?
    var before: ((RouteBatchRequest) -> Void)?
    var malformedAt: Int?
    func beginMainlandChanges() throws {
        guard canChangeRoutes, !inProgress else { throw SimFailure.helper }
        systemRoutes = try SystemRouteReader.readVerifiedRoutes()
        inProgress = true
        starts += 1
    }
    func endMainlandChanges(snapshot: [SystemRouteEntry]?) {
        precondition(inProgress)
        inProgress = false
        ends += 1
        systemRoutes = snapshot ?? []
    }
    func sendMainlandBatch(_ req: RouteBatchRequest) async throws -> RouteBatchReply {
        precondition(inProgress)
        await Task.yield()
        if req.cidrs.isEmpty {
            probes += 1
            if rejectProbe { throw SimFailure.helper }
            return .init(results: [])
        }
        let index = writes.count + 1
        if throwAt == index { throw SimFailure.helper }
        precondition(req.cidrs.count <= RouteBatchRequest.maxCount && RouteBatchRequest.isValidGateway(req.gateway))
        precondition(req.cidrs.allSatisfy { RouteBatchRequest.publicNetwork($0, excluding: req.gateway) != nil })
        if index == malformedAt { return .init(results: []) }
        before?(req)
        writes.append(req)
        let results = req.cidrs.map { cidr -> RouteBatchResult in
            if reject.contains(cidr) { return .init(status: .failed, errorMessage: "test failure") }
            if req.add {
                if SystemRouteReader.table[cidr] != nil { return .init(status: .alreadyExists) }
                SystemRouteReader.table[cidr] = .init(cidr: cidr, gateway: req.gateway)
                return .init(status: .added)
            }
            guard let record = SystemRouteReader.table[cidr], record.gateway == req.gateway,
                  record.isStatic && record.isGateway && !record.isScoped else { return .init(status: .notFound) }
            SystemRouteReader.table[cidr] = nil
            return .init(status: .removed)
        }
        after?(index)
        return .init(results: results)
    }
}
