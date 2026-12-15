#!/bin/bash
# Runs the GuardCore scenario tests.
set -euo pipefail
cd "$(dirname "$0")"
source toolchain-fix/flags.sh
mkdir -p build
swiftc -swift-version 5 -target arm64-apple-macos14.0 ${SWIFT_FIX_FLAGS[@]+"${SWIFT_FIX_FLAGS[@]}"} \
  -o build/guardcore-tests Sources/DeskGuard/GuardCore.swift Tests/main.swift
./build/guardcore-tests
