// xcrun swiftc StaticRouter/Services/HelperRecovery.swift scripts/test-helper-recovery.swift \
//    -o /tmp/test-helper-recovery && /tmp/test-helper-recovery
// No ServiceManagement, XPC or routing calls. All state and timing are synthetic.
import Foundation

@main @MainActor
struct RecoveryTests {
    enum Fault: Error { case denied, unexpectedIdentity }

    static func main() async throws {
        try await check([true], .connected, registrations: 1, probes: 1)
        try await check([false, true], .connected, registrations: 1, probes: 2)
        try await check([false, false, true], .connected, registrations: 2, probes: 3)
        try await check([false, false, false, false], .unresponsive, registrations: 2, probes: 4)
        try await check([], .pendingApproval, registrations: 0, probes: 0, initial: .pendingApproval)
        try await check([], .unavailable, registrations: 0, probes: 0, initial: .unavailable)
        try await check([], .pendingApproval, registrations: 1, probes: 0, afterRegister: .pendingApproval)
        try await check([], .unavailable, registrations: 1, probes: 0, afterRegister: .unavailable)
        try await check([true], .connected, registrations: 1, probes: 1, afterRegister: .unavailable,
                        duringWait: .enabled)
        try await check([false], .pendingApproval, registrations: 1, probes: 1, duringWait: .pendingApproval)
        try await check([false], .unavailable, registrations: 1, probes: 1, duringWait: .unavailable)
        var count = 0
        do {
            _ = try await HelperRecovery.run(status: { .enabled }, reregister: {
                count += 1
                throw Fault.denied
            }, probe: { fatalError("no probe after registration denial") }, pause: { _ in })
            fatalError("registration denial ignored")
        } catch Fault.denied { precondition(count == 1) }
        do {
            _ = try await HelperRecovery.run(status: { .enabled }, reregister: { count += 1 },
                                            probe: { throw Fault.unexpectedIdentity }, pause: { _ in })
            fatalError("untrusted identity accepted")
        } catch Fault.unexpectedIdentity { precondition(count == 2) }
        print("PASS 13 recovery scenarios, including stale launch, approval, bounded retries and identity failures")
    }

    static func check(_ responses: [Bool], _ expected: HelperRecovery.Result,
                      registrations: Int, probes: Int,
                      initial: HelperRecovery.Status = .enabled,
                      afterRegister: HelperRecovery.Status = .enabled,
                      duringWait: HelperRecovery.Status? = nil) async throws {
        var current = initial
        var attempts = 0
        var calls = 0
        let outcome = try await HelperRecovery.run(status: { current }, reregister: {
            attempts += 1
            current = afterRegister
        }, probe: {
            precondition(current == .enabled && calls < responses.count)
            defer { calls += 1 }
            return responses[calls]
        }, pause: { _ in
            if let duringWait { current = duringWait }
        })
        precondition(outcome == expected && attempts == registrations && calls == probes)
    }
}
