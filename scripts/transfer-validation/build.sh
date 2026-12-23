#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
mkdir -p tmp/large-transfer
xcrun swiftc -O -whole-module-optimization -swift-version 6 -target "$(uname -m)-apple-macosx14.0" -DTRANSFER_PROBE -parse-as-library Sources/HappyLauncher/*.swift scripts/transfer-validation/TransferProbe.swift -o tmp/large-transfer/probe -lsqlite3
