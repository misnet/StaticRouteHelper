//
//  Modified by misnet for the StaticRouteHelper 2.4.1 fork.
//  AboutView.swift
//  StaticRouteHelper
//

import Foundation
import SwiftUI

struct AboutView: View {
    @State private var showingLicenses = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 104, height: 104)
                VStack(alignment: .leading, spacing: 6) {
                    Text("Static Route Helper")
                        .font(.largeTitle.bold())
                    Text(String(localized: "about.app.subtitle"))
                        .font(.body.weight(.medium))
                    Text(String(format: String(localized: "about.version"), AppVersion.current, AppVersion.build))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(String(localized: "about.changes"))
                    Spacer()
                    Link(String(localized: "about.homepage.button"), destination: ProjectLinks.fork)
                }
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "about.copyright"))
                        Text(String(localized: "about.license"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Link(String(localized: "about.upstream"), destination: ProjectLinks.upstream)
                }
            }
            .padding(16)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(RouterTheme.subtleBorder, lineWidth: 0.6))

            Button(String(localized: "about.notices")) { showingLicenses = true }
                .sheet(isPresented: $showingLicenses) {
                    LicenseNoticesView()
                }
        }
        .padding(20)
    }
}

private struct LicenseNoticesView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var thirdParty = false

    var body: some View {
        VStack(spacing: 14) {
            Picker(String(localized: "about.notices"), selection: $thirdParty) {
                Text(verbatim: "Apache License 2.0").tag(false)
                Text(String(localized: "about.third_party")).tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            ScrollView {
                Text(verbatim: contents)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .id(thirdParty)
            .background(Color(nsColor: .textBackgroundColor))
            HStack {
                Spacer()
                Button(String(localized: "common.ok")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600, height: 460)
    }

    private var contents: String {
        let name = thirdParty ? "ThirdPartyNotices" : "LICENSE"
        guard let url = Bundle.main.url(forResource: name, withExtension: thirdParty ? "txt" : nil),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return String(localized: "about.notices.unavailable")
        }
        return text
    }
}
