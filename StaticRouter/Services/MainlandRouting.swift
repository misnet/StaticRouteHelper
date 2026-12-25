//
//  MainlandRouting.swift
//  StaticRouteHelper
//

import Foundation
import SwiftData
import Combine

/// Shared by all windows. The IP list and kernel ownership journal are independent
/// of ordinary SwiftData rules, so importing thousands of CIDRs never creates rows.
@available(macOS 14, *)
@MainActor
final class MainlandRouting: ObservableObject {
    static let shared = MainlandRouting()

    @Published private(set) var library: MainlandIPLibrary?
    @Published private(set) var choices: [MainlandGateway.Choice] = []
    @Published private(set) var journal: MainlandJournal?
    @Published private(set) var updating = false
    @Published private(set) var progress: Int?
    @Published private(set) var total = 0
    @Published private(set) var stopping = false
    @Published var preview: MainlandPlan?
    @Published var message: String?
    @Published var error: String?
    @Published var manual: String { didSet { defaults.set(manual, forKey: "mainland.manual") } }
    @Published var automatic: Bool { didSet { defaults.set(automatic, forKey: "mainland.automatic") } }
    @Published var interface: String { didSet { defaults.set(interface, forKey: "mainland.interface") } }
    @Published var daily: Bool { didSet { defaults.set(daily, forKey: "mainland.daily") } }

    private let defaults: UserDefaults
    private let file: URL
    private var started = false
    private weak var router: RouterService?
    private var context: ModelContext?
    private var download: Task<Void, Never>?

    var managed: Int { journal?.owned.count ?? 0 }
    var active: Bool { managed > 0 || journal?.gateway != nil }
    var busy: Bool { updating || progress != nil }

    init(defaults: UserDefaults = .standard,
         file: URL = StoreLocation.appStoreDirectory.appendingPathComponent("MainlandRoutes.json")) {
        self.defaults = defaults
        self.file = file
        manual = defaults.string(forKey: "mainland.manual") ?? ""
        automatic = defaults.bool(forKey: "mainland.automatic")
        interface = defaults.string(forKey: "mainland.interface") ?? ""
        daily = defaults.bool(forKey: "mainland.daily")
    }

    func start(router: RouterService, context: ModelContext) async {
        guard !started else { return }
        started = true
        self.router = router
        self.context = context
        do {
            journal = try MainlandJournal.load(at: file, boot: MainlandJournal.currentBoot())
            if let journal, let gateway = journal.gateway {
                automatic = journal.interface != nil
                if let name = journal.interface { interface = name } else { manual = gateway }
            }
            refresh()
        } catch {
            self.error = error.localizedDescription
        }
        do {
            library = try await Task.detached(priority: .utility) { try MainlandIPLibrary.load() }.value
        } catch {
            self.error = error.localizedDescription
        }
        checkForUpdates()
    }

    func checkForUpdates() {
        guard daily, !busy, preview == nil else { return }
        let last = defaults.object(forKey: "mainland.checked") as? Date ?? .distantPast
        if Date().timeIntervalSince(last) >= 86400 { update() }
    }

    func update() {
        guard !busy, preview == nil else { return }
        updating = true
        message = nil
        error = nil
        download = Task {
            defer { updating = false; download = nil }
            do {
                let next = try await MainlandIPLibrary.update()
                let changed = next.cidrs != library?.cidrs
                library = next
                defaults.set(Date(), forKey: "mainland.checked")
                message = String(localized: "mainland.updated")
                if active && changed {
                    // A list update can be downloaded in the background. Applying it
                    // still requires review, unless daily synchronization was opted in.
                    let current = journal
                    if daily, current?.synchronized == true {
                        let next = try plan(enable: true)
                        guard next.gateway == current?.gateway, next.interface == current?.interface else {
                            throw MainlandError.changed
                        }
                        try await apply(next)
                    } else {
                        message = String(localized: "mainland.needs_sync")
                    }
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    func stop() {
        if progress != nil {
            stopping = true
        } else {
            download?.cancel()
        }
    }

    /// Follow a new gateway only for a previously
    /// confirmed interface, never by falling back to another device or a VPN.
    func refresh(networkChanged: Bool = false) {
        guard !busy, preview == nil else { return }
        do {
            let routes = try SystemRouteReader.readVerifiedRoutes()
            choices = MainlandGateway.automaticChoices(routes: routes)
            if var state = journal {
                state.reconcile(routes)
                if state != journal {
                    try state.save(at: file)
                    journal = state
                }
            }
            guard networkChanged, journal?.synchronized == true, let bound = journal?.interface, let old = journal?.gateway,
                  let choice = choices.first(where: { $0.interface == bound }),
                  choice.gateway != old, automatic, interface == bound, library != nil,
                  router?.canChangeRoutes == true else { return }
            let next = try plan(enable: true)
            Task { await run(next) }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func prepare(enable: Bool) {
        guard !busy else { return }
        error = nil
        message = nil
        do {
            preview = try plan(enable: enable)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func plan(enable: Bool) throws -> MainlandPlan {
        guard var state = journal, let context else { throw MainlandError.storage }
        let routes = try SystemRouteReader.readVerifiedRoutes()
        state.reconcile(routes)
        if state != journal {
            try state.save(at: file)
            journal = state
        }
        let name = automatic ? interface : nil
        var gateway: String?
        if enable {
            guard library != nil else { throw MainlandError.unavailable }
            gateway = try MainlandGateway.resolve(manual: manual, interface: name, routes: routes).gateway
        }
        let rules = try context.fetch(FetchDescriptor<RouteRule>())
        let shared = rules.filter { $0.isActive && state.owned[$0.cidrNotation] == $0.gateway }
        let custom = rules.map(\.cidrNotation)
        return MainlandPlan(cidrs: library?.cidrs ?? [], gateway: gateway, interface: enable ? name : nil,
                            journal: state, routes: routes, custom: custom,
                            activeManual: Set(shared.map(\.cidrNotation)))
    }

    func run(_ confirmed: MainlandPlan) async {
        guard !busy else { return }
        preview = nil
        do {
            // A sheet can stay open across a Wi-Fi change or a change to manual rules.
            let fresh = try plan(enable: confirmed.gateway != nil)
            guard fresh == confirmed else { throw MainlandError.changed }
            try await apply(fresh)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func apply(_ plan: MainlandPlan) async throws {
        guard let router, var state = journal else { throw MainlandError.storage }
        try router.beginMainlandChanges()
        error = nil
        message = nil
        total = plan.changes
        progress = 0
        stopping = false
        var snapshot: [SystemRouteEntry]?
        defer {
            journal = state
            progress = nil
            stopping = false
            router.endMainlandChanges(snapshot: snapshot)
        }
        // Confirm the journal is writable and the active helper knows the batch
        // protocol before issuing a single add or delete.
        try state.save(at: file)
        if plan.changes > 0 {
            let probe = try await router.sendMainlandBatch(.init(cidrs: [], gateway: "", add: false))
            guard probe.results.isEmpty else { throw MainlandError.reply }
        }
        var failures: [String] = []
        for cidr in plan.sharedWithManualRules { state.owned[cidr] = nil }
        state.synchronized = false
        state.interface = plan.interface
        state.gateway = plan.gateway
        try state.save(at: file)
        for batch in plan.batches {
            if stopping { break }
            // Recheck the selected gateway before each phase of a switch.
            // A plain disable must also work when the old gateway is offline.
            if let gateway = plan.gateway {
                let routes = plan.interface == nil ? [] : try SystemRouteReader.readVerifiedRoutes()
                let current = try MainlandGateway.resolve(manual: manual, interface: plan.interface, routes: routes)
                guard current.gateway == gateway else { throw MainlandError.changed }
            }
            let reply = try await router.sendMainlandBatch(batch)
            failures += try state.record(batch, reply: reply)
            try state.save(at: file)
            progress = (progress ?? 0) + batch.cidrs.count
        }
        let actual = try SystemRouteReader.readVerifiedRoutes()
        snapshot = actual
        let acknowledged = state.owned.count
        state.reconcile(actual)
        let missing = acknowledged - state.owned.count
        // Another process may immediately recreate a successfully removed route.
        // Report it without claiming deletion rights on the replacement.
        let reappeared = actual.filter { entry in
            guard entry.isStatic, entry.isGateway, !entry.isScoped, let cidr = entry.cidr else { return false }
            return plan.remove[cidr] == entry.gateway && state.owned[cidr] != entry.gateway
        }.count
        if state.owned.isEmpty { state.gateway = nil; state.interface = nil }
        state.synchronized = state.gateway != nil && !stopping && failures.isEmpty && missing == 0
        try state.save(at: file)
        if stopping {
            message = String(format: String(localized: "mainland.stopped"), state.owned.count)
        } else if !failures.isEmpty || missing > 0 {
            error = String(format: String(localized: "mainland.partial"), failures.count + missing,
                           state.owned.count, failures.first ?? String(localized: "route.alert.state_mismatch"))
        } else if reappeared > 0 {
            message = String(format: String(localized: "mainland.reappeared"), reappeared)
        } else {
            message = String(format: String(localized: "mainland.done"), state.owned.count, plan.skipped.count)
        }
    }
}
