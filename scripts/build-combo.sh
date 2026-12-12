#!/usr/bin/env bash
# Build combo.so: BOTH plugin groups registered in a single .so (control group).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GO_IMAGE="${GO_IMAGE:-docker.m.daocloud.io/library/golang:1.21-bullseye}"
echo "Building combo.so with $GO_IMAGE ..."
MSYS_NO_PATHCONV=1 docker run --rm \
  -v "$ROOT/combo:/src" -w /src \
  -e GOPROXY=https://goproxy.cn,direct -e CGO_ENABLED=1 -e GOFLAGS=-mod=mod \
  "$GO_IMAGE" go build -buildmode=c-shared -o combo.so .
ls -lh "$ROOT/combo/combo.so"
