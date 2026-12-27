#!/usr/bin/env python3
"""Sensitive-path scanner — project-agnostic, config-driven.

Scans git-tracked, non-binary, non-exempt files for sensitive substrings
(user-home and cluster filesystem roots, SLURM account names) and exits
non-zero if any unacceptable occurrence is found. Promoted into the
hpc-toolkit from analytic_signal_sst's SPEC-SEC §12.7 scanner so every
project gets the same mechanism; the *patterns* are ecosystem-wide
constants (one user across all repos), the *exempt lists* are
project-configured. The patterns are site values: they come from the
environment or the private site file, never from this file.

Design note: per the hpc-toolkit base-hook contract, project-specific
gates do NOT live in the base hook. This script is a reusable mechanism a
project wires into its OWN hooks/pre-commit, e.g.::

    python "$(git rev-parse --show-toplevel)/hpc/check_sensitive_paths.py" || exit 1

Configuration (all optional; env wins over defaults)
----------------------------------------------------
SENSITIVE_PATTERNS         Space/comma-separated literal substrings to flag.
                           Default: SENSITIVE_PATTERNS from the site file
                           ($CLAUDE_INFRA_SITE_CONF, else
                           ~/.config/claude-infra/site.conf; template:
                           hpc-toolkit/templates/site.conf.example). This
                           machine's own home directory is always added.
SENSITIVE_EXEMPT_PREFIXES  Space/comma-separated path prefixes exempt entirely
                           (documentation / tests / operational scripts).
                           These ADD to the built-in documentary defaults.
SENSITIVE_EXEMPT_FILES     Space/comma-separated exact relpaths exempt entirely
                           (config files whose PURPOSE is to define these
                           values). Project-specific; no built-in default.

Usage
-----
    python check_sensitive_paths.py            # exit 0 clean, 1 on violation
"""

from __future__ import annotations

import os
import re
import shlex
import subprocess
import sys
from pathlib import Path


def _split(env_val: str) -> list[str]:
    """Split a space/comma-separated env value into a clean token list."""
    return [t for t in re.split(r"[,\s]+", env_val.strip()) if t]


def _project_root() -> Path:
    """Repo top-level via git (the script installs under <root>/hpc/)."""
    out = subprocess.run(
        ["git", "rev-parse", "--show-toplevel"],
        capture_output=True,
        text=True,
        check=True,
    )
    return Path(out.stdout.strip())


# --- patterns: site values, read from the private site file -----------------
def site_conf_path() -> Path:
    env = os.environ.get("CLAUDE_INFRA_SITE_CONF", "")
    return Path(env) if env else Path.home() / ".config" / "claude-infra" / "site.conf"


def site_patterns(path: Path | None = None) -> list[str]:
    """SENSITIVE_PATTERNS from the site file (a KEY="value" fragment), or [] when absent.

    Read without executing the file: only a literal `SENSITIVE_PATTERNS=...` line counts."""
    path = path or site_conf_path()
    try:
        lines = path.read_text().splitlines()
    except OSError:
        return []
    for line in lines:
        m = re.match(r"\s*(?:export\s+)?SENSITIVE_PATTERNS=(.*)$", line)
        if m:
            try:
                words = shlex.split(m.group(1), comments=True)
            except ValueError:
                return []
            return _split(" ".join(words))
    return []


def default_patterns() -> list[str]:
    """This machine's own home directory, plus the site file's patterns (deduplicated)."""
    out = [str(Path.home())] + site_patterns()
    return list(dict.fromkeys(p for p in out if p and p != "/"))

# --- documentary / operational prefixes exempt by default --------------------
DEFAULT_EXEMPT_PREFIXES: tuple[str, ...] = (
    "specs/",
    "docs/",
    "tests/",
    "examples/",
    "memory/",
    ".claude/",
    "CLAUDE.md",
    "PROMPT.md",
    "README.md",
    "CHANGELOG.md",
    "TODO.md",
    # hpc/ and scripts/ hold operational tooling that legitimately references
    # cluster paths and reads them from config at runtime.
    "hpc/",
    "scripts/",
)

BINARY_EXTENSIONS = (
    ".png",
    ".jpg",
    ".jpeg",
    ".gif",
    ".ico",
    ".pdf",
    ".h5",
    ".npy",
    ".npz",
    ".pkl",
    ".whl",
    ".hdr",
    ".nii",
    ".gz",
)


def _config() -> tuple[list[tuple[str, re.Pattern[str]]], tuple[str, ...], frozenset[str]]:
    pats_env = os.environ.get("SENSITIVE_PATTERNS", "")
    patterns = _split(pats_env) if pats_env else default_patterns()
    compiled = [(p, re.compile(re.escape(p))) for p in patterns]

    prefixes = tuple(DEFAULT_EXEMPT_PREFIXES) + tuple(
        _split(os.environ.get("SENSITIVE_EXEMPT_PREFIXES", ""))
    )
    exempt_files = frozenset(_split(os.environ.get("SENSITIVE_EXEMPT_FILES", "")))
    return compiled, prefixes, exempt_files


def git_tracked_files(root: Path) -> list[str]:
    out = subprocess.run(
        ["git", "ls-files"],
        cwd=root,
        capture_output=True,
        text=True,
        check=True,
    )
    return [f for f in out.stdout.splitlines() if f.strip()]


def is_binary(relpath: str) -> bool:
    return relpath.endswith(BINARY_EXTENSIONS)


def is_exempt(relpath: str, prefixes: tuple[str, ...], files: frozenset[str]) -> bool:
    if relpath in files:
        return True
    if relpath.endswith("/check_sensitive_paths.py"):  # the scanner itself
        return True
    return any(relpath.startswith(p) or relpath == p.rstrip("/") for p in prefixes)


def scan_file(root: Path, relpath: str, compiled, prefixes, files) -> list[str]:
    if is_binary(relpath) or is_exempt(relpath, prefixes, files):
        return []
    fp = root / relpath
    if not fp.is_file():
        return []
    try:
        text = fp.read_text(errors="replace")
    except (OSError, UnicodeDecodeError):
        return []
    out: list[str] = []
    for lineno, line in enumerate(text.splitlines(), 1):
        for label, pat in compiled:
            if pat.search(line):
                out.append(f"  {relpath}:{lineno}: {label} — {line.strip()[:120]}")
    return out


def main(argv: list[str] | None = None) -> int:
    _ = argv
    root = _project_root()
    compiled, prefixes, files = _config()
    violations: list[str] = []
    for relpath in git_tracked_files(root):
        violations.extend(scan_file(root, relpath, compiled, prefixes, files))
    if violations:
        print(
            "Sensitive paths found in tracked files. Each finding must be:\n"
            "  (a) in an exempt config file (SENSITIVE_EXEMPT_FILES),\n"
            "  (b) under an exempt documentary prefix, or\n"
            "  (c) removed / rewritten.\nViolations:",
            file=sys.stderr,
        )
        for v in violations:
            print(v, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
