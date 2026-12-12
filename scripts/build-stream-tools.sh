#!/usr/bin/env bash
# Build the streaming upstream and client Linux binaries (static, CGO off).
# Needs a Go toolchain on the host (1.21+). Output: stream/stream_upstream, stream/stream_client
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
BENCH_DIR="$(cd "$HERE/.." && pwd)"
cd "$BENCH_DIR/stream"
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o stream_upstream stream_upstream.go
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -o stream_client stream_client.go
echo "built stream_upstream and stream_client"
