#!/usr/bin/env bash
# Start the streaming upstream (one token / 30ms, 1000 tokens) on envoy-bench network.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
BENCH_DIR="$(cd "$HERE/.." && pwd)"
GO_IMG="docker.m.daocloud.io/library/golang:1.22-bullseye"

docker rm -f stream-up >/dev/null 2>&1 || true
docker run -d --name stream-up --network envoy-bench --cpus=2 \
  -v "$BENCH_DIR/stream:/app" -w /app "$GO_IMG" \
  ./stream_upstream -port 8080 -interval 30ms -tokens 1000 >/dev/null 2>&1
sleep 2
echo "stream-up running: $(docker inspect -f '{{.State.Running}}' stream-up 2>/dev/null)"
