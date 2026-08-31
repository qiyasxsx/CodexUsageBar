#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_PATH="$("$ROOT_DIR/scripts/build.sh")"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"
DEST_PATH="$INSTALL_DIR/CodexUsageBar.app"

mkdir -p "$INSTALL_DIR"
BACKUP_DIR="$(mktemp -d "$INSTALL_DIR/.CodexUsageBar-install.XXXXXX")"
BACKUP_PATH="$BACKUP_DIR/CodexUsageBar.app"
STAGED_PATH="$BACKUP_DIR/CodexUsageBar.new.app"
HAD_PREVIOUS=0
DEST_REPLACED=0
LOCK_ACQUIRED=0
INSTALL_LOCK_DIR="${TMPDIR:-/tmp}/local.codex.usagebar-controller-calibration.lock"

cleanup() {
  rm -rf "$BACKUP_DIR"
  if [[ "$LOCK_ACQUIRED" == "1" ]]; then
    rmdir "$INSTALL_LOCK_DIR" >/dev/null 2>&1 || true
  fi
}

restore_previous() {
  trap - ERR INT TERM
  if [[ "$DEST_REPLACED" == "1" && -x "$DEST_PATH/Contents/MacOS/CodexUsageBar" ]]; then
    "$DEST_PATH/Contents/MacOS/CodexUsageBar" --controller-stop-usagebar-instances >/dev/null 2>&1 || true
  fi
  if [[ "$DEST_REPLACED" == "1" && -d "$DEST_PATH" ]]; then
    mv "$DEST_PATH" "$BACKUP_DIR/CodexUsageBar.failed.app"
  fi
  if [[ "$HAD_PREVIOUS" == "1" && -d "$BACKUP_PATH" ]]; then
    mv "$BACKUP_PATH" "$DEST_PATH"
  fi
  if [[ -d "$DEST_PATH" ]]; then
    open "$DEST_PATH" >/dev/null 2>&1 || true
  fi
  cleanup
}

handle_error() {
  local exit_code="${1:-1}"
  restore_previous
  exit "$exit_code"
}

handle_signal() {
  local exit_code="$1"
  restore_previous
  exit "$exit_code"
}

trap 'handle_error $?' ERR
trap 'handle_signal 130' INT
trap 'handle_signal 143' TERM

codesign --force --deep --sign - "$APP_PATH" >/dev/null
cp -R "$APP_PATH" "$STAGED_PATH"
STAGED_EXECUTABLE="$STAGED_PATH/Contents/MacOS/CodexUsageBar"

if ! mkdir "$INSTALL_LOCK_DIR" 2>/dev/null; then
  echo "controller calibration or another install is active: $INSTALL_LOCK_DIR" >&2
  cleanup
  exit 1
fi
LOCK_ACQUIRED=1
defaults write local.codex.usagebar governor.managedModeEnabled -bool false
defaults delete local.codex.usagebar governor.controllerCalibrationVersion >/dev/null 2>&1 || true
defaults delete local.codex.usagebar governor.controllerCalibrationAccountFingerprint >/dev/null 2>&1 || true
"$STAGED_EXECUTABLE" --controller-stop-usagebar-instances >/dev/null

if [[ -d "$DEST_PATH" ]]; then
  HAD_PREVIOUS=1
  mv "$DEST_PATH" "$BACKUP_PATH"
fi
DEST_REPLACED=1
mv "$STAGED_PATH" "$DEST_PATH"
open "$DEST_PATH"

running_count=0
for _ in 1 2 3 4 5 6 7 8 9 10; do
  running_count="$("$DEST_PATH/Contents/MacOS/CodexUsageBar" --controller-usagebar-instance-count)"
  if [[ "$running_count" == "1" ]]; then break; fi
  sleep 0.2
done

if [[ "$running_count" != "1" ]]; then
  echo "expected one installed CodexUsageBar instance, found $running_count" >&2
  handle_error 1
fi

trap - ERR INT TERM
cleanup
echo "$DEST_PATH"
