import Foundation
import SwiftData

struct CheckError: Error, CustomStringConvertible {
    var description: String
}
func expect(_ check: Bool, _ why: String, at line: Int = #line) throws {
    if !check { throw CheckError(description: "line \(line): \(why)") }
}

@MainActor
final class Fixture {
    let router = RouterService()
    let defaults = MemoryDefaults()
    let container: ModelContainer
    let context: ModelContext
    let file = StoreLocation.appStoreDirectory.appendingPathComponent(UUID().uuidString + ".json")
    let gateway = "192.0.2.1"
    let batch = RouteBatchRequest.maxCount
    let other = "192.0.2.2"
    var controller: MainlandRouting
    var cidrs: [String] { controller.library?.cidrs ?? [] }
    var count: Int { cidrs.count }
    init() async throws {
        SystemRouteReader.table = [:]
        SystemRouteReader.unreadable = false
        SystemRouteReader.uplink = gateway
        container = try ModelContainer(for: RouteRule.self, RouteGroup.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        context = ModelContext(container)
        controller = MainlandRouting(defaults: defaults, file: file)
        await controller.start(router: router, context: context)
        try expect(count >= 2000 && controller.error == nil && controller.journal != nil, "initialization: \(controller.error ?? "no library")")
        try expect(!controller.active && router.starts == 0 && router.writes.isEmpty, "startup made changes")
        controller.manual = gateway
    }

    func preview(_ enable: Bool = true) throws -> MainlandPlan {
        controller.prepare(enable: enable)
        guard let p = controller.preview else { throw CheckError(description: "preview unavailable: \(controller.error ?? "")") }
        return p
    }

    func perform(_ enable: Bool = true) async throws {
        let plan = try preview(enable)
        await controller.run(plan)
        try expect(controller.preview == nil && !controller.busy && !router.inProgress && router.starts == router.ends, "lock leak")
    }

    func matchesDisk() throws {
        let saved = try MainlandJournal.load(at: file, boot: MainlandJournal.currentBoot())
        try expect(controller.journal == saved, "journal and disk disagree")
    }

    func restart() async throws {
        let starts = router.starts
        controller = MainlandRouting(defaults: defaults, file: file)
        await controller.start(router: router, context: context)
        try expect(controller.error == nil && starts == router.starts, "restart error or unexpected write")
    }

    func addCustom(_ cidr: String) throws {
        let parts = cidr.split(separator: "/")
        context.insert(RouteRule(network: String(parts[0]), prefixLength: Int(parts[1])!,
                                 gatewayType: .ipAddress, gateway: other))
        try context.save()
    }

    func enabled() throws {
        try expect(controller.error == nil && controller.active && controller.message != nil, "enable failed")
        try expect(controller.managed == count && SystemRouteReader.table.count == count, "wrong owned route count")
        try matchesDisk()
    }

    func disabled() throws {
        try expect(controller.error == nil && !controller.active && controller.managed == 0, "disable failed")
        try matchesDisk()
    }

    func testRoundTrip() async throws {
        let n = count
        try expect(try preview().changes == n && router.writes.isEmpty, "preview should not write")
        try await perform()
        try enabled()
        let batches = (n + batch - 1) / batch
        try expect(router.probes == 1 && router.writes.count == batches, "unexpected batch count")
        try await restart()
        try expect(controller.managed == n && controller.manual == gateway, "restart forgot routes")
        let noop = try preview()
        try expect(noop.changes == 0 && noop.kept == n, "repeated enable should be empty")
        await controller.run(noop)
        try expect(router.writes.count == batches, "repeated enable made changes")
        try await perform(false)
        try disabled()
        try expect(router.writes.count == 2 * batches && SystemRouteReader.table.isEmpty, "disable left routes")
        try expect(try context.fetchCount(FetchDescriptor<RouteRule>()) == 0, "SwiftData polluted")
        print("INFO actual library \(n) prefixes, \(batches) batches each way")
    }

    func testPreview() async throws {
        let p = try preview()
        controller.manual = other
        await controller.run(p)
        try expect(controller.error != nil && router.starts == 0, "gateway changed while preview open")
        let q = try preview()
        try addCustom(cidrs[0])
        await controller.run(q)
        try expect(controller.error != nil && router.starts == 0, "custom rules changed while preview open")
        let r = try preview()
        SystemRouteReader.table[cidrs[1]] = .init(cidr: cidrs[1], gateway: other)
        await controller.run(r)
        try expect(controller.error != nil && router.starts == 0, "system routes changed while preview open")
        let s = try preview()
        try expect(s.skipped == [cidrs[0], cidrs[1]], "manual/system protection")
        SystemRouteReader.unreadable = true
        await controller.run(s)
        try expect(controller.error != nil && router.starts == 0, "unreadable table must fail closed")
    }

    func testCoexistence() async throws {
        let ids = cidrs
        let external = ids[0], scoped = ids[1], race = ids[2], replaced = ids[3], custom = ids[4]
        SystemRouteReader.table[external] = .init(cidr: external, gateway: gateway)
        SystemRouteReader.table[scoped] = .init(cidr: scoped, gateway: other, isScoped: true)
        try addCustom(custom)
        router.before = { request in
            if request.add && request.cidrs.contains(race) {
                SystemRouteReader.table[race] = .init(cidr: race, gateway: self.gateway)
            }
        }
        try await perform()
        try expect(controller.error != nil && controller.managed == ids.count - 4, "existing or custom routes adopted")
        try expect(!router.writes.contains(where: { $0.cidrs.contains(custom) }), "wrote protected manual")
        SystemRouteReader.table[replaced] = .init(cidr: replaced, gateway: other)
        try await perform(false)
        try disabled()
        try expect(Set(SystemRouteReader.table.keys) == [external, scoped, race, replaced], "removed foreign route")
    }

    func testNewManualRule() async throws {
        try await perform()
        let key = cidrs[0]
        let parts = key.split(separator: "/")
        let rule = RouteRule(network: String(parts[0]), prefixLength: Int(parts[1])!,
                             gatewayType: .ipAddress, gateway: gateway, isActive: true)
        context.insert(rule)
        try context.save()
        let disable = try preview(false)
        try expect(disable.sharedWithManualRules == [key] && disable.remove[key] == nil, "active rule would be deleted")
        try expect(controller.managed == count, "preview transferred ownership before confirmation")
        await controller.run(disable)
        try disabled()
        try expect(SystemRouteReader.table.count == 1 && SystemRouteReader.table[key]?.gateway == gateway,
                   "removed newly shared route")
    }

    func testPartial() async throws {
        let first = cidrs[0], last = cidrs[count - 1]
        router.reject = [first, last]
        try await perform()
        try expect(controller.error != nil && controller.managed == count - 2, "per-entry failures")
        try matchesDisk()
        router.reject = []
        try expect(try preview().add == [first, last], "retry should apply only missing routes")
        try await perform()
        try enabled()
        router.reject = [first]
        try await perform(false)
        try expect(controller.error != nil && controller.managed == 1 && controller.active, "failed delete retained")
        try matchesDisk()
        router.reject = []
        try await perform(false)
        try disabled()
    }

    func testStop() async throws {
        router.after = { [weak self] index in if index == 2 { self?.controller.stop() } }
        try await perform()
        try expect(controller.message != nil && controller.error == nil && controller.managed == 2 * batch,
                   "stop must persist completed batches only")
        try matchesDisk()
        try await restart()
        try expect(controller.managed == 2 * batch, "restart after interrupted add")
        router.after = { [weak self] index in if index == 3 { self?.controller.stop() } }
        try await perform(false)
        try expect(controller.managed == batch && controller.active, "interrupted delete lost journal")
        try matchesDisk()
        router.after = nil
        try await perform(false)
        try disabled()
    }

    func testTransport() async throws {
        router.rejectProbe = true
        try await perform()
        try expect(controller.error != nil && router.writes.isEmpty && !controller.active, "failed handshake must block writes")
        router.rejectProbe = false
        router.throwAt = 3
        try await perform()
        try expect(controller.error != nil && controller.managed == 2 * batch, "transport failure after two batches")
        try matchesDisk()
        router.throwAt = nil
        router.malformedAt = 3
        try await perform()
        try expect(controller.error != nil && controller.managed == 2 * batch, "empty reply cannot claim routes")
        try matchesDisk()
        router.malformedAt = nil
        try await perform(false)
        try disabled()
    }

    func testReadback() async throws {
        let vanished = cidrs[0]
        router.after = { index in if index == 1 { SystemRouteReader.table[vanished] = nil } }
        try await perform()
        try expect(controller.error != nil && controller.managed == count - 1, "missing route not detected after success")
        try matchesDisk()
        let p = try preview()
        try expect(p.add == [vanished], "missing route not recoverable")
    }

    func testNetworkChange() async throws {
        controller.automatic = true
        controller.interface = "en0"
        router.after = { [weak self] index in
            if index == 1 { SystemRouteReader.uplink = self?.other }
        }
        try await perform()
        try expect(controller.error != nil && controller.managed == batch && router.writes.count == 1, "stale auto gateway used after first batch")
        try matchesDisk()
        router.after = nil
        try await perform()
        try enabled()
        try expect(SystemRouteReader.table.values.allSatisfy { $0.gateway == other }, "repair gateway after interruption")
        SystemRouteReader.uplink = nil
        try await perform(false)
        try disabled()
    }

    func testAutoFollow() async throws {
        controller.automatic = true
        controller.interface = "en0"
        try await perform()
        try enabled()
        try await restart()
        let starts = router.starts
        SystemRouteReader.uplink = nil
        controller.refresh(networkChanged: true)
        await Task.yield()
        try expect(router.starts == starts, "disconnected interface should not select another")
        SystemRouteReader.uplink = other
        controller.refresh(networkChanged: true)
        for _ in 0..<4000 {
            if router.starts > starts && !controller.busy { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try expect(router.starts == starts + 1 && !controller.busy, "automatic follow not performed or stalled")
        try enabled()
        try expect(SystemRouteReader.table.values.allSatisfy { $0.gateway == other }, "follow selected NIC")
    }

    func testPausedAuto() async throws {
        controller.automatic = true
        controller.interface = "en0"
        router.after = { [weak self] index in if index == 1 { self?.controller.stop() } }
        try await perform()
        try expect(controller.managed == batch && controller.journal?.synchronized == false, "incomplete state")
        try await restart()
        let starts = router.starts
        SystemRouteReader.uplink = other
        controller.refresh(networkChanged: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        try expect(router.starts == starts && !controller.busy, "stopped operation resumed automatically")
    }

    func testAfterDeleteRace() async throws {
        router.after = { [weak self] index in if index == 1 { self?.controller.stop() } }
        try await perform()
        let before = SystemRouteReader.table
        router.after = { index in if index == 2 { SystemRouteReader.table = before } }
        try await perform(false)
        try expect(!controller.active && controller.managed == 0, "readopted re-created routes")
        try expect(SystemRouteReader.table == before, "touched re-created routes")
        try expect(controller.message == String(format: String(localized: "mainland.reappeared"), batch),
                   "missing notification after external recreation")
    }

    func testPreflightFailure() async throws {
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        try await perform()
        try expect(controller.error != nil && router.probes == 0 && router.writes.isEmpty, "no writable journal")
    }

    func testStartupSafety() async throws {
        try await perform()
        try enabled()
        let boot = MainlandJournal(boot: "previous-boot", owned: [cidrs[0]: gateway])
        try boot.save(at: file)
        try await restart()
        try expect(!controller.active && controller.managed == 0, "deletion rights survive reboot")
        try expect(try preview(false).changes == 0, "attempted delete across reboot")
        try Data("invalid".utf8).write(to: file)
        controller = MainlandRouting(defaults: defaults, file: file)
        await controller.start(router: router, context: context)
        try expect(controller.error != nil && controller.journal == nil, "corrupt journal silently ignored")
        controller.prepare(enable: false)
        try expect(controller.preview == nil && controller.error != nil, "corrupt journal accepted deletes")
    }
}

@main @MainActor struct ControllerTests {
    static func main() async {
        defer { try? FileManager.default.removeItem(at: StoreLocation.appStoreDirectory) }
        let scenarios: [(String, (Fixture) async throws -> Void)] = [
            ("enable/restart/no-op/disable", { try await $0.testRoundTrip() }),
            ("preview invalidation and table read failure", { try await $0.testPreview() }),
            ("custom, scoped, externally replaced and racing routes", { try await $0.testCoexistence() }),
            ("new matching manual rule after activation", { try await $0.testNewManualRule() }),
            ("partial add/delete failures and retry", { try await $0.testPartial() }),
            ("interrupted add/delete and restart", { try await $0.testStop() }),
            ("probe failure, batch transport failure, malformed reply", { try await $0.testTransport() }),
            ("post-write readback mismatch", { try await $0.testReadback() }),
            ("gateway changed between batches", { try await $0.testNetworkChange() }),
            ("follow chosen NIC after disconnect/reconnect", { try await $0.testAutoFollow() }),
            ("no implicit resume after stop and network change", { try await $0.testPausedAuto() }),
            ("external re-creation after delete", { try await $0.testAfterDeleteRace() }),
            ("journal preflight write failure", { try await $0.testPreflightFailure() }),
            ("boot change and corrupt journal", { try await $0.testStartupSafety() })
        ]
        var failures = 0
        for (name, scenario) in scenarios {
            do {
                let fixture = try await Fixture()
                try await scenario(fixture)
                print("PASS \(name)")
            } catch {
                failures += 1
                print("FAIL \(name) : \(error)")
            }
            fflush(stdout)
        }
        print("RESULT \(scenarios.count - failures)/\(scenarios.count)")
        if failures > 0 {
            try? FileManager.default.removeItem(at: StoreLocation.appStoreDirectory)
            exit(1)
        }
    }
}
