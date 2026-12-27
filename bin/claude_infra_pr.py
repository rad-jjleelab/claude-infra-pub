#!/usr/bin/env python3
"""claude_infra_pr.py — open a pull request against claude-infra from a host with no pre-push gate.

Written for the Windows 11 host (Git for Windows, HTTPS remote, no installed gate), where
`hooks/claude-infra-pre-push` cannot run as installed: its shebang, pinned tools and ssh-route
checks are macOS-specific. This script reuses the gate's own scans, so the policy has one home
(DRY), and adds the checks a branch push needs. It is fail-closed: any check that cannot run
refuses. Like the gate, it is accident prevention, not a security boundary.

It refuses unless ALL of:
  1. the checkout is a claude-infra clone: `origin` fetches from the repository named by
     GITHUB_REPO in origin/<base>:bin/claude_infra_remote.conf (https or ssh spelling);
  2. the current branch is a named branch other than <base>, its working tree is clean, and it
     is ahead of a freshly fetched origin/<base> by at least one commit, with no merge needed;
  3. no transport rerouting is configured (`url.*.insteadOf`, GIT_SSH*, GIT_PROXY_COMMAND,
     core.sshCommand);
  4. the repository has the visibility pinned as EXPECTED_VISIBILITY in the base branch's conf
     (absent = private). Private: an anonymous `git ls-remote` is refused for lack of
     credentials while an authenticated one succeeds. Public: the anonymous probe succeeds.
     Either way, when gh is signed in, `gh api` must report that visibility, full_name exactly
     GITHUB_REPO and fork false (DRAFT 2026-12-20, operator review pending);
  5. gitleaks passes over the pushed range and the pushed tree, and the gate's mandate scan
     (emails, Claude session URLs and trailers, keys, account fields, subject labels, denylisted
     paths, binary files) finds nothing in origin/<base>..HEAD.

The gate, its gitleaks config and its waiver file are read from origin/<base>, never from the
working tree or the branch being pushed: a branch cannot relax the policy it is judged by.

It then pushes HEAD to refs/heads/<branch> at the repository's canonical HTTPS URL, named
explicitly (so `origin`'s push URL may stay disabled), never forced, never to <base>. With gh
signed in it opens a draft PR; otherwise it prints the compare URL to open in a browser.

Usage (from the branch's worktree, with the claude-infra env's interpreter):
    python bin/claude_infra_pr.py --dry-run          # every check, no push
    python bin/claude_infra_pr.py --title "..."      # check, push, open the PR
Standard library only (Python >= 3.9).
"""
from __future__ import annotations

import argparse
import importlib.machinery
import importlib.util
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

GATE_FILES = ("hooks/claude-infra-pre-push", "hooks/claude-infra-gitleaks.toml",
              "hooks/claude-infra-gate.allow")
CONF = "bin/claude_infra_remote.conf"
REROUTE_ENV = ("GIT_SSH", "GIT_SSH_COMMAND", "GIT_SSH_VARIANT", "GIT_PROXY_COMMAND")
NO_CRED_MARKERS = ("could not read username", "authentication failed", "repository not found",
                   "terminal prompts disabled")
BRANCH_OK = re.compile(r"[A-Za-z0-9][A-Za-z0-9._/-]{0,99}")


def die(reason: str, detail: str) -> None:
    print(f"\nclaude_infra_pr: REFUSING.\n   {detail}", file=sys.stderr)
    print(f"REFUSE={reason}", file=sys.stderr)
    sys.exit(1)


def run(*args: str, env: dict[str, str] | None = None, timeout: int = 120
        ) -> subprocess.CompletedProcess[str]:
    return subprocess.run(list(args), capture_output=True, encoding="utf-8", errors="replace",
                          env=env, timeout=timeout)


def git(*args: str) -> str:
    r = run("git", *args)
    if r.returncode != 0:
        die("git_error", f"git {' '.join(args[:3])} failed: {r.stderr.strip()[:300]}")
    return r.stdout.strip()


def parse_conf(text: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def repo_urls(repo: str) -> tuple[str, tuple[str, ...]]:
    """(canonical HTTPS push URL, every accepted spelling of origin's fetch URL)."""
    https = f"https://github.com/{repo}.git"
    return https, (https, https[:-4], f"git@github.com:{repo}.git",
                   f"ssh://git@github.com/{repo}.git")


def no_reroute() -> None:
    for var in REROUTE_ENV:
        if os.environ.get(var):
            die("transport_rerouted", f"{var} is set.")
    r = run("git", "config", "--get-regexp", r"^(url\..*\.(pushinsteadof|insteadof)|core\.sshcommand)$")
    if r.stdout.strip():
        die("transport_rerouted", "git config rewrites URLs or the ssh command: "
            + ", ".join(line.split()[0] for line in r.stdout.splitlines()))


def check_visibility(url: str, repo: str, want: str) -> str:
    """Refuse unless the repository has visibility `want`. Returns how that was established."""
    if want not in ("private", "public"):
        die("no_allowlist", f"EXPECTED_VISIBILITY must be private or public (got {want!r}).")
    anon_env = dict(os.environ, GIT_TERMINAL_PROMPT="0", GCM_INTERACTIVE="never", GIT_ASKPASS="",
                    SSH_ASKPASS="")
    anon = run("git", "-c", "credential.helper=", "-c", "core.askPass=", "ls-remote", url, "HEAD",
               env=anon_env, timeout=60)
    if want == "public":
        if anon.returncode != 0:
            die("not_public", f"{repo} refused an anonymous request, but the conf expects it to "
                f"be public: {anon.stderr.strip()[:200]}")
        how = "anonymous access works"
    else:
        if anon.returncode == 0:
            die("not_private", f"{repo} answered an anonymous request: it is public, but the conf "
                "expects private. If that is intended, the operator sets EXPECTED_VISIBILITY.")
        if not any(m in anon.stderr.lower() for m in NO_CRED_MARKERS):
            die("visibility_unchecked", "the anonymous probe failed for a reason other than "
                f"missing credentials (network?): {anon.stderr.strip()[:200]}")
        auth = run("git", "ls-remote", url, "HEAD", env=dict(os.environ, GIT_TERMINAL_PROMPT="0"),
                   timeout=60)
        if auth.returncode != 0:
            die("visibility_unchecked", "the authenticated probe failed, so the anonymous refusal "
                f"proves nothing: {auth.stderr.strip()[:200]}")
        how = "anonymous access refused"
    gh = shutil.which("gh")
    if gh and run(gh, "auth", "status").returncode == 0:
        r = run(gh, "api", f"repos/{repo}", "--jq",
                '[.visibility, .full_name, (.fork | tostring)] | join(" ")', timeout=60)
        got = r.stdout.split()
        if r.returncode != 0 or got != [want, repo, "false"]:
            die(f"not_{want}" if len(got) == 3 and got[0] != want else "repo_identity",
                f"gh api repos/{repo} did not report {want}, full_name {repo}, fork false "
                f"(got {r.stdout.strip()!r}, rc={r.returncode}).")
        how += f"; gh api {want}, not a fork"
    return how


def load_trusted_gate(base_ref: str, tmp: Path):
    """Materialise the gate and its policy from <base_ref> and import the gate as a module."""
    for rel in GATE_FILES:
        r = subprocess.run(["git", "show", f"{base_ref}:{rel}"], capture_output=True)
        if r.returncode != 0:
            die("gate_missing", f"{base_ref}:{rel} is not readable.")
        (tmp / Path(rel).name).write_bytes(r.stdout)
    path = str(tmp / "claude-infra-pre-push")
    loader = importlib.machinery.SourceFileLoader("claude_infra_gate", path)
    spec = importlib.util.spec_from_loader("claude_infra_gate", loader)
    if spec is None:
        die("gate_missing", "could not load the gate module.")
    gate = importlib.util.module_from_spec(spec)
    loader.exec_module(gate)
    return gate


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--dry-run", action="store_true", help="run every check; push nothing")
    ap.add_argument("--base", default="main", help="base branch (default: main)")
    ap.add_argument("--title", help="PR title (default: the tip commit's subject)")
    ap.add_argument("--body", default="", help="PR body")
    ap.add_argument("--ready", action="store_true", help="open the PR ready, not as a draft")
    args = ap.parse_args(argv[1:])
    for stream in (sys.stdout, sys.stderr):  # the gate prints non-ASCII; cp1252 consoles cannot
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", errors="replace")

    top = git("rev-parse", "--show-toplevel")
    os.chdir(top)
    no_reroute()

    # 1. identity of the checkout, from the conf on the remote's base branch
    git("fetch", "--quiet", "origin", f"+refs/heads/{args.base}:refs/remotes/origin/{args.base}")
    base_ref = f"refs/remotes/origin/{args.base}"
    conf = parse_conf(git("show", f"{base_ref}:{CONF}"))
    repo = conf.get("GITHUB_REPO", "")
    if not re.fullmatch(r"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+", repo):
        die("no_allowlist", f"{base_ref}:{CONF} has no usable GITHUB_REPO.")
    push_url, accepted = repo_urls(repo)
    fetch_url = git("remote", "get-url", "origin")
    if fetch_url not in accepted:
        die("not_claude_infra", f"origin fetches from {fetch_url!r}, not {repo}.")

    # 2. the branch
    branch = git("branch", "--show-current")
    if not branch or not BRANCH_OK.fullmatch(branch):
        die("bad_branch", f"not on a pushable named branch (got {branch!r}).")
    if branch in (args.base, conf.get("DEFAULT_BRANCH", conf.get("ALLOWED_BRANCH", "main"))):
        die("base_branch", f"{branch} is the base branch: this script only pushes PR branches.")
    if git("status", "--porcelain"):
        die("dirty_tree", "the working tree has uncommitted changes; commit or stash them, so "
            "what is scanned is what you reviewed.")
    head = git("rev-parse", "HEAD")
    base = git("rev-parse", base_ref)
    if run("git", "merge-base", "--is-ancestor", base, head).returncode != 0:
        die("behind_base", f"{branch} does not contain origin/{args.base}; rebase or merge first.")
    rng = f"{base}..{head}"
    n = int(git("rev-list", "--count", rng))
    if n == 0:
        die("nothing_to_push", f"{branch} has no commits beyond origin/{args.base}.")

    # 4. visibility, as the base branch's conf pins it
    how = check_visibility(push_url, repo, conf.get("EXPECTED_VISIBILITY", "private"))

    # 5. scans, with the policy from the base branch
    with tempfile.TemporaryDirectory(prefix="claude-infra-pr-") as tmp:
        gate = load_trusted_gate(base_ref, Path(tmp))
        if hasattr(gate, "configure"):  # a base gate with site values in the conf
            gate.configure(conf)
        gate.run_gitleaks(top, head, [rng])
        try:  # a base-branch gate from before branch-name scanning takes no `branch`
            findings = gate.mandate_scan(head, [rng], branch=branch)
        except TypeError:
            findings = gate.mandate_scan(head, [rng])
        gate.report(findings)

    print(f"checks passed: {repo} ({how}); {n} commit(s) on {branch}; gitleaks and mandate scan "
          "clean.")
    compare = f"https://github.com/{repo}/compare/{args.base}...{branch}?expand=1"
    if args.dry_run:
        print(f"dry run: nothing pushed. Would push {head[:10]} to refs/heads/{branch}.")
        return 0

    # push: explicit URL, explicit ref, no force
    r = subprocess.run(["git", "push", push_url, f"{head}:refs/heads/{branch}"])
    if r.returncode != 0:
        die("push_failed", f"git push exited {r.returncode} (a non-fast-forward is never forced).")
    run("git", "fetch", "--quiet", "origin", f"+refs/heads/{branch}:refs/remotes/origin/{branch}")

    gh = shutil.which("gh")
    if gh and run(gh, "auth", "status").returncode == 0:
        if run(gh, "pr", "view", branch, "--repo", repo).returncode == 0:
            print(f"pushed; the PR for {branch} already exists and now includes {head[:10]}.")
            return 0
        title = args.title or git("log", "-1", "--format=%s", head)
        cmd = [gh, "pr", "create", "--repo", repo, "--base", args.base, "--head", branch,
               "--title", title, "--body", args.body]
        if not args.ready:
            cmd.append("--draft")
        if subprocess.run(cmd).returncode == 0:
            return 0
        print("gh pr create failed; open the PR in a browser instead:", file=sys.stderr)
    print(f"pushed. Open the pull request here:\n  {compare}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
