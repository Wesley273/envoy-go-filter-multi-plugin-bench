#!/usr/bin/env bash
# Streaming benchmark runner: measures TTFB + token pacing + Envoy CPU.
#
# Usage:
#   ./scripts/bench-stream.sh <label> <config.yaml> <concurrency> [duration_sec] [auth]
#
# Examples:
#   ./scripts/bench-stream.sh pt10 stream-pt-10.yaml 1000 40
#   ./scripts/bench-stream.sh split5 stream-split-5.yaml 1000 40 "fooname:validpassword"
#
# Prerequisites:
#   - stream-up container running (see scripts/start-stream-up.sh)
#   - ./stream/stream_client Linux binary built (see stream/README)
set -u

LABEL="${1:?label required}"
CFG="${2:?config required}"
CONC="${3:-100}"
DUR="${4:-40}"
AUTH="${5:-}"

HERE="$(cd "$(dirname "$0")" && pwd)"
BENCH_DIR="$(cd "$HERE/.." && pwd)"
OUT="$BENCH_DIR/results-stream"
mkdir -p "$OUT"

ENVOY_IMG="docker.m.daocloud.io/envoyproxy/envoy-contrib:v1.26.1"
GO_IMG="docker.m.daocloud.io/library/golang:1.22-bullseye"

docker rm -f envoy-stream >/dev/null 2>&1 || true
docker run -d --name envoy-stream --network envoy-bench --cpus=2 --memory=4g \
  -v "$BENCH_DIR:/etc/envoy" -e GODEBUG=cgocheck=0 \
  "$ENVOY_IMG" envoy --concurrency 2 -c "/etc/envoy/$CFG" >/dev/null 2>&1
sleep 6

alive=$(docker inspect -f '{{.State.Running}}' envoy-stream 2>/dev/null)
if [ "$alive" != "true" ]; then
  echo "NOT RUNNING: $LABEL"
  docker logs envoy-stream 2>&1 | grep -iE 'panic|fatal' | tail -5
  docker rm -f envoy-stream >/dev/null 2>&1 || true
  exit 2
fi

# CPU sampler (1 Hz)
CPU_FILE="$OUT/${LABEL}_cpu.txt"
: > "$CPU_FILE"
( while :; do
    docker stats envoy-stream --no-stream --format '{{.CPUPerc}}' 2>/dev/null >> "$CPU_FILE"
    sleep 1
  done ) &
SP=$!

AUTHARG=()
if [ -n "$AUTH" ]; then AUTHARG=(-auth "$AUTH"); fi

docker run --rm --network envoy-bench -v "$BENCH_DIR/stream:/app" -w /app "$GO_IMG" \
  ./stream_client -url "http://envoy-stream:10000/stream" \
  -c "$CONC" -t "${DUR}s" "${AUTHARG[@]}" -out /app/_result.json >/dev/null 2>&1

kill $SP 2>/dev/null || true
wait $SP 2>/dev/null || true

cp "$BENCH_DIR/stream/_result.json" "$OUT/${LABEL}.json" 2>/dev/null || echo '{}' > "$OUT/${LABEL}.json"
rm -f "$BENCH_DIR/stream/_result.json"

CPU=$(python3 -c "
import statistics
v=[float(x.strip().rstrip('%')) for x in open('$CPU_FILE') if x.strip().endswith('%')]
print('avg=%.1f%% max=%.1f%%' % (statistics.mean(v) if v else 0, max(v) if v else 0))
")
python3 -c "
import json
d=json.load(open('$OUT/${LABEL}.json'))
print('$LABEL  cpu=$CPU  done=%s err=%s ttfb_avg=%.1fms ttfb_p50=%.1fms inter_token=%.1fms' % (
  d.get('completed'), d.get('errors'), d.get('ttfb_avg_ms',0), d.get('ttfb_p50_ms',0), d.get('inter_token_avg_ms',0)))
"
docker rm -f envoy-stream >/dev/null 2>&1 || true
