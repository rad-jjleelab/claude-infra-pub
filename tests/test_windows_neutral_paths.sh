#!/usr/bin/env bash
# The /handoff family derives two paths from the cwd: the session-dir key under
# ~/.claude/projects (cwd with / _ . mapped to '-') and the tasks dir under the
# system tmp. Both were macOS-only, so MATTA (Windows 11, Git Bash) ran patched
# copies. The neutral form (2026-11-06, requested by the feature-mlsiemens seat):
#   * key: munge `cygpath -w "$PWD"` when cygpath exists, also mapping ':' and '\'
#     (D:\PROJ_01234 -> D--PROJ-01234, verified on MATTA);
#   * tmp: `cygpath -u "$TEMP"` in Git Bash, else /private/tmp.
# Load-bearing: on macOS the result is IDENTICAL to the old munge. This test runs
# the snippets AS WRITTEN in the docs (extracted, not restated), under BSD and GNU
# sed, against the old expression on real cwd values.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FILES=(commands/handoff.md commands/handoff-from-transcript.md docs/transcript-extraction.md)
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want '$2', got '$3')"; fail=1; fi; }
old_munge() { echo "$1" | /usr/bin/sed 's#[/_.]#-#g'; }

# ── 1. No macOS-only form survives; every site carries the neutral form ──────────
for f in "${FILES[@]}"; do
  _check "$f: no old munge" 0 "$(grep -c "sed 's#\[/_.\]#-#g'" "$ROOT/$f")"
  _check "$f: no hardcoded tmp in TASKS lines" 0 \
    "$(grep -E '^(TASKS=|\[ -z "\$TASKS" \])' "$ROOT/$f" | grep -c '/private/tmp/claude')"
done
_count() { grep -c -F "$2" "$ROOT/$1"; }
M="sed 's#[:\\\\/_.]#-#g'"
_check "handoff.md munge sites"                 2 "$(_count commands/handoff.md "$M")"
_check "handoff-from-transcript.md munge sites" 1 "$(_count commands/handoff-from-transcript.md "$M")"
_check "transcript-extraction.md munge sites"   2 "$(_count docs/transcript-extraction.md "$M")"
_check "handoff.md tmp sites"                   2 "$(_count commands/handoff.md '"$_tmp"/claude-*/')"
_check "transcript-extraction.md tmp sites"     2 "$(_count docs/transcript-extraction.md '"$_tmp"/claude-*/')"

# ── 2. Extract the snippets exactly as shipped ──────────────────────────────────
CWD_LINES="$(cat "${FILES[@]/#/$ROOT/}" | grep -E '^_cwd=' | sort -u)"
KEY_LINES="$(cat "${FILES[@]/#/$ROOT/}" | grep -F "$M" | sort -u)"
TMP_LINES="$(cat "${FILES[@]/#/$ROOT/}" | grep -E '^_tmp=' | sort -u)"
_check "one distinct _cwd= line" 1 "$(printf '%s\n' "$CWD_LINES" | grep -c .)"
_check "one distinct _tmp= line" 1 "$(printf '%s\n' "$TMP_LINES" | grep -c .)"
# Presence: the key lines really were found (2 shapes: D=… and P=…).
_check "two key-line shapes (D= and P=)" 2 "$(printf '%s\n' "$KEY_LINES" | sed 's/=.*//' | sort -u | grep -c .)"

# Evaluate the shipped key snippet for a cwd; echo the key (D's basename, or P).
# $1 = cwd, $2 = PATH to use (selects sed flavour and cygpath presence).
key_for() {
  local line out
  while IFS= read -r line; do
    # bash re-derives PWD from the real cwd at startup, so set it inside the script.
    out="$(env -i HOME="$HOME" PATH="$2" bash -c "PWD=\"\$1\"
$CWD_LINES
$line
printf '%s\n' \"\${D:-\$P}\"" _ "$1")"
    printf '%s\n' "${out##*/}"
  done <<< "$KEY_LINES" | sort -u
}

FAKE="$(mktemp -d)"; trap 'rm -rf "$FAKE"' EXIT
[ -n "$FAKE" ] && [ -d "$FAKE" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty FAKE reach `cd`/`rm -rf`
mkdir -p "$FAKE/bsd" "$FAKE/gnu" "$FAKE/win"
ln -s /usr/bin/sed "$FAKE/bsd/sed"
GSED="$(command -v gsed || true)"
[ -n "$GSED" ] && ln -s "$GSED" "$FAKE/gnu/sed"
# Fake Git Bash cygpath: -w maps the fixture cwd to its Windows form, -u maps $TEMP.
cat > "$FAKE/win/cygpath" <<'EOS'
#!/bin/sh
case "$1" in
  -w) echo 'D:\PROJ_01234' ;;
  -u) echo '/c/Users/u/AppData/Local/Temp' ;;
esac
EOS
chmod +x "$FAKE/win/cygpath"
ln -s "${GSED:-/usr/bin/sed}" "$FAKE/win/sed"

# ── 3. macOS: identical to the old munge on real cwd values ─────────────────────
CWDS=("$ROOT" "$(dirname "$ROOT")/claude-infra" "$HOME/PycharmProjects/dynesty/idif2026"
      "$HOME/PycharmProjects/dynesty/idif2026-chore-fanout-resolved-remote"
      "$HOME/PycharmProjects/analytic_signal_sst" "/a/b_c/d.e/f g")
for c in "${CWDS[@]}"; do
  want="$(old_munge "$c")"
  _check "BSD sed, no cygpath: $c" "$want" "$(key_for "$c" "$FAKE/bsd:/usr/bin:/bin")"
  if [ -n "$GSED" ]; then
    _check "GNU sed, no cygpath: $c" "$want" "$(key_for "$c" "$FAKE/gnu:/usr/bin:/bin")"
  else
    echo "  skip GNU sed (gsed not installed)"
  fi
done
# Presence: at least one real key exists on this machine, so the equality is about
# keys Claude Code actually made, not only synthetic paths.
real=0
for c in "${CWDS[@]}"; do [ -d "$HOME/.claude/projects/$(old_munge "$c")" ] && real=$((real + 1)); done
if [ "$real" -gt 0 ]; then echo "  ok   $real cwd fixture(s) match an existing session dir"
else echo "  skip no fixture matches an existing ~/.claude/projects key on this machine"; fi

# ── 4. Git Bash: the Windows cwd maps to MATTA's verified key ────────────────────
_check "Git Bash key for D:\\PROJ_01234" "D--PROJ-01234" "$(key_for /d/PROJ_01234 "$FAKE/win:/usr/bin:/bin")"

# ── 5. tmp prefix ───────────────────────────────────────────────────────────────
tmp_for() { env -i PATH="$1" ${2:+TEMP="$2"} bash -c "$TMP_LINES
printf '%s' \"\$_tmp\""; }
_check "macOS tmp prefix"                 /private/tmp "$(tmp_for "$FAKE/bsd:/usr/bin:/bin" "")"
_check "TEMP set but no cygpath"          /private/tmp "$(tmp_for "$FAKE/bsd:/usr/bin:/bin" '/x')"
_check "Git Bash tmp prefix"  /c/Users/u/AppData/Local/Temp \
  "$(tmp_for "$FAKE/win:/usr/bin:/bin" 'C:\Users\u\AppData\Local\Temp')"
exit $fail
