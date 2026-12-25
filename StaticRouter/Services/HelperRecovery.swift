//
//  HelperRecovery.swift
//  StaticRouteHelper
//

import Foundation

/// A successful SMAppService registration does not guarantee launchd can start
/// the new binary yet. Only invoked after the user requests recovery. The probe
/// is a read-only handshake. No route request is retained or replayed here.
@MainActor
enum HelperRecovery {
    enum Status { case enabled, pendingApproval, unavailable }
    enum Result { case connected, pendingApproval, unavailable, unresponsive }

    static func run(
        status: () -> Status,
        reregister: () async throws -> Void,
        probe: () async throws -> Bool,
        pause: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) async throws -> Result {
        for attempt in 0..<2 {
            try Task.checkCancellation()
            switch status() {
            case .pendingApproval: return .pendingApproval
            case .unavailable: return .unavailable
            case .enabled: break
            }
            try await reregister()
            // Registration can still show as absent briefly after register() returns.
            for _ in 0..<4 {
                guard status() == .unavailable else { break }
                try await pause(250_000_000)
            }
            for handshake in 0..<2 {
                if handshake > 0 { try await pause(1_000_000_000) }
                try Task.checkCancellation()
                switch status() {
                case .pendingApproval: return .pendingApproval
                case .unavailable: return .unavailable
                case .enabled: break
                }
                if try await probe() { return .connected }
            }
            // Allow macOS to finish replacing the old background item before
            // the single additional registration. Recheck approval first.
            if attempt == 0 { try await pause(1_500_000_000) }
        }
        switch status() {
        case .pendingApproval: return .pendingApproval
        case .unavailable: return .unavailable
        case .enabled: return .unresponsive
        }
    }
}
