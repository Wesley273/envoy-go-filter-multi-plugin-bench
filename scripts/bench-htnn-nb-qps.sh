#!/usr/bin/env bash
# Short-connection QPS benchmark for the HTNN NonBlockingPhases experiment.
# Usage: ./scripts/bench-htnn-nb-qps.sh <label> <config.yaml> [duration] [connections]
set -u

LABEL="${1:?label required}"
CFG="${2:?config required}"
DUR="${3:-15s}"
CONN="${4:-50}"

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
if command -v cygpath >/dev/null 2>&1; then ROOT_WIN="$(cygpath -m "$ROOT")"; else ROOT_WIN="$ROOT"; fi

ENVOY_IMG="docker.m.daocloud.io/envoyproxy/envoy:contrib-v1.32.0"
FORTIO_IMG="docker.m.daocloud.io/fortio/fortio:latest"
NETWORK="envoy-bench"
OUT="$ROOT/results-htnn-nb"
mkdir -p "$OUT"

dx() { MSYS_NO_PATHCONV=1 docker "$@"; }

dx rm -f envoy-nb >/dev/null 2>&1 || true
dx run -d --name envoy-nb --network "$NETWORK" --cpus=2 --memory=4g \
  -v "$ROOT_WIN:/etc/envoy" -e GODEBUG=cgocheck=0 \
  "$ENVOY_IMG" envoy --concurrency 2 -c "/etc/envoy/$CFG" >/dev/null 2>&1
# Let Docker's embedded DNS register the new container name before resolving it.
sleep 2

ready=0
for i in $(seq 1 40); do
  alive=$(dx inspect -f '{{.State.Running}}' envoy-nb 2>/dev/null || echo false)
  if [ "$alive" != "true" ]; then break; fi
  if dx run --rm --network "$NETWORK" "$FORTIO_IMG" \
      load -curl "http://envoy-nb:10000/" >/dev/null 2>&1; then
    ready=1; break
  fi
  sleep 1
done

if [ "$ready" -ne 1 ]; then
  echo "NOT_READY $LABEL"
  dx logs envoy-nb 2>&1 | grep -iE 'panic|fatal|segv|assert' | tail -5 || true
  echo "NOT_READY $LABEL" > "$OUT/${LABEL}.status"
  dx rm -f envoy-nb >/dev/null 2>&1 || true
  exit 2
fi

dx run --rm --network "$NETWORK" "$FORTIO_IMG" \
  load -qps 0 -c "$CONN" -t 3s "http://envoy-nb:10000/" >/dev/null 2>&1 || true

dx run --rm --network "$NETWORK" -v "$ROOT_WIN/results-htnn-nb:/data" "$FORTIO_IMG" \
  load -a -data-dir /data -c "$CONN" -qps 0 -t "$DUR" \
  -labels "$LABEL" "http://envoy-nb:10000/" > "$OUT/${LABEL}.txt" 2>&1

echo "OK $LABEL $(grep 'All done' "$OUT/${LABEL}.txt" | tail -1)"
echo "OK $LABEL" > "$OUT/${LABEL}.status"
dx rm -f envoy-nb >/dev/null 2>&1 || true
