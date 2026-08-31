#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/codexusagebar-core-tests.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

swiftc \
  -target arm64-apple-macos13.0 \
  -module-cache-path "$TMP_DIR/ModuleCache" \
  -framework AppKit \
  -framework ApplicationServices \
  -framework Combine \
  "$ROOT_DIR/CodexUsageBar/AccountIdentity.swift" \
  "$ROOT_DIR/CodexUsageBar/AppLogger.swift" \
  "$ROOT_DIR/CodexUsageBar/CodexAppServerClient.swift" \
  "$ROOT_DIR/CodexUsageBar/CodexDesktopIdentity.swift" \
  "$ROOT_DIR/CodexUsageBar/CodexExecutableIdentity.swift" \
  "$ROOT_DIR/CodexUsageBar/ControllerCalibrationIdentity.swift" \
  "$ROOT_DIR/CodexUsageBar/CodexQueueClient.swift" \
  "$ROOT_DIR/CodexUsageBar/ControllerCalibrationCLI.swift" \
  "$ROOT_DIR/CodexUsageBar/CodexUsageProvider.swift" \
  "$ROOT_DIR/CodexUsageBar/CodexThreadProvider.swift" \
  "$ROOT_DIR/CodexUsageBar/GovernedTurnEvidence.swift" \
  "$ROOT_DIR/CodexUsageBar/GovernorPersistence.swift" \
  "$ROOT_DIR/CodexUsageBar/GovernorPreferences.swift" \
  "$ROOT_DIR/CodexUsageBar/MenuLabels.swift" \
  "$ROOT_DIR/CodexUsageBar/QuotaPolicy.swift" \
  "$ROOT_DIR/CodexUsageBar/ProjectIdentity.swift" \
  "$ROOT_DIR/CodexUsageBar/RolloutActivityProvider.swift" \
  "$ROOT_DIR/CodexUsageBar/ThreadSettingsController.swift" \
  "$ROOT_DIR/CodexUsageBar/UsageProvider.swift" \
  "$ROOT_DIR/CodexUsageBar/UsageSnapshot.swift" \
  "$ROOT_DIR/CodexUsageBar/UsageStore.swift" \
  "$ROOT_DIR/Tests/CoreTests.swift" \
  -o "$TMP_DIR/CoreTests"

"$TMP_DIR/CoreTests" "$@"
