// Run scripts/test-route-batch.sh on macOS.
// Synthetic snapshots and a recording writer only. No sockets, system routes or privileges.
import Darwin
import Foundation

@main
struct RouteBatchTests {
    static func main() throws {
        let gateway = "192.168.2.1"
        let target = "1.2.3.0/24"
        let other = "8.8.8.0/24"
        func entry(_ prefix: Int = 24, via: String = "192.168.2.1", flags: String = "UGSc") -> SystemRouteEntry {
            SystemRouteEntry(destination: "1.2.3.0", gateway: via, flags: flags,
                             networkInterface: "en0", expire: "", prefixLength: prefix)
        }
        var writes: [String] = []
        var snapshots = 0
        func run(_ cidrs: [String], add: Bool, via: String = "192.168.2.1",
                 routes: [SystemRouteEntry] = []) -> [RouteBatchStatus] {
            let request = RouteBatchRequest(cidrs: cidrs, gateway: via, add: add)
            let reply = PFRouteWriter.processBatch(request, snapshot: {
                snapshots += 1
                return routes
            }) { network, mask in
                writes.append("\(network) \(mask)")
                return RouteBatchResult(status: add ? .added : .removed)
            }
            return reply.results.map(\.status)
        }

        let invalid = ["0.0.0.0/0", "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8",
                       "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "192.0.0.0/8",
                       "192.0.2.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24",
                       "224.0.0.0/8", "255.255.255.255/32", "1.2.3.1/24", "1.2.3.0/024",
                       "1.2.3.0/33", "1.2.3.0", "1.2.03.0/24", "1.2.3.0/+24", "1.2.3.0/24\0"]
        for cidr in invalid {
            precondition(run([cidr, target], add: true) == [.failed, .failed], "Accepted \(cidr)")
        }
        for badGateway in ["", "127.0.0.1", "0.0.0.0", "224.0.0.1", "1.2.3.1", "1.2.3.0\0"] {
            precondition(run([target], add: true, via: badGateway) == [.failed])
        }
        precondition(run([], add: true).isEmpty)
        precondition(run(Array(repeating: target, count: 65), add: true).isEmpty)
        precondition(run([target, target], add: true) == [.failed, .failed])
        precondition(snapshots == 0)
        let request = RouteBatchRequest(cidrs: [target], gateway: gateway, add: false)
        let failure = PFRouteWriter.processBatch(request, snapshot: { throw POSIXError(.EIO) }) { _, _ in
            fatalError("Snapshot failed, must not write")
        }
        precondition(failure.results.first?.status == .failed)
        precondition(run([target], add: false, routes: [entry(16)]) == [.notFound])
        for conflicts in [[entry(via: "192.168.2.2")], [entry(flags: "UG")], [entry(flags: "US")],
                          [entry(flags: "UGSI")], [entry(), entry(flags: "UGSI")]] {
            precondition(run([target], add: true, routes: conflicts) == [.alreadyExists])
            precondition(run([target], add: false, routes: conflicts) == [.failed])
        }
        precondition(writes.isEmpty)

        precondition(run([target, other], add: true, routes: [entry()]) == [.alreadyExists, .added])
        precondition(run([target, other], add: false, routes: [entry()]) == [.removed, .notFound])
        precondition(writes == ["8.8.8.0 255.255.255.0", "1.2.3.0 255.255.255.0"])
        precondition(run([target], add: false, via: "1.2.3.1", routes: [entry(via: "1.2.3.1")]) == [.removed])
        precondition(PFRouteWriter.writeFailure(errno: EEXIST, isAdd: true).status == .alreadyExists)
        precondition(PFRouteWriter.writeFailure(errno: ESRCH, isAdd: false).status == .notFound)
        precondition(PFRouteWriter.writeFailure(errno: EACCES, isAdd: true).status == .failed)

        let full = (0..<64).map { "1.2.\($0).0/24" }
        snapshots = 0
        precondition(run(full, add: true) == Array(repeating: .added, count: 64))
        precondition(snapshots == 1)
        let json = try JSONEncoder().encode(failure)
        let decoded = try JSONDecoder().decode(RouteBatchReply.self, from: json)
        precondition(decoded.results.first?.errorMessage == failure.results.first?.errorMessage)
        print("PASS batch bounds, validation, ownership, conflicts, failure handling, ordered replies")
    }
}
