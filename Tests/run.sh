#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
cp ../ClaudeCodexBar.swift "$temp/main.swift"
swiftc -module-cache-path "$temp/ModuleCache" -swift-version 5 -D USAGE_TESTS "$temp/main.swift" UsageTests.swift -o "$temp/UsageTests"
"$temp/UsageTests"
