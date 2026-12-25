#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d "${TMPDIR:-/tmp}/static-router-batch.XXXXXX")"
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 5 Shared/RouterCommand.swift RouteHelper/PFRouteWriter.swift \
  StaticRouter/Services/SystemRouteReader.swift scripts/test-route-batch.swift -o "$work/tests"
"$work/tests"
