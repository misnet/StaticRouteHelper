// xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" Shared/{RouterCommand,DNSResolver}.swift \
//   StaticRouter/Services/{DNSInterfaces,DNSDiagnostics,DNSAliases,DNSAliasChecks,DNSRouting}.swift \
//   scripts/test-dns-{aliases,routing}.swift -o /tmp/test-dns-routing
// Simulated service changes, DNS answers, route lookups, preference store and XPC. No system monitor or live network.

import Foundation

private typealias Config = DNSResolverConfiguration
private let host = "img.example.org", first = "192.0.2.53", backup = "192.0.2.54", other = "192.0.2.55"

private struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String, line: Int = #line) { description = "line \(line): \(reason)" }
}

private func expect(_ value: Bool, _ why: String, line: Int = #line) throws {
    if !value { throw Failure(why, line: line) }
}

private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func set(_ value: Bool, forKey key: String) { values[key] = value }
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func bool(forKey key: String) -> Bool { values[key] as? Bool ?? false }
    override func removeObject(forKey key: String) { values[key] = nil }

    func expireDailyCheck() {
        for key in values.keys where values[key] is Date { values[key] = Date().addingTimeInterval(-86401) }
    }
}

@MainActor
final class RouterService {
    var canChangeRoutes = true
    fileprivate var actual = Config.empty
    var calls = [DNSResolverAction]()
    var writes: Int { calls.filter { $0 == .apply }.count }
    var conflict = false
    var malformed = false
    var rejectWrite = false
    var loseReply = false
    var onPreview: (() -> Void)?
    var onCompare: (() -> Void)?
    var queries = [String]()
    var onAliasQuery: (() -> Void)?
    var aliasQueries: [(host: String, servers: [String])] = []
    var chains: [String: [String]] = [:]
    var failedResolver: String?
    var wired = [first, backup]
    var paths: DNSRouting.Paths = [
        first: .init(interface: "en7", gateway: "192.0.2.1"),
        backup: .init(interface: "en7", gateway: "192.0.2.1"),
        other: .init(interface: "en7", gateway: nil),
        "198.51.100.53": .init(interface: "en0", gateway: nil)
    ]

    func sendDNS(_ request: DNSResolverRequest) async throws -> DNSResolverReply {
        guard canChangeRoutes else { throw Failure("Helper unavailable") }
        calls.append(request.action)
        if malformed { return .init(current: .init(domains: [host], servers: []), conflicts: [], errorMessage: nil) }
        if request.action != .inspect {
            if conflict || request.expected != actual {
                return .init(current: actual, conflicts: [host], errorMessage: nil)
            }
            if request.action == .preview { onPreview?() }
            if request.action == .apply {
                if rejectWrite { throw Failure("interrupted before writing") }
                actual = request.desired
                if loseReply { throw Failure("interrupted after writing") }
            }
        }
        return .init(current: actual, conflicts: [], errorMessage: nil)
    }

    private func answers(_ servers: [String]) -> [DNSDiagnostics.Answer] {
        servers.map { server in
            if server == failedResolver { return .unavailable("TIMEOUT") }
            return .init(ipv4: ["192.0.2.10"], ipv6: [], errorMessage: nil, aliases: chains[server] ?? [])
        }
    }

    fileprivate func controller(_ defaults: MemoryDefaults = MemoryDefaults()) -> DNSRouting {
        let controller = DNSRouting(defaults: defaults, interfaces: {
            var choices = [DNSInterfaces.Choice(interface: "en0", servers: ["198.51.100.53"])]
            if !self.wired.isEmpty { choices.append(.init(interface: "en7", servers: self.wired)) }
            return choices
        }, lookup: { servers in
            self.paths.filter { servers.contains($0.key) }
        }, compare: { host, servers in
            self.queries.append(host)
            self.onCompare?()
            let vpn = DNSDiagnostics.Answer(ipv4: ["203.0.113.10"], ipv6: ["2001:db8::1"],
                                            errorMessage: nil, aliases: ["vpn.example.org"])
            return .init(system: vpn, direct: self.answers(servers), routes: self.paths)
        }, resolveAliases: { host, servers in
            self.aliasQueries.append((host, servers))
            let reply = self.answers(servers)
            self.onAliasQuery?()
            return reply
        })
        controller.start(router: self, monitorNetwork: false)
        return controller
    }
}

@MainActor
private extension DNSRouting {
    func configure() throws {
        draft.interface = "en7"
        try draft.insert(host)
    }

    func plan(disable: Bool = false) async throws -> Plan {
        await prepare(disable: disable)
        guard !busy, let preview, error == nil else { throw Failure("no preview: \(error ?? "unknown")") }
        return preview
    }

    func enable() async throws {
        try configure()
        let candidate = try await plan()
        await apply(candidate)
        try expect(active && error == nil && !busy && !hasChanges && appliedInterface == "en7", "initial activation")
    }

    func finishChecks() async throws {
        for _ in 0..<200 {
            if aliases.progress == nil { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw Failure("alias worker never finished")
    }

    func reject(_ record: DNSAliasCheck, _ selected: Set<String>, line: Int = #line) throws {
        let original = draft
        try expect((try? supplement(record, selected: selected)) == nil && draft == original,
                   "accepted an invalid alias selection", line: line)
    }
}

@main @MainActor
struct DNSRoutingTests {
    static func draft() throws {
        var d = DNSDraft()
        try d.insert("  # comment\r\n IMG.Example.org. \n \n \(host)\n api.example.org ")
        try expect(d.domains == ["api.example.org", host], "batch normalization and duplicate removal")
        d.rules[0].enabled = false
        try d.insert("\(host)\ncdn.example.org")
        try d.insert("pictures.example.org", replacing: host)
        try expect(d.rules.count == 3 && !d.rules[0].enabled && d.rules[0].name == "pictures.example.org", "edit keeps disabled")
        let original = d
        for invalid in ["ok.example.org\n*bad.example.org", "https://example.org", "api.example.org",
                        String(repeating: "a", count: 131073)] {
            try expect((try? d.insert(invalid)) == nil && d == original, "failed import partially changed draft")
        }
        try expect((try? d.insert("api.example.org", replacing: "pictures.example.org")) == nil && d == original, "rename collision")
        d.rules.removeFirst()
        try expect(d.domains == ["api.example.org", "cdn.example.org"], "delete changed unrelated rules")
        try expect(DNSRule.matches(host, suffix: host) && DNSRule.matches("a." + host, suffix: host)
                   && !DNSRule.matches("not" + host, suffix: host), "domain boundary")
        var full = DNSDraft()
        try full.insert((0..<Config.maxDomains).map { "\($0).example.org" }.joined(separator: "\n"))
        try expect((try? full.insert(host)) == nil && full.rules.count == Config.maxDomains, "rule limit")
        try full.insert(host, replacing: "0.example.org")
        d.follow = false
        d.primary = " \(first) "
        d.backup = backup
        try expect(try d.servers(in: []) == [first, backup], "manual order")
        for invalid in [first, "bad", "127.0.0.1"] {
            d.backup = invalid
            try expect((try? d.servers(in: [])) == nil, "invalid or duplicate backup")
        }
        print("PASS domain CRUD, atomic import, scope, limit and server validation")
    }

    static func lifecycle() async throws {
        let service = RouterService(), preferences = MemoryDefaults()
        var c = service.controller(preferences)
        await c.refresh(automatic: true)
        try expect(service.calls.isEmpty, "unused feature contacted helper")
        try c.configure()
        let proposed = try await c.plan()
        try expect(service.calls == [.inspect, .preview] && service.actual == .empty, "preview wrote configuration")
        await c.apply(proposed)
        await c.apply(proposed)
        try expect(service.calls == [.inspect, .preview, .apply] && service.actual == proposed.desired &&
                   c.query == host && c.preview == nil && !c.busy, "apply replay or stale preview")
        try c.draft.insert("draft.example.org")
        c.draft.interface = "en0"
        let saved = c.draft
        c = service.controller(preferences)
        await c.refresh()
        try expect(c.draft == saved && c.appliedInterface == "en7" && c.hasChanges, "lost draft or binding after restart")
        service.wired = [other]
        await c.refresh(automatic: true)
        try expect(service.actual == Config(domains: [host], servers: [other]) && c.draft == saved,
                   "automatic refresh published unconfirmed DNS or domains")
        await c.refresh(automatic: true)
        try expect(service.writes == 2, "unchanged follow repeated write")
        service.wired = [first]
        service.paths[first] = .init(interface: "utun0", gateway: nil)
        await c.refresh(automatic: true)
        try expect(c.error != nil && service.writes == 2 && service.actual.servers == [other],
                   "automatic refresh followed an unexpected VPN exit")
        service.wired = []
        await c.refresh(automatic: true)
        try expect(c.error != nil && service.writes == 2 && c.active, "disconnected interface changed DNS")
        let removal = try await c.plan(disable: true)
        await c.apply(removal)
        try expect(!c.active && service.actual == .empty && c.draft == saved, "offline disable lost draft")
        service.wired = [first]
        await service.controller(preferences).refresh(automatic: true)
        try expect(service.writes == 3 && service.actual == .empty, "re-enabled after disable")
        print("PASS preview, single apply, persistence, confirmed-only following, disconnect and disable")
    }

    static func manual() async throws {
        let s = RouterService(), c = s.controller()
        try c.configure()
        c.draft.follow = false
        c.draft.primary = first
        c.draft.backup = backup
        s.wired = []
        let proposal = try await c.plan()
        await c.apply(proposal)
        try expect(c.active && c.appliedInterface == nil && !c.hasChanges && s.actual.servers == [first, backup],
                   "manual settings did not apply")
        s.wired = [other]
        await c.refresh(automatic: true)
        try expect(s.writes == 1 && s.actual == proposal.desired, "manual setting followed changed interface")
        c.draft.rules[0].enabled = false
        let removal = try await c.plan()
        try expect(removal.desired == .empty && removal.previous == proposal.desired, "disabling last rule")
        let external = Config(domains: ["external.example.org"], servers: [other])
        s.actual = external
        await c.apply(removal)
        try expect(c.error != nil && c.current == external && s.actual == external && !c.busy,
                   "external changes between preview and apply were lost")
        print("PASS manual DNS, last disabled rule and conflict during confirmation")
    }

    static func guards() async throws {
        let s = RouterService(), c = s.controller()
        try c.configure()
        s.wired = []
        await c.prepare()
        try expect(c.preview == nil && c.error != nil, "preview disconnected interface")
        s.wired = [first, backup]
        s.paths[backup] = .init(interface: "utun0", gateway: nil)
        await c.prepare()
        try expect(c.preview == nil && c.error != nil, "backup via VPN")
        s.paths[backup] = nil
        await c.prepare()
        try expect(c.preview == nil && c.error != nil, "missing route")
        s.wired = [first]
        s.conflict = true
        await c.prepare()
        try expect(c.preview == nil && c.error != nil, "conflicting resolver")
        s.conflict = false
        s.malformed = true
        await c.prepare()
        try expect(c.preview == nil && c.error != nil, "malformed reply")
        s.malformed = false
        var p = try await c.plan()
        s.paths[first] = .init(interface: "en7", gateway: "192.0.2.2")
        await c.apply(p)
        try expect(c.error != nil && c.preview == nil, "next hop changed after preview")
        p = try await c.plan()
        s.wired = [other]
        await c.apply(p)
        try expect(c.error != nil && s.writes == 0, "server changed after preview")
        p = try await c.plan()
        c.networkChanged()
        await c.apply(p)
        try expect(s.writes == 0, "revision changed during confirmation")
        p = try await c.plan()
        c.draft.rules[0].enabled = false
        await c.apply(p)
        try expect(s.writes == 0, "draft changed during confirmation")
        c.draft.rules[0].enabled = true
        s.onPreview = { [weak c] in c?.draft.interface = "en0" }
        await c.prepare()
        try expect(c.preview == nil && s.writes == 0, "draft changed while preparing")
        print("PASS disconnected, VPN, missing route, conflict, bad reply, stale network and stale draft")
    }

    static func failures() async throws {
        for delivered in [false, true] {
            let prefs = MemoryDefaults(), s = RouterService()
            let c = s.controller(prefs)
            try await c.enable()
            let removal = try await c.plan(disable: true)
            s.rejectWrite = !delivered
            s.loseReply = delivered
            await c.apply(removal)
            try expect(c.error != nil && !c.busy && c.current == s.actual && c.appliedInterface == nil,
                       "transport failure failed readback or retained consent")
            try expect(c.active != delivered && s.calls.suffix(2) == [.apply, .inspect], "ambiguous write replay")
            s.wired = [other]
            await c.apply(removal)
            await c.refresh(automatic: true)
            await s.controller(prefs).refresh(automatic: true)
            try expect(s.writes == 2, "failed write replayed after automatic refresh or restart")
        }
        let s = RouterService(), c = s.controller()
        try await c.enable()
        s.actual = Config(domains: ["changed.example.org"], servers: [other])
        s.wired = [other]
        await c.refresh(automatic: true)
        try expect(s.writes == 1 && c.error != nil && c.appliedInterface == nil, "external change overwritten")
        let restored = s.controller()
        await restored.refresh()
        try expect(restored.draft.domains == s.actual.domains && restored.draftServers == [other] &&
                   !restored.draft.follow && s.writes == 1, "missing preferences caused writes or prevented recovery")
        print("PASS lost replies before/after write, readback, no replay, external state and preference recovery")
    }

    static func diagnostics() async throws {
        let s = RouterService(), c = s.controller()
        try c.configure()
        c.query = " IMG.Example.org. "
        await c.diagnose()
        try expect(s.queries == [host] && c.test?.servers == [first, backup] && c.test?.report.system.ipv6.count == 1 &&
                   c.test?.report.direct.count == 2, "diagnostics")
        c.query = "bad input"
        try expect(c.test == nil, "query edit retained results")
        await c.diagnose()
        try expect(c.error != nil && s.queries.count == 1, "sent invalid query")
        c.query = host
        s.onCompare = { [weak c] in c?.query = "changed.example.org" }
        await c.diagnose()
        try expect(c.test == nil, "query changed while waiting")
        s.onCompare = { [weak c] in c?.draft.interface = "en0" }
        await c.diagnose()
        try expect(c.test == nil, "DNS selection changed while waiting")
        s.onCompare = { [weak c] in c?.networkChanged() }
        await c.diagnose()
        try expect(c.test == nil && s.calls.isEmpty && !c.busy, "network changed while waiting, or diagnostic used helper")
        print("PASS diagnostic comparison, invalid input, stale answers and no XPC")
    }

    static func discovery() async throws {
        let edge = "edge.service.net", last = "last.service.net", alternate = "alternate.service.net"
        let s = RouterService(), prefs = MemoryDefaults()
        let c = s.controller(prefs)
        s.chains = [first: [edge, last], backup: [edge, alternate]]
        try c.configure()
        c.checkAliases([host, host, "unlisted.example.org"])
        try await c.finishChecks()
        guard let found = c.aliases.records[host] else { throw Failure("new domain not checked") }
        try expect(s.aliasQueries.map(\.host) == [host] && found.servers == [first, backup] &&
                   found.missing(in: c.draft) == [edge, last, alternate] && c.aliases.selected == host,
                   "first hop missing, wrong order, duplicate, or unrelated query")
        try expect(c.draft.domains == [host] && !c.aliases.daily, "discovery changed rules or enabled daily checks")
        let mixed = s.controller()
        try mixed.configure()
        mixed.aliases.record(host: host, servers: [first, backup], answers: [
            .init(ipv4: ["192.0.2.11"], ipv6: ["2001:db8::11"], errorMessage: nil,
                  aliases: [edge, last], alternateAliases: [edge, alternate]),
            .init(ipv4: ["192.0.2.12"], ipv6: [], errorMessage: nil, aliases: [last])
        ])
        let paths = mixed.aliases.records[host]
        try expect(paths?.chains == [[edge, last], [edge, alternate], [last]] &&
                   paths?.pathLabels == [first + " · A", first + " · AAAA", backup] &&
                   paths?.missing(in: mixed.draft) == [edge, last, alternate], "joined unrelated IPv4 and IPv6 chains")

        // A caller cannot invent another target, replay edited data or accept stale history.
        let forged = DNSAliasCheck(host: host, servers: found.servers, chains: [["fake.service.net"], []], date: found.date)
        try c.reject(forged, ["fake.service.net"])
        try c.reject(found, [edge, "fake.service.net"])
        try c.reject(found, [])
        let restored = s.controller(prefs)
        try expect(restored.aliases.records[host] != nil, "lost persisted alias history")
        try restored.reject(found, [edge])

        try c.supplement(found, selected: [edge])
        try expect(c.draft.rules == [DNSRule(name: host), DNSRule(name: edge, sources: [host])] &&
                   c.query == host && c.hasChanges && !c.active, "supplement did not stage only the selected first hop")
        c.checkAliases([edge])
        try await c.finishChecks()
        try expect(s.aliasQueries.count == 1, "recursively resolved a generated rule")

        // A diagnostic reuses the direct answers and never trusts the VPN's unrelated chain.
        s.chains = [first: [edge, alternate], backup: [edge]]
        await c.diagnose()
        guard let compared = c.aliases.records[host] else { throw Failure("diagnostic ignored aliases") }
        try expect(compared.previous == found.chains && compared.aliases == [edge, alternate] &&
                   compared.missing(in: c.draft) == [alternate] && c.aliases.changedCount == 1 &&
                   s.aliasQueries.count == 1 && s.queries == [host], "comparison provenance or change detection")
        try c.reject(found, [last])
        c.networkChanged()
        try c.reject(compared, [alternate])
        try expect(s.calls.isEmpty && s.actual == .empty, "alias discovery or draft edits contacted the Helper")
        print("PASS first-hop discovery, direct comparison, staged selection, forgery and stale result rejection")
    }

    static func staleChecks() async throws {
        for event in ["network", "interface", "draft"] {
            let s = RouterService(), c = s.controller()
            try c.configure()
            s.chains = [first: ["late.service.net"]]
            s.onAliasQuery = { [weak c] in
                switch event {
                case "network": c?.networkChanged()
                case "interface": c?.draft.interface = "en0"
                default: c?.draft.rules[0].enabled = false
                }
            }
            c.checkAliases()
            try await c.finishChecks()
            try expect(s.aliasQueries.count == 1 && c.aliases.records.isEmpty && c.aliases.failures.isEmpty &&
                       s.calls.isEmpty, "accepted late answer after \(event) change")
        }
        let s = RouterService(), c = s.controller()
        try c.configure()
        s.chains[first] = ["edge.service.net"]
        c.checkAliases()
        try await c.finishChecks()
        guard let good = c.aliases.records[host] else { throw Failure("missing preflight baseline") }
        s.aliasQueries.removeAll()
        s.paths[backup] = .init(interface: "utun3", gateway: nil)
        c.checkAliases()
        try await c.finishChecks()
        try expect(c.aliases.notice != nil && s.aliasQueries.isEmpty, "sent aliases to DNS with wrong interface")
        try expect(c.aliases.records[host] == good, "failed preflight erased successful baseline")
        try c.reject(good, ["edge.service.net"])
        print("PASS network, resolver and draft invalidation during discovery and preflight route mismatch")
    }

    static func diagnosticPaths() async throws {
        let s = RouterService(), c = s.controller()
        try c.configure()
        c.query = host
        s.chains[first] = ["edge.service.net"]
        await c.diagnose()
        guard let trusted = c.aliases.records[host] else { throw Failure("missing diagnostic baseline") }
        try expect(c.aliases.usable(trusted, servers: c.draftServers), "valid diagnostic not selectable")
        let path = s.paths[backup]
        s.paths[backup] = .init(interface: "utun3", gateway: nil)
        s.chains[first] = ["changed.service.net"]
        await c.diagnose()
        try expect(c.test?.report.direct.first?.aliases == ["changed.service.net"] &&
                   c.test?.report.routes[backup]?.interface == "utun3", "wrong-path diagnostic hid raw data")
        try expect(c.aliases.notice != nil && c.aliases.records[host] == trusted &&
                   !c.aliases.usable(trusted, servers: c.draftServers), "wrong-path response trusted as new baseline")
        try c.reject(trusted, ["edge.service.net"])
        s.paths[backup] = path
        await c.diagnose()
        guard let fresh = c.aliases.records[host] else { throw Failure("lost baseline on recovery") }
        try expect(c.aliases.notice == nil && fresh.aliases == ["changed.service.net"] &&
                   c.aliases.usable(fresh, servers: c.draftServers), "failed diagnostic recovery")
        s.wired = [other]
        try c.reject(fresh, ["changed.service.net"])
        try expect(s.calls.isEmpty && s.aliasQueries.isEmpty, "diagnostics triggered XPC or duplicate DNS lookup")
        print("PASS wrong-interface diagnostic visibility, rejection, recovery and server revalidation")
    }

    static func scheduledChecks() async throws {
        let s = RouterService(), prefs = MemoryDefaults()
        let edge = "edge.service.net", next = "next.service.net"
        let original = s.controller(prefs)
        try original.configure()
        try original.draft.insert("off.example.org")
        original.draft.rules[1].enabled = false
        try original.draft.supplement(host: host, aliases: [edge])
        s.chains = [first: [edge], backup: [edge]]
        original.aliases.daily = true
        original.checkDailyAliases()
        try await original.finishChecks()
        try expect(s.aliasQueries.isEmpty, "scheduled query before apply")
        let candidate = try await original.plan()
        await original.apply(candidate)
        try await original.finishChecks()
        guard let baseline = original.aliases.records[host] else { throw Failure("missing first scheduled check") }
        try expect(s.aliasQueries.map(\.host) == [host] && s.aliasQueries.first?.servers == [first, backup] &&
                   baseline.previous == nil && s.writes == 1, "checked disabled or generated domain, or altered live DNS")
        original.checkDailyAliases()
        try await original.finishChecks()
        let sameDay = s.controller(prefs)
        await sameDay.refresh()
        try await sameDay.finishChecks()
        try expect(sameDay.aliases.daily && s.aliasQueries.count == 1, "24-hour throttle lost on restart")

        // Move only the in-memory timestamp back by one day. Never check draft-only servers or hosts.
        prefs.expireDailyCheck()
        let tomorrow = s.controller(prefs)
        tomorrow.draft.interface = "en0"
        await tomorrow.refresh()
        try await tomorrow.finishChecks()
        tomorrow.draft.interface = "en7"
        try tomorrow.draft.insert("private.example.org")
        tomorrow.checkDailyAliases()
        try await tomorrow.finishChecks()
        try expect(s.aliasQueries.count == 1, "scheduled DNS disclosed unconfirmed domain or server")
        tomorrow.draft.rules.removeLast()
        s.chains[backup] = [next]
        tomorrow.checkDailyAliases()
        tomorrow.checkDailyAliases()
        try await tomorrow.finishChecks()
        guard let changed = tomorrow.aliases.records[host] else { throw Failure("missing changed aliases") }
        try expect(s.aliasQueries.count == 2 && s.aliasQueries.last?.host == host &&
                   s.aliasQueries.last?.servers == s.actual.servers && changed.previous == baseline.chains &&
                   changed.aliases == [edge, next] && tomorrow.aliases.changedCount == 1 &&
                   tomorrow.aliases.selected == host && !tomorrow.hasChanges, "missed daily change or duplicate run")

        s.failedResolver = backup
        s.chains[first] = []
        tomorrow.checkAliases()
        try await tomorrow.finishChecks()
        try expect(tomorrow.aliases.failures == [host] && tomorrow.aliases.records[host] == changed &&
                   tomorrow.aliases.changedCount == 1, "timeout erased successful history or dismissed change")
        try tomorrow.reject(changed, [next])
        let restored = s.controller(prefs)
        try expect(restored.aliases.records[host] == changed, "timeout replaced persisted success")
        restored.aliases.acknowledge(host)
        try expect(s.controller(prefs).aliases.changedCount == 0, "acknowledgement not persisted")
        try expect(s.writes == 1 && s.actual == candidate.desired && s.queries.isEmpty,
                   "alias checks rewrote configuration or used system DNS")
        print("PASS daily scope, opt-in, persisted throttle, change notices and failure-safe history")
    }

    static func verifyScheduledSettings() async throws {
        let confirmed = Config(domains: [host], servers: [first, backup])
        let replacement = Config(domains: ["external.example.org"], servers: confirmed.servers)
        let newResolver = Config(domains: [host], servers: [other])
        for actual in [Config.empty, replacement, newResolver, confirmed] {
            let s = RouterService(), c = s.controller()
            try await c.enable()
            try expect(!c.aliases.daily && s.aliasQueries.isEmpty, "daily checks not opt-in")
            // A second user or app can change these files without editing this user's draft.
            s.actual = actual
            c.aliases.daily = true
            let calls = s.calls.count
            await c.verifyDailyAliases()
            try await c.finishChecks()
            try expect(s.calls.dropFirst(calls) == [.inspect] && s.actual == actual,
                       "scheduled verification failed to inspect or rewrote the machine settings")
            if actual == confirmed {
                try expect(s.aliasQueries.map(\.host) == [host] && s.aliasQueries.first?.servers == confirmed.servers,
                           "skipped verified daily query")
            } else {
                try expect(s.aliasQueries.isEmpty, "queried a removed or replaced DNS configuration")
            }
        }
        print("PASS scheduled verification re-reads applied domains and servers before DNS queries")
    }

    static func main() async throws {
        try DNSAliasModelTests.run()
        try draft()
        try await lifecycle()
        try await manual()
        try await failures()
        try await diagnostics()
        try await guards()
        try await discovery()
        try await staleChecks()
        try await diagnosticPaths()
        try await scheduledChecks()
        try await verifyScheduledSettings()
    }
}
