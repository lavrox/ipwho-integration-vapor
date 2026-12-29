#!/usr/bin/env bash
# Builds the example package, which depends on this one as an application would,
# and starts it. No calls to the API: every request here comes from 127.0.0.1,
# which is never looked up.
set -euo pipefail
cd "$(dirname "$0")/.."

# Its own folder inside .build, so CI caches it too and it and the tests don't
# rebuild over each other.
swift build --package-path example --scratch-path .build/example
binary="$(swift build --package-path example --scratch-path .build/example --show-bin-path)/Example"

log=$(mktemp)
IPWHO_API_KEY=not-a-real-key "$binary" serve --hostname 127.0.0.1 --port 38123 >"$log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true; cat "$log"; rm -f "$log"' EXIT

curl -sf --retry 30 --retry-connrefused --retry-delay 1 http://127.0.0.1:38123/ | grep 'error=no_public_ip' >/dev/null
curl -sf http://127.0.0.1:38123/shop | grep 'Shop open' >/dev/null
test "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:38123/anz)" = 403
echo "package check passed"
