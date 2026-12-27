"""Tests for scripts/read_scope.py: which files a plugin script may open."""
from __future__ import annotations

import importlib.util
import subprocess
import sys
from pathlib import Path

import pytest

_SCRIPTS = Path(__file__).resolve().parent.parent / "scripts"


def _load(name: str):
    spec = importlib.util.spec_from_file_location(name, _SCRIPTS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


read_scope = _load("read_scope")


def _write(path: Path, text: str = "x = 1\n") -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")
    return path


@pytest.fixture(scope="module")
def repo(tmp_path_factory: pytest.TempPathFactory) -> Path:
    """A git repository with tracked, untracked, ignored and forbidden files."""
    root = tmp_path_factory.mktemp("scope") / "repo"
    _write(root / "src" / "pkg" / "a.py")
    _write(root / "src" / "pkg" / "b.py")
    _write(root / "src" / "pkg" / "notes.txt", "n\n")
    _write(root / "src" / "new_untracked.py")
    _write(root / "data" / "REDCap_x" / "loader.py", "SECRET = 1\n")
    _write(root / "src" / "redcap_export.py", "SECRET = 2\n")
    _write(root / "scratch" / "ignored.py")
    _write(root / "private" / "p.py")
    _write(root / ".gitignore", "scratch/\n")
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    for rel in ("src/pkg", "data", "src/redcap_export.py", "private", ".gitignore"):
        subprocess.run(["git", "-C", str(root), "add", rel], check=True)
    return root


@pytest.mark.parametrize(
    ("rel", "deny", "denied"),
    [
        ("src/pkg/a.py", (), False),
        ("data/REDCap_x/loader.py", (), True),
        ("src/redcap_export.py", (), True),
        ("src/RedCap.py", (), True),
        ("secrets/key.py", ("secrets",), True),
        ("src/Private/a.py", ("src/private/*",), True),
        ("src/pkg/a.py", ("secrets", ""), False),
    ],
)
def test_the_deny_rule_itself_needs_no_repository(
    rel: str, deny: tuple[str, ...], denied: bool, tmp_path: Path
) -> None:
    """The fast tier keeps the rule: a forbidden name is refused before any file is opened."""
    assert (read_scope.denied_by(rel, deny) is not None) is denied
    scope = read_scope.Scope(tmp_path, deny)
    if denied:
        with pytest.raises(read_scope.ScopeError):
            scope.check(rel)
        with pytest.raises(read_scope.ScopeError):
            scope.read(rel)
    else:
        scope.check(rel)


@pytest.mark.slow  # starts a process
def test_lists_tracked_and_unignored_files_as_posix_paths(repo: Path) -> None:
    scope = read_scope.Scope.for_path(repo)
    assert scope.files([repo / "src"]) == ["src/new_untracked.py", "src/pkg/a.py", "src/pkg/b.py"]


@pytest.mark.slow  # starts a process
def test_ignored_files_are_never_listed(repo: Path) -> None:
    scope = read_scope.Scope.for_path(repo)
    assert "scratch/ignored.py" not in scope.files([repo])
    with pytest.raises(read_scope.ScopeError):
        scope.files([repo / "scratch" / "ignored.py"])


@pytest.mark.slow  # starts a process
def test_forbidden_names_are_dropped_from_a_directory_and_reported(repo: Path) -> None:
    scope = read_scope.Scope.for_path(repo)
    names = scope.files([repo])
    assert not [n for n in names if "redcap" in n.lower()]
    assert scope.refused([repo]) == ["data/REDCap_x/loader.py", "src/redcap_export.py"]


@pytest.mark.slow  # starts a process
@pytest.mark.parametrize("rel", ["data/REDCap_x/loader.py", "data/REDCap_x", "src/redcap_export.py"])
def test_a_forbidden_target_named_explicitly_is_an_error(repo: Path, rel: str) -> None:
    scope = read_scope.Scope.for_path(repo)
    with pytest.raises(read_scope.ScopeError, match="redcap"):
        scope.files([repo / rel])
    with pytest.raises(read_scope.ScopeError):
        scope.read(rel)


@pytest.mark.slow  # starts a process
def test_a_forbidden_file_is_never_opened(repo: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    """Listing and reading a whole repository opens no forbidden file."""
    opened: list[str] = []
    real = read_scope.tokenize.open

    def spy(name, *args, **kwargs):
        opened.append(str(name))
        return real(name, *args, **kwargs)

    monkeypatch.setattr(read_scope.tokenize, "open", spy)
    scope = read_scope.Scope.for_path(repo)
    for rel in scope.files([repo]):
        scope.read(rel)
    assert opened and not [n for n in opened if "redcap" in n.lower()]


@pytest.mark.slow  # starts a process
def test_caller_deny_globs(repo: Path) -> None:
    scope = read_scope.Scope.for_path(repo, deny=["private", "src/pkg/b*.py"])
    assert scope.files([repo]) == ["src/new_untracked.py", "src/pkg/a.py"]
    with pytest.raises(read_scope.ScopeError, match="deny pattern"):
        scope.files([repo / "private" / "p.py"])


@pytest.mark.slow  # starts a process
def test_non_ascii_source_is_decoded_as_python_decodes_it(repo: Path) -> None:
    _write(repo / "greek" / "greek.py", "\u03b1 = 1  # \u03b2\n")
    scope = read_scope.Scope.for_path(repo)
    assert "\u03b1 = 1" in scope.read("greek/greek.py")


@pytest.mark.slow  # starts a process
def test_a_link_out_of_the_repository_is_refused(repo: Path, tmp_path: Path) -> None:
    outside = _write(tmp_path / "outside" / "o.py")
    link = repo / "linked" / "link.py"
    link.parent.mkdir(exist_ok=True)
    try:
        link.symlink_to(outside)
    except OSError:
        pytest.skip("symlinks are not available to this user")
    scope = read_scope.Scope.for_path(repo)
    assert "linked/link.py" not in scope.files([repo])
    with pytest.raises(read_scope.ScopeError, match="outside"):
        scope.read("linked/link.py")


@pytest.mark.slow  # starts a process
def test_outside_a_repository_is_an_error(tmp_path: Path) -> None:
    lone = _write(tmp_path / "lone" / "x.py")
    with pytest.raises(read_scope.ScopeError):
        read_scope.Scope.for_path(lone).files([lone])


@pytest.mark.slow  # starts a process
def test_cli_lists_and_refuses(repo: Path, capsys: pytest.CaptureFixture[str]) -> None:
    assert read_scope.main([str(repo / "src" / "pkg")]) == 0
    assert capsys.readouterr().out.split() == ["src/pkg/a.py", "src/pkg/b.py"]
    assert read_scope.main([str(repo / "data" / "REDCap_x")]) == 2
    assert read_scope.main([str(repo / "nowhere")]) == 2


@pytest.mark.slow  # starts a process
def test_read_bytes_checks_the_name_first_and_returns_the_bytes(repo: Path) -> None:
    scope = read_scope.Scope.for_path(repo)
    (repo / "src" / "pkg" / "crlf.txt").write_bytes(b"\xef\xbb\xbfa\r\nb\r\n")
    assert scope.read_bytes("src/pkg/crlf.txt") == b"\xef\xbb\xbfa\r\nb\r\n"
    with pytest.raises(read_scope.ScopeError, match="redcap"):
        scope.read_bytes("src/redcap_export.py")
