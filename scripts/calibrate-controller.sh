#!/usr/bin/env bash
set -euo pipefail

THREAD_ID="${1:-}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${APP_PATH:-}" && -x "$SCRIPT_DIR/../MacOS/CodexUsageBar" ]]; then
  APP_PATH="$(cd "$SCRIPT_DIR/../.." && pwd)"
else
  APP_PATH="${APP_PATH:-$HOME/Applications/CodexUsageBar.app}"
fi
APP_EXECUTABLE="$APP_PATH/Contents/MacOS/CodexUsageBar"
STATE_DB="${CODEX_STATE_DB:-$HOME/.codex/state_5.sqlite}"
PREFERENCE_DOMAIN="local.codex.usagebar"

if [[ ! "$THREAD_ID" =~ ^[0-9a-fA-F-]{36}$ ]]; then
  echo "usage: $0 <dedicated-calibration-thread-uuid>" >&2
  exit 2
fi
for executable in "$APP_EXECUTABLE" /usr/bin/sqlite3 /usr/bin/open; do
  if [[ ! -x "$executable" ]]; then
    echo "required executable unavailable: $executable" >&2
    exit 1
  fi
done
if [[ ! -f "$STATE_DB" ]]; then
  echo "Codex state database unavailable: $STATE_DB" >&2
  exit 1
fi

restart_safely() {
  defaults write "$PREFERENCE_DOMAIN" governor.managedModeEnabled -bool false
  if [[ -d "$APP_PATH" ]]; then
    open "$APP_PATH" >/dev/null 2>&1 || true
  fi
}

LOCK_DIR="${TMPDIR:-/tmp}/local.codex.usagebar-controller-calibration.lock"
RESTART_REQUIRED=0
LOCK_RELEASE_ALLOWED=0
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  echo "another calibration is running, or a stale calibration lock requires inspection: $LOCK_DIR" >&2
  exit 1
fi
cleanup() {
  if (( RESTART_REQUIRED == 1 )); then
    restart_safely
  fi
  if (( LOCK_RELEASE_ALLOWED == 1 )); then
    rmdir "$LOCK_DIR" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

defaults write "$PREFERENCE_DOMAIN" governor.managedModeEnabled -bool false
defaults delete "$PREFERENCE_DOMAIN" governor.controllerCalibrationVersion >/dev/null 2>&1 || true
defaults delete "$PREFERENCE_DOMAIN" governor.controllerCalibrationAccountFingerprint >/dev/null 2>&1 || true
"$APP_EXECUTABLE" --controller-stop-usagebar-instances >/dev/null
RESTART_REQUIRED=1
LOCK_RELEASE_ALLOWED=1

DESKTOP_TOKEN="$("$APP_EXECUTABLE" --controller-desktop-token)"
DESKTOP_SESSION="$("$APP_EXECUTABLE" --controller-desktop-session-token)"
CONTROLLER_TOKEN="$("$APP_EXECUTABLE" --controller-calibration-token)"
ACCOUNT_FINGERPRINT="$("$APP_EXECUTABLE" --controller-account-fingerprint)"
if [[ -z "$DESKTOP_TOKEN" || -z "$DESKTOP_SESSION" || -z "$CONTROLLER_TOKEN" || -z "$ACCOUNT_FINGERPRINT" ]]; then
  echo "unable to lock the uniquely running ChatGPT/Codex Desktop identity" >&2
  exit 1
fi

assert_desktop_session() {
  local current_token current_session current_controller_token
  current_token="$("$APP_EXECUTABLE" --controller-desktop-token)"
  current_session="$("$APP_EXECUTABLE" --controller-desktop-session-token)"
  current_controller_token="$("$APP_EXECUTABLE" --controller-calibration-token)"
  if [[ "$current_token" != "$DESKTOP_TOKEN" \
      || "$current_session" != "$DESKTOP_SESSION" \
      || "$current_controller_token" != "$CONTROLLER_TOKEN" ]]; then
    echo "ChatGPT/Codex Desktop changed during calibration" >&2
    exit 1
  fi
}

assert_account_identity() {
  local current_account_fingerprint
  current_account_fingerprint="$("$APP_EXECUTABLE" --controller-account-fingerprint)"
  if [[ "$current_account_fingerprint" != "$ACCOUNT_FINGERPRINT" ]]; then
    echo "ChatGPT/Codex account changed during calibration" >&2
    exit 1
  fi
}

read_probe() {
  local probe_output
  probe_output="$(CODEX_STATE_DB="$STATE_DB" "$APP_EXECUTABLE" --controller-calibration-probe --thread "$THREAD_ID")"
  IFS='|' read -r PROBE_MARKER PROBE_LIFECYCLE PROBE_COMPLETE_COUNT PROBE_SETTINGS_COUNT \
    PROBE_MODEL PROBE_EFFORT PROBE_TIER PROBE_LAST_ORDINAL <<<"$probe_output"
  if [[ "$PROBE_MARKER" != "CALIBRATION_PROBE" \
      || ! "$PROBE_COMPLETE_COUNT" =~ ^[0-9]+$ \
      || ! "$PROBE_SETTINGS_COUNT" =~ ^[0-9]+$ \
      || ! "$PROBE_LAST_ORDINAL" =~ ^[0-9]+$ ]]; then
    echo "invalid calibration probe response" >&2
    exit 1
  fi
}

read_phase_probe() {
  local baseline="$1"
  local probe_output
  probe_output="$(CODEX_STATE_DB="$STATE_DB" "$APP_EXECUTABLE" \
    --controller-calibration-probe --thread "$THREAD_ID" --after-ordinal "$baseline")"
  IFS='|' read -r PHASE_MARKER PHASE_STATUS PHASE_LAST_ORDINAL PHASE_STARTED_TURN \
    PHASE_TERMINAL_TURN PHASE_MODEL PHASE_EFFORT PHASE_TIER <<<"$probe_output"
  if [[ "$PHASE_MARKER" != "CALIBRATION_PHASE" \
      || ! "$PHASE_LAST_ORDINAL" =~ ^[0-9]+$ \
      || ( "$PHASE_STATUS" != "pending" && "$PHASE_STATUS" != "verified" && "$PHASE_STATUS" != "invalid" ) ]]; then
    echo "invalid phase-bound calibration probe response" >&2
    exit 1
  fi
}

assert_desktop_session
assert_account_identity
read_probe
if [[ "$PROBE_LIFECYCLE" != "task_complete" && "$PROBE_LIFECYCLE" != "turn_aborted" ]]; then
  echo "calibration task is not terminal before calibration" >&2
  exit 1
fi
CALIBRATION_BASELINE_ORDINAL="$PROBE_LAST_ORDINAL"

run_phase() {
  local phase="$1"
  local expected_effort="$2"
  local expected_tier="$3"
  local deadline actual

  assert_desktop_session
  assert_account_identity
  read_probe
  if [[ "$PROBE_LAST_ORDINAL" != "$CALIBRATION_BASELINE_ORDINAL" ]]; then
    echo "calibration rollout changed between phases: $phase" >&2
    exit 1
  fi
  if [[ "$PROBE_LIFECYCLE" != "task_complete" && "$PROBE_LIFECYCLE" != "turn_aborted" ]]; then
    echo "calibration task is not terminal before phase $phase" >&2
    exit 1
  fi

  # Invoke each phase exactly once. A nonzero or timed-out result is never
  # retried automatically because the queue outcome may be unknown.
  "$APP_EXECUTABLE" --controller-calibrate --thread "$THREAD_ID" --phase "$phase" \
    --expected-desktop-session "$DESKTOP_SESSION" \
    --expected-controller-token "$CONTROLLER_TOKEN" \
    --expected-account-fingerprint "$ACCOUNT_FINGERPRINT"

  deadline=$((SECONDS + 300))
  while (( SECONDS < deadline )); do
    assert_desktop_session
    read_phase_probe "$CALIBRATION_BASELINE_ORDINAL"
    if [[ "$PHASE_STATUS" == "invalid" ]]; then
      echo "calibration phase evidence is ambiguous or conflicting: $phase" >&2
      exit 1
    fi
    if [[ "$PHASE_STATUS" == "verified" ]]; then
      break
    fi
    sleep 1
  done
  if [[ "$PHASE_STATUS" != "verified" ]]; then
    echo "calibration phase did not complete safely: $phase" >&2
    exit 1
  fi

  actual="turn=$PHASE_STARTED_TURN model=$PHASE_MODEL effort=$PHASE_EFFORT tier=$PHASE_TIER"
  if [[ "$PHASE_STARTED_TURN" == "none" \
      || "$PHASE_STARTED_TURN" != "$PHASE_TERMINAL_TURN" \
      || "$PHASE_MODEL" != "gpt-5.6-sol" \
      || "$PHASE_EFFORT" != "$expected_effort" \
      || "$PHASE_TIER" != "$expected_tier" ]]; then
    echo "calibration settings mismatch for phase $phase: $actual" >&2
    exit 1
  fi
  assert_desktop_session
  assert_account_identity
  CALIBRATION_BASELINE_ORDINAL="$PHASE_LAST_ORDINAL"
  echo "CALIBRATION_PHASE_VERIFIED $phase $actual"
}

run_phase standard medium default
run_phase fast high priority
run_phase standard medium default

assert_desktop_session
assert_account_identity
read_probe
if [[ "$PROBE_LAST_ORDINAL" != "$CALIBRATION_BASELINE_ORDINAL" \
    || "$PROBE_LIFECYCLE" != "task_complete" ]]; then
  echo "calibration evidence changed before final commit" >&2
  exit 1
fi
defaults write "$PREFERENCE_DOMAIN" governor.controllerCalibrationVersion -string "$CONTROLLER_TOKEN"
defaults write "$PREFERENCE_DOMAIN" governor.controllerCalibrationAccountFingerprint -string "$ACCOUNT_FINGERPRINT"
echo "CONTROLLER_CALIBRATED identity=$DESKTOP_TOKEN controller=verified thread=$THREAD_ID"
