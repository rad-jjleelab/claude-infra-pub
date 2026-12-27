#!/usr/bin/env python3
"""read_scope.py - the one place a plugin script decides which source files it may open.

A script started through a shell is outside the permission rules that guard the Read tool,
so a script that walks a directory opens whatever is there. Every plugin script that reads
project source or history takes its file list from here instead.

Rules
-----
1. Files come only from ``git ls-files`` (tracked, plus untracked files that are not
   ignored). Nothing is found by walking the filesystem, so ignored data directories are
   never listed, let alone opened.
2. A path is refused when any of its segments contains a denied word (``redcap`` always,
   compared without regard to case) or when it matches a caller-supplied deny glob.
3. A path that leaves the repository through a symlink is refused.
4. A target named explicitly that is refused is an error, not a silent skip.

Usage as a module::

    scope = read_scope.Scope.for_path(Path("src/pkg"), deny=["data/**"])
    for rel in scope.files(["src/pkg"]):
        text = scope.read(rel)

Usage as a command (lists what a script would be allowed to open)::

    python read_scope.py [--deny GLOB ...] [--suffix .py] TARGET [TARGET ...]

Exit: 0 listed; 2 a target is refused, is not in a git repository, or matches no file.

Limits: the deny list is a list of names, not a classifier of content; a sensitive file
with an innocent name that git does not ignore is listed. Keep such files ignored.
"""
from __future__ import annotations

import argparse
import fnmatch
import os
import subprocess
import sys
import tokenize
from dataclasses import dataclass, field
from pathlib import Path, PurePosixPath
from typing import Sequence

ALWAYS_DENIED: tuple[str, ...] = ("redcap",)


class ScopeError(Exception):
    """A path may not be read, or the scope cannot be established."""


def denied_by(rel_posix: str, deny: Sequence[str] = ()) -> str | None:
    """Return why ``rel_posix`` may not be read, or ``None`` when it may.

    Parameters
    ----------
    rel_posix
        Repository-relative path with forward slashes.
    deny
        Extra globs (``fnmatch`` syntax, matched without regard to case against the whole
        path). A glob with no wildcard also denies everything beneath that directory.
    """
    lowered = rel_posix.lower()
    for segment in PurePosixPath(lowered).parts:
        for word in ALWAYS_DENIED:
            if word in segment:
                return f"segment '{segment}' contains '{word}'"
    for glob in deny:
        pattern = glob.strip().replace("\\", "/").lower().rstrip("/")
        if not pattern:
            continue
        if fnmatch.fnmatchcase(lowered, pattern) or lowered.startswith(pattern + "/"):
            return f"matches deny pattern '{glob}'"
    return None


def _git(root: Path, *args: str) -> str:
    """Run git in ``root`` and return its stdout; raise ``ScopeError`` on failure."""
    try:
        done = subprocess.run(
            ["git", "-C", str(root), *args],
            capture_output=True, text=True, encoding="utf-8", errors="replace", check=False,
        )
    except OSError as exc:  # git missing
        raise ScopeError(f"cannot run git: {exc}") from exc
    if done.returncode != 0:
        raise ScopeError(f"git {' '.join(args[:2])} failed: {done.stderr.strip()}")
    return done.stdout


@dataclass(frozen=True)
class Scope:
    """The readable files of one repository.

    Attributes
    ----------
    root
        Absolute path of the repository's working tree.
    deny
        Caller-supplied deny globs, added to ``ALWAYS_DENIED``.
    """

    root: Path
    deny: tuple[str, ...] = field(default_factory=tuple)

    @classmethod
    def for_path(cls, start: Path, deny: Sequence[str] = ()) -> Scope:
        """Build the scope of the repository that contains ``start``."""
        here = start if start.is_dir() else start.parent
        if not here.is_dir():
            raise ScopeError(f"{start}: no such file or directory")
        top = _git(here, "rev-parse", "--show-toplevel").strip()
        if not top:
            raise ScopeError(f"{start}: not inside a git working tree")
        return cls(Path(top).resolve(), tuple(deny))

    def relative(self, target: Path | str) -> str:
        """Return ``target`` as a repository-relative POSIX path.

        The path is made absolute without following symlinks, so the name checked against
        the deny list is the name the caller gave.
        """
        path = Path(target)
        if not path.is_absolute():
            path = Path.cwd() / path
        plain = Path(os.path.normpath(str(path)))
        for candidate in (plain, plain.parent.resolve() / plain.name):
            rel = os.path.relpath(candidate, self.root)
            if rel == ".":
                return "."
            if not rel.startswith("..") and not os.path.isabs(rel):
                return Path(rel).as_posix()
        raise ScopeError(f"{target}: outside the repository {self.root}")

    def check(self, rel_posix: str) -> None:
        """Raise ``ScopeError`` unless ``rel_posix`` may be read."""
        reason = denied_by(rel_posix, self.deny)
        if reason:
            raise ScopeError(f"{rel_posix}: refused ({reason})")
        resolved = (self.root / rel_posix).resolve()
        if resolved != self.root and self.root not in resolved.parents:
            raise ScopeError(f"{rel_posix}: refused (resolves outside the repository)")
        reason = denied_by(resolved.relative_to(self.root).as_posix(), self.deny)
        if reason:
            raise ScopeError(f"{rel_posix}: refused (link target: {reason})")

    def files(self, targets: Sequence[Path | str], suffix: str = ".py") -> list[str]:
        """List the readable files under ``targets``.

        Parameters
        ----------
        targets
            Files or directories, absolute or relative to the current directory.
        suffix
            Keep only names ending with this; ``""`` keeps every file.

        Returns
        -------
        list of str
            Sorted repository-relative POSIX paths.

        Raises
        ------
        ScopeError
            When a target is itself refused, or a target matches no listed file.
        """
        found: set[str] = set()
        for target in targets:
            rel = self.relative(target)
            if rel != ".":
                self.check(rel)
            listed = _git(
                self.root, "ls-files", "-z", "--cached", "--others", "--exclude-standard",
                "--", rel,
            )
            names = [n for n in listed.split("\0") if n and n.endswith(suffix)]
            names = [n for n in names if (self.root / n).is_file()]
            if not names:
                raise ScopeError(
                    f"{target}: no {suffix or 'file'} known to git here (untracked and ignored "
                    "files are never read)"
                )
            for name in names:
                if denied_by(name, self.deny) is None and self._inside(name):
                    found.add(name)
        return sorted(found)

    def refused(self, targets: Sequence[Path | str], suffix: str = ".py") -> list[str]:
        """List files under ``targets`` that git knows and the deny rules exclude."""
        out: set[str] = set()
        for target in targets:
            rel = self.relative(target)
            listed = _git(
                self.root, "ls-files", "-z", "--cached", "--others", "--exclude-standard",
                "--", rel,
            )
            for name in listed.split("\0"):
                if name and name.endswith(suffix):
                    if denied_by(name, self.deny) is not None or not self._inside(name):
                        out.add(name)
        return sorted(out)

    def read(self, rel_posix: str) -> str:
        """Return the text of one source file, decoded as Python decodes it."""
        self.check(rel_posix)
        with tokenize.open(self.root / rel_posix) as handle:
            return handle.read()

    def read_bytes(self, rel_posix: str) -> bytes:
        """Return the bytes of one file, after the same check as ``read``.

        For a hash of the file as stored: no decoding, no newline translation.
        """
        self.check(rel_posix)
        return (self.root / rel_posix).read_bytes()

    def _inside(self, rel_posix: str) -> bool:
        """True when the file does not leave the repository or reach a denied name."""
        try:
            self.check(rel_posix)
        except ScopeError:
            return False
        return True


def main(argv: Sequence[str] | None = None) -> int:
    """List the files a plugin script would be allowed to open."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("targets", nargs="+")
    parser.add_argument("--deny", action="append", default=[], metavar="GLOB")
    parser.add_argument("--suffix", default=".py")
    args = parser.parse_args(argv)
    try:
        scope = Scope.for_path(Path(args.targets[0]), args.deny)
        names = scope.files(args.targets, args.suffix)
        skipped = scope.refused(args.targets, args.suffix)
    except ScopeError as exc:
        print(f"[STOP] {exc}", file=sys.stderr)
        return 2
    for name in names:
        print(name)
    if skipped:
        print(f"[NOTE] {len(skipped)} file(s) refused by the deny rules and not listed",
              file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
