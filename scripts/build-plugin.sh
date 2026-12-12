#!/usr/bin/env bash
# Build the Go passthrough filter shared library for Envoy 1.26.1.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if command -v cygpath >/dev/null 2>&1; then
  ROOT_WIN="$(cygpath -m "$ROOT")"   # Git Bash: C:/Users/... form for Docker -v
else
  ROOT_WIN="$ROOT"
fi

GO_IMAGE="${GO_IMAGE:-docker.m.daocloud.io/library/golang:1.21-bullseye}"
GOPROXY="${GOPROXY:-https://goproxy.cn,direct}"

dx() { MSYS_NO_PATHCONV=1 docker "$@"; }

echo "Building filter.so with $GO_IMAGE ..."
# Use glibc <= 2.31 (bullseye) to match Envoy 1.26.1 (Ubuntu 20.04).
# bookworm-built .so fails with: GLIBC_2.34 not found
dx run --rm -v "$ROOT_WIN:/src" -w /src \
  -e GOPROXY="$GOPROXY" -e CGO_ENABLED=1 -e GOFLAGS=-mod=mod \
  "$GO_IMAGE" go build -buildmode=c-shared -o filter.so .

echo "Done: $ROOT/filter.so"
