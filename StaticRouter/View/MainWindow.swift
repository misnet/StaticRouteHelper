//
//  Modified by misnet for the StaticRouteHelper 2.4.1 fork.
//  MainWindow.swift
//  StaticRouteHelper
//

import SwiftUI
import SwiftData

// MARK: - Sidebar Selection (macOS 14+)

@available(macOS 14, *)
enum SidebarItem: Hashable {
    case allRoutes
    case mainland
    case dns
    case group(RouteGroup)
    case systemRoutes
}

// MARK: - Legacy Sidebar Selection (macOS 12–13)

enum LegacySidebarItem: Hashable {
    case allRoutes
    case systemRoutes
}

// MARK: - MainWindow

struct MainWindow: View {
    @EnvironmentObject private var routerService: RouterService

    var body: some View {
        Group {
            if #available(macOS 14, *) {
                MainWindow14()
            } else {
                LegacyMainWindow()
            }
        }
        .tint(RouterTheme.accent)
    }
}

// MARK: - macOS 14+ Main Window

@available(macOS 14, *)
struct MainWindow14: View {
    @EnvironmentObject private var routerService: RouterService
    @Environment(\.modelContext) private var modelContext
    @StateObject private var mainland = MainlandRouting.shared
    @StateObject private var dns = DNSRouting.shared
    @State private var selection: SidebarItem? = .allRoutes
    @State private var routeError: String?
    @State private var recoveryError: String?

    var body: some View {
        NavigationSplitView {
            SidebarView(selection: $selection, routeError: $routeError)
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 280)
        } detail: {
            detail(for: selection)
                .frame(minWidth: 400)
                .background(
                    LinearGradient(
                        colors: [
                            Color(nsColor: .windowBackgroundColor),
                            Color(nsColor: .underPageBackgroundColor)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        }
        .frame(minWidth: 600, minHeight: 420)
        .environmentObject(mainland)
        .environmentObject(dns)
        .task { dns.start(router: routerService) }
        .task { await mainland.start(router: routerService, context: modelContext) }
        .onReceive(NotificationCenter.default.publisher(for: .routeTableNeedsRecalibration)) { _ in
            mainland.refresh(networkChanged: true)
            dns.networkChanged()
        }
        .onReceive(NotificationCenter.default.publisher(for: .routeDidChange)) { note in
            // Ignore the temporary host/ARP entries created by the diagnostic itself.
            if note.userInfo?["isStatic"] as? Bool == true { dns.networkChanged() }
        }
        .onReceive(Timer.publish(every: 3600, on: .main, in: .common).autoconnect()) { _ in
            mainland.checkForUpdates()
            Task { await dns.verifyDailyAliases() }
        }
        .alert(
            String(localized: "route.alert.update_failed.title"),
            isPresented: Binding(
                get: { routeError != nil },
                set: { if !$0 { routeError = nil } }
            )
        ) {
            Button(String(localized: "common.ok"), role: .cancel) {}
        } message: {
            Text(routeError ?? "")
        }
        .alert(
            String(localized: "route.list.recovery.alert.title"),
            isPresented: Binding(
                get: { routerService.smAppServiceRecoveryState != nil },
                set: { if !$0 { routerService.clearSMAppServiceRecoveryState() } }
            )
        ) {
            if routerService.smAppServiceRecoveryState?.canAutoReinstall == true {
                Button(String(localized: "route.list.recovery.alert.auto_reinstall")) {
                    performAutoReinstall()
                }
            }
            Button(String(localized: "route.list.recovery.alert.cancel"), role: .cancel) {
                routerService.clearSMAppServiceRecoveryState()
            }
        } message: {
            let fallback = String(localized: "route.list.recovery.alert.message")
            Text(routerService.smAppServiceRecoveryState?.errorMessage ?? fallback)
        }
        .alert(
            String(localized: "route.list.recovery.alert.title"),
            isPresented: Binding(get: { recoveryError != nil }, set: { if !$0 { recoveryError = nil } })
        ) {
            if routerService.helperStatus == .installed && routerService.helperManager.activeMethod == .smAppService {
                Button(String(localized: "route.helper.retry")) { performAutoReinstall() }
            }
            Button(String(localized: "common.ok"), role: .cancel) {}
        } message: {
            Text(recoveryError ?? "")
        }
    }

    private func performAutoReinstall() {
        Task {
            do {
                try await routerService.autoReinstallSMAppServiceHelper()
                routerService.clearSMAppServiceRecoveryState()
            } catch {
                recoveryError = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private func detail(for item: SidebarItem?) -> some View {
        VStack(spacing: 0) {
            helperBanner
            switch item {
            case .allRoutes, .none:
                RouteListView(group: nil, routeError: $routeError)
                    .disabled(routerService.applyingMainlandRoutes)
            case .mainland:
                MainlandRoutingView()
            case .dns:
                DNSRoutingView()
            case .group(let group):
                RouteListView(group: group, routeError: $routeError)
                    .disabled(routerService.applyingMainlandRoutes)
            case .systemRoutes:
                SystemRouteTableView()
            }
        }
    }

    /// Priority-ordered banner:
    /// 1) pending activation, 2) not installed-like states, 3) bless upgrade info.
    @ViewBuilder
    private var helperBanner: some View {
        if routerService.isAutoReinstallInProgress {
            StatusBanner(style: .info, message: "route.helper.reconnecting") {
                ProgressView().controlSize(.small)
            }
        } else if routerService.helperStatus == .pendingActivation {
            // Priority 1: installed but background switch is off — needs user approval
            StatusBanner(style: .warning, message: "helper.banner.pending_approval.message") {
                SettingsNavigator.Entry {
                    Text(String(localized: "helper.banner.goto_settings"))
                }
            }
        } else if routerService.helperStatus != .installed {
            // Priority 2: helper not installed / needs upgrade / not compatible
            StatusBanner(style: .warning, message: "helper.banner.message") {
                SettingsNavigator.Entry {
                    Text(String(localized: "helper.banner.goto_settings"))
                }
            }
        } else if routerService.helperManager.activeMethod == .smJobBless {
            // Priority 3 (macOS 14+ only): installed via bless, modern method available
            StatusBanner(style: .info, message: "helper.banner.bless_upgrade.message") {
                SettingsNavigator.Entry {
                    Text(String(localized: "helper.banner.goto_settings"))
                }
            }
        }
    }
}

// MARK: - Legacy Main Window (macOS 12–13)

struct LegacyMainWindow: View {
    @EnvironmentObject private var routerService: RouterService
    @State private var selection: LegacySidebarItem? = .allRoutes

    var body: some View {
        NavigationView {
            LegacySidebarView(selection: $selection)
                .frame(minWidth: 180, idealWidth: 220, maxWidth: 280)
            legacyDetail(for: selection)
                .frame(minWidth: 400)
                .background(
                    LinearGradient(
                        colors: [
                            Color(nsColor: .windowBackgroundColor),
                            Color(nsColor: .underPageBackgroundColor)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        }
        .frame(minWidth: 600, minHeight: 420)
    }

    @ViewBuilder
    private func legacyDetail(for item: LegacySidebarItem?) -> some View {
        VStack(spacing: 0) {
            // macOS 12–13: only show warning banner (no SMAppService upgrade suggestion)
            if routerService.helperStatus != .installed {
                StatusBanner(style: .warning, message: "helper.banner.message") {
                    SettingsNavigator.Entry {
                        Text(String(localized: "helper.banner.goto_settings"))
                    }
                }
            }
            switch item {
            case .allRoutes, .none:
                LegacyRouteListView()
            case .systemRoutes:
                SystemRouteTableView()
            }
        }
    }
}

// MARK: - Legacy Sidebar View (macOS 12–13)

struct LegacySidebarView: View {
    @Binding var selection: LegacySidebarItem?

    var body: some View {
        List(selection: $selection) {
            Label(String(localized: "sidebar.all_routes"), systemImage: "list.bullet")
                .tag(LegacySidebarItem.allRoutes)

            Section(String(localized: "sidebar.section.system")) {
                Label(String(localized: "sidebar.system.route_table"), systemImage: "network")
                    .tag(LegacySidebarItem.systemRoutes)
            }
        }
        .navigationTitle("Static Route Helper")
        .safeAreaInset(edge: .bottom) {
            HStack {
                Spacer()
                SettingsNavigator.Entry {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 26, height: 22)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(String(localized: "sidebar.toolbar.settings.tooltip"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.bar)
        }
    }
}
