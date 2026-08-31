#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/codexusagebar-rollout-tests.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

swiftc \
  -target arm64-apple-macos13.0 \
  -module-cache-path "$TMP_DIR/ModuleCache" \
  "$ROOT_DIR/CodexUsageBar/ProjectIdentity.swift" \
  "$ROOT_DIR/CodexUsageBar/RolloutActivityProvider.swift" \
  "$ROOT_DIR/Tests/RolloutActivityTests.swift" \
  -o "$TMP_DIR/RolloutActivityTests"

"$TMP_DIR/RolloutActivityTests" "$@"
