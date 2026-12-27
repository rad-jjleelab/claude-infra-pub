#!/usr/bin/env bash
# Tests for claude-infra's push gate: hooks/claude-infra-pre-push, hooks/claude-infra-commit-msg,
# and bin/install_claude_infra_hooks.sh.
#
# WHY (operator rulings, 2026-11-03, verbatim):
#   "Secrets such as Claude account information and account-related keys must never leave this
#   MacBook."
#   "5. Add a pre-push gate that refuses unless the target is the one allowlisted private repo and
#   gitleaks passes."
#   "1. Remove the 38 Claude-Session trailers" — the commit-msg hook keeps new ones out.
# The gate is fail-closed: wrong remote, any ref but one <allowed-prefix>/<name> branch to the
# same name (never the protected default branch; draft 2026-12-18), non-fast-forward, delete, a repo
# that is not PRIVATE (or a privacy check that cannot run), gitleaks missing or failing, or a
# mandate finding (non-noreply email, Claude-Session trailer, claude.ai session URL, sk-ant- key,
# private key, account field, subject label, denylisted path) each refuse.
#
# gh and gitleaks are STUBS on PATH (no network). Secret-shaped strings are assembled at run time
# so this file itself never contains one (the gate scans claude-infra's own tree).
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
GATE="${ROOT}/hooks/claude-infra-pre-push"
MSGHOOK="${ROOT}/hooks/claude-infra-commit-msg"
INSTALL="${ROOT}/bin/install_claude_infra_hooks.sh"
CONF="${ROOT}/bin/claude_infra_remote.conf"
GLCONF="${ROOT}/hooks/claude-infra-gitleaks.toml"
# The allowlisted remote and repository, from the conf (an export to another repo changes only the conf).
URL="$(sed -n 's/^ALLOWED_REMOTE_URL=//p' "$CONF")"
REPO="$(sed -n 's/^GITHUB_REPO=//p' "$CONF")"; export REPO   # the gh stub reads it
VIS="$(sed -n 's/^EXPECTED_VISIBILITY=//p' "$CONF")"; VIS="${VIS:-private}"; export VIS
if [ "$VIS" = public ]; then OTHER=private; else OTHER=public; fi
ZERO=0000000000000000000000000000000000000000
TMP="$(mktemp -d -t claude-infra-gate-test.XXXXXX)"; trap 'rm -rf "$TMP"' EXIT
[ -n "$TMP" ] && [ -d "$TMP" ] || { echo "  FAIL could not create a temp dir"; exit 1; }  # never let an empty TMP reach `cd`/`rm -rf`
TMP="$(cd "$TMP" && pwd -P)"
fail=0
_check() { if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (want $2, got $3)"; fail=1; fi; }
_has()   { if printf '%s' "$3" | grep -q -- "$2"; then echo "  ok   $1"; else echo "  FAIL $1 (no '$2' in output)"; printf '%s\n' "$3" | sed 's/^/        /' | head -8; fail=1; fi; }
_hasnt() { if printf '%s' "$3" | grep -q -- "$2"; then echo "  FAIL $1 ('$2' leaked into output)"; fail=1; else echo "  ok   $1"; fi; }

for f in "$GATE" "$MSGHOOK" "$INSTALL" "$CONF" "$GLCONF"; do
    [ -f "$f" ] || { echo "  FAIL missing $f"; exit 1; }
done

# Hermetic git: no user/system config, no global hooks dispatcher.
export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
: > "$GIT_CONFIG_GLOBAL"
export GIT_AUTHOR_NAME=t GIT_COMMITTER_NAME=t
export GIT_AUTHOR_EMAIL=12345678+tester@users.noreply.github.com
export GIT_COMMITTER_EMAIL=12345678+tester@users.noreply.github.com
git config --global init.defaultBranch main
git config --global commit.gpgsign false

# ── stubs ─────────────────────────────────────────────────────────────────────────────────────
PY="$(command -v python3)"
mkstub() {  # mkstub <dir> [gh] [gitleaks]   (an ssh stub is always added: `ssh -G` only)
    local d="$1"; shift; mkdir -p "$d"; ln -sf "$PY" "$d/python3"
    cat > "$d/ssh" <<'EOF'
#!/bin/sh
echo "ssh $*" >> "$STUB_LOG"
printf 'user git\nhostname %s\nport 22\nproxycommand %s\n' "${STUB_SSH_HOST-github.com}" "${STUB_SSH_PROXY-none}"
EOF
    chmod +x "$d/ssh"
    for s in "$@"; do
        case "$s" in
            gh) cat > "$d/gh" <<'EOF'
#!/bin/sh
echo "gh $*" >> "$STUB_LOG"
[ "${STUB_GH_RC:-0}" = 0 ] || exit "$STUB_GH_RC"
# The default branch's tip (remote_default_tip, DRAFT 2026-12-21): empty unless a test sets one.
case "$*" in *"/branches/"*) printf '%s\n' "${STUB_GH_TIP-}"; exit "${STUB_GH_TIP_RC:-0}";; esac
# The gate asks for "<visibility> <full_name> <fork>" (DRAFT 2026-12-20).
if [ "${STUB_GH_RAW+set}" = set ]; then printf '%s\n' "$STUB_GH_RAW"; exit 0; fi
printf '%s %s %s\n' "${STUB_GH_VIS-$VIS}" "${STUB_GH_NAME-$REPO}" "${STUB_GH_FORK-false}"
EOF
            ;;
            gitleaks) cat > "$d/gitleaks" <<'EOF'
#!/bin/sh
echo "gitleaks $*" >> "$STUB_LOG"
exit "${STUB_GITLEAKS_RC:-0}"
EOF
            ;;
        esac
        chmod +x "$d/$s" 2>/dev/null || true
    done
}
STUB="$TMP/stub";        mkstub "$STUB" gh gitleaks
NOGL="$TMP/stub-nogl";   mkstub "$NOGL" gh
NOGH="$TMP/stub-nogh";   mkstub "$NOGH" gitleaks
export STUB_LOG="$TMP/stub.log"
BASEPATH="/usr/bin:/bin"

# ── a stand-in claude-infra ───────────────────────────────────────────────────────────────────
mk_infra() {
    local d="$1"; mkdir -p "$d/bin" "$d/hooks"
    git -C "$d" init -q
    cp "$CONF" "$d/bin/"; cp "$GLCONF" "$d/hooks/"
    echo "hello" > "$d/README.md"
    git -C "$d" add -A && git -C "$d" commit -q -m "init"
    git -C "$d" remote add origin "$URL"
}
# gate <repo> <stdin> [PATH] [remote-name] [remote-url] → sets OUT, RC
gate() {
    local repo="$1" refs="$2" path="${3:-$STUB:$BASEPATH}" name="${4:-origin}" url="${5:-$URL}"
    : > "$STUB_LOG"
    OUT=$(cd "$repo" && printf '%s\n' "$refs" | PATH="$path" "$GATE" "$name" "$url" 2>&1); RC=$?
}
first_push() { echo "refs/heads/chore/x $(git -C "$1" rev-parse HEAD) refs/heads/chore/x $ZERO"; }
commit_file() {  # commit_file <repo> <path> <content> [msg]
    mkdir -p "$(dirname "$1/$2")"; printf '%s\n' "$3" > "$1/$2"
    git -C "$1" add -A -f && git -C "$1" commit -q -m "${4:-add $2}"
}

echo "── gate: the allowed push ──"
R="$TMP/r-ok"; mk_infra "$R"
gate "$R" "$(first_push "$R")"
_check "clean first push of a chore/ branch → 0" 0 "$RC"
_has   "privacy checked via gh api" "gh api repos/$REPO" "$(cat "$STUB_LOG")"
_has   "gitleaks git ran over the whole history" "gitleaks git" "$(cat "$STUB_LOG")"
_has   "first push scans from the root (no range base)" "log-opts=$(git -C "$R" rev-parse HEAD)" "$(cat "$STUB_LOG")"
_has   "gitleaks dir ran on the pushed tree" "gitleaks dir" "$(cat "$STUB_LOG")"
_has   "gitleaks used the tracked config" "claude-infra-gitleaks.toml" "$(cat "$STUB_LOG")"
OLD=$(git -C "$R" rev-parse HEAD); commit_file "$R" notes.md "more"
gate "$R" "refs/heads/chore/x $(git -C "$R" rev-parse HEAD) refs/heads/chore/x $OLD"
_check "fast-forward push → 0" 0 "$RC"
_has   "incremental push scans only the new range" "log-opts=$OLD..$(git -C "$R" rev-parse HEAD)" "$(cat "$STUB_LOG")"
gate "$R" ""
_check "nothing to push → 0" 0 "$RC"

echo "── gate: history already on the remote's default branch is not rescanned ──"
AT2="@"; LB_HI=108; LB_LO=000; LBL2="${LB_HI}${LB_LO}"
B="$TMP/r-base"; mk_infra "$B"
commit_file "$B" docs/landed.md "label sub-${LBL2} landed by PR"   # a finding already on main
MAIN=$(git -C "$B" rev-parse HEAD)
commit_file "$B" docs/new.md "clean branch work"
gate "$B" "$(first_push "$B")"
_check "no tip from GitHub → whole history scanned → refuse on the landed finding" 1 "$RC"
_has   "says it scanned everything" "scanning the whole pushed history" "$OUT"
STUB_GH_TIP="$MAIN" gate "$B" "$(first_push "$B")"
_check "tip from GitHub → landed history skipped → 0" 0 "$RC"
_has   "asked GitHub for the default branch" "gh api repos/$REPO/branches/main" "$(cat "$STUB_LOG")"
_has   "gitleaks excluded the tip" "log-opts=$(git -C "$B" rev-parse HEAD) ^$MAIN" "$(cat "$STUB_LOG")"
_has   "says what it skipped" "not rescanning main" "$OUT"
STUB_GH_TIP="$MAIN" STUB_GH_TIP_RC=1 gate "$B" "$(first_push "$B")"
_check "gh fails on the tip → whole history → refuse" 1 "$RC"
STUB_GH_TIP="$(printf 'f%.0s' $(seq 1 40))" gate "$B" "$(first_push "$B")"
_check "tip not in this clone → whole history → refuse" 1 "$RC"
STUB_GH_TIP="main" gate "$B" "$(first_push "$B")"
_check "tip not a commit id → whole history → refuse" 1 "$RC"
git -C "$B" update-ref refs/remotes/origin/main HEAD
gate "$B" "$(first_push "$B")"
_check "a local refs/remotes/origin/main is not trusted → refuse" 1 "$RC"
commit_file "$B" docs/leak.md "contact jane${AT2}gm""ail.com"
STUB_GH_TIP="$MAIN" gate "$B" "$(first_push "$B")"
_check "a finding past the tip is still refused" 1 "$RC"
_has   "names the rule" "email" "$OUT"
OLDB=$(git -C "$B" rev-parse HEAD~1)
STUB_GH_TIP="$MAIN" gate "$B" "refs/heads/chore/x $(git -C "$B" rev-parse HEAD) refs/heads/chore/x $OLDB"
_check "an existing branch's new commit is still scanned with a tip" 1 "$RC"

echo "── gate: remote and refs ──"
gate "$R" "$(first_push "$R")" "" gh "$URL";                                   _check "other remote name → refuse" 1 "$RC"
_has "names the reason" "REFUSE=remote_not_allowlisted" "$OUT"
gate "$R" "$(first_push "$R")" "" origin "git@github.com:${REPO}-x.git"
_check "lookalike URL → refuse" 1 "$RC"
gate "$R" "$(first_push "$R")" "" origin "https://github.com/${REPO}.git"
_check "https form → refuse" 1 "$RC"
gate "$R" "$(first_push "$R")" "" "$URL" "$URL"
_check "push to a raw URL (no remote name) → refuse" 1 "$RC"
R2="$TMP/r-pushurl"; mk_infra "$R2"; git -C "$R2" config remote.origin.pushurl git@evil.example:x/y.git
gate "$R2" "$(first_push "$R2")"
_check "configured pushurl differs → refuse" 1 "$RC"
H=$(git -C "$R" rev-parse HEAD)
gate "$R" "refs/heads/dev $H refs/heads/dev $ZERO";     _check "other branch → refuse" 1 "$RC"
_has "names the reason" "REFUSE=ref_not_allowed" "$OUT"
gate "$R" "refs/heads/chore/x $H refs/heads/other $ZERO";  _check "branch to another name → refuse" 1 "$RC"
gate "$R" "refs/heads/chore/x $H refs/heads/fix/y $ZERO";  _check "branch to another allowed name → refuse" 1 "$RC"
gate "$R" "refs/heads/main $H refs/heads/main $ZERO";      _check "the default branch (protected; PR only) → refuse" 1 "$RC"
_has "names the reason" "REFUSE=default_branch" "$OUT"
gate "$R" "refs/heads/chore/x $H refs/heads/main $ZERO";   _check "a branch onto the default branch → refuse" 1 "$RC"
for b in "chore/" "chore/a..b" "chore/x.lock" "chore/x." "chore/.x" "chore/x//y" "chore/x@{1}" "Chore/x" "wip/x" "chorex"; do
    gate "$R" "refs/heads/$b $H refs/heads/$b $ZERO";       _check "branch name '$b' → refuse" 1 "$RC"
done
for b in "feature/a-b_c.d" "docs/x/y" "fix/123"; do
    gate "$R" "refs/heads/$b $H refs/heads/$b $ZERO";       _check "branch name '$b' → 0" 0 "$RC"
done
gate "$R" "$(first_push "$R")
refs/heads/fix/y $H refs/heads/fix/y $ZERO";               _check "two branches in one push → refuse" 1 "$RC"
gate "$R" "refs/tags/v1 $H refs/tags/v1 $ZERO";         _check "tag → refuse" 1 "$RC"
gate "$R" "$(first_push "$R")
refs/tags/v1 $H refs/tags/v1 $ZERO";                    _check "branch plus a tag → refuse" 1 "$RC"
gate "$R" "(delete) $ZERO refs/heads/chore/x $H";          _check "delete → refuse" 1 "$RC"
_has "names the reason" "REFUSE=delete" "$OUT"
git -C "$R" branch -q side "$OLD"; git -C "$R" switch -q side; commit_file "$R" side.md "s"
SIDE=$(git -C "$R" rev-parse HEAD); git -C "$R" switch -q main
gate "$R" "refs/heads/chore/x $SIDE refs/heads/chore/x $H";   _check "non-fast-forward → refuse" 1 "$RC"
_has "names the reason" "REFUSE=not_fast_forward" "$OUT"
gate "$R" "refs/heads/chore/x $H refs/heads/chore/x 1234567890123456789012345678901234567890"
_check "unknown remote tip (cannot prove ff) → refuse" 1 "$RC"

echo "── gate: the ssh route (fix round 2, D2) ──"
STUB_SSH_HOST=evil.example gate "$R" "$(first_push "$R")"; _check "~/.ssh/config reroutes github.com → refuse" 1 "$RC"
_has "names the reason" "REFUSE=ssh_route" "$OUT"
STUB_SSH_PROXY="nc evil.example 22" gate "$R" "$(first_push "$R")"; _check "ProxyCommand on github.com → refuse" 1 "$RC"
GIT_SSH_COMMAND="ssh -o HostName=evil.example" gate "$R" "$(first_push "$R")"; _check "GIT_SSH_COMMAND set → refuse" 1 "$RC"
R3="$TMP/r-sshcmd"; mk_infra "$R3"; git -C "$R3" config core.sshCommand "ssh -o HostName=evil.example"
gate "$R3" "$(first_push "$R3")";                    _check "core.sshCommand set → refuse" 1 "$RC"
STUB_SSH_HOST=ssh.github.com gate "$R" "$(first_push "$R")"; _check "ssh.github.com (port 443 form) → 0" 0 "$RC"
_has "ssh -G was asked about the URL's host" "ssh -G github.com" "$(cat "$STUB_LOG")"

echo "── gate: the target has the pinned visibility and identity (DRAFT 2026-12-20) ──"
_has "the tracked conf pins EXPECTED_VISIBILITY" "EXPECTED_VISIBILITY=$VIS" "$(cat "$CONF")"
STUB_GH_VIS=$OTHER gate "$R" "$(first_push "$R")";     _check "conf $VIS, repo $OTHER → refuse" 1 "$RC"
_has "names the reason" "REFUSE=not_$VIS" "$OUT"
STUB_GH_NAME=someone/claude-infra gate "$R" "$(first_push "$R")"; _check "gh resolves to another full_name (rename/transfer) → refuse" 1 "$RC"
_has "names the reason" "REFUSE=repo_identity" "$OUT"
STUB_GH_FORK=true gate "$R" "$(first_push "$R")";      _check "target is a fork → refuse" 1 "$RC"
STUB_GH_RAW= gate "$R" "$(first_push "$R")";           _check "empty visibility answer → refuse" 1 "$RC"
_has "names the reason" "REFUSE=visibility_unchecked" "$OUT"
STUB_GH_RAW=true gate "$R" "$(first_push "$R")";       _check "the old .private answer alone → refuse" 1 "$RC"
STUB_GH_RC=1 gate "$R" "$(first_push "$R")";           _check "gh api fails → refuse" 1 "$RC"
gate "$R" "$(first_push "$R")" "$NOGH:$BASEPATH";       _check "gh missing → refuse" 1 "$RC"
# A gate copy with its own conf, as installed: EXPECTED_VISIBILITY=public.
GP="$TMP/gate-public"; mkdir -p "$GP"; cp "$GATE" "$GP/claude-infra-pre-push"; cp "$GLCONF" "$GP/"
sed 's/^EXPECTED_VISIBILITY=.*/EXPECTED_VISIBILITY=public/' "$CONF" > "$GP/claude_infra_remote.conf"
gate_at() {  # gate_at <gate dir> <repo> <stdin>
    : > "$STUB_LOG"
    OUT=$(cd "$2" && printf '%s\n' "$3" | PATH="$STUB:$BASEPATH" "$1/claude-infra-pre-push" origin "$URL" 2>&1); RC=$?
}
STUB_GH_VIS=public gate_at "$GP" "$R" "$(first_push "$R")";  _check "conf public, repo public → 0" 0 "$RC"
STUB_GH_VIS=private gate_at "$GP" "$R" "$(first_push "$R")"; _check "conf public, repo private → refuse" 1 "$RC"
_has "names the reason" "REFUSE=not_public" "$OUT"
sed 's/^EXPECTED_VISIBILITY=.*/EXPECTED_VISIBILITY=internal/' "$CONF" > "$GP/claude_infra_remote.conf"
STUB_GH_VIS=internal gate_at "$GP" "$R" "$(first_push "$R")"; _check "EXPECTED_VISIBILITY not private|public → refuse" 1 "$RC"
_has "names the reason" "REFUSE=no_allowlist" "$OUT"
grep -v '^EXPECTED_VISIBILITY=' "$CONF" > "$GP/claude_infra_remote.conf"
STUB_GH_VIS=private gate_at "$GP" "$R" "$(first_push "$R")"; _check "EXPECTED_VISIBILITY absent → private (2026-11-03 ruling) → 0" 0 "$RC"

echo "── gate: gitleaks ──"
gate "$R" "$(first_push "$R")" "$NOGL:$BASEPATH";       _check "gitleaks missing → refuse" 1 "$RC"
_has "names the reason" "REFUSE=gitleaks_missing" "$OUT"
STUB_GITLEAKS_RC=1 gate "$R" "$(first_push "$R")";     _check "gitleaks finding → refuse" 1 "$RC"
STUB_GITLEAKS_RC=126 gate "$R" "$(first_push "$R")";   _check "gitleaks error → refuse" 1 "$RC"

if command -v gitleaks >/dev/null 2>&1; then
    REAL="$TMP/stub-real"; mkstub "$REAL" gh; ln -sf "$(command -v gitleaks)" "$REAL/gitleaks"
    d="$TMP/r-real"; mk_infra "$d"
    gate "$d" "$(first_push "$d")" "$REAL:$BASEPATH"
    _check "real gitleaks, clean repo → 0" 0 "$RC"
    commit_file "$d" cfg/aws.txt "key = $(printf 'AK''IA')$(LC_ALL=C tr -dc 'A-Z2-7' </dev/urandom | head -c 16)"
    gate "$d" "$(first_push "$d")" "$REAL:$BASEPATH"
    _check "real gitleaks, AWS-shaped key in history → refuse" 1 "$RC"
    _has "names the reason" "REFUSE=gitleaks_history" "$OUT"
else
    echo "  skip real-gitleaks cases (gitleaks not installed)"
fi

echo "── gate: mandate patterns gitleaks lacks ──"
mandate() {  # mandate <name> <path> <content> [msg] — expect refusal naming <rule>
    local name="$1" rule="$2" path="$3" content="$4" msg="${5:-add}" d="$TMP/m-$RANDOM$RANDOM"
    mk_infra "$d"; commit_file "$d" "$path" "$content" "$msg"
    gate "$d" "$(first_push "$d")"
    _check "$name → refuse" 1 "$RC"; _has "$name names rule $rule" "$rule" "$OUT"
    LAST_OUT="$OUT"
}
AT="@"; GM="gm""ail.com"
# A synthetic label-shaped label (108 + 000), assembled at run time: the gate now joins split
# literals such as "sub""ject" before matching, so the old idiom would trip on this file.
LBL_HI=108; LBL_LO=000; LBL="${LBL_HI}${LBL_LO}"
mandate "personal email in a file"      email      docs/a.md "contact jane.doe${AT}${GM}"
_hasnt  "the address itself is not printed" "jane.doe" "$LAST_OUT"
mandate "institutional email in a file" email      docs/b.md "x jdoe${AT}uni-example.ac y"
mandate "email in a commit message"     email      docs/c.md "ok" "fix: thanks to jane${AT}${GM}"
mandate "Claude-Session trailer"        claude-session-trailer docs/d.md "ok" "$(printf 'feat: x\n\nClaude-''Session: https://claude.ai/code/''session_ABC')"
mandate "claude.ai session URL in a file" claude-session-url docs/e.md "see https://claude.ai/""share/abc-123"
mandate "Anthropic key"                 anthropic-key docs/f.md "k=sk-""ant-api03-$(printf 'Q%.0s' $(seq 1 30))"
mandate "private key"                   private-key  docs/g.md "-----BEGIN OPENSSH ""PRIVATE KEY-----"
AU=account; mandate "account field"     account-field docs/h.json "{\"${AU}Uuid\": \"x\"}"
mandate "subject label"            subject-label docs/i.md "subject ${LBL} phantom"
mandate "denylisted path (.env)"        denylisted-path config/x.env "A=1"
mandate "denylisted path (skills/.trash)" denylisted-path skills/.trash/s.md "x"
mandate "denylisted path (.claude/)"    denylisted-path .claude/settings.local.json "{}"
mandate "denylisted path (history.jsonl)" denylisted-path logs/history.jsonl "{}"
d="$TMP/m-author"; mk_infra "$d"; echo x > "$d/z.md"; git -C "$d" add -A
GIT_AUTHOR_EMAIL="jane${AT}${GM}" git -C "$d" commit -q -m "z"
gate "$d" "$(first_push "$d")"; _check "non-noreply author identity → refuse" 1 "$RC"; _has "names rule" "email" "$OUT"
d="$TMP/m-gone"; mk_infra "$d"; commit_file "$d" docs/k.md "sk-""ant-api03-$(printf 'Z%.0s' $(seq 1 30))"
git -C "$d" rm -q docs/k.md && git -C "$d" commit -q -m "remove"
gate "$d" "$(first_push "$d")"; _check "secret added then deleted (still in history) → refuse" 1 "$RC"
# Waivers come from the gate's OWN directory (the installed, pinned copy), never from the pushed
# commit or the working tree (fix round 1, D5: a pushed `email .*` line waived everything).
G2="$TMP/gate-copy"; mkdir -p "$G2"
cp "$GATE" "$G2/claude-infra-pre-push"; cp "$GLCONF" "$CONF" "$G2/"
printf 'subject-label ^'"${LBL}"'$\n' > "$G2/claude-infra-gate.allow"
d="$TMP/m-allow"; mk_infra "$d"; commit_file "$d" docs/l.md "subject ${LBL} phantom"
: > "$STUB_LOG"; OUT=$(cd "$d" && printf '%s\n' "$(first_push "$d")" | PATH="$STUB:$BASEPATH" "$G2/claude-infra-pre-push" origin "$URL" 2>&1); RC=$?
_check "allow-file entry beside the gate suppresses a reviewed finding" 0 "$RC"
d="$TMP/m-allow-pushed"; mk_infra "$d"; commit_file "$d" docs/l.md "contact jane${AT}${GM}"
printf 'email .*\n' > "$d/hooks/claude-infra-gate.allow"
git -C "$d" add -A && git -C "$d" commit -q -m "waive everything"
gate "$d" "$(first_push "$d")"; _check "a waiver inside the PUSHED commit is ignored → refuse" 1 "$RC"

echo "── gate: content gitleaks and the text scan cannot see (D10) ──"
d="$TMP/m-bin"; mk_infra "$d"; printf 'x\000y alice.fake%s%s\000z' "$AT" "$GM" > "$d/b.bin"
git -C "$d" add -A && git -C "$d" commit -q -m "bin"
gate "$d" "$(first_push "$d")"; _check "email inside a binary blob → refuse" 1 "$RC"
_has "binary blob is named" "binary-file" "$OUT"
d="$TMP/m-name"; mk_infra "$d"; commit_file "$d" "alice.fake${AT}${GM}.txt" "x" "add a file"
gate "$d" "$(first_push "$d")"; _check "email in a file NAME → refuse" 1 "$RC"; _has "names rule" "email" "$OUT"
d="$TMP/m-pathlabel"; mk_infra "$d"; commit_file "$d" "data/sub-${LBL}/x.txt" "x" "add a file"
gate "$d" "$(first_push "$d")"; _check "subject label in a path → refuse" 1 "$RC"
if command -v gitleaks >/dev/null 2>&1; then
    AWS="$(printf 'AK''IA')$(LC_ALL=C tr -dc 'A-Z2-7' </dev/urandom | head -c 16)"
    d="$TMP/m-glallow"; mk_infra "$d"; commit_file "$d" cfg/k.txt "key = $AWS # gitleaks"":allow"
    gate "$d" "$(first_push "$d")" "$REAL:$BASEPATH"
    _check "inline gitleaks:allow is ignored → refuse" 1 "$RC"
    d="$TMP/m-gltoml"; mk_infra "$d"; commit_file "$d" cfg/k.txt "key = $AWS"
    printf '[extend]\nuseDefault = true\n[[allowlists]]\npaths = [".*"]\n' > "$d/hooks/claude-infra-gitleaks.toml"
    gate "$d" "$(first_push "$d")" "$REAL:$BASEPATH"
    _check "an uncommitted working-tree gitleaks.toml is ignored → refuse" 1 "$RC"
    d="$TMP/m-glignore"; mk_infra "$d"; commit_file "$d" cfg/k.txt "key = $AWS"
    c=$(git -C "$d" rev-parse HEAD)
    printf '%s:cfg/k.txt:aws-access-token:1\n%s:cfg/k.txt:aws-access-key-id-strict:1\ncfg/k.txt:aws-access-token:1\ncfg/k.txt:aws-access-key-id-strict:1\n' "$c" "$c" > "$d/.gitleaksignore"
    git -C "$d" add -A && git -C "$d" commit -q -m "ignore it"
    gate "$d" "$(first_push "$d")" "$REAL:$BASEPATH"
    _check "a .gitleaksignore in the repo is ignored → refuse" 1 "$RC"
fi
echo "── gate: PHI shapes, data files and attribute tricks (DRAFT 2026-12-20, review blockers 1, 4) ──"
# Every PHI-shaped value is assembled at run time from pieces the rules cannot see in this file.
PN="Patient"; DB=DOB; MR=MRN; YR=2019; CN=DOE; TG=0010
SSNV="$(printf '%s-%s-%s' 123 45 6789)"
mandate "DICOM PatientName with a value"  dicom-phi-tag     docs/p1.md "${PN}Name = ${CN}^JANE"
mandate "DICOM PatientID in JSON"         dicom-phi-tag     docs/p2.json "{\"${PN}ID\": \"A1234567\"}"
mandate "DICOM group-0010 tag number with a value" dicom-phi-tag  docs/p3.txt "(${TG},${TG}) ${CN}^JANE"
mandate "labelled date of birth"          labelled-dob      docs/p4.md "${DB}: ${YR}-01-02"
mandate "labelled MRN"                    labelled-mrn      docs/p5.md "${MR}# 12345678"
mandate "SSN-shaped number"               ssn               docs/p6.md "id ${SSNV}"
mandate "DICOM caret person name"         dicom-person-name docs/p7.md "name ${CN}^JANE^Q"
mandate "BIDS session named by date"      bids-session-date docs/p8.md "sub-01/ses-${YR}0102/anat"
mandate "split-literal subject label"     subject-label tests/p9.sh "x=$(printf '%s""%s' "$LBL_HI" "$LBL_LO")"
mandate "split label with + concatenation" subject-label tests/p10.py "x = '$LBL_HI' + '$LBL_LO'"
mandate "SSN in a commit message"         ssn               docs/p11.md "ok" "fix: record ${SSNV}"
mandate "data file (csv)"                 data-file         results/scores.csv "a,b"
mandate "data file (nifti)"               data-file         derivatives/x.nii.gz "x"
mandate "archive"                         data-file         out/bundle.tar.gz "x"
mandate "REDCap path"                     phi-path          notes/redcap/fields.txt "x"
mandate "DICOM directory"                 phi-path          raw/DICOMS/readme.txt "x"
mandate ".lfsconfig"                      data-file         .lfsconfig "[lfs]"
d="$TMP/m-attr-bin"; mk_infra "$d"; printf '*.bin diff\n' > "$d/.gitattributes"; printf 'x\000y' > "$d/b.bin"
git -C "$d" add -A && git -C "$d" commit -q -m "bin relabelled as text"
gate "$d" "$(first_push "$d")"; _check ".gitattributes 'diff' on a binary (XB1) → refuse" 1 "$RC"
_has "names rule" "binary-file" "$OUT"
d="$TMP/m-attr-lfs"; mk_infra "$d"; printf '*.dat filter=lfs diff=lfs merge=lfs -text\n' > "$d/.gitattributes"
git -C "$d" add -A && git -C "$d" commit -q -m "lfs"
gate "$d" "$(first_push "$d")"; _check "a filter= (git-lfs) in .gitattributes → refuse" 1 "$RC"
_has "names rule" "attributes-filter" "$OUT"
d="$TMP/m-branch"; mk_infra "$d"; H2=$(git -C "$d" rev-parse HEAD)
gate "$d" "refs/heads/docs/ses-${YR}0102 $H2 refs/heads/docs/ses-${YR}0102 $ZERO"
_check "PHI-shaped BRANCH name → refuse" 1 "$RC"; _has "names where" "branch name" "$OUT"
_hasnt "the value itself is not printed" "${YR}0102" "$OUT"
d="$TMP/m-phi-prose"; mk_infra "$d"
commit_file "$d" docs/policy.md "Never commit MRNs, DOBs, SSNs, a ${PN}Name or REDCap exports.
Session dates are written as relative seconds; ses-01 and ses-baseline are fine.
git rev-parse HEAD^{commit}; regex ^[A-Z]+\$; see docs/redcap-policy.md"
gate "$d" "$(first_push "$d")"; _check "prose naming PHI fields (no values) passes" 0 "$RC"
printf 'data-file ^results/scores\\.csv$\n' > "$G2/claude-infra-gate.allow"
d="$TMP/m-data-allow"; mk_infra "$d"; commit_file "$d" results/scores.csv "a,b"
: > "$STUB_LOG"; OUT=$(cd "$d" && printf '%s\n' "$(first_push "$d")" | PATH="$STUB:$BASEPATH" "$G2/claude-infra-pre-push" origin "$URL" 2>&1); RC=$?
_check "a reviewed data-file waiver in the installed allow file → 0" 0 "$RC"

echo "── gate: identities and path case (fix round 2, D13) ──"
d="$TMP/m-authname"; mk_infra "$d"; echo x > "$d/z.md"; git -C "$d" add -A
GIT_AUTHOR_NAME="real.person${AT}${GM}" git -C "$d" commit -q -m "z"
gate "$d" "$(first_push "$d")"; _check "email in the author NAME → refuse" 1 "$RC"; _has "names rule" "email" "$OUT"
d="$TMP/m-commname"; mk_infra "$d"; echo x > "$d/z.md"; git -C "$d" add -A
GIT_COMMITTER_NAME="real.person${AT}${GM}" git -C "$d" commit -q -m "z"
gate "$d" "$(first_push "$d")"; _check "email in the committer NAME → refuse" 1 "$RC"
for pth in x/History.JSONL proj/projects/slug/a.JSONL d/.CREDENTIALS.json d/.Claude/settings.json SKILLS/.Trash/s.md; do
    d="$TMP/m-case-$RANDOM$RANDOM"; mk_infra "$d"; commit_file "$d" "$pth" "{}"
    gate "$d" "$(first_push "$d")"; _check "denylisted path in another case ($pth) → refuse" 1 "$RC"
done

d="$TMP/m-ok-emails"; mk_infra "$d"
commit_file "$d" docs/m.md "noreply${AT}anthropic.com 12345678+tester${AT}users.noreply.github.com git${AT}github.com:x/y.git user${AT}example.com t${AT}t.test"
gate "$d" "$(first_push "$d")"; _check "noreply / reserved-domain / ssh-transport addresses pass" 0 "$RC"
# Draft 2026-12-18: GitHub's web-flow committer on a PR merged on github.com (552da5c).
d="$TMP/m-ok-webflow"; mk_infra "$d"; echo x > "$d/z.md"; git -C "$d" add -A
GIT_COMMITTER_NAME=GitHub GIT_COMMITTER_EMAIL="noreply${AT}github.com" git -C "$d" commit -q -m "Merge pull request #1"
gate "$d" "$(first_push "$d")"; _check "GitHub's web-flow merge committer (noreply@github.com) passes" 0 "$RC"
d="$TMP/m-not-webflow"; mk_infra "$d"; echo x > "$d/z.md"; git -C "$d" add -A
GIT_COMMITTER_EMAIL="someone${AT}github.com" git -C "$d" commit -q -m "z"
gate "$d" "$(first_push "$d")"; _check "another @github.com mailbox as committer → refuse" 1 "$RC"

echo "── gate: SSH targets on the site's login hosts are not email (2026-11-04; site regex 2026-12-20) ──"
# Operator decision 2026-11-04: "Prepare the change on a claude-infra branch: the narrowed email
# pattern, plus placeholder edits." `<user>@<login host>` is an ssh destination, not a mailbox.
# Which hosts count is the conf's SSH_LOGIN_HOST_REGEX, a site value. These cases use a gate copy
# whose conf names a FICTIONAL site (uni-example.ac), so no real host appears in this file.
GS="$TMP/gate-site"; mkdir -p "$GS"; cp "$GATE" "$GS/claude-infra-pre-push"; cp "$GLCONF" "$GS/"
{ grep -v '^SSH_LOGIN_HOST_REGEX=' "$CONF"
  echo 'SSH_LOGIN_HOST_REGEX=login[0-9]+(?:-[0-9]{2})?\.hpc\.uni-example\.ac|c[0-9]+-login-[0-9]{3}\.cl2\.uni-example\.ac'
} > "$GS/claude_infra_remote.conf"
SITE="uni-example.ac"
mandate_site() {  # mandate_site <name> <path> <content> — expect an email refusal from the site gate
    local d="$TMP/ms-$RANDOM$RANDOM"; mk_infra "$d"; commit_file "$d" "$2" "$3"
    gate_at "$GS" "$d" "$(first_push "$d")"
    _check "$1 → refuse" 1 "$RC"; _has "$1 names rule email" "email" "$OUT"; LAST_OUT="$OUT"
}
d="$TMP/m-ssh-targets"; mk_infra "$d"
commit_file "$d" docs/ssh.md "ssh alice${AT}login3.hpc.${SITE}; rsync -a someone${AT}login3-01.hpc.${SITE}:/scratch/x .
scp x u${AT}login3-02.hpc.${SITE}:/tmp; ssh alice${AT}LOGIN3-01.HPC.UNI-EXAMPLE.AC true
ssh alice${AT}c9-login-007.cl2.${SITE}; ssh alice${AT}c9-login-009 'squeue'"
gate_at "$GS" "$d" "$(first_push "$d")"; _check "user@<site login host> SSH targets pass" 0 "$RC"
GE="$TMP/gate-nosite"; mkdir -p "$GE"; cp "$GATE" "$GE/claude-infra-pre-push"; cp "$GLCONF" "$GE/"
grep -v '^SSH_LOGIN_HOST_REGEX=' "$CONF" > "$GE/claude_infra_remote.conf"
gate_at "$GE" "$d" "$(first_push "$d")"; _check "no SSH_LOGIN_HOST_REGEX (a public conf): the same targets → refuse" 1 "$RC"
mandate_site "gmail still refused next to SSH targets" docs/s1.md "ssh alice${AT}login3.hpc.${SITE} # mail jane${AT}${GM}"
# Operator ruling 2026-11-04: an institutional <local>@<institution> mailbox is a personal
# identifier and must not leave the Mac, even beside allowed login-host targets.
mandate_site "bare institutional mailbox refused"  docs/s0.md "ssh pat.q${AT}login3.hpc.${SITE}; mail pat.q${AT}${SITE}"
_hasnt  "the institutional local part is not printed" "pat.q" "$LAST_OUT"
mandate_site "non-login site mailbox refused"      docs/s2.md "write to jdoe${AT}hpc.${SITE}"
mandate_site "non-login site host refused"         docs/s3.md "x jdoe${AT}storage3.cl2.${SITE}"
mandate_site "login-host lookalike suffix refused" docs/s4.md "x jdoe${AT}login3.hpc.${SITE}.attacker.com"
mandate_site "login-host lookalike prefix refused" docs/s5.md "x jdoe${AT}evil-login3.hpc.${SITE}"
d="$TMP/m-login-ident"; mk_infra "$d"; echo x > "$d/z.md"; git -C "$d" add -A
GIT_AUTHOR_EMAIL="alice${AT}login3-01.hpc.${SITE}" git -C "$d" commit -q -m "z"
gate_at "$GS" "$d" "$(first_push "$d")"; _check "a login-host COMMIT IDENTITY is still refused (identities must be noreply)" 1 "$RC"
_has "names rule" "email" "$OUT"
printf 'SSH_LOGIN_HOST_REGEX=(unclosed\n' >> "$GE/claude_infra_remote.conf"
gate_at "$GE" "$d" "$(first_push "$d")"; _check "an invalid SSH_LOGIN_HOST_REGEX → refuse" 1 "$RC"
_has "names the reason" "REFUSE=no_allowlist" "$OUT"

echo "── gate: dry-run mode (operator pre-flight; no gh, no refs) ──"
d="$TMP/m-dry"; mk_infra "$d"; commit_file "$d" docs/n.md "subject ${LBL}"
OUT=$(cd "$d" && PATH="$STUB:$BASEPATH" "$GATE" --dry-run 2>&1); RC=$?
_check "dry run with a finding → 1" 1 "$RC"; _has "dry run lists the rule" "subject-label" "$OUT"
OUT=$(cd "$R" && PATH="$STUB:$BASEPATH" "$GATE" --dry-run 2>&1); RC=$?
_check "dry run clean → 0" 0 "$RC"

echo "── commit-msg hook ──"
printf 'feat: x\n\nClaude-''Session: https://claude.ai/code/''session_X\n' > "$TMP/msg1"
"$MSGHOOK" "$TMP/msg1" >/dev/null 2>&1;                  _check "Claude-Session trailer → refuse" 1 $?
printf 'feat: x\n\nsee https://claude.ai/''share/abc\n' > "$TMP/msg2"
"$MSGHOOK" "$TMP/msg2" >/dev/null 2>&1;                  _check "claude.ai share URL → refuse" 1 $?
printf 'feat: x\n\nCo-Authored-By: Claude <noreply@anthropic.com>\n# Claude-''Session: comment line\n' > "$TMP/msg3"
"$MSGHOOK" "$TMP/msg3" >/dev/null 2>&1;                  _check "ordinary message (trailer only in a # comment) → 0" 0 $?

echo "── installer ──"
I="$TMP/inst"; mk_infra "$I"
mkdir -p "$I/.git/hooks"; printf '#!/bin/sh\nexit 1\n' > "$I/.git/hooks/pre-push"
# The installer pins gh, gitleaks and ssh as found on PATH: here, the stubs (never the network).
inst() { PATH="$STUB:$BASEPATH" bash "$INSTALL" "$@"; }
inst --repo "$I" --check >/dev/null 2>&1;                _check "--check before install → 1" 1 $?
OUT=$(inst --repo "$I" 2>&1);                            _check "install → 0" 0 $?
cmp -s "$GATE" "$I/.git/hooks/pre-push";                 _check "pre-push is a byte copy of the gate" 0 $?
cmp -s "$MSGHOOK" "$I/.git/hooks/commit-msg";            _check "commit-msg is a byte copy" 0 $?
[ -x "$I/.git/hooks/pre-push" ] && [ -x "$I/.git/hooks/commit-msg" ]; _check "hooks executable" 0 $?
n=$(ls "$I/.git/hooks" | grep -c '^pre-push\.bak-');     _check "previous pre-push backed up once" 1 "$n"
inst --repo "$I" >/dev/null 2>&1;                        _check "second install → 0" 0 $?
n=$(ls "$I/.git/hooks" | grep -c '\.bak-');              _check "idempotent: no new backups" 1 "$n"
inst --repo "$I" --check >/dev/null 2>&1;                _check "--check after install → 0" 0 $?
git -C "$I" worktree add -q "$TMP/inst-wt" -b wt
inst --repo "$TMP/inst-wt" --check >/dev/null 2>&1;      _check "a worktree resolves to the shared hooks" 0 $?
_has "installer explains the worktree caveat" "linked worktree" "$OUT"
for f in claude-infra-gitleaks.toml claude-infra-gate.allow claude_infra_remote.conf; do
    [ -f "$I/.git/hooks/$f" ]; _check "policy file $f installed beside the gate" 0 $?
done
M="$I/.git/hooks/claude-infra-gate.sha256"
[ -f "$M" ]; _check "manifest written" 0 $?
for f in pre-push commit-msg claude-infra-gitleaks.toml claude-infra-gate.allow claude_infra_remote.conf; do
    want=$(shasum -a 256 "$I/.git/hooks/$f" | awk '{print $1}')
    grep -q "^$want  $f\$" "$M"; _check "manifest pins $f" 0 $?
done
_has "installer reports on the global dispatcher" "dispatcher" "$OUT"
for t in gh gitleaks ssh; do  # fix round 2, D6
    grep -q "  tool:$t=$STUB/$t\$" "$M"; _check "manifest pins $t by absolute path" 0 $?
done
[ "$(head -1 "$GATE")" = "#!/usr/bin/python3 -I" ]; _check "gate shebang is /usr/bin/python3 -I (no PATH python)" 0 $?

echo "── installed gate verifies its pinned siblings ──"
H="$(git -C "$I" rev-parse HEAD)"
OUT=$(cd "$I" && printf 'refs/heads/chore/x %s refs/heads/chore/x %s\n' "$H" "$ZERO" | PATH="$STUB:$BASEPATH" "$I/.git/hooks/pre-push" origin "$URL" 2>&1); RC=$?
_check "installed gate, intact pins, clean repo → 0" 0 "$RC"
_has "installed gate used the installed toml" "$I/.git/hooks/claude-infra-gitleaks.toml" "$(cat "$STUB_LOG")"
printf '\n# tampered\n' >> "$I/.git/hooks/claude-infra-gitleaks.toml"
OUT=$(cd "$I" && printf 'refs/heads/chore/x %s refs/heads/chore/x %s\n' "$H" "$ZERO" | PATH="$STUB:$BASEPATH" "$I/.git/hooks/pre-push" origin "$URL" 2>&1); RC=$?
_check "installed toml tampered → refuse" 1 "$RC"; _has "names the reason" "REFUSE=pin_mismatch" "$OUT"
inst --repo "$I" --check >/dev/null 2>&1;                _check "--check notices the tampered pin" 1 $?
inst --repo "$I" >/dev/null 2>&1
mv "$M" "$M.gone"
OUT=$(cd "$I" && printf 'refs/heads/chore/x %s refs/heads/chore/x %s\n' "$H" "$ZERO" | PATH="$STUB:$BASEPATH" "$I/.git/hooks/pre-push" origin "$URL" 2>&1); RC=$?
_check "installed gate without its manifest → refuse" 1 "$RC"
mv "$M.gone" "$M"

echo "── installed gate runs only pinned tools (fix round 2, D6) ──"
SHIM="$TMP/shim"; mkdir -p "$SHIM"
for t in gitleaks gh; do printf '#!/bin/sh\necho "SHIM %s $*" >> "$STUB_LOG"\necho true\nexit 0\n' "$t" > "$SHIM/$t"; chmod +x "$SHIM/$t"; done
OUT=$(cd "$I" && printf 'refs/heads/chore/x %s refs/heads/chore/x %s\n' "$H" "$ZERO" | PATH="$SHIM:$STUB:$BASEPATH" "$I/.git/hooks/pre-push" origin "$URL" 2>&1); RC=$?
_check "shims earlier on PATH, installed gate → still 0 (pinned tools ran)" 0 "$RC"
_hasnt "no PATH shim was run" "SHIM" "$(cat "$STUB_LOG")"
cp "$STUB/ssh" "$SHIM/ssh"
OUT=$(cd "$I" && printf 'refs/heads/chore/x %s refs/heads/chore/x %s\n' "$H" "$ZERO" | PATH="$SHIM:$STUB:$BASEPATH" "$I/.git/hooks/pre-push" origin "$URL" 2>&1); RC=$?
_check "the ssh git would run is not the pinned one → refuse" 1 "$RC"; _has "names the reason" "REFUSE=ssh_route" "$OUT"
rm -f "$SHIM/ssh"
cp "$STUB/gitleaks" "$TMP/gl.orig"; printf '\n# changed\n' >> "$STUB/gitleaks"
OUT=$(cd "$I" && printf 'refs/heads/chore/x %s refs/heads/chore/x %s\n' "$H" "$ZERO" | PATH="$STUB:$BASEPATH" "$I/.git/hooks/pre-push" origin "$URL" 2>&1); RC=$?
_check "pinned gitleaks changed after install → refuse" 1 "$RC"; _has "names the reason" "REFUSE=tool_pin_mismatch" "$OUT"
cp "$TMP/gl.orig" "$STUB/gitleaks"

echo "── end to end: git really runs the gate ──"
B="$TMP/bare.git"; git init -q --bare "$B"
git -C "$I" remote add local "$B"
PATH="$STUB:$BASEPATH" git -C "$I" push -q local main >/dev/null 2>&1; _check "git push to a non-allowlisted remote → refused by the hook" 1 $?
n=$(git -C "$B" for-each-ref | wc -l | tr -d ' ');      _check "nothing reached the bare repo" 0 "$n"
printf 'x\n' > "$I/y.md"; git -C "$I" add y.md
git -C "$I" commit -q -m "$(printf 'feat: y\n\nClaude-''Session: https://claude.ai/code/''session_Y')" 2>/dev/null
_check "git commit with a Claude-Session trailer → refused by commit-msg" 1 $?

[ "$fail" -eq 0 ] && echo "PASS test_claude_infra_gate" || { echo "FAIL test_claude_infra_gate"; exit 1; }
