//
//  DNSRoutingView.swift
//  StaticRouteHelper · misnet 2.4.2
//

import SwiftUI
import UniformTypeIdentifiers

@available(macOS 14, *)
struct DNSRoutingView: View {
    @EnvironmentObject private var dns: DNSRouting
    @EnvironmentObject private var router: RouterService
    @EnvironmentObject private var mainland: MainlandRouting
    @State private var editor: Editor?
    @State private var filter = ""
    @State private var deleting: DNSRule?
    @State private var owners: DNSRule?

    private struct Editor: Identifiable {
        let id = UUID()
        var old: String?
        var batch = false
        var suggested = ""
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("dns.title").font(.title2.bold())
                    Spacer()
                    if dns.busy { ProgressView().controlSize(.small) }
                    Circle().fill(dns.active ? RouterTheme.success : Color.secondary).frame(width: 8, height: 8)
                    Text(dns.current.map {
                        $0.domains.isEmpty ? String(localized: "mainland.off") :
                            String(format: String(localized: "dns.count"), $0.domains.count)
                    } ?? String(localized: "dns.unknown")).font(.callout)
                    Button { Task { await dns.refresh() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }.help(Text("dns.refresh")).accessibilityLabel(Text("dns.refresh"))
                }
                Text("dns.summary").foregroundStyle(.secondary)
                if dns.active, let current = dns.current {
                    LabeledContent(String(localized: "dns.current"), value:
                        ([dns.appliedInterface].compactMap { $0 } + current.servers).joined(separator: " · "))
                        .font(.callout).textSelection(.enabled)
                    DisclosureGroup(String(localized: "dns.liveRules")) {
                        Text(verbatim: current.domains.joined(separator: "\n"))
                            .font(.callout.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.callout)
                }
                serverSection
                ruleSection
                DNSAliasView(checks: dns.aliases)
                actions
                if let error = dns.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(RouterTheme.danger)
                        .textSelection(.enabled)
                } else if let message = dns.message {
                    Text(message).foregroundStyle(.secondary)
                }
                diagnosticSection
            }
            .disabled(dns.busy)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 640, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .task {
            dns.start(router: router)
            await dns.refresh()
        }
        .sheet(item: $editor) { value in
            DNSRuleEditor(old: value.old, batch: value.batch, suggested: value.suggested).environmentObject(dns)
        }
        .sheet(item: $owners) { rule in
            VStack(alignment: .leading, spacing: 12) {
                Text("dns.aliasOwners").font(.title2.bold())
                Text(verbatim: rule.name).font(.body.monospaced()).textSelection(.enabled)
                ScrollView {
                    Text(verbatim: (rule.sources ?? []).joined(separator: "\n"))
                        .font(.body.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 175)
                Text("dns.aliasOwnerHelp").font(.callout)
                HStack { Spacer(); Button("common.ok") { owners = nil }.keyboardShortcut(.defaultAction) }
            }.padding(20).frame(width: 410)
        }
        .sheet(item: $deleting) { rule in
            deletionReview(rule)
        }
        .sheet(isPresented: Binding(get: { dns.preview != nil }, set: { if !$0 { dns.preview = nil } })) {
            if let plan = dns.preview { confirmation(plan) }
        }
    }

    private var serverSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                Picker(String(localized: "dns.servers"), selection: $dns.draft.follow) {
                    Text("mainland.automatic").tag(true)
                    Text("mainland.manual").tag(false)
                }.labelsHidden().pickerStyle(.segmented)
                if dns.draft.follow {
                    Picker(String(localized: "mainland.interface"), selection: $dns.draft.interface) {
                        Text("mainland.choose").tag("")
                        if !dns.draft.interface.isEmpty && !dns.choices.contains(where: { $0.interface == dns.draft.interface }) {
                            Text(verbatim: "\(dns.draft.interface) · \(String(localized: "mainland.disconnected"))").tag(dns.draft.interface)
                        }
                        ForEach(dns.choices) { option in
                            Text(verbatim: ([option.interface] + option.servers).joined(separator: " · ")).tag(option.interface)
                        }
                    }
                    Text("dns.follow").font(.callout).foregroundStyle(.secondary)
                } else {
                    TextField("dns.primary", text: $dns.draft.primary)
                    TextField("dns.backup", text: $dns.draft.backup)
                }
            }.padding(7).textFieldStyle(.roundedBorder)
        } label: { Label("dns.servers", systemImage: "server.rack") }
    }

    private var ruleSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("dns.add") { editor = Editor() }
                    Button("dns.import") { editor = Editor(batch: true) }
                    Spacer()
                    Text(verbatim: "\(dns.draft.domains.count) / \(dns.draft.rules.count)").monospacedDigit()
                        .help(Text("dns.selected"))
                }
                if dns.draft.rules.count > 6 || !filter.isEmpty {
                    TextField("dns.filter", text: $filter).textFieldStyle(.roundedBorder)
                }
                if !dns.draft.rules.isEmpty {
                    let rows = dns.draft.rules.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { rule in
                                Divider()
                                ruleRow(rule)
                            }
                            if rows.isEmpty { Text("dns.noMatches").foregroundStyle(.secondary) }
                        }
                    }.frame(height: min(180, CGFloat(max(1, rows.count)) * 36))
                }
                Text("dns.scope").font(.callout).foregroundStyle(.secondary)
            }.padding(7)
        } label: { Label("dns.rules", systemImage: "list.bullet") }
    }

    private func ruleRow(_ rule: DNSRule) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: rule.name).font(.body.monospaced()).lineLimit(1)
                .truncationMode(.middle).help(rule.name).textSelection(.enabled)
            Spacer(minLength: 0)
            Button { dns.query = rule.name } label: {
                Image(systemName: "magnifyingglass")
            }.help(Text("dns.selectTest")).accessibilityLabel(Text("dns.selectTest"))
            if rule.sources != nil {
                Button { owners = rule } label: { Image(systemName: "link") }
                    .help(Text("dns.aliasOwners")).accessibilityLabel(Text("dns.aliasOwners"))
            } else {
                Button { editor = Editor(old: rule.name) } label: {
                    Image(systemName: "pencil")
                }.help(Text("dns.edit")).accessibilityLabel(Text("dns.edit"))
            }
            Button(role: .destructive) { deleting = rule } label: { Image(systemName: "trash") }
                .help(Text("dns.delete")).accessibilityLabel(Text("dns.delete"))
            Toggle(rule.name, isOn: Binding(get: { dns.draft.isEnabled(rule) }, set: { enabled in
                if let i = dns.draft.rules.firstIndex(where: { $0.name == rule.name }) {
                    dns.draft.rules[i].enabled = enabled
                }
            })).labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(rule.sources.map { !$0.contains(where: dns.draft.coversSource) } ?? false)
        }.buttonStyle(.borderless).frame(height: 35)
    }

    private func deletionReview(_ rule: DNSRule) -> some View {
        var next = dns.draft
        next.rules.removeAll { $0.name == rule.name }
        let removed = next.pruneAliases()
        return VStack(alignment: .leading, spacing: 12) {
            Text("dns.delete").font(.title2.bold())
            Text(verbatim: rule.name).font(.body.monospaced()).textSelection(.enabled)
            if !removed.isEmpty {
                Text("dns.aliasOrphans")
                ScrollView {
                    Text(verbatim: removed.joined(separator: "\n")).font(.callout.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                }.frame(maxHeight: 150)
            }
            if let sources = rule.sources {
                Text("dns.aliasOwners")
                ScrollView {
                    Text(verbatim: sources.joined(separator: "\n")).font(.callout.monospaced()).textSelection(.enabled)
                }.frame(maxHeight: 125)
            }
            Text("dns.aliasOwnerHelp").font(.callout)
            HStack {
                Spacer()
                Button("route.edit.button.cancel") { deleting = nil }.keyboardShortcut(.cancelAction)
                Button("dns.delete", role: .destructive) {
                    dns.draft = next
                    deleting = nil
                }.disabled(dns.busy || !dns.draft.rules.contains(rule))
            }
        }.padding(20).frame(width: 410)
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if dns.hasChanges { Text("dns.draft").foregroundStyle(.secondary).font(.callout) }
            HStack {
                Spacer()
                if dns.active {
                    Button("mainland.disable") { Task { await dns.prepare(disable: true) } }
                }
                if !dns.draft.domains.isEmpty && dns.hasChanges {
                    Button(dns.active ? String(localized: "mainland.sync") : String(localized: "mainland.preview")) {
                        Task { await dns.prepare() }
                    }.buttonStyle(.borderedProminent)
                }
            }.disabled(!router.canChangeRoutes)
        }
    }

    private var diagnosticSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    TextField("dns.query", text: $dns.query).font(.body.monospaced()).textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await dns.diagnose() } }
                    Button(dns.active && !dns.hasChanges ? String(localized: "dns.check") : String(localized: "dns.compare")) {
                        Task { await dns.diagnose() }
                    }.disabled(dns.query.isEmpty)
                }
                Text("dns.testNote").font(.callout).foregroundStyle(.secondary)
                if let test = dns.test {
                    DNSReportView(test: test, current: dns.current, gateway: mainland.journal?.gateway, library: mainland.library)
                        .textSelection(.enabled)
                    if test.report.direct.contains(where: { !$0.aliases.isEmpty }), !dns.draft.coversSource(test.host) {
                        if let existing = dns.draft.rules.first(where: { $0.name == test.host }) {
                            Text(existing.sources == nil ? String(localized: "dns.aliasEnableSource") :
                                String(localized: "dns.aliasUseSource")).font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("dns.aliasNeedSource").font(.callout).foregroundStyle(.secondary)
                            Button("dns.aliasAddSource") { editor = Editor(suggested: test.host) }
                        }
                    }
                }
            }.padding(7)
        } label: { Label("dns.test", systemImage: "magnifyingglass") }
    }

    private func confirmation(_ plan: DNSRouting.Plan) -> some View {
        let removing = plan.desired.domains.isEmpty
        let added = plan.desired.domains.filter { !plan.previous.domains.contains($0) }
        let removed = plan.previous.domains.filter { !plan.desired.domains.contains($0) }
        let retained = plan.desired.domains.filter { plan.previous.domains.contains($0) }
        return VStack(alignment: .leading, spacing: 12) {
            Text("dns.review").font(.title2.bold())
            if !plan.previous.servers.isEmpty {
                LabeledContent(String(localized: "dns.current"), value: plan.previous.servers.joined(separator: ", "))
            }
            if let name = plan.follow { LabeledContent(String(localized: "mainland.automatic"), value: name) }
            ForEach(plan.desired.servers, id: \.self) { address in
                LabeledContent(address, value: DNSReportView.path(plan.paths[address])).font(.body.monospaced())
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 9) {
                    reviewList("dns.added", added)
                    reviewList("dns.kept", retained)
                    reviewList("dns.removed", removed)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 175).textSelection(.enabled)
            Text(removing ? String(localized: "dns.removeNote") : String(localized: "dns.reviewNote"))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if !removing {
                Text("dns.overlap").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("route.edit.button.cancel") { dns.preview = nil }.keyboardShortcut(.cancelAction)
                Button(removing ? String(localized: "mainland.disable") : String(localized: "mainland.apply")) {
                    Task { await dns.apply(plan) }
                }.buttonStyle(.borderedProminent).disabled(dns.busy)
            }
        }.padding(20).frame(width: 430)
    }

    @ViewBuilder private func reviewList(_ key: LocalizedStringKey, _ names: [String]) -> some View {
        if !names.isEmpty {
            Text(key).fontWeight(.semibold)
            Text(verbatim: names.joined(separator: "\n")).font(.callout.monospaced())
        }
    }
}

@available(macOS 14, *)
private struct DNSRuleEditor: View {
    @EnvironmentObject var dns: DNSRouting
    @Environment(\.dismiss) private var dismiss
    let old: String?
    let batch: Bool
    let suggested: String
    @State private var text = ""
    @State private var error: String?
    @State private var picking = false
    @State private var detectAliases = true

    private var orphans: [String] {
        guard let old else { return [] }
        var next = dns.draft
        guard (try? next.insert(text, replacing: old)) != nil else { return [] }
        return next.pruneAliases()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(batch ? String(localized: "dns.import") : old == nil ? String(localized: "dns.add") : String(localized: "dns.edit"))
                .font(.title2.bold())
            if batch {
                Text("dns.importNote")
                TextEditor(text: $text).font(.body.monospaced()).frame(height: 160)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(RouterTheme.subtleBorder))
                Button("dns.pick") { picking = true }
            } else {
                TextField("dns.query", text: $text).font(.body.monospaced()).textFieldStyle(.roundedBorder)
            }
            Text("dns.scope").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("dns.aliasOnSave", isOn: $detectAliases)
            Text("dns.aliasOnSaveNote").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !orphans.isEmpty {
                Text("dns.aliasOrphans").foregroundStyle(RouterTheme.warning)
                ScrollView {
                    Text(verbatim: orphans.joined(separator: "\n")).font(.callout.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 100)
            }
            if let error { Text(error).foregroundStyle(RouterTheme.danger).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("route.edit.button.cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("route.edit.button.save") {
                    do {
                        var next = dns.draft
                        try next.insert(text, replacing: old)
                        _ = next.pruneAliases()
                        let existing = Set(dns.draft.rules.map(\.name))
                        let added = next.rules.filter { $0.sources == nil && (!existing.contains($0.name) || $0.name == old) }
                        let names = added.map(\.name)
                        dns.draft = next
                        if let name = names.first { dns.query = name }
                        if detectAliases { dns.checkAliases(names) }
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction).disabled(dns.busy)
            }
        }
        .padding(20).frame(width: 410)
        .onAppear { text = old ?? suggested }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.plainText]) { result in
            do {
                let url = try result.get()
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let data = try file.read(upToCount: 131073) ?? Data()
                guard data.count <= 131072 else { throw DNSIssue.limit }
                guard let decoded = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
                text = String(decoded.drop(while: { $0 == "\u{feff}" }))
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }
}

@available(macOS 14, *)
private struct DNSReportView: View {
    let test: DNSRouting.Test
    let current: DNSResolverConfiguration?
    let gateway: String?
    let library: MainlandIPLibrary?

    static func path(_ hop: DNSDiagnostics.Hop?) -> String {
        guard let hop else { return String(localized: "dns.noRoute") }
        return [hop.gateway, hop.interface].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        let report = test.report
        let covered = current?.domains.contains(where: { DNSRule.matches(test.host, suffix: $0) }) == true
        VStack(alignment: .leading, spacing: 9) {
            Divider()
            HStack {
                Text(current == nil ? String(localized: "dns.unknown") :
                    covered ? String(localized: "dns.covered") : String(localized: "dns.uncovered"))
                Spacer()
                Text(test.date, style: .time).foregroundStyle(.secondary)
            }
            if let gateway, !report.system.ipv4.isEmpty {
                let count = report.system.ipv4.filter { report.routes[$0]?.gateway == gateway }.count
                let matches = count == report.system.ipv4.count && report.system.errorMessage == nil
                Label(String(format: String(localized: "dns.hits"), count, report.system.ipv4.count, gateway),
                      systemImage: matches ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(matches ? RouterTheme.success : RouterTheme.warning)
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) {
                    rows(String(localized: "dns.system"), report.system, compact: true)
                        .frame(minWidth: 228, maxWidth: .infinity, alignment: .leading)
                    Divider()
                    directResults(compact: true)
                        .frame(minWidth: 228, maxWidth: .infinity, alignment: .leading)
                }
                VStack(alignment: .leading, spacing: 8) {
                    rows(String(localized: "dns.system"), report.system)
                    Divider()
                    directResults(compact: false)
                }
            }
            Text("dns.caveat").font(.caption).foregroundStyle(.secondary)
        }.font(.callout)
    }

    private func directResults(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("dns.direct").fontWeight(.semibold)
            ForEach(Array(test.servers.enumerated()), id: \.offset) { i, server in
                if test.report.direct.indices.contains(i) {
                    if i > 0 { Divider() }
                    rows("\(server) → \(Self.path(test.report.routes[server]))", test.report.direct[i], compact: compact)
                    if !test.report.direct[i].aliases.isEmpty {
                        DisclosureGroup(String(localized: "dns.aliasTitle")) {
                            let paths = test.report.direct[i].aliasPaths
                            ForEach(paths.indices, id: \.self) { index in
                                let prefix = paths.count == 1 ? "" : (index == 0 ? "A · " : "AAAA · ")
                                Text(verbatim: prefix + ([test.host] + paths[index]).joined(separator: "\n→ "))
                                    .font(.caption.monospaced()).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
            }
        }
    }

    private func rows(_ title: String, _ answer: DNSDiagnostics.Answer, compact: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fontWeight(.semibold)
            if let issue = answer.errorMessage {
                Text(String(format: String(localized: "dns.lookupError"), issue)).foregroundStyle(RouterTheme.warning)
            }
            ForEach(answer.ipv4, id: \.self) { ip in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(verbatim: ip).font(.callout.monospaced())
                        if let library {
                            Text(library.matchingCIDR(ip) ?? "—").font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        if !compact { Text(Self.path(test.report.routes[ip])).font(.callout.monospaced()) }
                    }
                    if compact {
                        Text("→ " + Self.path(test.report.routes[ip])).font(.callout.monospaced())
                    }
                }
            }
            if !answer.ipv6.isEmpty {
                DisclosureGroup(String(localized: "dns.ipv6")) {
                    Text(verbatim: answer.ipv6.joined(separator: "\n")).font(.caption.monospaced())
                }
            }
        }
    }
}
