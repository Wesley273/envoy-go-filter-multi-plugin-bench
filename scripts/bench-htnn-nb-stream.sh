#!/usr/bin/env bash
# Streaming benchmark for the HTNN NonBlockingPhases experiment.
# Usage: ./scripts/bench-htnn-nb-stream.sh <label> <config.yaml> [concurrency] [duration_sec]
set -u

LABEL="${1:?label required}"
CFG="${2:?config required}"
CONC="${3:-1000}"
DUR="${4:-40}"

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
if command -v cygpath >/dev/null 2>&1; then ROOT_WIN="$(cygpath -m "$ROOT")"; else ROOT_WIN="$ROOT"; fi

ENVOY_IMG="docker.m.daocloud.io/envoyproxy/envoy:contrib-v1.32.0"
GO_IMG="docker.m.daocloud.io/library/golang:1.22-bullseye"
NETWORK="envoy-bench"
OUT="$ROOT/results-stream-nb"
mkdir -p "$OUT"

dx() { MSYS_NO_PATHCONV=1 docker "$@"; }

dx rm -f envoy-stream >/dev/null 2>&1 || true
dx run -d --name envoy-stream --network "$NETWORK" --cpus=2 --memory=4g \
  -v "$ROOT_WIN:/etc/envoy" -e GODEBUG=cgocheck=0 \
  "$ENVOY_IMG" envoy --concurrency 2 -c "/etc/envoy/$CFG" >/dev/null 2>&1
# Let Docker's embedded DNS register the new container name before resolving it.
sleep 6

alive=$(dx inspect -f '{{.State.Running}}' envoy-stream 2>/dev/null || echo false)
if [ "$alive" != "true" ]; then
  echo "NOT_RUNNING $LABEL"
  dx logs envoy-stream 2>&1 | grep -iE 'panic|fatal|segv' | tail -5 || true
  echo "NOT_RUNNING $LABEL" > "$OUT/${LABEL}.status"
  dx rm -f envoy-stream >/dev/null 2>&1 || true
  exit 2
fi

CPU_FILE="$OUT/${LABEL}_cpu.txt"
: > "$CPU_FILE"
( while :; do
    docker stats envoy-stream --no-stream --format '{{.CPUPerc}}' 2>/dev/null >> "$CPU_FILE"
    sleep 1
  done ) &
SP=$!

dx run --rm --network "$NETWORK" -v "$ROOT_WIN/stream:/app" -w /app "$GO_IMG" \
  ./stream_client -url "http://envoy-stream:10000/stream" \
  -c "$CONC" -t "${DUR}s" -out /app/_result.json >/dev/null 2>&1

kill $SP 2>/dev/null || true
wait $SP 2>/dev/null || true

cp "$ROOT/stream/_result.json" "$OUT/${LABEL}.json" 2>/dev/null || echo '{}' > "$OUT/${LABEL}.json"
rm -f "$ROOT/stream/_result.json"

CPU=$(python3 -c "
import statistics
v=[float(x.strip().rstrip('%')) for x in open('${ROOT_WIN}/results-stream-nb/${LABEL}_cpu.txt') if x.strip().endswith('%')]
print('avg=%.1f%% max=%.1f%%' % (statistics.mean(v) if v else 0, max(v) if v else 0))
")
python3 -c "
import json,sys
label,cpu=sys.argv[1],sys.argv[2]
d=json.load(open('${ROOT_WIN}/results-stream-nb/'+label+'.json'))
print('%s  cpu=%s  done=%s err=%s ttfb_avg=%.1fms ttfb_p50=%.1fms inter_token=%.1fms' % (
  label, cpu, d.get('completed'), d.get('errors'), d.get('ttfb_avg_ms',0), d.get('ttfb_p50_ms',0), d.get('inter_token_avg_ms',0)))
" "$LABEL" "$CPU"
echo "OK $LABEL" > "$OUT/${LABEL}.status"
dx rm -f envoy-stream >/dev/null 2>&1 || true
