#!/usr/bin/env bash
# Remove benchmark containers and network.
set -euo pipefail

dx() { MSYS_NO_PATHCONV=1 docker "$@"; }

dx rm -f envoy-bench upstream >/dev/null 2>&1 || true
dx network rm envoy-bench >/dev/null 2>&1 || true

echo "cleaned"
