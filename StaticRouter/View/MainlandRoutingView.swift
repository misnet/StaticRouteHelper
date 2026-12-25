//
//  MainlandRoutingView.swift
//  StaticRouteHelper
//

import SwiftUI

@available(macOS 14, *)
struct MainlandRoutingView: View {
    @EnvironmentObject private var policy: MainlandRouting
    @EnvironmentObject private var router: RouterService

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text(String(localized: "mainland.title")).font(.title2.bold())
                    Spacer()
                    status
                }
                Text(String(localized: "mainland.summary"))
                    .foregroundStyle(.secondary)
                gateway
                actions
                feedback
                library
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 640, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .onAppear { policy.refresh() }
        .sheet(isPresented: Binding(get: { policy.preview != nil }, set: { if !$0 { policy.preview = nil } })) {
            if let plan = policy.preview { confirmation(plan) }
        }
    }

    private var status: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(policy.active ? (policy.journal?.synchronized == true && policy.managed > 0
                      ? RouterTheme.success : RouterTheme.warning) : Color.secondary)
                .frame(width: 8, height: 8)
            Text(policy.active ? String(format: String(localized: "mainland.managed"), policy.managed)
                               : String(localized: "mainland.off"))
                .monospacedDigit()
        }
        .font(.callout)
    }

    private var gateway: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                Picker(String(localized: "mainland.gateway"), selection: $policy.automatic) {
                    Text(String(localized: "mainland.manual")).tag(false)
                    Text(String(localized: "mainland.automatic")).tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                if policy.automatic {
                    Picker(String(localized: "mainland.interface"), selection: $policy.interface) {
                        Text(String(localized: "mainland.choose")).tag("")
                        if !policy.interface.isEmpty && !policy.choices.contains(where: { $0.interface == policy.interface }) {
                            Text("\(policy.interface)  ·  \(String(localized: "mainland.disconnected"))").tag(policy.interface)
                        }
                        ForEach(policy.choices) { choice in
                            Text("\(choice.interface)  ·  \(choice.gateway)").tag(choice.interface)
                        }
                    }
                    Text(String(localized: "mainland.follow")).font(.callout).foregroundStyle(.secondary)
                } else {
                    TextField(String(localized: "mainland.gateway"), text: $policy.manual,
                              prompt: Text(verbatim: "192.168.1.1"))
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                }
                if policy.active {
                    Text(String(localized: "mainland.locked")).font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .disabled(policy.busy || policy.active)
        } label: {
            Label(String(localized: "mainland.gateway"), systemImage: "network")
        }
    }

    private var actions: some View {
        HStack {
            if policy.busy {
                if let progress = policy.progress {
                    ProgressView(value: Double(progress), total: Double(max(1, policy.total)))
                    Text("\(progress) / \(policy.total)").monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                    Text(String(localized: "mainland.downloading"))
                    Spacer()
                }
                Button(String(localized: "mainland.stop")) { policy.stop() }
                    .disabled(policy.stopping)
            } else {
                Spacer()
                if policy.active {
                    Button(String(localized: "mainland.disable")) { policy.prepare(enable: false) }
                        .disabled(!router.canChangeRoutes)
                }
                Button(policy.active ? String(localized: "mainland.sync") : String(localized: "mainland.preview")) {
                    policy.prepare(enable: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!router.canChangeRoutes || policy.library == nil)
            }
        }
    }

    @ViewBuilder
    private var feedback: some View {
        if let error = policy.error {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(RouterTheme.danger)
                .textSelection(.enabled)
        } else if let message = policy.message {
            Text(message).foregroundStyle(.secondary)
        }
        if policy.active && !policy.busy && (policy.journal?.synchronized != true || policy.managed == 0) {
            Text(String(localized: "mainland.incomplete")).font(.callout)
        }
    }

    private var library: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    if let list = policy.library {
                        Text(String(format: String(localized: "mainland.segments"), list.cidrs.count))
                            .fontWeight(.medium)
                        Text(list.date, format: Date.FormatStyle(timeZone: .gmt).year().month().day())
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(String(localized: "mainland.update")) { policy.update() }
                }
                Toggle(String(localized: "mainland.daily"), isOn: $policy.daily)
                Text(String(localized: "mainland.source")).foregroundStyle(.secondary).font(.callout)
            }
            .padding(8)
            .disabled(policy.busy)
        } label: {
            HStack {
                Label(String(localized: "mainland.library"), systemImage: "tray.full")
                Spacer()
                Link("APNIC ↗", destination: MainlandIPLibrary.sourceURL)
            }
        }
    }

    private func confirmation(_ plan: MainlandPlan) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(String(localized: "mainland.review")).font(.title2.bold())
            if let gateway = plan.gateway {
                LabeledContent(String(localized: "mainland.gateway"), value: gateway)
            }
            Divider()
            if plan.gateway != nil {
                count(String(localized: "mainland.add"), plan.add.count)
                count(String(localized: "mainland.keep"), plan.kept)
                count(String(localized: "mainland.skip"), plan.skipped.count)
                if !plan.skipped.isEmpty {
                    Text(plan.skipped.prefix(3).joined(separator: "   ") + (plan.skipped.count > 3 ? " …" : ""))
                        .font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            if !plan.sharedWithManualRules.isEmpty {
                count(String(localized: "mainland.shared"), plan.sharedWithManualRules.count)
            }
            count(String(localized: "mainland.remove"), plan.remove.count)
            Text(plan.gateway == nil ? String(localized: "mainland.cleanup") : String(localized: "mainland.priority"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(String(localized: "route.edit.button.cancel")) { policy.preview = nil }
                    .keyboardShortcut(.cancelAction)
                Button(plan.gateway == nil ? String(localized: "mainland.disable") : String(localized: "mainland.apply")) {
                    Task { await policy.run(plan) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 420)
    }

    private func count(_ title: String, _ value: Int) -> some View {
        LabeledContent(title, value: value.formatted()).monospacedDigit()
    }
}
