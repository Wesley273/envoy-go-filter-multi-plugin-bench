#!/usr/bin/env bash
# Build the Go basic-auth filter shared library (10 plugin names).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if command -v cygpath >/dev/null 2>&1; then
  ROOT_WIN="$(cygpath -m "$ROOT")"
else
  ROOT_WIN="$ROOT"
fi

GO_IMAGE="${GO_IMAGE:-docker.m.daocloud.io/library/golang:1.21-bullseye}"
GOPROXY="${GOPROXY:-https://goproxy.cn,direct}"

dx() { MSYS_NO_PATHCONV=1 docker "$@"; }

echo "Building basic-auth/basic-auth.so with $GO_IMAGE ..."
dx run --rm -v "$ROOT_WIN/basic-auth:/src" -w /src \
  -e GOPROXY="$GOPROXY" -e CGO_ENABLED=1 -e GOFLAGS=-mod=mod \
  "$GO_IMAGE" go build -buildmode=c-shared -o basic-auth.so .

echo "Done: $ROOT/basic-auth/basic-auth.so"
