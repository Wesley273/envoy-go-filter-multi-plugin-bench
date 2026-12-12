#!/usr/bin/env bash
# Benchmark multi-.so scenarios (split across library_ids vs merged into one .so), 2c4g constrained.
# Prerequisites: build-plugin.sh, build-basic-auth.sh, build-combo.sh
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if command -v cygpath >/dev/null 2>&1; then
  ROOT_WIN="$(cygpath -m "$ROOT")"
else
  ROOT_WIN="$ROOT"
fi

ENVOY_IMAGE="${ENVOY_IMAGE:-docker.m.daocloud.io/envoyproxy/envoy-contrib:v1.26.1}"
FORTIO_IMAGE="${FORTIO_IMAGE:-docker.m.daocloud.io/fortio/fortio:latest}"
NGINX_IMAGE="${NGINX_IMAGE:-docker.m.daocloud.io/library/nginx:alpine}"
NETWORK="${NETWORK:-envoy-bench}"
DURATION="${DURATION:-20s}"
CONNECTIONS="${CONNECTIONS:-100}"
WARMUP="${WARMUP:-3s}"
AUTH="Authorization: Basic Zm9vbmFtZTp2YWxpZHBhc3N3b3Jk"

dx() { MSYS_NO_PATHCONV=1 docker "$@"; }
OUT="$ROOT/results-multi-so"
mkdir -p "$OUT"

if ! dx network inspect "$NETWORK" >/dev/null 2>&1; then dx network create "$NETWORK" >/dev/null; fi
if ! dx inspect upstream >/dev/null 2>&1; then dx run -d --name upstream --network "$NETWORK" "$NGINX_IMAGE" >/dev/null; fi

run_one() {
  label="$1"; cfg="$2"
  echo "=== $label ($cfg) ==="
  dx rm -f envoy-ms >/dev/null 2>&1 || true
  dx run -d --name envoy-ms --network "$NETWORK" --cpus=2 --memory=4g \
    -v "$ROOT_WIN:/etc/envoy" -e GODEBUG=cgocheck=0 \
    "$ENVOY_IMAGE" envoy --concurrency 2 -c "/etc/envoy/$cfg" >/dev/null
  for i in $(seq 1 30); do
    dx run --rm --network "$NETWORK" "$FORTIO_IMAGE" load -curl -H "$AUTH" http://envoy-ms:10000/ >/dev/null 2>&1 && break
    sleep 1
  done
  dx run --rm --network "$NETWORK" "$FORTIO_IMAGE" load -qps 0 -c 50 -t "$WARMUP" -H "$AUTH" http://envoy-ms:10000/ >/dev/null 2>&1 || true
  dx run --rm --network "$NETWORK" -v "$ROOT_WIN/results-multi-so:/data" "$FORTIO_IMAGE" \
    load -a -data-dir /data -c "$CONNECTIONS" -qps 0 -t "$DURATION" -H "$AUTH" \
    -labels "$label" http://envoy-ms:10000/ > "$OUT/$label.txt" 2>&1
  grep -E 'All done' "$OUT/$label.txt" | tail -1 || true
}

items=(
  "bare:envoy-0.yaml"
  "merged10:multi-so-merged.yaml"
  "split10:multi-so-split.yaml"
  "splitmin:multi-so-split-min.yaml"
  "mergedlarge:multi-so-merged-large.yaml"
  "splitlarge:multi-so-split-large.yaml"
)
for item in "${items[@]}"; do run_one "${item%%:*}" "${item##*:}"; done

dx rm -f envoy-ms >/dev/null 2>&1 || true
echo "Done. Run: python3 scripts/summarize-multi-so.py"
