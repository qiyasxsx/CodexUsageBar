#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/quota-policy.XXXXXX")"
trap 'rm -rf "$TEMP_DIR"' EXIT

swiftc -module-cache-path "$TEMP_DIR/module-cache" "$ROOT_DIR/CodexUsageBar/QuotaPolicy.swift" "$ROOT_DIR/Tests/QuotaPolicyTests.swift" -o "$TEMP_DIR/quota-policy-tests"
"$TEMP_DIR/quota-policy-tests"
