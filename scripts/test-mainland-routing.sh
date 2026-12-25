#!/usr/bin/env bash
# macOS 14+. All writes go to temporary files and an in-memory route table.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "/tmp/static-router-mainland.XXXXXX")"
trap 'rm -rf "$work"' EXIT
compile_and_run() {
    local suite="$1"
    shift
    xcrun swiftc -O -swift-version 5 Shared/RouterCommand.swift "$@" -o "$work/$suite"
    "$work/$suite"
}
bash scripts/test-route-batch.sh
compile_and_run snapshot StaticRouter/Services/{SystemRouteReader,MainlandGateway}.swift scripts/test-route-snapshot.swift
compile_and_run library StaticRouter/Persistence/Store/StoreLocation.swift StaticRouter/Services/MainlandIPLibrary.swift scripts/test-mainland-library.swift
compile_and_run plan StaticRouter/Services/{SystemRouteReader,MainlandPlan}.swift scripts/test-mainland-plan.swift
cp Resources/MainlandIPv4.txt "$work/"
cp -R Resources/Locale/{en,zh-Hans}.lproj "$work/"
compile_and_run flow -target "$(uname -m)-apple-macos14.0" StaticRouter/Model/{RouteGroup,RouteRule}.swift \
    StaticRouter/Services/{MainlandPlan,MainlandIPLibrary,MainlandRouting}.swift scripts/mainland/{Fixture,ControllerTests}.swift
