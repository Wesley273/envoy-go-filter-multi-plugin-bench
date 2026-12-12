#!/usr/bin/env bash
# Benchmark under 2 CPU / 4 GB constraint: passthrough and basic-auth, up to 10 plugins.
# Usage:
#   ./scripts/bench-2c4g.sh              # all: pt 0 1 2 3 5 10, ba 0 1 2 3 5 10
#   ./scripts/bench-2c4g.sh pt 0 3 10    # passthrough only
#   ./scripts/bench-2c4g.sh ba 1 10      # basic-auth only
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

OUT="$ROOT/results-2c4g"
mkdir -p "$OUT"

if ! dx network inspect "$NETWORK" >/dev/null 2>&1; then
  dx network create "$NETWORK" >/dev/null
fi
if ! dx inspect upstream >/dev/null 2>&1; then
  dx run -d --name upstream --network "$NETWORK" "$NGINX_IMAGE" >/dev/null
fi

run_one() {
  mode="$1"; n="$2"
  if [ "$mode" = "pt" ] || [ "$n" = "0" ]; then
    # n=0 means bare Envoy, shared by both scenarios (no golang filter).
    cfg="/etc/envoy/envoy-0.yaml"
  else
    cfg="/etc/envoy/basic-auth-$n.yaml"
  fi
  label="${mode}_n${n}"

  echo "=== $label ==="
  dx rm -f envoy-bench2 >/dev/null 2>&1 || true
  dx run -d --name envoy-bench2 --network "$NETWORK" \
    --cpus=2 --memory=4g \
    -v "$ROOT_WIN:/etc/envoy" -e GODEBUG=cgocheck=0 \
    "$ENVOY_IMAGE" envoy --concurrency 2 -c "$cfg" >/dev/null

  ready=0
  for i in $(seq 1 30); do
    if dx run --rm --network "$NETWORK" "$FORTIO_IMAGE" \
        load -curl -H "$AUTH" "http://envoy-bench2:10000/" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 1
  done
  if [ "$ready" -ne 1 ]; then
    echo "Envoy not ready for $label"
    dx logs envoy-bench2 2>&1 | tail -30 || true
    return
  fi

  dx run --rm --network "$NETWORK" "$FORTIO_IMAGE" \
    load -qps 0 -c 50 -t "$WARMUP" -H "$AUTH" \
    "http://envoy-bench2:10000/" >/dev/null 2>&1 || true

  dx run --rm --network "$NETWORK" -v "$ROOT_WIN/results-2c4g:/data" "$FORTIO_IMAGE" \
    load -a -data-dir /data -c "$CONNECTIONS" -qps 0 -t "$DURATION" \
    -H "$AUTH" -labels "$label" "http://envoy-bench2:10000/" \
    > "$OUT/$label.txt" 2>&1

  grep -E 'All done' "$OUT/$label.txt" | tail -1 || true
}

MODE="${1:-all}"
if [ "$MODE" = "all" ]; then
  for n in 0 1 2 3 5 10; do run_one pt "$n"; done
  for n in 0 1 2 3 5 10; do run_one ba "$n"; done
elif [ "$MODE" = "pt" ]; then
  shift
  [ "$#" -eq 0 ] && set -- 0 1 2 3 5 10
  for n in "$@"; do run_one pt "$n"; done
elif [ "$MODE" = "ba" ]; then
  shift
  [ "$#" -eq 0 ] && set -- 0 1 2 3 5 10
  for n in "$@"; do run_one ba "$n"; done
else
  echo "Unknown mode: $MODE (use all|pt|ba)" >&2
  exit 1
fi

dx rm -f envoy-bench2 >/dev/null 2>&1 || true
echo "Done. Run: python3 scripts/summarize-2c4g.py"
