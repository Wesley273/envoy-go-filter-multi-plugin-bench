#!/usr/bin/env bash
# Build the custom HTNN benchmark shared library (fm + 10 noop plugins + native pt).
#
# The HTNN source is cloned to ../htnn (relative to workspace). This script
# copies htnn-so/main.go into the HTNN tree and builds with the Envoy 1.32 SDK
# using golang:1.22-bullseye, then copies the resulting .so back here.
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
BENCH_DIR="$(cd "$HERE/.." && pwd)"
WORKSPACE="$(cd "$BENCH_DIR/.." && pwd)"
HTNN_DIR="$WORKSPACE/htnn"
GO_IMG="docker.m.daocloud.io/library/golang:1.22-bullseye"

if [ ! -d "$HTNN_DIR/api" ]; then
  echo "HTNN source not found at $HTNN_DIR"
  echo "Clone it first: git clone --depth 1 https://github.com/mosn/htnn.git $HTNN_DIR"
  exit 1
fi

mkdir -p "$HTNN_DIR/bench-so"
cp "$BENCH_DIR/htnn-so/main.go" "$HTNN_DIR/bench-so/main.go"
cp "$BENCH_DIR/htnn-so/go.mod" "$HTNN_DIR/bench-so/go.mod"

docker run --rm -v "$HTNN_DIR:/htnn" -w /htnn/bench-so \
  -e GOPROXY=https://goproxy.cn,direct -e CGO_ENABLED=1 \
  -e GOFLAGS=-mod=mod -e GOWORK=off "$GO_IMG" \
  go build -tags=so -buildmode=c-shared -o htnn-bench.so .

cp "$HTNN_DIR/bench-so/htnn-bench.so" "$BENCH_DIR/htnn-bench.so"
ls -lh "$BENCH_DIR/htnn-bench.so"
echo "built $BENCH_DIR/htnn-bench.so"
