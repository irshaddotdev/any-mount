#!/bin/sh
# Builds the guest agent and packs it with the Linux kernel and tools.
set -e
cd "$(dirname "$0")/.."
root=$PWD
mkdir -p build
cd guest
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags='-s -w' -o "$root/build/agent" ./cmd/agent
go build -o "$root/build/mkguest" ./cmd/mkguest
cd "$root"
build/mkguest -agent build/agent "$@"
