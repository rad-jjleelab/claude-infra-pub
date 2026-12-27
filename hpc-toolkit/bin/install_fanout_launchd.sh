#!/bin/bash
################################################################################
# hpc/install_fanout_launchd.sh — Install (or uninstall) the post-merge
# fan-out launchd agent.
#
# Label is com.<PROJECT_NAME>.fanout and the dotfolder is ${DOTFOLDER}, both
# read from hpc/project.conf — nothing project-specific is hardcoded.
#
# Schedules hpc/fanout_main.sh to run every 10 minutes (StartInterval=600)
# AND at session login (RunAtLoad=true). The agent is per-user (lives in
# ~/Library/LaunchAgents/) and uses launchctl bootstrap/bootout to register.
#
# Usage:
#   bash hpc/install_fanout_launchd.sh            # install + start
#   bash hpc/install_fanout_launchd.sh --uninstall # stop + remove
#   bash hpc/install_fanout_launchd.sh --status    # show current state
#
# What it does on install:
#   1. Writes the plist to ~/Library/LaunchAgents/<LABEL>.plist.
#   2. `launchctl bootstrap gui/$UID <plist>` to register + start.
#   3. Reports the next fire time and where logs land.
#
# What it does on uninstall:
#   1. `launchctl bootout gui/$UID/<LABEL>` to deregister + stop.
#   2. Removes the plist file.
#   3. Leaves the log files in place (the operator can inspect / remove).
#
# Trigger discipline:
#   - StartInterval=600 fires every 10 minutes while the system is awake.
#     macOS suspends the timer cleanly during sleep; on wake, the next
#     tick fires.
#   - RunAtLoad=true fires once immediately at login (or right after the
#     bootstrap command), so a missed-during-sleep tick is caught up on.
#   - NOT StartCalendarInterval — that can wake the Mac, which we don't
#     want. StartInterval respects power management.
#
# Spec: SPEC_development_workflow.md §9 (post-merge fan-out automation).
################################################################################

# ── DEPRECATED (operator ruling 2026-12-18): Mac-to-cluster code push. Removal 2027-01-08.
# First action: warn on stderr, then continue as before. Wording: hpc/lib_deprecation.sh.
# shellcheck source=lib_deprecation.sh
if . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib_deprecation.sh" 2>/dev/null; then
  hpc_code_push_deprecation_warn install_fanout_launchd.sh
else
  echo "⚠️  DEPRECATED: hpc/install_fanout_launchd.sh pushes code from the Mac to a cluster (hpc/lib_deprecation.sh missing; see docs/hpc-toolkit-reference.md)." >&2
fi

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Per-project identity from hpc/project.conf (PROJECT_NAME → launchd label,
# DOTFOLDER → logs). Portable fallbacks apply when the conf is absent.
if [ -f "${REPO_ROOT}/hpc/project.conf" ]; then
  # shellcheck source=project.conf
  . "${REPO_ROOT}/hpc/project.conf"
fi
PROJECT_NAME="${PROJECT_NAME:-$(basename "$REPO_ROOT")}"
DOTFOLDER="${DOTFOLDER:-${HOME}/.${PROJECT_NAME}}"

LABEL="com.${PROJECT_NAME}.fanout"
PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
SCRIPT_PATH="${REPO_ROOT}/hpc/fanout_main.sh"
LOG_DIR="${DOTFOLDER}/logs"
INTERVAL_SEC=600   # 10 minutes

MODE="install"
for arg in "$@"; do
  case "$arg" in
    --uninstall) MODE="uninstall" ;;
    --status)    MODE="status" ;;
    -h|--help)
      sed -n '3,30p' "${BASH_SOURCE[0]}"
      exit 0
      ;;
    *)
      echo "ERROR: unknown arg '$arg'" >&2
      exit 1
      ;;
  esac
done

# ── Pre-flight checks ─────────────────────────────────────────────────────────

if [[ "$OSTYPE" != darwin* ]]; then
  echo "ERROR: launchd is macOS-only. On Linux use a systemd timer (not yet packaged here)." >&2
  exit 2
fi

if [[ "$MODE" != "status" ]] && [[ "$MODE" != "uninstall" ]]; then
  if [[ ! -x "$SCRIPT_PATH" ]]; then
    echo "ERROR: $SCRIPT_PATH not executable; chmod +x first." >&2
    exit 3
  fi
fi

# ── Helpers ───────────────────────────────────────────────────────────────────

_is_loaded() {
  launchctl list 2>/dev/null | awk '{print $3}' | grep -qx "$LABEL"
}

_unload() {
  if _is_loaded; then
    launchctl bootout "gui/$UID/${LABEL}" 2>/dev/null || \
      launchctl unload "$PLIST_PATH" 2>/dev/null || true
  fi
}

_write_plist() {
  mkdir -p "$(dirname "$PLIST_PATH")" "$LOG_DIR"
  cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>${SCRIPT_PATH}</string>
    <string>--from-launchd</string>
  </array>
  <key>StartInterval</key>
  <integer>${INTERVAL_SEC}</integer>
  <key>RunAtLoad</key>
  <true/>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/fanout-launchd.out</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/fanout-launchd.err</string>
  <key>WorkingDirectory</key>
  <string>${REPO_ROOT}</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>PATH</key>
    <string>/usr/local/bin:/usr/bin:/bin:/opt/homebrew/bin</string>
  </dict>
</dict>
</plist>
EOF
}

# ── Dispatch ──────────────────────────────────────────────────────────────────

case "$MODE" in
  install)
    echo "Installing ${LABEL}…"
    _unload
    _write_plist
    chmod 0644 "$PLIST_PATH"
    launchctl bootstrap "gui/$UID" "$PLIST_PATH"
    echo
    echo "  Installed: ${PLIST_PATH}"
    echo "  Interval:  every ${INTERVAL_SEC}s (= $((INTERVAL_SEC / 60)) minutes)"
    echo "  Runs at:   session login (RunAtLoad) + every tick while awake"
    echo "  Logs:      ${LOG_DIR}/fanout.log  (main log; one line per event)"
    echo "             ${LOG_DIR}/fanout-launchd.out  (launchd stdout)"
    echo "             ${LOG_DIR}/fanout-launchd.err  (launchd stderr)"
    echo
    echo "Inspect status:  bash $(basename "${BASH_SOURCE[0]}") --status"
    echo "Tail main log:   tail -f ${LOG_DIR}/fanout.log"
    echo "Uninstall:       bash $(basename "${BASH_SOURCE[0]}") --uninstall"
    ;;

  uninstall)
    echo "Uninstalling ${LABEL}…"
    _unload
    if [[ -f "$PLIST_PATH" ]]; then
      rm -f "$PLIST_PATH"
      echo "  Removed plist: ${PLIST_PATH}"
    else
      echo "  No plist present at ${PLIST_PATH}"
    fi
    echo "  Logs left in place: ${LOG_DIR}/ (remove manually if not wanted)"
    ;;

  status)
    if _is_loaded; then
      echo "✓ ${LABEL} is loaded"
      launchctl list "${LABEL}" 2>/dev/null | grep -E '^\s+"(PID|LastExitStatus)"' || true
    else
      echo "✗ ${LABEL} is NOT loaded"
    fi
    if [[ -f "$PLIST_PATH" ]]; then
      echo "  plist:  ${PLIST_PATH}"
    else
      echo "  plist:  (not present)"
    fi
    echo "  logs:   ${LOG_DIR}/fanout*.{log,out,err}"
    ;;
esac
