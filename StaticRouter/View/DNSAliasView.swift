//
//  DNSAliasView.swift
//  StaticRouteHelper · misnet 2.4.2
//

import SwiftUI

@available(macOS 14, *)
struct DNSAliasView: View {
    @EnvironmentObject private var dns: DNSRouting
    @EnvironmentObject private var mainland: MainlandRouting
    @ObservedObject var checks: DNSAliasChecks
    @State private var review: DNSAliasCheck?

    private var names: [String] {
        Set(checks.records.keys).union(checks.failures).sorted()
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    if let progress = checks.progress {
                        ProgressView().controlSize(.small)
                        Text(progress).monospacedDigit()
                        Button("mainland.stop") { checks.cancel() }
                    } else {
                        Button("dns.aliasScan") { dns.checkAliases() }
                            .disabled(dns.draft.domains.isEmpty)
                    }
                    Spacer()
                    Toggle("dns.aliasDaily", isOn: $checks.daily)
                        .onChange(of: checks.daily) { _, daily in
                            if daily { Task { await dns.verifyDailyAliases() } }
                        }
                }
                Text("dns.aliasScope").font(.callout).foregroundStyle(.secondary)
                if let notice = checks.notice {
                    Label(notice, systemImage: "exclamationmark.triangle").foregroundStyle(RouterTheme.warning)
                }
                if !names.isEmpty {
                    let host = names.contains(checks.selected) ? checks.selected : names[0]
                    Picker(String(localized: "dns.aliasSource"), selection: Binding(
                        get: { host }, set: { checks.selected = $0 }
                    )) {
                        ForEach(names, id: \.self) { name in
                            Text(verbatim: displayName(name)).tag(name)
                        }
                    }
                    if checks.failures.contains(host) {
                        Label("dns.aliasFailed", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(RouterTheme.warning)
                    }
                    if let record = checks.records[host] {
                        result(record)
                    }
                }
            }.padding(7)
        } label: {
            HStack {
                Label("dns.aliasTitle", systemImage: "link")
                if checks.changedCount > 0 {
                    Text(String(format: String(localized: "dns.aliasUpdates"), checks.changedCount))
                        .foregroundStyle(RouterTheme.warning)
                }
            }
        }
        .sheet(item: $review) { record in
            DNSAliasReview(record: record, draft: dns.draft)
                .environmentObject(dns)
        }
    }

    private func displayName(_ host: String) -> String {
        var suffix = ""
        if checks.failures.contains(host) { suffix = String(localized: "dns.aliasError") }
        else if let row = checks.records[host] {
            if row.previous != nil { suffix = String(localized: "dns.aliasChanged") }
            else if !routeMatches(row) && row.aliases.contains(where: { row.state(of: $0, draft: dns.draft) == .missing }) {
                suffix = String(localized: "dns.aliasSomeMissing")
            }
        }
        return suffix.isEmpty ? host : host + " · " + suffix
    }

    private func routeMatches(_ row: DNSAliasCheck) -> Bool {
        guard let gateway = mainland.journal?.gateway, let test = dns.test, test.host == row.host,
              test.servers == row.servers, test.report.direct.flatMap(\.aliasPaths) == row.chains,
              test.report.system.errorMessage == nil, !test.report.system.ipv4.isEmpty else { return false }
        return test.report.system.ipv4.allSatisfy { test.report.routes[$0]?.gateway == gateway }
    }

    private func result(_ row: DNSAliasCheck) -> some View {
        let usable = checks.usable(row, servers: dns.draftServers)
        let selectable = row.aliases.contains { [.missing, .shared].contains(row.state(of: $0, draft: dns.draft)) }
        let missing = row.missing(in: dns.draft).count
        return VStack(alignment: .leading, spacing: 7) {
            if let old = row.previous {
                Label("dns.aliasChanged", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(RouterTheme.warning)
                DisclosureGroup(String(localized: "dns.aliasBefore")) {
                    Text(verbatim: old.map { $0.isEmpty ? "—" : $0.joined(separator: " → ") }.joined(separator: "\n"))
                        .font(.callout.monospaced()).textSelection(.enabled)
                }
                Button("dns.aliasAcknowledge") { checks.acknowledge(row.host) }
            }
            if row.aliases.isEmpty {
                Text("dns.aliasNone").foregroundStyle(.secondary)
            } else {
                if missing > 0 && usable && routeMatches(row) {
                    Label("dns.aliasRouteOK", systemImage: "checkmark.circle").foregroundStyle(RouterTheme.success)
                } else if missing > 0 {
                    Label(String(format: String(localized: "dns.aliasHint"), missing),
                          systemImage: "exclamationmark.triangle").foregroundStyle(RouterTheme.warning)
                }
                ForEach(row.chains.indices, id: \.self) { index in
                    let chain = row.chains[index]
                    let same = row.pathLabels == nil && row.chains.first == row.chains.last
                    if index == 0 || !same {
                        let labels = row.pathLabels ?? row.servers
                        Text(verbatim: same ? labels.joined(separator: " · ") : labels[index])
                            .font(.caption.monospaced()).foregroundStyle(.secondary)
                        if chain.isEmpty { Text("dns.aliasNone").foregroundStyle(.secondary) }
                        ForEach(chain, id: \.self) { name in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "arrow.turn.down.right").foregroundStyle(.secondary)
                                Text(verbatim: name).font(.callout.monospaced()).textSelection(.enabled)
                                Spacer(minLength: 4)
                                let state = row.state(of: name, draft: dns.draft)
                                Text(state.title).fixedSize().foregroundStyle(state.color)
                            }
                        }
                    }
                }
            }
            if !usable && !checks.failures.contains(row.host) {
                Text("dns.aliasStale").foregroundStyle(.secondary)
            }
            HStack {
                Text(row.date, format: .dateTime.month().day().hour().minute()).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("dns.aliasRetry") { dns.checkAliases([row.host]) }
                    .disabled(!dns.draft.coversSource(row.host) || checks.progress != nil)
                if selectable && dns.draft.coversSource(row.host) {
                    Button("dns.aliasChoose") { review = row }
                        .disabled(!usable || checks.progress != nil)
                }
            }
        }.font(.callout)
    }
}

@available(macOS 14, *)
private extension DNSAliasCheck.State {
    var title: String {
        switch self {
        case .covered: return String(localized: "dns.aliasCovered")
        case .missing: return String(localized: "dns.aliasMissing")
        case .disabled: return String(localized: "dns.aliasDisabled")
        case .shared: return String(localized: "dns.aliasShared")
        case .blocked: return String(localized: "dns.aliasBlocked")
        }
    }
    var color: Color {
        switch self {
        case .covered: return RouterTheme.success
        case .missing, .disabled, .blocked: return RouterTheme.warning
        case .shared: return RouterTheme.accent
        }
    }
}

@available(macOS 14, *)
private struct DNSAliasReview: View {
    @EnvironmentObject private var dns: DNSRouting
    @Environment(\.dismiss) private var dismiss
    let record: DNSAliasCheck
    let draft: DNSDraft
    @State private var selected: Set<String>
    @State private var error: String?

    init(record: DNSAliasCheck, draft: DNSDraft) {
        self.record = record
        self.draft = draft
        _selected = State(initialValue: Set(record.missing(in: draft).prefix(1)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("dns.aliasReview").font(.title2.bold())
            Text(verbatim: record.host).font(.body.monospaced()).textSelection(.enabled)
            Text("dns.aliasNote").fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(record.aliases, id: \.self) { name in
                        let state = record.state(of: name, draft: draft)
                        Toggle(isOn: Binding(get: { selected.contains(name) }, set: { checked in
                            if checked { selected.insert(name) } else { selected.remove(name) }
                        })) {
                            Text(verbatim: name).font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                            Text(state.title).font(.caption).foregroundStyle(state.color)
                        }.disabled(state != .missing && state != .shared)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 230)
            if let error { Text(error).foregroundStyle(RouterTheme.danger) }
            HStack {
                Spacer()
                Button("route.edit.button.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("dns.aliasStage") {
                    do {
                        guard draft == dns.draft else { throw DNSIssue.changed }
                        try dns.supplement(record, selected: selected)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.disabled(selected.isEmpty || dns.busy).buttonStyle(.borderedProminent)
            }
        }.padding(20).frame(width: 445)
    }
}
