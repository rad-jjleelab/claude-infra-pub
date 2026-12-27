#!/usr/bin/env bash
################################################################################
# project-init.sh — create (or adopt) a project that follows Pattern A′ from its first commit.
#
# Spec: claude-infra specs/SPEC_pattern_a_onboarding.md §1. Driven by /project-init.
#
# Usage:
#   project-init.sh <path> --gh-repo <owner/name> [--adopt] [--conda-env <name>]
#                   [--github] [--hpc] [--dry-run]
#
#   <path>        new project directory (must not be a git repo), or with --adopt an
#                 existing clone, which must be on 'main'
#   --gh-repo     GitHub slug recorded in hpc/project.conf (required; no default slug)
#   --github      ALSO create that repository on GitHub (private), push main, set
#                 squash-only / delete-branch-on-merge / Actions disabled   [network]
#   --hpc         ALSO run hpc/setup_remotes.sh (CHPC and RIS bare remotes)     [network]
#   --dry-run     print every action; change nothing
#
# Local steps never overwrite an existing file; each skip is reported.
# Exit: 0 ok · 1 refused (path state) · 2 usage · 3 a step failed
################################################################################
set -uo pipefail

SELF_DIR="$(cd "$(dirname "$0")" && pwd)"
TK="$SELF_DIR/../hpc-toolkit"
TPL="$TK/templates/project-init"
DEFAULT_BRANCH=main

P=""; GH_REPO=""; ADOPT=0; CONDA_ENV=""; GITHUB=0; HPC=0; DRY=0
while [ $# -gt 0 ]; do
    case "$1" in
        --gh-repo) GH_REPO="${2:-}"; shift 2 ;;
        --gh-repo=*) GH_REPO="${1#*=}"; shift ;;
        --adopt) ADOPT=1; shift ;;
        --conda-env) CONDA_ENV="${2:-}"; shift 2 ;;
        --github) GITHUB=1; shift ;;
        --hpc) HPC=1; shift ;;
        --dry-run) DRY=1; shift ;;
        -h|--help) sed -n '2,21p' "$0"; exit 0 ;;
        -*) echo "project-init: unknown flag: $1" >&2; exit 2 ;;
        *) [ -z "$P" ] && P="$1" || { echo "project-init: extra argument: $1" >&2; exit 2; }; shift ;;
    esac
done
if [ -z "$P" ] || [ -z "$GH_REPO" ]; then
    echo "usage: project-init.sh <path> --gh-repo <owner/name> [--adopt] [--github] [--hpc] [--dry-run]" >&2
    exit 2
fi
case "$GH_REPO" in */*) ;; *) echo "project-init: --gh-repo must be owner/name" >&2; exit 2 ;; esac
case "$P" in /*) ;; *) P="$PWD/$P" ;; esac
NAME="$(basename "$P")"

say() { if [ "$DRY" = 1 ]; then echo "WOULD: $*"; else echo "  $*"; fi; }
run() { say "$*"; [ "$DRY" = 1 ] || "$@" || { echo "✗ step failed: $*" >&2; exit 3; }; }

# ── Preconditions ────────────────────────────────────────────────────────────
IS_REPO=0; git -C "$P" rev-parse --is-inside-work-tree >/dev/null 2>&1 && IS_REPO=1
if [ "$ADOPT" = 1 ]; then
    [ "$IS_REPO" = 1 ] || { echo "✗ --adopt: $P is not a git repository" >&2; exit 1; }
    CUR=$(git -C "$P" branch --show-current)
    if [ "$CUR" != "$DEFAULT_BRANCH" ]; then
        echo "✗ $P is on '${CUR:-(detached)}', not on '$DEFAULT_BRANCH'. Pattern A′ adopts a clone from its default branch:" >&2
        echo "    git -C $P switch $DEFAULT_BRANCH" >&2
        echo "    git -C $P worktree add ../$NAME-${CUR//\//-} $CUR     # the branch keeps its commits" >&2
        exit 1
    fi
else
    if [ "$IS_REPO" = 1 ]; then
        echo "✗ $P is already a git repository; use --adopt to bring it into Pattern A′" >&2; exit 1
    fi
    if [ -d "$P" ] && [ -n "$(ls -A "$P" 2>/dev/null)" ]; then
        echo "✗ $P exists and is not empty; use an empty or new directory (or git init it and --adopt)" >&2; exit 1
    fi
fi

echo "==> project-init: $NAME ($([ "$ADOPT" = 1 ] && echo adopt || echo new)) → $GH_REPO$([ "$DRY" = 1 ] && echo ', dry run')"

# ── Repository and first commit ──────────────────────────────────────────────
if [ "$ADOPT" = 0 ]; then
    run mkdir -p "$P"
    run git -C "$P" init -q -b "$DEFAULT_BRANCH"
fi
if ! git -C "$P" rev-parse -q --verify HEAD >/dev/null 2>&1; then
    run git -C "$P" commit -q --allow-empty --no-verify -m "chore: initialize repository"
fi

# ── Scaffold files (never overwrite) ─────────────────────────────────────────
ADDED=()
render() {  # render <template> <dest>
    local src="$1" dst="$P/$2"
    if [ -e "$dst" ]; then echo "  skip $2 (exists)"; return; fi
    say "write $2"
    [ "$DRY" = 1 ] && return
    mkdir -p "$(dirname "$dst")"
    python3 - "$src" "$dst" "$NAME" "$GH_REPO" "$(date +%Y-%m-%d)" <<'PY'
import sys
src, dst, name, gh, date = sys.argv[1:6]
pid = "".join(c for c in name.upper() if c.isalnum())
text = (open(src).read().replace("__PROJECT_NAME__", name).replace("__PROJECT_ID__", pid)
        .replace("__GH_REPO__", gh).replace("__DATE__", date))
open(dst, "w").write(text)
PY
    ADDED+=("$2")
}
render "$TPL/CLAUDE.md.template" CLAUDE.md
render "$TPL/SPEC_development_workflow.md.template" specs/infrastructure/SPEC_development_workflow.md
render "$TPL/known_issues_detail.md.template" docs/known_issues_detail.md
if [ -e "$P/scripts/build_known_issues_index.py" ]; then
    echo "  skip scripts/build_known_issues_index.py (exists)"
else
    say "write scripts/build_known_issues_index.py"
    if [ "$DRY" = 0 ]; then
        mkdir -p "$P/scripts"; cp "$TPL/build_known_issues_index.py" "$P/scripts/"
        ADDED+=(scripts/build_known_issues_index.py)
    fi
fi
if [ ! -e "$P/docs/known_issues.md" ]; then
    say "generate docs/known_issues.md"
    if [ "$DRY" = 0 ]; then
        (cd "$P" && python3 scripts/build_known_issues_index.py >/dev/null) || { echo "✗ known-issues index failed" >&2; exit 3; }
        ADDED+=(docs/known_issues.md)
    fi
fi

# refs/ is local-only (global CLAUDE.md § Reference Material).
if [ "$DRY" = 1 ] || ! git -C "$P" check-ignore -q refs/pdf/x.pdf 2>/dev/null; then
    if [ -e "$P/.gitignore" ] && grep -qx 'refs/' "$P/.gitignore"; then :; else
        say "add 'refs/' to .gitignore"
        if [ "$DRY" = 0 ]; then
            printf '\n# Reference PDFs and their extractions: local-only, never committed.\nrefs/\n' >> "$P/.gitignore"
            ADDED+=(.gitignore)
        fi
    fi
fi

# ── Toolkit ──────────────────────────────────────────────────────────────────
if [ -d "$P/hpc" ]; then
    echo "  skip toolkit install (hpc/ exists; record its provenance in hpc/.hpc_toolkit_version — mode=hand-ported if ported by hand — before any hpc-toolkit-sync.sh)"
else
    INSTALL=(bash "$TK/install.sh" "$P" --gh-repo "$GH_REPO")
    [ -n "$CONDA_ENV" ] && INSTALL+=(--conda-env "$CONDA_ENV")
    if [ "$DRY" = 1 ]; then
        say "${INSTALL[*]}"
    else
        say "${INSTALL[*]}"
        "${INSTALL[@]}" >/dev/null || { echo "✗ install.sh failed" >&2; exit 3; }
        chmod +x "$P"/hooks/* "$P"/hpc/*.sh 2>/dev/null
        ADDED+=(hpc hooks .github)
        [ -f "$P/ruff.toml" ] && ADDED+=(ruff.toml)
    fi
fi

# Relative hooks path: each worktree runs its own branch's hooks (spec I-3).
HP=$(git -C "$P" config --local --get core.hooksPath 2>/dev/null || true)
if [ -z "$HP" ]; then
    run git -C "$P" config core.hooksPath hooks
elif [ "$HP" != hooks ]; then
    echo "  ⚠ core.hooksPath is '$HP'; Pattern A′ prefers 'hooks' (left unchanged)"
fi

# ── Scaffold commit ──────────────────────────────────────────────────────────
if [ "$DRY" = 0 ] && [ "${#ADDED[@]}" -gt 0 ]; then
    git -C "$P" add -- "${ADDED[@]}"
    if command -v gitleaks >/dev/null 2>&1; then
        (cd "$P" && gitleaks protect --staged --no-banner --redact >/dev/null 2>&1) \
            || { echo "✗ gitleaks flagged the scaffold; nothing committed" >&2; exit 3; }
    fi
    # Hooks are skipped for this one generated commit only: their python gates need the
    # project's conda env, which does not exist yet. gitleaks ran above.
    git -C "$P" commit -q --no-verify -m "chore: Pattern A′ scaffold (project-init)" \
        -m "Toolkit $(cat "$TK/VERSION" 2>/dev/null), PR template, CLAUDE.md, workflow spec, known-issues scaffold, refs/ ignored. claude-infra specs/SPEC_pattern_a_onboarding.md §1." \
        -- "${ADDED[@]}" || { echo "✗ scaffold commit failed" >&2; exit 3; }
    echo "  committed scaffold on $DEFAULT_BRANCH: $(git -C "$P" log --oneline -1)"
fi

# ── Network steps (opt-in) ───────────────────────────────────────────────────
if [ "$GITHUB" = 1 ]; then
    run gh repo create "$GH_REPO" --private --source "$P" --remote origin --push
    run gh api -X PATCH "repos/$GH_REPO" -F allow_squash_merge=true -F allow_merge_commit=false \
        -F allow_rebase_merge=false -F delete_branch_on_merge=true --silent
    run gh api -X PUT "repos/$GH_REPO/actions/permissions" -F enabled=false --silent
fi
if [ "$HPC" = 1 ]; then
    say "(cd $P && bash hpc/setup_remotes.sh)"
    if [ "$DRY" = 0 ]; then (cd "$P" && bash hpc/setup_remotes.sh) || { echo "✗ setup_remotes.sh failed" >&2; exit 3; }; fi
fi

# ── Next steps ───────────────────────────────────────────────────────────────
echo
echo "Next steps:"
[ "$GITHUB" = 1 ] || echo "  - GitHub (private): $(basename "$0") $P --adopt --gh-repo $GH_REPO --github"
[ "$HPC" = 1 ]    || echo "  - CHPC/RIS remotes: $(basename "$0") $P --adopt --gh-repo $GH_REPO --hpc"
echo "  - GitHub PAT on both clusters (operator): pbpaste | HPC_TARGET=<chpc|ris> bash hpc/install_gh_pat.sh"
echo "  - After the first green hpc-ci, protect main (non-strict):"
echo "      gh api -X PUT repos/$GH_REPO/branches/main/protection --input - <<<'{\"required_status_checks\":{\"strict\":false,\"contexts\":[\"hpc-ci\"]},\"enforce_admins\":false,\"required_pull_request_reviews\":null,\"restrictions\":null}'"
echo "  - Start work in a seat, never in the primary: /worktree-push feature/<slug>"

if [ "$DRY" = 0 ]; then
    echo
    bash "$SELF_DIR/pattern-a-doctor.sh" --full -C "$P" || true
fi
exit 0
