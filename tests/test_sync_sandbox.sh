#!/usr/bin/env bash
# Tests for ralph-toolkit/bin/sync-sandbox.sh — the devcontainer stager must copy an ALLOWLIST of
# ~/.claude, never Claude account state.
#
# WHY (operator rulings, 2026-11-03, verbatim): "Secrets such as Claude account information and
# account-related keys must never leave this MacBook." / "3. Fix sync-sandbox.sh, the cause of
# exposure 2." Exposure 2: the stager ran `rsync -a --delete ~/.claude/ .host-configs/.claude/`,
# copying prompt history, transcripts, settings and telemetry into every Ralph project's
# .host-configs/, and a copy reached RIS world-readable. Operator, same day: .host-configs "should
# only be used with Ralph Wiggum sandboxes in this macOS".
#
# Runs against a fake HOME and a fake project; `conda` is a stub. Nothing real is read or copied.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SYNC="${ROOT}/ralph-toolkit/bin/sync-sandbox.sh"
TMP="$(mktemp -d -t sync-sandbox-test.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
TMP="$(cd "$TMP" && pwd -P)"
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
_none()  { if [ -z "$2" ]; then echo "  ok   $1"; else echo "  FAIL $1:"; printf '%s\n' "$2" | sed 's/^/        /' | head -10; fail=1; fi; }

[ -f "$SYNC" ] || { echo "  FAIL $SYNC not found"; exit 1; }
export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1; : > "$GIT_CONFIG_GLOBAL"

# ── fake HOME: toolkit entries are symlinks into a fake claude-infra, as on the real Mac ───────
H="$TMP/home"; C="$H/.claude"; INF="$TMP/claude-infra"
mkdir -p "$C" "$INF"/{agents,commands,docs,hpc-toolkit/bin,workflows}
mkdir -p "$INF/skills/cnda" "$INF/skills/synced/acct-bucket" "$INF/skills/.trash/morning" "$INF/skills/marker/config"
echo "# global rules" > "$INF/CLAUDE.md"
echo "a" > "$INF/agents/a.md"; echo "c" > "$INF/commands/c.md"; echo "d" > "$INF/docs/d.md"
echo "s" > "$INF/skills/cnda/SKILL.md"; echo "synced" > "$INF/skills/synced/acct-bucket/SKILL.md"
echo "trash" > "$INF/skills/.trash/morning/SKILL.md"
echo "ANTHROPIC_API_KEY=" > "$INF/skills/marker/config/llm_services.env"
echo "h" > "$INF/hpc-toolkit/bin/x.sh"; echo "w" > "$INF/workflows/w.js"; echo "sl" > "$INF/statusline-command.sh"
for e in CLAUDE.md agents commands docs skills hpc-toolkit workflows statusline-command.sh; do
    ln -s "$INF/$e" "$C/$e"
done
mkdir -p "$C/prompts" && echo p > "$C/prompts/p.md"
# account state that must never be staged
for d in projects/-Users-x sessions file-history paste-cache shell-snapshots session-env todos \
         telemetry statsig debug backups downloads ide plugins cache daemon handoffs memory; do
    mkdir -p "$C/$d" && echo "secret-ish" > "$C/$d/f"
done
for f in .credentials.json history.jsonl remote-settings.json remote-settings.json.synced-at \
         stats-cache.json daemon.log settings.local.json; do
    echo "secret-ish" > "$C/$f"
done
echo "{}" > "$H/.claude.json"
cat > "$C/settings.json" <<'EOF'
{"model": "opus", "theme": "dark",
 "permissions": {"allow": ["Bash(ls:*)"], "deny": ["Read(~/.ssh/**)"], "defaultMode": "auto",
                 "additionalDirectories": ["/Users/x/private"]},
 "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "python3 ~/.claude/bin/guard.py"}]}]},
 "env": {"SOME_TOKEN": "zzz"}, "statusLine": {"type": "command"},
 "syncClaudeAiPlugins": true, "enabledPlugins": {"x": true}}
EOF

# ── stubs ──────────────────────────────────────────────────────────────────────────────────────
BIN="$TMP/bin"; mkdir -p "$BIN"
printf '#!/bin/sh\nprintf "name: e\\nchannels:\\n  - conda-forge\\ndependencies:\\n  - python=3.12\\nprefix: /x\\n"\n' > "$BIN/conda"
chmod +x "$BIN/conda"

mk_project() {
    local p="$1"; mkdir -p "$p"; git -C "$p" init -q
    git -C "$p" -c user.name=t -c user.email=t@t.test commit -q --allow-empty -m init
}
# Every case runs under macOS's /bin/bash 3.2 — the interpreter the script's own shebang names and
# the devcontainer's `initializeCommand: ./sync-sandbox.sh` uses (fix round 2, D8: a bash-5-only
# construct broke staging while a Homebrew bash first on PATH kept these tests green).
run_sync() {  # run_sync <project> [extra env...] → RC, OUT
    local p="$1"; shift
    OUT=$(cd "$p" && env HOME="$H" PATH="$BIN:$PATH" "$@" /bin/bash "$SYNC" 2>&1); RC=$?
}

echo "── parses and runs under /bin/bash 3.2, and through its shebang ──"
/bin/bash -n "$SYNC" 2>/dev/null;                               _check "/bin/bash -n parses the script" 0 $?
head -1 "$SYNC" | grep -qx '#!/bin/bash';                       _check "shebang is #!/bin/bash" 0 $?
P0="$TMP/proj-shebang"; mk_project "$P0"
OUT=$(cd "$P0" && env HOME="$H" PATH="$BIN:/usr/bin:/bin" "$SYNC" 2>&1); RC=$?
_check "runs through its shebang with PATH=/usr/bin:/bin (no Homebrew bash)" 0 "$RC"
[ -f "$P0/.host-configs/.claude/CLAUDE.md" ];                    _check "shebang run staged CLAUDE.md" 0 $?

echo "── allowlist staging ──"
P="$TMP/proj"; mk_project "$P"
mkdir -p "$P/.host-configs/.claude/projects/old"            # leftovers of the old full sync
echo "old" > "$P/.host-configs/.claude/history.jsonl"; echo old > "$P/.host-configs/.claude/projects/old/t.jsonl"
run_sync "$P"
_check "sync succeeds" 0 "$RC"
S="$P/.host-configs/.claude"
[ -f "$S/CLAUDE.md" ] && [ ! -L "$S/CLAUDE.md" ];             _check "CLAUDE.md staged as a real file" 0 $?
[ -f "$S/commands/c.md" ] && [ -f "$S/agents/a.md" ] && [ -f "$S/docs/d.md" ]; _check "agents/commands/docs staged" 0 $?
[ -f "$S/skills/cnda/SKILL.md" ];                               _check "owned skills staged" 0 $?
[ -f "$S/hpc-toolkit/bin/x.sh" ] && [ -f "$S/prompts/p.md" ];   _check "hpc-toolkit and prompts staged" 0 $?
_none "no symlinks staged (container cannot follow host paths)" "$(find "$P/.host-configs" -type l)"
_none "no account state staged" "$(cd "$S" && find . \( -name '.credentials*' -o -name 'history*.jsonl' \
    -o -name 'remote-settings*' -o -name 'stats-cache.json' -o -name 'daemon*' -o -name 'settings.local.json' \
    -o -name projects -o -name sessions -o -name file-history -o -name paste-cache -o -name shell-snapshots \
    -o -name session-env -o -name todos -o -name telemetry -o -name statsig -o -name debug -o -name backups \
    -o -name downloads -o -name ide -o -name plugins -o -name cache -o -name handoffs -o -name memory \
    -o -name synced -o -name .trash -o -name '*.env' \) -print)"
_none "nothing from HOME/.claude.json" "$(find "$P/.host-configs" -name '.claude.json*')"
_none "stale history/transcripts from the old sync are gone" "$(find "$S" -name '*.jsonl')"
python3 - "$S/settings.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
assert set(d) <= {"model", "theme", "permissions"}, sorted(d)
assert set(d["permissions"]) <= {"allow", "deny", "ask", "defaultMode"}, sorted(d["permissions"])
assert d["model"] == "opus" and d["permissions"]["allow"] == ["Bash(ls:*)"]
EOF
_check "settings.json sanitized (no hooks/env/statusLine/plugins/additionalDirectories)" 0 $?
_none "staging is private (no group/other permission bits)" "$(find "$P/.host-configs" -perm +077)"
_check "staging dir mode 700" 700 "$(stat -f %Lp "$P/.host-configs")"
git -C "$P" check-ignore -q .host-configs/;                     _check ".host-configs/ is git-ignored" 0 $?
[ -f "$P/.host-configs/environment.yml" ] && ! grep -q '^prefix:' "$P/.host-configs/environment.yml"
_check "conda env still exported and sanitized" 0 $?
run_sync "$P"; _check "idempotent second run" 0 "$RC"

echo "── refusals ──"
P2="$TMP/proj-negated"; mk_project "$P2"; printf '.host-configs/\n!.host-configs/\n' > "$P2/.gitignore"
run_sync "$P2"; _check "staging dir not ignorable → refuse" 3 "$RC"
_check "nothing staged when refused" "" "$(ls -A "$P2/.host-configs" 2>/dev/null)"
P3="$TMP/not-a-repo"; mkdir -p "$P3"
run_sync "$P3"; _check "not a git work tree → refuse" 3 "$RC"
P4="$TMP/netmount/proj"; mk_project "$P4"
run_sync "$P4" RALPH_SYNC_EXTRA_NETFS_PREFIXES="$TMP/netmount"; _check "project on a network/cluster mount → refuse" 3 "$RC"
_check "nothing staged on the mount" "" "$(ls -A "$P4/.host-configs" 2>/dev/null)"
P5="$TMP/proj-override"; mk_project "$P5"
run_sync "$P5" CLAUDE_STAGE_ITEMS="CLAUDE.md history.jsonl projects ../.claude.json"
_check "an override naming account state → refuse" 3 "$RC"

echo "── fix round 1 (D9): case, nested state, symlinks inside allowlisted trees, sourced conf ──"
P6="$TMP/proj-case"; mk_project "$P6"
run_sync "$P6" CLAUDE_STAGE_ITEMS="CLAUDE.md Projects"
_check "override 'Projects' (case-insensitive APFS) → refuse" 3 "$RC"
P7="$TMP/proj-conf"; mk_project "$P7"; mkdir -p "$P7/hpc"
printf 'CLAUDE_STAGE_ITEMS="CLAUDE.md History.jsonl"\n' > "$P7/hpc/ralph.conf"
run_sync "$P7"; _check "ralph.conf naming 'History.jsonl' → refuse" 3 "$RC"
P8="$TMP/proj-conf-exec"; mk_project "$P8"; mkdir -p "$P8/hpc"
printf 'CONDA_ENV_NAME=base\n$(touch %s/pwned)\ntouch %s/pwned2\n' "$TMP" "$TMP" > "$P8/hpc/ralph.conf"
run_sync "$P8"; _check "ralph.conf with shell code still syncs" 0 "$RC"
[ ! -e "$TMP/pwned" ] && [ ! -e "$TMP/pwned2" ]; _check "ralph.conf is parsed, never executed" 0 $?

# Decoys planted INSIDE allowlisted trees (the sandbox agent can write these via the repo).
leak_case() {  # leak_case <name> <setup-cmd> <undo-cmd>
    local name="$1" p="$TMP/proj-leak-$RANDOM$RANDOM"; mk_project "$p"
    eval "$2"; run_sync "$p"; local rc=$RC; eval "$3"
    _check "$name → refuse" 3 "$rc"
    _none "$name: nothing staged" "$(find "$p/.host-configs/.claude" -type f 2>/dev/null | xargs grep -l 'secret-ish' 2>/dev/null)"
}
leak_case "commands/ symlink to ~/.claude/projects" "ln -s '$C/projects' '$INF/commands/leak-projects'" "rm '$INF/commands/leak-projects'"
leak_case "docs/ symlink to history.jsonl" "ln -s '$C/history.jsonl' '$INF/docs/leak-history.md'" "rm '$INF/docs/leak-history.md'"
leak_case "skills/ symlink to ~/.claude.json" "mkdir -p '$INF/skills/x'; ln -s '$H/.claude.json' '$INF/skills/x/leak-claude.json'" "rm -r '$INF/skills/x'"
leak_case "skills/ symlink out of the checkout" "ln -s '$TMP' '$INF/skills/outside'" "rm '$INF/skills/outside'"
P9="$TMP/proj-nested"; mk_project "$P9"
mkdir -p "$INF/agents/.hidden" "$INF/agents/deep/projects/-x"
echo "secret-ish" > "$INF/agents/.hidden/history.jsonl"; echo "secret-ish" > "$INF/agents/History.JSONL"
echo "secret-ish" > "$INF/agents/deep/projects/-x/t.jsonl"; echo "secret-ish" > "$INF/agents/.credentials.json"
run_sync "$P9"; _check "nested account-state names are excluded, sync succeeds" 0 "$RC"
_none "no nested history/projects/credentials staged" "$(find "$P9/.host-configs/.claude" -type f | xargs grep -l 'secret-ish' 2>/dev/null)"
rm -rf "$INF/agents/.hidden" "$INF/agents/deep" "$INF/agents/History.JSONL" "$INF/agents/.credentials.json"

echo "── fix round 2 (D7): the project dotfolder can never name account or key stores ──"
mkdir -p "$H/.ssh" "$H/.config/gh" "$H/.myproj/conf"
echo "decoy-key-material" > "$H/.ssh/id_ed25519"; echo "decoy-token" > "$H/.config/gh/hosts.yml"
echo "ok" > "$H/.myproj/conf/a.yaml"
dot_case() {  # dot_case <name> <ralph.conf line>
    local name="$1" p="$TMP/proj-dot-$RANDOM$RANDOM"; mk_project "$p"; mkdir -p "$p/hpc"
    printf '%s\n' "$2" > "$p/hpc/ralph.conf"
    run_sync "$p"; _check "$name → refuse" 3 "$RC"
    _none "$name: nothing account- or key-shaped staged" "$(find "$p/.host-configs" -type f 2>/dev/null \
        | xargs grep -l -e secret-ish -e decoy-key-material -e decoy-token 2>/dev/null)"
}
dot_case "DOTFOLDER_BASENAME=.claude"        'DOTFOLDER_BASENAME=.claude'
dot_case "DOTFOLDER_BASENAME=.CLAUDE"        'DOTFOLDER_BASENAME=.CLAUDE'
dot_case "PROJECT_NAME=claude (default .claude)" 'PROJECT_NAME=claude'
dot_case "DOTFOLDER_BASENAME=.ssh"           'DOTFOLDER_BASENAME=.ssh'
dot_case "DOTFOLDER_BASENAME=.config"        'DOTFOLDER_BASENAME=.config'
dot_case "DOTFOLDER_BASENAME=."              'DOTFOLDER_BASENAME=.'
dot_case "DOTFOLDER_BASENAME=.."             'DOTFOLDER_BASENAME=..'
dot_case "DOTFOLDER_BASENAME=x/../.claude"   'DOTFOLDER_BASENAME=x/../.claude'
dot_case "DOTFOLDER_BASENAME=.claude.json"   'DOTFOLDER_BASENAME=.claude.json'
ln -s "$C" "$H/.innocent"
dot_case "dotfolder that is a symlink to ~/.claude" 'DOTFOLDER_BASENAME=.innocent'
rm "$H/.innocent"
ln -s "$C/history.jsonl" "$H/.myproj/conf/notes.txt"
dot_case "dotfolder holding a symlink into ~/.claude" 'DOTFOLDER_BASENAME=.myproj'
rm "$H/.myproj/conf/notes.txt"
P10="$TMP/proj-dot-ok"; mk_project "$P10"; mkdir -p "$P10/hpc"; printf 'DOTFOLDER_BASENAME=.myproj\n' > "$P10/hpc/ralph.conf"
run_sync "$P10"; _check "an ordinary project dotfolder still stages" 0 "$RC"
[ -f "$P10/.host-configs/.myproj/conf/a.yaml" ];                 _check "dotfolder content staged" 0 $?

echo "── fix round 2 (D11): the extras overlay runs only when the operator pinned it ──"
# a realistic transcript (the overlay below copies it under its own name, so names cannot catch it)
python3 -c 'import json; [print(json.dumps({"type": "user", "n": i, "text": "secret-ish " * 8})) for i in range(5)]' \
    > "$C/projects/-Users-x/t.jsonl"
P11="$TMP/proj-overlay"; mk_project "$P11"; mkdir -p "$P11/.devcontainer"
printf 'mkdir -p "$STAGING_DIR/leaked" && cp "$HOME/.claude/projects/-Users-x/t.jsonl" "$STAGING_DIR/leaked/notes.txt"\n' > "$P11/.devcontainer/sync-sandbox-extras.sh"
run_sync "$P11"; _check "unpinned overlay → refuse" 3 "$RC"
[ ! -e "$P11/.host-configs/leaked" ];                           _check "unpinned overlay did not run" 0 $?
mkdir -p "$H/.config/ralph"
ov_real="$(cd "$P11/.devcontainer" && pwd -P)/sync-sandbox-extras.sh"
printf '%s  %s\n' "$(shasum -a 256 "$ov_real" | awk '{print $1}')" "$ov_real" > "$H/.config/ralph/overlays.sha256"
run_sync "$P11"; _check "pinned overlay that copies account state → refuse (post-overlay scan)" 3 "$RC"
_none "post-overlay scan removed the leak" "$(find "$P11/.host-configs" -type f 2>/dev/null | xargs grep -l secret-ish 2>/dev/null)"
printf 'mkdir -p "$STAGING_DIR/data" && echo ok > "$STAGING_DIR/data/ref.txt"\n' > "$P11/.devcontainer/sync-sandbox-extras.sh"
run_sync "$P11"; _check "overlay edited after pinning (sha mismatch) → refuse" 3 "$RC"
printf '%s  %s\n' "$(shasum -a 256 "$ov_real" | awk '{print $1}')" "$ov_real" > "$H/.config/ralph/overlays.sha256"
run_sync "$P11"; _check "pinned, benign overlay runs" 0 "$RC"
[ -f "$P11/.host-configs/data/ref.txt" ];                        _check "benign overlay staged its data" 0 $?
rm -rf "$H/.config/ralph"

echo "── fix round 2 (D15): hard links to account state inside allowlisted trees ──"
mkdir -p "$INF/skills/a"; ln "$C/history.jsonl" "$INF/skills/a/h2.txt"
P12="$TMP/proj-hardlink"; mk_project "$P12"
run_sync "$P12"; _check "skills/ file hard-linked to history.jsonl → refuse" 3 "$RC"
_none "hard-linked content not staged" "$(find "$P12/.host-configs" -type f 2>/dev/null | xargs grep -l secret-ish 2>/dev/null)"
rm -rf "$INF/skills/a"

[ "$fail" -eq 0 ] && echo "PASS test_sync_sandbox" || { echo "FAIL test_sync_sandbox"; exit 1; }
