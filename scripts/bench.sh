#!/usr/bin/env bash
# Run the Envoy Go-filter multi-plugin benchmark.
# Usage: ./scripts/bench.sh [n ...]      e.g. ./scripts/bench.sh 0 1 3 5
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

if [ "$#" -eq 0 ]; then
  NS=(0 1 2 3 5)
else
  NS=("$@")
fi

dx() { MSYS_NO_PATHCONV=1 docker "$@"; }

mkdir -p "$ROOT/results"

if ! dx network inspect "$NETWORK" >/dev/null 2>&1; then
  echo "Creating network $NETWORK ..."
  dx network create "$NETWORK" >/dev/null
fi

if ! dx inspect upstream >/dev/null 2>&1; then
  echo "Starting nginx upstream ..."
  dx run -d --name upstream --network "$NETWORK" "$NGINX_IMAGE" >/dev/null
fi

for n in "${NS[@]}"; do
  cfg="$ROOT/envoy-$n.yaml"
  if [ ! -f "$cfg" ]; then
    echo "Missing envoy-$n.yaml, skipping n=$n"
    continue
  fi

  echo "=== n=$n ==="
  dx rm -f envoy-bench >/dev/null 2>&1 || true
  dx run -d --name envoy-bench --network "$NETWORK" \
    -v "$ROOT_WIN:/etc/envoy" -e GODEBUG=cgocheck=0 \
    "$ENVOY_IMAGE" envoy --concurrency 4 -c "/etc/envoy/envoy-$n.yaml" >/dev/null

  ready=0
  for i in $(seq 1 30); do
    if dx run --rm --network "$NETWORK" "$FORTIO_IMAGE" \
        load -curl "http://envoy-bench:10000/" >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 1
  done

  if [ "$ready" -ne 1 ]; then
    echo "Envoy not ready for n=$n; logs:"
    dx logs envoy-bench 2>&1 | tail -30 || true
    continue
  fi

  dx run --rm --network "$NETWORK" "$FORTIO_IMAGE" \
    load -qps 0 -c 50 -t "$WARMUP" "http://envoy-bench:10000/" >/dev/null 2>&1 || true

  dx run --rm --network "$NETWORK" -v "$ROOT_WIN/results:/data" "$FORTIO_IMAGE" \
    load -a -data-dir /data -c "$CONNECTIONS" -qps 0 -t "$DURATION" \
    -labels "n$n" "http://envoy-bench:10000/" > "$ROOT/results/n$n.txt" 2>&1

  grep -E 'All done' "$ROOT/results/n$n.txt" | tail -1 || true
done

dx rm -f envoy-bench >/dev/null 2>&1 || true
echo "Done. Summarize with: python3 scripts/summarize.py"
