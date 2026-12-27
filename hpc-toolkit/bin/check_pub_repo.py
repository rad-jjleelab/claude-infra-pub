#!/usr/bin/env python3
"""Public-repository scanner: identifiers, user paths and site values in paths and content.

Built once in claude-infra's hpc-toolkit (operator rulings pmod-infra P-7 and pvc-infra P-5,
2026-12-22: "Once in hpc-toolkit") and installed into every repository that is published, as
``hpc/check_pub_repo.py``. Contract: idif2026 ``SPEC_idif2026_pub`` AC 4.1 and AC 4.2.

What it flags, in file **paths** and file **content**:

- ``subject-code``  a six-digit subject code of the form 108 followed by three digits, bare or
  with ``sub-``;
- ``session-date``  ``ses-`` followed by eight digits (a scan date in a session label);
- ``cohort[i]``     each regex in the project's ``PUB_SCAN_COHORT_PATTERNS`` (other cohorts);
- ``user-home``     ``/Users/<name>``, ``/home/<name>`` and ``C:\\Users\\<name>``, except the names
  in ``PUB_SCAN_ALLOWED_HOMES`` (default: ``Shared``);
- ``noreply-other`` a GitHub noreply address other than those in ``PUB_SCAN_ALLOWED_AUTHORS``;
- ``site:<KEY>#i``  each literal in a ``SENSITIVE_PATTERNS*`` key of the real site files, when
  they exist (below).

In ``--push`` mode it also scans commit messages, and flags an author or committer address that
is not an allowed noreply address (``author-email``, ``noreply-other``).

The built-in patterns need no overlay, so the check runs on every seat. Site patterns come only
from the REAL site files, ``~/.config/claude-infra/site.conf`` and
``~/.config/claude-infra/projects/<project>/site.conf``. ``CLAUDE_INFRA_SITE_CONF`` is ignored on
purpose: test suites point it at fixtures, and a scanner fed fixture patterns passes vacuously.
``PUB_SCAN_SITE_CONF`` and ``PUB_SCAN_PROJECT_SITE_CONF`` name other real files when a host keeps
them elsewhere. The output always has one separate line, ``site patterns: N applied`` or
``site patterns: unmeasured (<reason>)``.

Matched text is never printed: a hit names the pattern, the path (with the match masked as
``«pattern»``) and the line. Site values never appear in the output.

Modes
-----
``--staged``             pre-commit: the paths and content staged in the index.
``--push REMOTE``        pre-push: reads the hook's ref lines on stdin and scans every commit not
                         already on REMOTE (paths, content, message, identities).
``--report [--rev REV | --dir PATH] [--json OUT]``
                         AC 4.2: a full tree (default ``HEAD``) or a plain directory; per-pattern
                         hit counts over paths and content, and the binaries it could not scan.

Exit codes: 0 clean, 1 hits, 2 could not run (fail closed).

Per-project configuration (``hpc/project.conf``; an exported variable of the same name wins)
---------------------------------------------------------------------------------------------
``PUB_SCAN``                  ``1`` makes the toolkit hooks run this scanner.
``PUB_SCAN_ALLOWED_AUTHORS``  accepted noreply addresses (space-separated).
``PUB_SCAN_COHORT_PATTERNS``  Python regexes for other cohorts' codes (space-separated).
``PUB_SCAN_EXCLUDE``          globs of paths skipped entirely (``dir/`` means the subtree);
                              always counted in the summary.
``PUB_SCAN_ALLOWED_HOMES``    names allowed after ``/Users/`` or ``/home/`` (default ``Shared``).
``PUB_SCAN_SITE_PROJECT``     overlay project directory name (default ``PROJECT_NAME``).
``PUB_SCAN_MAX_BYTES``        larger files are listed as not scanned (default 50000000).

Standard library only, Python 3.7+, so it runs on any seat without the project environment.
"""

from __future__ import annotations

import argparse
import bisect
import fnmatch
import json
import os
import re
import shlex
import subprocess
import sys
from dataclasses import dataclass, field
from pathlib import Path
from typing import Callable, Dict, List, Optional, Sequence, Tuple

EXIT_CLEAN, EXIT_HITS, EXIT_ERROR = 0, 1, 2
ZERO_SHA = "0" * 40
SNIFF_BYTES = 8000  # git's own binary heuristic: a NUL in the first 8000 bytes
MIN_SITE_PATTERN = 3  # a shorter literal would match almost anything
MAX_LISTED_HITS = 200

CONF_KEYS = ("PROJECT_NAME", "PUB_SCAN_ALLOWED_AUTHORS", "PUB_SCAN_COHORT_PATTERNS",
             "PUB_SCAN_EXCLUDE", "PUB_SCAN_ALLOWED_HOMES", "PUB_SCAN_SITE_PROJECT",
             "PUB_SCAN_MAX_BYTES")
SITE_KEY = re.compile(r"SENSITIVE_PATTERNS(?:_[A-Za-z0-9_]+)?")
ASSIGN = re.compile(r"^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$")
REF = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?:(:?-)([^${}]*))?\}"
                 r"|\$([A-Za-z_][A-Za-z0-9_]*)")
NOREPLY_DOMAIN = "users.noreply.github.com"
WEB_FLOW = "noreply@github.com"  # GitHub's own committer address for web merges


class ScanError(Exception):
    """The scan could not run; the caller exits 2."""


# ── configuration ────────────────────────────────────────────────────────────────────────────
def expand(val: str, scope: Dict[str, str], key: str, strict: bool) -> str:
    """Expand ``${VAR}``, ``${VAR:-d}``, ``${VAR-d}`` and ``$VAR`` as bash would, from ``scope``.

    Unset names expand to empty, as in bash. Nested defaults expand inside out. With ``strict``,
    any ``$`` left over (``$(cmd)``, ``${VAR#x}``, …) stops the scan: the scanner evaluates no
    other shell, and a half-expanded value would be a wrong pattern."""
    def sub(m: "re.Match[str]") -> str:
        name = m.group(1) or m.group(4)
        cur = scope.get(name)
        op = m.group(2)
        if op is not None and (cur is None or (op == ":-" and cur == "")):
            return m.group(3)
        return cur or ""

    for _ in range(8):  # one pass per nesting level
        new = REF.sub(sub, val)
        if new == val:
            break
        val = new
    if strict and "$" in val:
        raise ScanError(f"{key}= uses shell the scanner does not evaluate (only ${{VAR}}, "
                        f"${{VAR:-default}} and $VAR)")
    return val


def parse_assignments(text: str, want: Callable[[str], bool],
                      scope: Optional[Dict[str, str]] = None,
                      strict: bool = False) -> Dict[str, str]:
    """``KEY=value`` lines of a bash fragment, evaluated in order without executing it.

    Variable references expand against ``scope`` (the environment plus every earlier assignment,
    including those of a file parsed before with the same ``scope``), so ``KEY="${KEY:-value}"``
    yields ``value`` and a key composed of other keys yields their values. Lines of keys for
    which ``want`` is false are evaluated best-effort and never stop the scan. ``strict``: a
    wanted value with shell left unexpanded stops the scan (site patterns)."""
    scope = dict(os.environ) if scope is None else scope
    out: Dict[str, str] = {}
    for line in text.splitlines():
        m = ASSIGN.match(line)
        if not m:
            continue
        key, raw = m.groups()
        wanted = bool(want(key))
        try:
            words = shlex.split(raw, comments=True)
        except ValueError as exc:
            if wanted:
                raise ScanError(f"cannot parse {key}= ({exc})") from exc
            continue
        try:
            val = expand(" ".join(words), scope, key, strict=wanted and strict)
        except ScanError:
            if wanted:
                raise
            continue
        scope[key] = val
        if wanted:
            out[key] = val
    return out


@dataclass
class Config:
    """Per-project settings: ``hpc/project.conf``, overridden by the environment."""

    project: str = ""
    allowed_authors: frozenset = frozenset()
    cohort: List[str] = field(default_factory=list)
    exclude: List[str] = field(default_factory=list)
    allowed_homes: frozenset = frozenset({"Shared"})
    site_project: str = ""
    max_bytes: int = 50_000_000

    @classmethod
    def load(cls, root: Optional[Path], env: Dict[str, str]) -> "Config":
        vals: Dict[str, str] = {}
        conf = root / "hpc" / "project.conf" if root else None
        if conf and conf.is_file():
            try:
                text = conf.read_text(errors="replace")
            except OSError as exc:
                raise ScanError(f"cannot read hpc/project.conf ({exc})") from exc
            vals = parse_assignments(text, lambda k: k in CONF_KEYS)
        for k in CONF_KEYS:
            if k in env:
                vals[k] = env[k]
        cfg = cls()
        cfg.project = vals.get("PROJECT_NAME", "")
        cfg.allowed_authors = frozenset(a.lower() for a in vals.get(
            "PUB_SCAN_ALLOWED_AUTHORS", "").split())
        cfg.cohort = vals.get("PUB_SCAN_COHORT_PATTERNS", "").split()
        cfg.exclude = vals.get("PUB_SCAN_EXCLUDE", "").split()
        if "PUB_SCAN_ALLOWED_HOMES" in vals:
            cfg.allowed_homes = frozenset(vals["PUB_SCAN_ALLOWED_HOMES"].split()) | {"Shared"}
        cfg.site_project = vals.get("PUB_SCAN_SITE_PROJECT", "") or cfg.project
        if vals.get("PUB_SCAN_MAX_BYTES"):
            try:
                cfg.max_bytes = int(vals["PUB_SCAN_MAX_BYTES"])
            except ValueError as exc:
                raise ScanError("PUB_SCAN_MAX_BYTES is not an integer") from exc
        return cfg

    def excluded(self, path: str) -> bool:
        for pat in self.exclude:
            if pat.endswith("/"):
                if path.startswith(pat):
                    return True
            elif fnmatch.fnmatchcase(path, pat) or fnmatch.fnmatchcase(path.rsplit("/", 1)[-1],
                                                                        pat):
                return True
        return False


@dataclass
class Site:
    """Site patterns from the real site files, or the reason there are none."""

    state: str = "unmeasured"
    reason: str = "scan did not run"
    patterns: List[Tuple[str, str]] = field(default_factory=list)  # (id, literal)

    def line(self) -> str:
        if self.state == "applied":
            return f"site patterns: {len(self.patterns)} applied ({self.reason})"
        return f"site patterns: unmeasured ({self.reason})"


def _tilde(p: Path) -> str:
    try:
        return "~/" + str(p.relative_to(Path.home()))
    except ValueError:
        return str(p)


def load_site(cfg: Config, env: Dict[str, str]) -> Site:
    """Literal ``SENSITIVE_PATTERNS*`` values from the shared and the project site file."""
    base = Path.home() / ".config" / "claude-infra"
    shared = Path(env["PUB_SCAN_SITE_CONF"]) if env.get("PUB_SCAN_SITE_CONF") \
        else base / "site.conf"
    files: List[Tuple[str, Path]] = [("", shared)]
    if env.get("PUB_SCAN_PROJECT_SITE_CONF"):
        files.append((cfg.site_project or "project", Path(env["PUB_SCAN_PROJECT_SITE_CONF"])))
    elif cfg.site_project:
        files.append((cfg.site_project, base / "projects" / cfg.site_project / "site.conf"))

    present = [(tag, p) for tag, p in files if p.is_file()]
    if not present:
        return Site("unmeasured", "no site file: " + ", ".join(_tilde(p) for _, p in files))
    seen: Dict[str, str] = {}
    scope = dict(os.environ)  # shared file first, then the project file, as config.sh sources them
    for tag, path in present:
        try:
            text = path.read_text(errors="replace")
        except OSError as exc:
            raise ScanError(f"cannot read site file {_tilde(path)} ({exc.strerror})") from exc
        for key, val in parse_assignments(text, SITE_KEY.fullmatch, scope,
                                             strict=True).items():
            for i, lit in enumerate((t for t in re.split(r"[,\s]+", val) if t), 1):
                pid = f"site:{tag + ':' if tag else ''}{key}#{i}"
                if len(lit) < MIN_SITE_PATTERN:
                    raise ScanError(f"site pattern {pid} is shorter than {MIN_SITE_PATTERN} "
                                    f"characters")
                seen.setdefault(lit, pid)
    where = ", ".join(_tilde(p) for _, p in present)
    if not seen:
        return Site("unmeasured", f"no SENSITIVE_PATTERNS* keys in {where}")
    return Site("applied", where, [(pid, lit) for lit, pid in seen.items()])


# ── rules ────────────────────────────────────────────────────────────────────────────────────
@dataclass
class Rule:
    id: str
    regex: "re.Pattern[str]"
    allow: Optional[Callable[["re.Match[str]"], bool]] = None

    def find(self, text: str):
        for m in self.regex.finditer(text):
            if self.allow is None or not self.allow(m):
                yield m


BUILTIN_IDS = ("subject-code", "session-date", "user-home", "noreply-other")


def build_rules(cfg: Config, site: Site) -> List[Rule]:
    rules = [
        Rule("subject-code", re.compile(r"(?<![0-9])(?:sub-)?108[0-9]{3}(?![0-9])")),
        Rule("session-date", re.compile(r"ses-[0-9]{8}")),
        Rule("user-home",
             re.compile(r"(?<![A-Za-z0-9_.\-/\\])(?:[A-Za-z]:)?[/\\](?:Users|home)[/\\]"
                        r"(?P<name>[A-Za-z0-9._\-]+)"),
             lambda m: m.group("name") in cfg.allowed_homes),
        Rule("noreply-other",
             re.compile(r"[A-Za-z0-9][A-Za-z0-9._%+\-]*@" + re.escape(NOREPLY_DOMAIN), re.I),
             lambda m: m.group(0).lower() in cfg.allowed_authors),
    ]
    for i, pat in enumerate(cfg.cohort, 1):
        try:
            rules.append(Rule(f"cohort[{i}]", re.compile(pat)))
        except re.error as exc:
            raise ScanError(f"PUB_SCAN_COHORT_PATTERNS entry {i} is not a regex ({exc})") from exc
    rules += [Rule(pid, re.compile(re.escape(lit))) for pid, lit in site.patterns]
    return rules


# ── findings ─────────────────────────────────────────────────────────────────────────────────
@dataclass
class Hit:
    rule: str
    kind: str  # path | content | message | identity
    where: str  # masked path, or a commit
    line: Optional[int] = None
    commit: Optional[str] = None

    def render(self) -> str:
        loc = self.where + (f":{self.line}" if self.line else "")
        if self.commit and self.kind == "content":
            loc += f" (commit {self.commit[:9]})"
        return f"  HIT {self.rule:<16} {self.kind:<8} {loc}"


def mask(text: str, rules: Sequence[Rule]) -> Tuple[str, List[str]]:
    """``text`` with every match replaced by ``«rule»``, and the ids that matched."""
    spans: List[Tuple[int, int, str]] = []
    for r in rules:
        spans += [(m.start(), m.end(), r.id) for m in r.find(text)]
    spans.sort()
    out, pos, ids = [], 0, []
    for s, e, rid in spans:
        ids.append(rid)
        if s < pos:
            continue
        out += [text[pos:s], f"«{rid}»"]
        pos = e
    out.append(text[pos:])
    return "".join(out), ids


@dataclass
class Item:
    """One file to scan: a git blob or a file on disk."""

    path: str
    sha: Optional[str] = None
    disk: Optional[Path] = None
    commit: Optional[str] = None
    special: str = ""  # "submodule" | "symlink-disk"


@dataclass
class Result:
    mode: str
    target: str
    rules: List[Rule]
    hits: List[Hit] = field(default_factory=list)
    paths: int = 0
    content: int = 0
    binaries: List[str] = field(default_factory=list)
    unscanned: List[str] = field(default_factory=list)  # too large, submodules
    excluded: List[str] = field(default_factory=list)
    commits: Optional[int] = None

    def scan_text(self, text: str, path_masked: str, kind: str = "content",
                  commit: Optional[str] = None) -> None:
        starts = [0] + [i + 1 for i, c in enumerate(text) if c == "\n"]
        for r in self.rules:
            for m in r.find(text):
                line = bisect.bisect_right(starts, m.start())
                self.hits.append(Hit(r.id, kind, path_masked, line, commit))


# ── git plumbing ─────────────────────────────────────────────────────────────────────────────
def git(root: Path, *args: str, stdin: Optional[bytes] = None) -> bytes:
    try:
        p = subprocess.run(["git", "-C", str(root), *args], input=stdin,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    except OSError as exc:
        raise ScanError(f"git not runnable ({exc})") from exc
    if p.returncode != 0:
        err = p.stderr.decode(errors="replace").strip().splitlines()
        raise ScanError(f"git {args[0]} failed: {err[-1] if err else p.returncode}")
    return p.stdout


def toplevel(cwd: Path) -> Path:
    return Path(git(cwd, "rev-parse", "--show-toplevel").decode().strip())


def parse_raw(out: bytes, header_commits: bool = False) -> List[Item]:
    """Items from ``--raw -z --no-renames`` output (diff, diff-tree [--stdin])."""
    toks = out.split(b"\0")
    items: List[Item] = []
    commit: Optional[str] = None
    i = 0
    while i < len(toks):
        tok = toks[i].decode(errors="replace").strip()
        i += 1
        if not tok:
            continue
        if not tok.startswith(":"):
            if header_commits:
                commit = tok.split()[0]
            continue
        meta = tok[1:].split()
        path = toks[i].decode(errors="surrogateescape") if i < len(toks) else ""
        i += 1
        new_mode, new_sha, status = meta[1], meta[3], meta[4]
        if status.startswith("D") or new_sha == ZERO_SHA:
            continue
        items.append(Item(path, new_sha, commit=commit,
                          special="submodule" if new_mode == "160000" else ""))
    return items


def read_blobs(root: Path, shas: Sequence[str], max_bytes: int) -> Dict[str, Optional[bytes]]:
    """Blob bytes by sha (``None`` when larger than ``max_bytes``), through one cat-file each."""
    uniq = list(dict.fromkeys(shas))
    if not uniq:
        return {}
    sizes: Dict[str, int] = {}
    for line in git(root, "cat-file", "--batch-check",
                    stdin=("\n".join(uniq) + "\n").encode()).decode().splitlines():
        parts = line.split()
        if len(parts) < 3 or parts[1] == "missing":
            raise ScanError(f"object {parts[0] if parts else '?'} is missing")
        sizes[parts[0]] = int(parts[2])
    want = [s for s in uniq if sizes[s] <= max_bytes]
    out: Dict[str, Optional[bytes]] = {s: None for s in uniq if s not in want}
    if want:
        data = git(root, "cat-file", "--batch", stdin=("\n".join(want) + "\n").encode())
        pos = 0
        for sha in want:
            nl = data.index(b"\n", pos)
            size = int(data[pos:nl].split()[2])
            out[sha] = data[nl + 1:nl + 1 + size]
            pos = nl + 1 + size + 1
    return out


def scan_items(res: Result, cfg: Config, root: Optional[Path], items: List[Item]) -> None:
    kept: List[Item] = []
    seen_paths = set()
    for it in items:
        if cfg.excluded(it.path):
            if it.path not in res.excluded:
                res.excluded.append(it.path)
            continue
        kept.append(it)
        if it.path not in seen_paths:
            seen_paths.add(it.path)
            res.paths += 1
            masked, ids = mask(it.path, res.rules)
            res.hits += [Hit(rid, "path", masked, None, it.commit) for rid in ids]
    blobs = read_blobs(root, [i.sha for i in kept if i.sha and not i.special],
                       cfg.max_bytes) if root else {}
    done = set()
    for it in kept:
        key = it.sha or str(it.disk)
        if key in done:
            continue
        done.add(key)
        masked, _ = mask(it.path, res.rules)
        if it.special == "submodule":
            res.unscanned.append(f"{masked} (submodule)")
            continue
        if it.disk is not None:
            try:
                if it.disk.is_symlink():
                    data: Optional[bytes] = os.readlink(it.disk).encode(errors="surrogateescape")
                elif it.disk.stat().st_size > cfg.max_bytes:
                    data = None
                else:
                    data = it.disk.read_bytes()
            except OSError as exc:
                raise ScanError(f"cannot read {masked} ({exc.strerror})") from exc
        else:
            data = blobs.get(it.sha or "")
        if data is None:
            res.unscanned.append(f"{masked} (larger than {cfg.max_bytes} bytes)")
            continue
        if b"\0" in data[:SNIFF_BYTES]:
            res.binaries.append(masked)
            continue
        res.content += 1
        res.scan_text(data.decode("utf-8", errors="replace"), masked, commit=it.commit)


# ── modes ────────────────────────────────────────────────────────────────────────────────────
def staged_items(root: Path) -> List[Item]:
    return parse_raw(git(root, "diff", "--cached", "--raw", "--no-abbrev", "-z",
                         "--no-renames", "--diff-filter=ACMRT"))


def tree_items(root: Path, rev: str) -> List[Item]:
    items = []
    for rec in git(root, "ls-tree", "-r", "-z", "--full-tree", rev).split(b"\0"):
        if not rec:
            continue
        meta, path = rec.split(b"\t", 1)
        mode, typ, sha = meta.decode().split()
        items.append(Item(path.decode(errors="surrogateescape"), sha,
                          special="submodule" if typ == "commit" else ""))
    return items


def dir_items(base: Path) -> List[Item]:
    if not base.is_dir():
        raise ScanError(f"{base} is not a directory")
    items = []
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames if d != ".git"
                             and not (Path(dirpath) / d).is_symlink())
        for d in os.listdir(dirpath):
            if (Path(dirpath) / d).is_symlink() and (Path(dirpath) / d).is_dir():
                filenames.append(d)
        for f in sorted(set(filenames)):
            p = Path(dirpath) / f
            items.append(Item(p.relative_to(base).as_posix(), disk=p))
    return items


def push_commits(root: Path, remote: str, lines: Sequence[str]) -> List[str]:
    commits: List[str] = []
    for line in lines:
        parts = line.split()
        if len(parts) < 4 or parts[1] == ZERO_SHA:
            continue
        local_sha, remote_sha = parts[1], parts[3]
        args = ["rev-list", local_sha, "--not"]
        if remote_sha != ZERO_SHA and subprocess.run(
                ["git", "-C", str(root), "cat-file", "-e", remote_sha + "^{commit}"],
                stderr=subprocess.DEVNULL).returncode == 0:
            args.append(remote_sha)
        if remote:
            args.append(f"--remotes={remote}")
        commits += git(root, *args).decode().split()
    return list(dict.fromkeys(commits))


def scan_push(res: Result, cfg: Config, root: Path, commits: List[str]) -> None:
    res.commits = len(commits)
    if not commits:
        return
    stdin = ("\n".join(commits) + "\n").encode()
    raw = git(root, "diff-tree", "--stdin", "-r", "-m", "--root", "--raw", "--no-abbrev", "-z",
              "--no-renames", "--diff-filter=ACMRT", stdin=stdin)
    scan_items(res, cfg, root, parse_raw(raw, header_commits=True))
    meta = git(root, "log", "--no-walk=unsorted", "--stdin",
               "--format=%H%x00%ae%x00%ce%x00%B%x00%x01", stdin=stdin)
    for rec in meta.split(b"\x01"):
        fields = rec.lstrip(b"\n").split(b"\0")
        if len(fields) < 4:
            continue
        sha, ae, ce, body = (f.decode(errors="replace") for f in fields[:4])
        where = f"commit {sha[:9]}"
        for role, addr in (("author", ae), ("committer", ce)):
            a = addr.strip().lower()
            if a in cfg.allowed_authors or a == WEB_FLOW:
                continue
            rid = "noreply-other" if a.endswith("@" + NOREPLY_DOMAIN) else "author-email"
            res.hits.append(Hit(rid, "identity", f"{where} {role}"))
        res.scan_text(body, where, kind="message")


# ── output ───────────────────────────────────────────────────────────────────────────────────
def summary(res: Result, cfg: Config) -> str:
    n_cohort = len(cfg.cohort)
    head = f"pub-scan {res.mode}: "
    if res.commits is not None:
        head += f"{res.commits} commit{'' if res.commits == 1 else 's'}, "
    return (head + f"scanned {res.paths} paths, {res.content} files' content "
            f"({len(res.binaries)} binary not scanned, {len(res.unscanned)} other not scanned, "
            f"{len(res.excluded)} excluded); "
            f"patterns applied: {len(BUILTIN_IDS)} built-in, {n_cohort} cohort")


def report_table(res: Result) -> List[str]:
    ids = [r.id for r in res.rules] + (["author-email"] if res.commits is not None else [])
    width = max(len(i) for i in ids + ["pattern"]) + 2
    rows = [f"{'pattern':<{width}}{'paths':>7}{'content':>9}"]
    for rid in ids:
        np_ = sum(1 for h in res.hits if h.rule == rid and h.kind == "path")
        nc = sum(1 for h in res.hits if h.rule == rid and h.kind != "path")
        rows.append(f"{rid:<{width}}{np_:>7}{nc:>9}")
    return rows


def write_json(path: str, res: Result, site: Site) -> None:
    ids = [r.id for r in res.rules] + (["author-email"] if res.commits is not None else [])
    doc = {
        "mode": res.mode, "target": res.target, "commits": res.commits,
        "paths_scanned": res.paths, "content_scanned": res.content,
        "patterns": [{"id": rid,
                      "paths": sum(1 for h in res.hits if h.rule == rid and h.kind == "path"),
                      "content": sum(1 for h in res.hits if h.rule == rid and h.kind != "path")}
                     for rid in ids],
        "binaries": res.binaries, "unscanned": res.unscanned, "excluded": res.excluded,
        "site": {"state": site.state, "count": len(site.patterns), "reason": site.reason},
        "hits": [{"pattern": h.rule, "kind": h.kind, "where": h.where, "line": h.line,
                  "commit": h.commit} for h in res.hits],
    }
    try:
        Path(path).write_text(json.dumps(doc, indent=2) + "\n")
    except OSError as exc:
        raise ScanError(f"cannot write {path} ({exc.strerror})") from exc


def main(argv: Optional[Sequence[str]] = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    mode = ap.add_mutually_exclusive_group()
    mode.add_argument("--staged", action="store_true", help="scan the index (pre-commit)")
    mode.add_argument("--push", metavar="REMOTE", help="scan commits to push; refs on stdin")
    mode.add_argument("--report", action="store_true", help="full-tree report (AC 4.2)")
    ap.add_argument("--rev", default="HEAD", help="--report: the revision (default HEAD)")
    ap.add_argument("--dir", help="--report: scan a plain directory instead of a revision")
    ap.add_argument("--json", help="--report: also write a JSON report here")
    args = ap.parse_args(argv)

    env = dict(os.environ)
    site = Site()
    out = sys.stdout
    try:
        if not (args.staged or args.push is not None or args.report):
            raise ScanError("give one of --staged, --push REMOTE, --report")
        root: Optional[Path] = None
        if not (args.report and args.dir):
            root = toplevel(Path.cwd())
        else:
            try:
                root = toplevel(Path.cwd())
            except ScanError:
                root = None
        cfg = Config.load(root, env)
        site = load_site(cfg, env)
        rules = build_rules(cfg, site)

        if args.staged:
            res = Result("staged", "index", rules)
            scan_items(res, cfg, root, staged_items(root))
        elif args.push is not None:
            res = Result("push", args.push, rules)
            scan_push(res, cfg, root, push_commits(root, args.push, sys.stdin.read().splitlines()))
        elif args.dir:
            base = Path(args.dir).resolve()
            res = Result("report", f"dir {args.dir}", rules)
            scan_items(res, cfg, None, dir_items(base))
        else:
            sha = git(root, "rev-parse", "--verify", args.rev + "^{commit}").decode().strip()
            res = Result("report", f"rev {args.rev} ({sha[:9]})", rules)
            scan_items(res, cfg, root, tree_items(root, sha))
        if args.json:
            write_json(args.json, res, site)
    except ScanError as exc:
        print(f"✗ pub-scan: could not run: {exc}", file=out)
        print(site.line(), file=out)
        return EXIT_ERROR
    except Exception as exc:  # fail closed on anything unexpected
        print(f"✗ pub-scan: could not run: {type(exc).__name__}: {exc}", file=out)
        print(site.line(), file=out)
        return EXIT_ERROR

    print(summary(res, cfg), file=out)
    if args.report:
        print(f"target: {res.target}", file=out)
        for row in report_table(res):
            print(row, file=out)
        print(f"binary files not scanned: {len(res.binaries)}", file=out)
        for b in res.binaries:
            print(f"  {b}", file=out)
        print(f"other files not scanned: {len(res.unscanned)}", file=out)
        for u in res.unscanned:
            print(f"  {u}", file=out)
        print(f"excluded paths: {len(res.excluded)}", file=out)
        for e in res.excluded:
            print(f"  {e}", file=out)
    else:
        for b in res.binaries:
            print(f"  binary not scanned: {b}", file=out)
        for u in res.unscanned:
            print(f"  not scanned: {u}", file=out)
    print(site.line(), file=out)
    if res.hits:
        if not args.report or len(res.hits) <= MAX_LISTED_HITS:
            for h in res.hits[:MAX_LISTED_HITS]:
                print(h.render(), file=out)
        if len(res.hits) > MAX_LISTED_HITS:
            print(f"  … {len(res.hits) - MAX_LISTED_HITS} more hits", file=out)
        print(f"✗ pub-scan: {len(res.hits)} hit{'s' if len(res.hits) != 1 else ''} "
              f"(matched text is not shown)", file=out)
        return EXIT_HITS
    print("✓ pub-scan: clean", file=out)
    return EXIT_CLEAN


if __name__ == "__main__":
    sys.exit(main())
