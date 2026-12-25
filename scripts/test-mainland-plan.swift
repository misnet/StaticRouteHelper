// From the project root on macOS:
// xcrun swiftc Shared/RouterCommand.swift StaticRouter/Services/{SystemRouteReader,MainlandPlan}.swift \
//   scripts/test-mainland-plan.swift -o /tmp/test-mainland-plan && /tmp/test-mainland-plan
// Only synthetic route snapshots and a temporary journal. No Helper or route writes.
import Foundation

@main
struct MainlandPlanTests {
    static let gateway = "192.168.1.1"
    static let next = "192.168.1.2"
    static let first = "1.2.3.0/24"
    static let second = "1.2.4.0/24"
    static let third = "1.3.5.0/24"

    static func route(_ cidr: String, via: String = gateway, flags: String = "UGSc") -> SystemRouteEntry {
        let parts = cidr.split(separator: "/")
        return SystemRouteEntry(destination: String(parts[0]), gateway: via, flags: flags,
                                networkInterface: "en0", expire: "", prefixLength: Int(parts[1])!)
    }

    static func main() throws {
        testChanges()
        try testOwnership()
        try testBatchesAndRestart()
        print("PASS mainland incremental plans, conflicts, gateway changes, ownership, batches, readback and restart")
    }

    static func testChanges() {
        let journal = MainlandJournal(boot: "A", owned: [first: gateway, second: gateway])
        let routes = [route(first), route(second)]
        func plan(_ targets: [String], via: String? = gateway, custom: [String] = []) -> MainlandPlan {
            MainlandPlan(cidrs: targets, gateway: via, interface: nil, journal: journal,
                         routes: routes, custom: custom)
        }
        let unchanged = plan([first, second])
        precondition(unchanged.kept == 2 && unchanged.changes == 0 && unchanged.batches.isEmpty)
        let delta = plan([first, third])
        precondition(delta.kept == 1 && delta.changes == 2 && delta.add == [third])
        precondition(delta.remove == [second: gateway])
        let stop = plan([], via: nil)
        precondition(stop.remove == journal.owned && stop.add.isEmpty && stop.kept == 0)

        // Manual equal or broader routes take priority. A narrower rule still wins by longest prefix.
        let manual = plan([first, second, third], custom: [first, "1.2.4.64/26", "1.3.0.0/16", "0.0.0.0/0"])
        precondition(manual.skipped == [first, third] && manual.kept == 1)
        precondition(manual.add.isEmpty && manual.remove == [first: gateway])
        let recursive = plan([first, third], via: "1.2.3.7")
        precondition(recursive.skipped == [first] && recursive.remove == journal.owned && recursive.add == [third])

        // Even an exact gateway match is not proof of ownership.
        let conflict = MainlandPlan(cidrs: [first, second, third], gateway: gateway, interface: nil,
                                    journal: MainlandJournal(boot: "A"),
                                    routes: [route(first), route(second, via: next), route(third, flags: "UGSI")],
                                    custom: [])
        precondition(conflict.skipped == [first, second, third] && conflict.changes == 0)
    }

    static func testOwnership() throws {
        var journal = MainlandJournal(boot: "A")
        let add = RouteBatchRequest(cidrs: [first, second, third], gateway: gateway, add: true)
        let failed = RouteBatchResult(status: .failed, errorMessage: "denied")
        let results: [RouteBatchResult] = [.init(status: .added), .init(status: .alreadyExists), failed]
        let errors = try journal.record(add, reply: .init(results: results))
        precondition(errors.count == 2 && errors[0].contains(second) && errors[1].contains("denied"))
        journal.reconcile([route(first), route(second), route(third)])
        precondition(journal.owned == [first: gateway])
        for snapshot in [[], [route(first, via: next)], [route("1.2.3.0/25")],
                         [route(first, flags: "UG")], [route(first, flags: "US")], [route(first, flags: "UGSI")]] {
            var copy = journal
            copy.reconcile(snapshot)
            precondition(copy.owned.isEmpty)
        }

        let remove = RouteBatchRequest(cidrs: add.cidrs, gateway: gateway, add: false)
        journal.owned = [first: gateway, second: gateway, third: gateway]
        let removed = try journal.record(remove, reply: .init(results: [
            .init(status: .removed), .init(status: .notFound), failed
        ]))
        precondition(removed.count == 1 && removed[0].contains(third) && journal.owned == [third: gateway])
        let stale = RouteBatchRequest(cidrs: [third], gateway: next, add: false)
        _ = try journal.record(stale, reply: .init(results: [.init(status: .notFound)]))
        precondition(journal.owned == [third: gateway])
        for reply: [RouteBatchResult] in [[], [.init(status: .added)]] {
            do {
                _ = try journal.record(stale, reply: .init(results: reply))
                fatalError("Accepted malformed deletion reply")
            } catch MainlandError.reply {}
        }
        let before = journal
        do {
            _ = try journal.record(add, reply: .init(results: [
                .init(status: .added), .init(status: .removed), .init(status: .added)
            ]))
            fatalError("Accepted a deletion status in an addition batch")
        } catch MainlandError.reply {}
        precondition(journal == before, "Malformed reply partially changed ownership")
    }

    static func testBatchesAndRestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("state/journal.json")
        var journal = try MainlandJournal.load(at: file, boot: "A")
        precondition(journal == MainlandJournal(boot: "A"))
        let targets = (0..<130).map { "1.4.\($0).0/24" }
        let old = "192.168.1.3"
        for (index, cidr) in targets.enumerated() { journal.owned[cidr] = index < 65 ? gateway : old }
        let snapshot = targets.map { route($0, via: journal.owned[$0]!) }
        let move = MainlandPlan(cidrs: targets, gateway: next, interface: "en0", journal: journal,
                                routes: snapshot, custom: [])
        let batches = move.batches
        precondition(move.changes == 260 && move.kept == 0 && move.remove == journal.owned)
        precondition(batches.map { $0.cidrs.count } == [64, 1, 64, 1, 64, 64, 2])
        precondition(batches.prefix(4).allSatisfy { !$0.add })
        precondition(batches.suffix(3).allSatisfy { $0.add && $0.gateway == next })
        precondition(batches.suffix(3).flatMap(\.cidrs) == targets)
        for (index, batch) in batches.enumerated() {
            if batch.add {
                precondition(batch.cidrs.allSatisfy { journal.owned[$0] == nil })
            } else {
                precondition(batch.cidrs.allSatisfy { journal.owned[$0] == batch.gateway })
            }
            let status: RouteBatchStatus = batch.add ? .added : .removed
            let reply = RouteBatchReply(results: Array(repeating: .init(status: status), count: batch.cidrs.count))
            let errors = try journal.record(batch, reply: reply)
            precondition(errors.isEmpty)
            if index == 3 { precondition(journal.owned.isEmpty) }
            if index == 4 {
                // Simulate a process exit after one successful addition batch.
                try journal.save(at: file)
                let saved = try MainlandJournal.load(at: file, boot: "A")
                let resume = MainlandPlan(cidrs: targets, gateway: next, interface: "en0", journal: saved,
                                          routes: batch.cidrs.map { route($0, via: next) }, custom: [])
                precondition(resume.kept == 64 && resume.add == Array(targets.dropFirst(64)) && resume.remove.isEmpty)
            }
        }
        journal.interface = "en0"
        journal.gateway = next
        try journal.save(at: file)
        let restored = try MainlandJournal.load(at: file, boot: "A")
        precondition(restored == journal && restored.owned.count == 130)
        let rebooted = try MainlandJournal.load(at: file, boot: "B")
        precondition(rebooted == MainlandJournal(boot: "B"))
        for bad in [["0.0.0.0/0": gateway], [first: "0.0.0.0"]] {
            try MainlandJournal(boot: "A", owned: bad).save(at: file)
            do {
                _ = try MainlandJournal.load(at: file, boot: "A")
                fatalError("Accepted an unsafe journal")
            } catch MainlandError.storage {}
        }
    }
}
