//
//  DNSRouting.swift
//  StaticRouteHelper · misnet 2.4.2
//

import Foundation
import Combine

struct DNSRule: Codable, Identifiable, Equatable {
    var name: String
    var enabled = true
    /// Only explicitly supplemented rules have sources. Existing drafts are manual.
    var sources: [String]? = nil
    var id: String { name }

    static func matches(_ host: String, suffix: String) -> Bool {
        host == suffix || host.hasSuffix("." + suffix)
    }
}

@available(macOS 14, *)
struct DNSDraft: Codable, Equatable {
    var follow = true
    var interface = ""
    var primary = ""
    var backup = ""
    var rules = [DNSRule]()

    /// Parse before mutating. Re-importing a disabled rule must not turn it back on.
    mutating func insert(_ text: String, replacing old: String? = nil) throws {
        guard text.utf8.count <= 131072 else { throw DNSIssue.limit }
        let lines = text.split(whereSeparator: \.isNewline)
        var names = [String]()
        var known = Set(rules.map(\.name))
        for line in lines {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.isEmpty || value.hasPrefix("#") { continue }
            guard let domain = DNSResolverConfiguration.canonicalDomain(value) else {
                throw DNSIssue.domain(String(value.prefix(80)))
            }
            if let old, old != domain, known.contains(domain) { throw DNSIssue.duplicate }
            if known.insert(domain).inserted || old == domain { names.append(domain) }
            guard known.count <= DNSResolverConfiguration.maxDomains + (old == nil ? 0 : 1) else { throw DNSIssue.limit }
        }
        guard !names.isEmpty else { throw DNSIssue.duplicate }
        if let old {
            guard names.count == 1, let i = rules.firstIndex(where: { $0.name == old }) else { throw DNSIssue.changed }
            rules[i].name = names[0]
        } else {
            rules += names.map { DNSRule(name: $0) }
        }
    }

    var domains: [String] { rules.filter { isEnabled($0) }.map(\.name).sorted() }

    func servers(in choices: [DNSInterfaces.Choice]) throws -> [String] {
        if follow {
            guard let result = choices.first(where: { $0.interface == interface }), !result.servers.isEmpty else {
                throw DNSIssue.disconnected
            }
            return result.servers
        }
        let a = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = backup.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RouteBatchRequest.isValidGateway(a), b.isEmpty || (b != a && RouteBatchRequest.isValidGateway(b)) else {
            throw DNSIssue.server
        }
        return b.isEmpty ? [a] : [a, b]
    }
}

enum DNSIssue: LocalizedError {
    case limit, duplicate, domain(String), disconnected, server, changed, route, conflict([String]), invalidReply
    var errorDescription: String? {
        switch self {
        case .limit: return String(localized: "dns.limit")
        case .duplicate: return String(localized: "dns.duplicate")
        case .domain(let value): return String(format: String(localized: "dns.invalidDomain"), value)
        case .disconnected: return String(localized: "dns.disconnected")
        case .server: return String(localized: "dns.invalidServer")
        case .changed: return String(localized: "dns.changed")
        case .route: return String(localized: "dns.routeMismatch")
        case .conflict(let names):
            return String(format: String(localized: "dns.conflicts"), names.joined(separator: ", "))
        case .invalidReply: return String(localized: "dns.invalidReply")
        }
    }
}

@available(macOS 14, *)
@MainActor
final class DNSRouting: ObservableObject {
    typealias Config = DNSResolverConfiguration
    typealias Paths = [String: DNSDiagnostics.Hop]
    static let shared = DNSRouting()

    struct Plan: Equatable {
        let previous: Config
        let desired: Config
        let follow: String?
        let paths: Paths
        let revision: Int
    }

    struct Test {
        let host: String
        let servers: [String]
        let report: DNSDiagnostics.Report
        let date: Date
    }

    /// Only a successful apply can change the interface being followed.
    /// Unsaved changes and another user's machine-wide configuration stay separate.
    private struct BindingRecord: Codable {
        let interface: String?
        let confirmed: Config
    }

    @Published var draft: DNSDraft {
        didSet {
            if let data = try? JSONEncoder().encode(draft) { defaults.set(data, forKey: Self.draftKey) }
            if oldValue != draft {
                revision += 1
                aliases.draftChanged(oldValue, draft)
                preview = nil
                test = nil
                message = nil
            }
        }
    }
    @Published private(set) var choices: [DNSInterfaces.Choice] = []
    @Published private(set) var current: Config?
    @Published private(set) var busy = false
    @Published private(set) var test: Test?
    @Published private(set) var message: String?
    @Published private(set) var error: String?
    @Published var preview: Plan?
    @Published var query = "" { didSet { if query != oldValue { test = nil } } }

    private static let draftKey = "DNSRoutingDraftV1"
    private static let bindingKey = "DNSRoutingBindingV1"
    private var binding: BindingRecord?
    private let defaults: UserDefaults
    private var monitor: DNSChangeMonitor?
    private var debounce: Task<Void, Never>?
    private var revision = 0
    private var pendingRefresh = false
    private weak var router: RouterService?
    private let interfaces: () -> [DNSInterfaces.Choice]
    private let lookup: ([String]) async -> Paths
    private let compare: (String, [String]) async -> DNSDiagnostics.Report
    let aliases: DNSAliasChecks

    init(defaults: UserDefaults = .standard,
         interfaces: @escaping () -> [DNSInterfaces.Choice] = DNSInterfaces.choices,
         lookup: @escaping ([String]) async -> Paths = DNSDiagnostics.routes(for:),
         compare: @escaping (String, [String]) async -> DNSDiagnostics.Report = DNSDiagnostics.compare(domain:servers:),
         resolveAliases: @escaping DNSAliasChecks.Query = DNSDiagnostics.aliases(domain:servers:)) {
        self.defaults = defaults
        aliases = DNSAliasChecks(defaults: defaults, query: resolveAliases, paths: lookup)
        self.interfaces = interfaces
        self.lookup = lookup
        self.compare = compare
        draft = defaults.data(forKey: Self.draftKey).flatMap { try? JSONDecoder().decode(DNSDraft.self, from: $0) } ?? DNSDraft()
        binding = defaults.data(forKey: Self.bindingKey).flatMap { try? JSONDecoder().decode(BindingRecord.self, from: $0) }
    }

    func start(router: RouterService, monitorNetwork: Bool = true) {
        guard self.router == nil else { return }
        self.router = router
        choices = interfaces()
        guard monitorNetwork else { return }
        monitor = DNSChangeMonitor { [weak self] in self?.networkChanged() }
        // An unused feature should never contact the Helper on launch.
        if binding != nil { scheduleRefresh() }
    }

    var active: Bool { current?.domains.isEmpty == false }
    var appliedInterface: String? { binding?.confirmed == current ? binding?.interface : nil }
    var draftServers: [String] { (try? draft.servers(in: choices)) ?? [] }
    var hasChanges: Bool {
        guard active else { return !draft.domains.isEmpty }
        return draft.domains != current?.domains || draftServers != current?.servers ||
            (draft.follow ? draft.interface : nil) != appliedInterface
    }

    func networkChanged() {
        revision += 1
        aliases.invalidate()
        test = nil
        if preview != nil {
            preview = nil
            error = DNSIssue.changed.localizedDescription
        }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled, let self else { return }
            // A fresh task owns the XPC operation. Cancelling a debounce timer
            // must never cancel a write half-way through.
            self.debounce = nil
            await self.refresh(automatic: true)
        }
    }

    private func finish() {
        busy = false
        if pendingRefresh {
            pendingRefresh = false
            scheduleRefresh()
        }
    }

    func refresh(automatic: Bool = false) async {
        guard !busy else { pendingRefresh = true; return }
        let oldServers = draftServers
        choices = interfaces()
        if oldServers != draftServers { aliases.invalidate() }
        if automatic && binding == nil { return }
        guard let router, router.canChangeRoutes else {
            if !automatic { error = String(localized: "route.alert.helper_unavailable") }
            return
        }
        busy = true
        defer { finish() }
        do {
            let actual = try await request(.inspect, previous: .empty, desired: .empty)
            if current != actual { test = nil }
            current = actual
            if !automatic { error = nil }
            // Recover managed rules even if local preferences were removed.
            if !actual.domains.isEmpty, defaults.data(forKey: Self.draftKey) == nil {
                var restored = DNSDraft()
                restored.follow = false
                restored.primary = actual.servers.first ?? ""
                restored.backup = actual.servers.dropFirst().first ?? ""
                restored.rules = actual.domains.map { DNSRule(name: $0) }
                draft = restored
            }
            guard let binding, binding.confirmed == actual else {
                if binding != nil { error = DNSIssue.changed.localizedDescription }
                return
            }
            guard let name = binding.interface, !actual.domains.isEmpty, preview == nil else {
                checkDailyAliases()
                return
            }
            guard let choice = choices.first(where: { $0.interface == name }) else { throw DNSIssue.disconnected }
            let next = Config(domains: actual.domains, servers: choice.servers)
            let generation = revision
            let paths = await lookup(next.servers)
            try validate(next, follow: name, paths: paths, generation: generation)
            if error == DNSIssue.disconnected.localizedDescription || error == DNSIssue.route.localizedDescription {
                error = nil
            }
            guard next != actual else { checkDailyAliases(); return }
            let plan = Plan(previous: actual, desired: next, follow: name, paths: paths, revision: generation)
            try await write(plan)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func request(_ action: DNSResolverAction, previous: Config, desired: Config) async throws -> Config {
        guard let router else { throw DNSIssue.invalidReply }
        let reply = try await router.sendDNS(.init(action: action, expected: previous, desired: desired))
        if !reply.conflicts.isEmpty { throw DNSIssue.conflict(reply.conflicts) }
        if let reason = reply.errorMessage {
            throw NSError(domain: "StaticRouter.DNS", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
        guard reply.current.isValid else { throw DNSIssue.invalidReply }
        return reply.current
    }

    private func validate(_ config: Config, follow: String?, paths: Paths, generation: Int) throws {
        guard revision == generation, config.isValid else { throw DNSIssue.changed }
        if let name = follow {
            guard interfaces().first(where: { $0.interface == name })?.servers == config.servers else { throw DNSIssue.changed }
            guard config.servers.allSatisfy({ paths[$0]?.interface == name }) else { throw DNSIssue.route }
        }
    }

    func prepare(disable: Bool = false) async {
        guard !busy else { return }
        aliases.cancel()
        busy = true
        defer { finish() }
        error = nil
        message = nil
        do {
            choices = interfaces()
            let generation = revision
            let remove = disable || draft.domains.isEmpty
            let next = remove ? Config.empty : try Config(domains: draft.domains, servers: draft.servers(in: choices))
            let follow = (!remove && draft.follow) ? draft.interface : nil
            let actual = try await request(.inspect, previous: .empty, desired: .empty)
            current = actual
            guard !remove || !actual.domains.isEmpty else { throw DNSIssue.changed }
            let paths = await lookup(next.servers)
            try validate(next, follow: follow, paths: paths, generation: generation)
            guard try await request(.preview, previous: actual, desired: next) == actual else { throw DNSIssue.changed }
            guard generation == revision else { throw DNSIssue.changed }
            preview = Plan(previous: actual, desired: next, follow: follow, paths: paths, revision: generation)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func apply(_ plan: Plan) async {
        guard !busy, plan == preview else { return }
        preview = nil
        busy = true
        defer { finish() }
        do {
            let paths = await lookup(plan.desired.servers)
            guard plan.paths == paths else { throw DNSIssue.changed }
            try await write(plan)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func write(_ plan: Plan) async throws {
        try validate(plan.desired, follow: plan.follow, paths: plan.paths, generation: plan.revision)
        let actual: Config
        do {
            actual = try await request(.apply, previous: plan.previous, desired: plan.desired)
            guard actual == plan.desired else { throw DNSIssue.invalidReply }
        } catch {
            // Unknown write outcome. Invalidate old auto-follow consent and read
            // back without replaying the action, even if the user was turning it off.
            binding = nil
            defaults.removeObject(forKey: Self.bindingKey)
            current = try? await request(.inspect, previous: .empty, desired: .empty)
            test = nil
            throw error
        }
        current = actual
        test = nil
        error = nil
        binding = active ? BindingRecord(interface: plan.follow, confirmed: actual) : nil
        if let binding { defaults.set(try JSONEncoder().encode(binding), forKey: Self.bindingKey) }
        else { defaults.removeObject(forKey: Self.bindingKey) }
        message = active ? String(localized: "dns.applied") : String(localized: "dns.disabled")
        if active && query.isEmpty { query = actual.domains[0] }
        if active { checkDailyAliases() }
        else { aliases.cancel() }
    }

    private var canCheckDaily: Bool {
        aliases.dailyDue && active && preview == nil && !hasChanges && binding?.confirmed == current
    }

    /// A timer or preference change can outlive another user's system-wide settings.
    /// Verify those settings without triggering an automatic reconfiguration.
    func verifyDailyAliases() async {
        guard !busy, canCheckDaily, router?.canChangeRoutes == true else { return }
        let generation = revision
        busy = true
        defer { finish() }
        do {
            let actual = try await request(.inspect, previous: .empty, desired: .empty)
            guard generation == revision, aliases.daily else { return }
            guard actual == current else {
                current = actual
                test = nil
                aliases.invalidate()
                throw DNSIssue.changed
            }
            checkDailyAliases()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Call immediately after inspecting or applying the confirmed configuration.
    func checkDailyAliases() {
        guard canCheckDaily, let current, (try? draft.servers(in: interfaces())) == current.servers else { return }
        aliases.run(aliases.hosts(in: draft), servers: current.servers, interface: appliedInterface, scheduled: true)
    }

    func checkAliases(_ hosts: [String]? = nil) {
        guard !busy, preview == nil else { return }
        choices = interfaces()
        let targets = hosts ?? aliases.hosts(in: draft)
        aliases.run(targets.filter { draft.coversSource($0) }, servers: draftServers,
                    interface: draft.follow ? draft.interface : nil)
    }

    func supplement(_ result: DNSAliasCheck, selected: Set<String>) throws {
        guard !busy, preview == nil, aliases.progress == nil, aliases.usable(result, servers: draftServers),
              (try? draft.servers(in: interfaces())) == result.servers,
              !selected.isEmpty, selected.isSubset(of: result.aliases),
              selected.allSatisfy({ [.missing, .shared].contains(result.state(of: $0, draft: draft)) })
        else { throw DNSIssue.changed }
        var next = draft
        try next.supplement(host: result.host, aliases: result.aliases.filter(selected.contains))
        draft = next
        query = result.host
    }

    func diagnose() async {
        guard !busy else { return }
        aliases.cancel()
        busy = true
        defer { finish() }
        error = nil
        test = nil
        message = nil
        do {
            choices = interfaces()
            guard let host = Config.canonicalDomain(query) else { throw DNSIssue.domain(query) }
            let servers = try draft.servers(in: choices)
            let generation = revision
            let report = await compare(host, servers)
            guard revision == generation, Config.canonicalDomain(query) == host, draftServers == servers,
                  (try? draft.servers(in: interfaces())) == servers else {
                throw DNSIssue.changed
            }
            test = Test(host: host, servers: servers, report: report, date: Date())
            if draft.follow && !servers.allSatisfy({ report.routes[$0]?.interface == draft.interface }) {
                aliases.rejectPath()
                return
            }
            if draft.coversSource(host) {
                aliases.record(host: host, servers: servers, answers: report.direct)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}
