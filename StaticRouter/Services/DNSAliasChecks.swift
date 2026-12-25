//
//  DNSAliasChecks.swift
//  StaticRouteHelper · misnet 2.4.2
//

import Foundation
import Combine

/// A snapshot from explicit DNS queries. A match here cannot prove what
/// resolver the system used while following a cross-domain CNAME.
@available(macOS 14, *)
struct DNSAliasCheck: Codable, Equatable, Identifiable {
    let host: String
    let servers: [String]
    let chains: [[String]]
    let date: Date
    var previous: [[String]]?
    var pathLabels: [String]? = nil
    var id: String { host }

    var aliases: [String] { Self.unique(chains.flatMap { $0 }) }

    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    enum State { case missing, shared, covered, disabled, blocked }

    func state(of alias: String, draft: DNSDraft) -> State {
        guard DNSResolverConfiguration.canonicalDomain(alias) == alias,
              !DNSRule.matches(host, suffix: alias) else { return .blocked }
        if draft.coversSource(alias) { return .covered }
        if let exact = draft.rules.first(where: { $0.name == alias }) {
            guard exact.enabled else { return .disabled }
            if let sources = exact.sources, !sources.contains(host) { return .shared }
            return .covered
        }
        return draft.domains.contains(where: { DNSRule.matches(alias, suffix: $0) }) ? .covered : .missing
    }

    func missing(in draft: DNSDraft) -> [String] {
        aliases.filter { state(of: $0, draft: draft) == .missing }
    }
}

/// Never calls the Helper. Results can only be used by the draft editor after
/// the user selects complete hostnames. Persist successful baselines for diffs.
@available(macOS 14, *)
@MainActor
final class DNSAliasChecks: ObservableObject {
    typealias Query = (String, [String]) async -> [DNSDiagnostics.Answer]
    typealias Paths = ([String]) async -> [String: DNSDiagnostics.Hop]
    private static let historyKey = "DNSAliasHistoryV1"
    private static let dailyKey = "DNSAliasDailyV1"
    private static let timeKey = "DNSAliasCheckedV1"
    private let defaults: UserDefaults
    private let query: Query
    private let paths: Paths
    private var worker: Task<Void, Never>?
    private var generation = 0
    private var lastDaily: Date
    private var fresh = Set<String>()
    @Published private(set) var records: [String: DNSAliasCheck]
    @Published private(set) var failures = Set<String>()
    @Published private(set) var progress: String?
    @Published private(set) var notice: String?
    @Published var selected = ""
    @Published var daily: Bool {
        didSet {
            defaults.set(daily, forKey: Self.dailyKey)
            if !daily { cancel() }
        }
    }

    init(defaults: UserDefaults, query: @escaping Query, paths: @escaping Paths) {
        self.defaults = defaults
        self.query = query
        self.paths = paths
        let decoder = JSONDecoder()
        let saved = defaults.data(forKey: Self.historyKey).flatMap {
            try? decoder.decode([String: DNSAliasCheck].self, from: $0)
        } ?? [:]
        records = saved.filter { key, row in
            key == row.host && DNSResolverConfiguration.canonicalDomain(key) == key &&
                (1...2).contains(row.servers.count) && (1...4).contains(row.chains.count) &&
                row.chains.count == (row.pathLabels ?? row.servers).count
        }
        daily = defaults.bool(forKey: Self.dailyKey)
        lastDaily = defaults.object(forKey: Self.timeKey) as? Date ?? .distantPast
    }

    var changedCount: Int { records.values.filter { $0.previous != nil }.count }
    var dailyDue: Bool { daily && worker == nil && Date().timeIntervalSince(lastDaily) >= 86400 }

    func rejectPath() {
        invalidate()
        notice = DNSIssue.route.localizedDescription
    }

    func cancel() {
        generation += 1
        worker?.cancel()
        worker = nil
        progress = nil
    }

    func invalidate() {
        cancel()
        fresh.removeAll()
        failures.removeAll()
        notice = nil
    }

    func draftChanged(_ before: DNSDraft, _ after: DNSDraft) {
        if before.follow != after.follow || before.interface != after.interface ||
            before.primary != after.primary || before.backup != after.backup {
            invalidate()
        } else {
            cancel()
        }
        // Keep disabled sources for later use. Remove history when the last
        // ordinary rule covering a host was actually deleted or renamed.
        let parents = after.rules.filter { $0.sources == nil }
        let keep: (String) -> Bool = { host in
            parents.contains { DNSRule.matches(host, suffix: $0.name) }
        }
        failures = failures.filter(keep)
        if records.keys.contains(where: { !keep($0) }) {
            records = records.filter { keep($0.key) }
            fresh.formIntersection(records.keys)
            persist()
        }
        if !keep(selected) { selected = "" }
    }

    func usable(_ record: DNSAliasCheck, servers: [String]) -> Bool {
        record.servers == servers && records[record.host] == record && fresh.contains(record.host) &&
            !failures.contains(record.host)
    }

    func acknowledge(_ host: String) {
        records[host]?.previous = nil
        persist()
    }

    func record(host: String, servers: [String], answers: [DNSDiagnostics.Answer], select: Bool = true) {
        if select {
            selected = host
            notice = nil
        }
        guard answers.count == servers.count, !servers.isEmpty,
              answers.allSatisfy({ $0.errorMessage == nil && (!$0.ipv4.isEmpty || !$0.ipv6.isEmpty) }) else {
            // A timeout or a partial answer is not proof an alias disappeared.
            failures.insert(host)
            fresh.remove(host)
            return
        }
        failures.remove(host)
        let chains = answers.flatMap(\.aliasPaths)
        let labels: [String]? = chains.count == servers.count ? nil : zip(servers, answers).flatMap { server, answer in
            answer.aliasPaths.count == 2 ? [server + " · A", server + " · AAAA"] : [server]
        }
        let old = records[host]
        let baseline = old?.previous ?? old?.chains
        let previous = baseline == chains ? nil : baseline
        if old == nil, records.count >= DNSResolverConfiguration.maxDomains,
           let oldest = records.values.min(by: { $0.date < $1.date }) {
            records.removeValue(forKey: oldest.host)
            fresh.remove(oldest.host)
        }
        fresh.insert(host)
        records[host] = DNSAliasCheck(host: host, servers: servers, chains: chains, date: Date(),
                                     previous: previous, pathLabels: labels)
        if select { persist() }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: Self.historyKey) }
    }

    func hosts(in draft: DNSDraft) -> [String] {
        let ordinary = draft.rules.filter { $0.sources == nil && $0.enabled }.map(\.name)
        let linked = draft.rules.filter { draft.isEnabled($0) }.flatMap { $0.sources ?? [] }
        let extra = (linked + records.keys.sorted()).filter { draft.coversSource($0) }
        return DNSAliasCheck.unique(ordinary + extra)
    }

    func run(_ hosts: [String], servers: [String], interface: String?, scheduled: Bool = false) {
        if scheduled && !dailyDue { return }
        guard !hosts.isEmpty else { return }
        cancel()
        fresh.subtract(hosts)
        notice = nil
        guard !servers.isEmpty else {
            notice = String(localized: "dns.aliasNoServer")
            return
        }
        let names = DNSAliasCheck.unique(hosts).filter { DNSResolverConfiguration.canonicalDomain($0) == $0 }
        guard !names.isEmpty else { return }
        if !scheduled { selected = names[0] }
        let token = generation
        progress = "0 / \(names.count)"
        worker = Task { [weak self] in
            guard let self else { return }
            defer {
                if token == generation {
                    progress = nil
                    worker = nil
                    persist()
                }
            }
            if let interface {
                let hops = await paths(servers)
                guard token == generation else { return }
                guard servers.allSatisfy({ hops[$0]?.interface == interface }) else {
                    rejectPath()
                    return
                }
            }
            for (index, host) in names.enumerated() {
                guard token == generation, !Task.isCancelled else { return }
                let answers = await query(host, servers)
                guard token == generation, !Task.isCancelled else { return }
                record(host: host, servers: servers, answers: answers, select: false)
                progress = "\(index+1) / \(names.count)"
            }
            if scheduled {
                lastDaily = Date()
                defaults.set(lastDaily, forKey: Self.timeKey)
            }
            if let changed = names.first(where: { self.records[$0]?.previous != nil }) {
                selected = changed
            } else if !scheduled, let found = names.first(where: { self.records[$0]?.aliases.isEmpty == false }) {
                selected = found
            }
        }
    }
}
