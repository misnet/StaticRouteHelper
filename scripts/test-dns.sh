#!/usr/bin/env bash
# Run on macOS 14+. Network replies, kernel routes, XPC and user settings
# are simulated. The file writer uses a dedicated temporary directory.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "/tmp/static-router-dns.XXXXXX")"
trap 'rm -rf "$work"' EXIT
run_suite() {
    local name="$1"
    shift
    xcrun swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos14.0" \
        Shared/{RouterCommand,DNSResolver}.swift "$@" "scripts/test-dns-$name.swift" -o "$work/$name"
    "$work/$name"
}
run_suite writer RouteHelper/DNSResolverWriter.swift
run_suite interfaces StaticRouter/Services/DNSInterfaces.swift
run_suite diagnostics StaticRouter/Services/DNSDiagnostics.swift
run_suite routing StaticRouter/Services/{DNSInterfaces,DNSDiagnostics,DNSAliases,DNSAliasChecks,DNSRouting}.swift \
    scripts/test-dns-aliases.swift
