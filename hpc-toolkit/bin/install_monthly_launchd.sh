#!/bin/bash
################################################################################
# hpc/install_monthly_launchd.sh — Install (or uninstall) the monthly
# trigger launchd agent.
#
# Label is com.<PROJECT_NAME>.ci_monthly and the dotfolder is ${DOTFOLDER},
# both read from hpc/project.conf — nothing project-specific is hardcoded.
#
# Schedules hpc/ci_monthly_trigger.sh to fire on the 1st of each month at
# 03:00 local time via StartCalendarInterval. Default behaviour is
# always-fire (monthly favors cohort regenerations whose validity may
# depend on data-side changes, not only code commits). Operator may opt
# into SHA-throttling by editing the plist's ProgramArguments to add
# `--throttle`.
#
# Usage:
#   bash hpc/install_monthly_launchd.sh            # install + start
#   bash hpc/install_monthly_launchd.sh --uninstall # stop + remove
#   bash hpc/install_monthly_launchd.sh --status    # show current state
#
# What it does on install:
#   1. Writes the plist to ~/Library/LaunchAgents/<LABEL>.plist.
#   2. `launchctl bootstrap gui/$UID <plist>` to register.
#   3. Reports where the trigger logs land.
#
# What it does on uninstall:
#   1. `launchctl bootout gui/$UID/<LABEL>` to deregister + stop.
#   2. Removes the plist file.
#   3. Leaves the log + state files in place (operator may inspect / remove).
#
# Trigger discipline:
#   - StartCalendarInterval Day=1 Hour=3 Minute=0 fires on the 1st of
#     each month at 03:00 local. macOS launchd does NOT wake the Mac
#     for StartCalendarInterval on its own; if the Mac is asleep when
#     the 1st @ 03:00 fires, the catch-up runs at next wake.
#   - RunAtLoad is NOT set: monthly should be calendar-driven, not
#     session-driven. (Contrast with the fanout agent, which uses
#     RunAtLoad=true because every-10-minute mirroring benefits from
#     a session-start kick-off.)
#   - The pairing with `pmset wake` is left as an operator choice; out
#     of the box this agent does NOT wake the Mac.
#
# Spec: SPEC_continuous_integration.md (monthly cadence).
################################################################################

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Per-project identity from hpc/project.conf (PROJECT_NAME → launchd label,
# DOTFOLDER → logs + state). Portable fallbacks apply when the conf is absent.
if [ -f "${REPO_ROOT}/hpc/project.conf" ]; then
  # shellcheck source=project.conf
  . "${REPO_ROOT}/hpc/project.conf"
fi
PROJECT_NAME="${PROJECT_NAME:-$(basename "$REPO_ROOT")}"
DOTFOLDER="${DOTFOLDER:-${HOME}/.${PROJECT_NAME}}"

LABEL="com.${PROJECT_NAME}.ci_monthly"
PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
SCRIPT_PATH="${REPO_ROOT}/hpc/ci_monthly_trigger.sh"
LOG_DIR="${DOTFOLDER}/logs"
FIRE_DAY=1
FIRE_HOUR=3
FIRE_MINUTE=0

MODE="install"
for arg in "$@"; do
  case "$arg" in
    --uninstall) MODE="uninstall" ;;
    --status)    MODE="status" ;;
    -h|--help)
      sed -n '3,45p' "${BASH_SOURCE[0]}"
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
  <key>StartCalendarInterval</key>
  <dict>
    <key>Day</key>
    <integer>${FIRE_DAY}</integer>
    <key>Hour</key>
    <integer>${FIRE_HOUR}</integer>
    <key>Minute</key>
    <integer>${FIRE_MINUTE}</integer>
  </dict>
  <key>StandardOutPath</key>
  <string>${LOG_DIR}/ci_monthly_trigger-launchd.out</string>
  <key>StandardErrorPath</key>
  <string>${LOG_DIR}/ci_monthly_trigger-launchd.err</string>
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
    printf "  Fires at:  Day %d @ %02d:%02d local time, monthly (calendar-driven)\n" "${FIRE_DAY}" "${FIRE_HOUR}" "${FIRE_MINUTE}"
    echo "  Wakes Mac: NO  (StartCalendarInterval alone does not wake;"
    echo "                  pair with \`pmset schedule\` if always-fire is wanted)"
    echo "  Default:   always-fire (monthly does not throttle on no-commits)"
    echo "             Edit plist ProgramArguments to add --throttle for SHA-throttling"
    echo "  Logs:      ${LOG_DIR}/ci_monthly_trigger.log  (main log; submit decisions)"
    echo "             ${LOG_DIR}/ci_monthly_trigger-launchd.out  (launchd stdout)"
    echo "             ${LOG_DIR}/ci_monthly_trigger-launchd.err  (launchd stderr)"
    echo "  State:     ${DOTFOLDER}/last_monthly_sha"
    echo
    echo "Inspect status:  bash $(basename "${BASH_SOURCE[0]}") --status"
    echo "Tail main log:   tail -f ${LOG_DIR}/ci_monthly_trigger.log"
    echo "Manual fire:     bash hpc/ci_monthly_trigger.sh --now"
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
    echo "  Logs + state left in place (remove manually if not wanted):"
    echo "    ${LOG_DIR}/ci_monthly_trigger*.{log,out,err}"
    echo "    ${DOTFOLDER}/last_monthly_sha"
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
    echo "  logs:   ${LOG_DIR}/ci_monthly_trigger*.{log,out,err}"
    if [[ -f "${DOTFOLDER}/last_monthly_sha" ]]; then
      last_sha="$(tr -d '[:space:]' < "${DOTFOLDER}/last_monthly_sha")"
      echo "  state:  last_monthly_sha = ${last_sha}"
    else
      echo "  state:  last_monthly_sha = (not yet set; trigger has not submitted)"
    fi
    ;;
esac
