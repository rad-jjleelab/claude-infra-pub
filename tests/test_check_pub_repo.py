"""Tests for hpc-toolkit/bin/check_pub_repo.py, the public-repository scanner, and its hook wiring.

Contract: idif2026 SPEC_idif2026_pub AC 4.1 / 4.2 (pmod-infra P4.1 / P4.2, pvc-infra 2.1);
operator rulings pmod P-7 and pvc P-5 (2026-12-22): "Once in hpc-toolkit".

Written for ``unittest`` so any python3 runs it (``python3 -I tests/test_check_pub_repo.py``);
pytest collects it too. Every test builds a throwaway git repository and points ``HOME`` at an
empty directory (or at a fixture overlay it writes), so no real site file is ever read.

Identifier-shaped strings are COMPUTED at run time, never written literally: claude-infra's own
push gate scans this file, and a literal subject code or session date would trip it.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCANNER = ROOT / "hpc-toolkit" / "bin" / "check_pub_repo.py"
PRE_COMMIT = ROOT / "hpc-toolkit" / "hooks" / "pre-commit"
PRE_PUSH = ROOT / "hpc-toolkit" / "hooks" / "pre-push"
ZERO = "0" * 40

SUBJ = str(54208 * 2 + 1)                # a subject-code-shaped number, computed
SES = "ses-" + str(20190000 + 1231)      # a session label carrying an 8-digit scan date
AUTHOR = "12345678+tester@users.noreply.github.com"
OTHER = "87654321+someone@users.noreply.github.com"


class Repo:
    """A temporary git repository with an empty HOME and hermetic git config."""

    def __init__(self, test: unittest.TestCase) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="pubscan-test-")).resolve()
        test.addCleanup(shutil.rmtree, self.tmp, True)
        self.home = self.tmp / "home"
        self.home.mkdir()
        self.root = self.tmp / "repo"
        self.root.mkdir()
        gitconfig = self.tmp / "gitconfig"
        gitconfig.write_text("[init]\n\tdefaultBranch = main\n[commit]\n\tgpgsign = false\n")
        self.env = {
            "HOME": str(self.home),
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "GIT_CONFIG_GLOBAL": str(gitconfig),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t",
            "GIT_COMMITTER_NAME": "t",
            "GIT_AUTHOR_EMAIL": AUTHOR,
            "GIT_COMMITTER_EMAIL": AUTHOR,
        }
        self.git("init", "-q")
        self.conf(PUB_SCAN_ALLOWED_AUTHORS=AUTHOR)

    def git(self, *args: str, stdin: str | None = None) -> str:
        out = subprocess.run(["git", *args], cwd=self.root, env=self.env, input=stdin,
                             capture_output=True, text=True, check=True)
        return out.stdout.strip()

    def write(self, rel: str, text: str | bytes) -> None:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(text, bytes):
            p.write_bytes(text)
        else:
            p.write_text(text)

    def conf(self, **keys: str) -> None:
        """hpc/project.conf in the toolkit's ``KEY="${KEY:-value}"`` form."""
        lines = ['PROJECT_NAME="${PROJECT_NAME:-demo}"']
        lines += [f'{k}="${{{k}:-{v}}}"' for k, v in keys.items()]
        self.write("hpc/project.conf", "\n".join(lines) + "\n")

    def add_commit(self, msg: str = "c") -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", msg)
        return self.git("rev-parse", "HEAD")

    def site(self, text: str, project: str | None = None) -> None:
        base = self.home / ".config" / "claude-infra"
        p = base / "projects" / project / "site.conf" if project else base / "site.conf"
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def scan(self, *args: str, stdin: str | None = None,
             extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        env = dict(self.env, **(extra_env or {}))
        return subprocess.run([sys.executable, str(SCANNER), *args], cwd=self.root, env=env,
                              input=stdin, capture_output=True, text=True)


class StagedMode(unittest.TestCase):
    """AC 4.1: pre-commit scans staged paths and content with the generic patterns."""

    def setUp(self) -> None:
        self.r = Repo(self)

    def test_clean_stage_passes_and_reports_presence(self) -> None:
        self.r.write("src/a.py", "x = 1\n")
        self.r.write("README.md", "hello\n")
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        # Presence assertion: what it scanned and how many patterns it applied.
        self.assertIn("scanned 3 paths, 3 files' content", p.stdout)
        self.assertIn("patterns applied: 4 built-in, 0 cohort", p.stdout)
        self.assertIn("site patterns: unmeasured", p.stdout)

    def test_site_line_is_its_own_line(self) -> None:
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        lines = [ln for ln in p.stdout.splitlines() if ln.startswith("site patterns: ")]
        self.assertEqual(len(lines), 1, p.stdout)

    def test_subject_code_in_content_bare_and_prefixed(self) -> None:
        self.r.write("a.txt", f"id {SUBJ}\n")
        self.r.write("b.txt", f"\n\nsub-{SUBJ}\n")
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertIn("subject-code", p.stdout)
        self.assertIn("a.txt:1", p.stdout)
        self.assertIn("b.txt:3", p.stdout)
        self.assertNotIn(SUBJ, p.stdout + p.stderr, "matched values are never printed")

    def test_longer_number_is_not_a_subject_code(self) -> None:
        self.r.write("a.txt", f"seed {SUBJ}9 and 9{SUBJ}\n")
        self.r.git("add", "-A")
        self.assertEqual(self.r.scan("--staged").returncode, 0)

    def test_subject_code_in_path_is_masked(self) -> None:
        self.r.write(f"data/sub-{SUBJ}/notes.txt", "fine\n")
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1)
        self.assertIn("path", p.stdout)
        self.assertIn("data/«subject-code»/notes.txt", p.stdout)
        self.assertNotIn(SUBJ, p.stdout)

    def test_session_date(self) -> None:
        self.r.write("a.txt", f"run {SES}_task\n")
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1)
        self.assertIn("session-date", p.stdout)

    def test_user_home_paths(self) -> None:
        for text in ("/Users/somebody/data", "/home/somebody/x", "C:\\Users\\somebody\\x"):
            with self.subTest(text=text):
                self.r.write("a.txt", text + "\n")
                self.r.git("add", "-A")
                p = self.r.scan("--staged")
                self.assertEqual(p.returncode, 1, p.stdout)
                self.assertIn("user-home", p.stdout)

    def test_user_home_placeholders_and_allowed_names_pass(self) -> None:
        self.r.conf(PUB_SCAN_ALLOWED_AUTHORS=AUTHOR, PUB_SCAN_ALLOWED_HOMES="runner")
        self.r.write("a.txt", "/Users/<name> /home/$USER ~/x /Users/Shared/x /home/runner/w "
                              "/scratch/u/home/x\n")
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 0, p.stdout)

    def test_symlink_target_is_scanned(self) -> None:
        os.symlink("/Users/somebody/overlay/CLAUDE.local.md", self.r.root / "CLAUDE.local.md")
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertIn("user-home", p.stdout)

    def test_noreply_other_than_allowed_author(self) -> None:
        self.r.write("a.txt", f"by {AUTHOR}\n")
        self.r.git("add", "-A")
        self.assertEqual(self.r.scan("--staged").returncode, 0)
        self.r.write("a.txt", f"by {OTHER}\n")
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1)
        self.assertIn("noreply-other", p.stdout)

    def test_noreply_with_no_allowed_author_configured_is_a_hit(self) -> None:
        self.r.conf()
        self.r.write("a.txt", f"by {AUTHOR}\n")
        self.r.git("add", "-A")
        self.assertEqual(self.r.scan("--staged").returncode, 1)

    def test_env_overrides_project_conf(self) -> None:
        self.r.write("a.txt", f"by {OTHER}\n")
        self.r.git("add", "-A")
        p = self.r.scan("--staged", extra_env={"PUB_SCAN_ALLOWED_AUTHORS": f"{AUTHOR} {OTHER}"})
        self.assertEqual(p.returncode, 0, p.stdout)

    def test_cohort_patterns_are_per_project(self) -> None:
        self.r.write("a.txt", "subject sub-COHORTA042\n")
        self.r.git("add", "-A")
        self.assertEqual(self.r.scan("--staged").returncode, 0)
        self.r.conf(PUB_SCAN_ALLOWED_AUTHORS=AUTHOR,
                    PUB_SCAN_COHORT_PATTERNS=r"sub-COHORTA\d+ sub-COHORTB[0-9]+")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertIn("cohort[1]", p.stdout)
        self.assertIn("patterns applied: 4 built-in, 2 cohort", p.stdout)

    def test_excluded_paths_are_skipped_and_counted(self) -> None:
        self.r.conf(PUB_SCAN_ALLOWED_AUTHORS=AUTHOR, PUB_SCAN_EXCLUDE="vendor/ *.lock")
        self.r.write("vendor/x.txt", f"{SUBJ}\n")
        self.r.write("a.lock", f"{SUBJ}\n")
        self.r.write("ok.txt", "fine\n")
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 0, p.stdout)
        self.assertIn("2 excluded", p.stdout)

    def test_binary_is_listed_not_scanned(self) -> None:
        self.r.write("img.bin", b"\x00\x01" + SUBJ.encode())
        self.r.git("add", "-A")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 0, p.stdout)
        self.assertIn("1 binary not scanned", p.stdout)
        self.assertIn("binary not scanned: img.bin", p.stdout)

    def test_unstaged_changes_are_not_scanned(self) -> None:
        self.r.write("a.txt", "fine\n")
        self.r.git("add", "-A")
        self.r.write("a.txt", f"{SUBJ}\n")  # working tree only
        self.assertEqual(self.r.scan("--staged").returncode, 0)

    def test_deletions_are_not_scanned(self) -> None:
        self.r.write(f"old-{SUBJ}.txt", "x\n")
        self.r.add_commit()
        self.r.git("rm", "-q", f"old-{SUBJ}.txt")
        self.assertEqual(self.r.scan("--staged").returncode, 0)


class SitePatterns(unittest.TestCase):
    """Site patterns: applied from the real site file(s), else 'unmeasured'; never printed."""

    def setUp(self) -> None:
        self.r = Repo(self)
        self.r.write("a.txt", "on the box at lab-host-7.example.org\n")
        self.r.git("add", "-A")

    def test_unmeasured_with_empty_home(self) -> None:
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 0)
        self.assertRegex(p.stdout, r"(?m)^site patterns: unmeasured \(no site file")

    def test_shared_site_file_applies_all_sensitive_keys(self) -> None:
        self.r.site('HPC_USER="x"\nSENSITIVE_PATTERNS="/scratch/zed /storage/zed"\n'
                    'SENSITIVE_PATTERNS_HOSTS="${SENSITIVE_PATTERNS_HOSTS:-lab-host-7}"\n')
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertRegex(p.stdout, r"(?m)^site patterns: 3 applied")
        self.assertIn("site:SENSITIVE_PATTERNS_HOSTS#1", p.stdout)
        self.assertNotIn("lab-host-7", p.stdout, "site values are never printed")

    def test_project_site_file_is_added(self) -> None:
        self.r.site('SENSITIVE_PATTERNS="/scratch/zed"\n')
        self.r.site('SENSITIVE_PATTERNS_HOSTS="lab-host-7"\n', project="demo")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertRegex(p.stdout, r"(?m)^site patterns: 2 applied")
        self.assertIn("site:demo:SENSITIVE_PATTERNS_HOSTS#1", p.stdout)

    def test_project_site_name_is_configurable(self) -> None:
        self.r.conf(PUB_SCAN_ALLOWED_AUTHORS=AUTHOR, PUB_SCAN_SITE_PROJECT="other")
        self.r.site('SENSITIVE_PATTERNS_X="lab-host-7"\n', project="other")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertRegex(p.stdout, r"(?m)^site patterns: 1 applied")

    def test_site_file_without_sensitive_keys_is_unmeasured(self) -> None:
        self.r.site('HPC_USER="x"\n')
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 0)
        self.assertRegex(p.stdout, r"(?m)^site patterns: unmeasured \(.*no SENSITIVE_PATTERNS")

    def test_claude_infra_site_conf_env_is_ignored(self) -> None:
        """Fixture-fed scanners pass vacuously (idif2026 risk); only the real file counts."""
        fixture = self.r.tmp / "fixture-site.conf"
        fixture.write_text('SENSITIVE_PATTERNS="lab-host-7"\n')
        p = self.r.scan("--staged", extra_env={"CLAUDE_INFRA_SITE_CONF": str(fixture)})
        self.assertRegex(p.stdout, r"(?m)^site patterns: unmeasured")

    def test_composed_value_expands_like_config_sh(self) -> None:
        """A project file whose SENSITIVE_PATTERNS composes the typed keys (as an overlay may)."""
        self.r.site('SENSITIVE_PATTERNS="/scratch/zed"\n')
        self.r.site('SENSITIVE_PATTERNS_ACCOUNTS="zed_lab"\n'
                    'SENSITIVE_PATTERNS_HOSTS="lab-host-7 lab-host-8"\n'
                    'SENSITIVE_PATTERNS_PATHS="/storage/zed"\n'
                    'SENSITIVE_PATTERNS="${SENSITIVE_PATTERNS:-} ${SENSITIVE_PATTERNS_ACCOUNTS} '
                    '${SENSITIVE_PATTERNS_HOSTS} $SENSITIVE_PATTERNS_PATHS ${UNSET_KEY:-}"\n',
                    project="demo")
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertRegex(p.stdout, r"(?m)^site patterns: 5 applied")
        self.assertIn("site:demo:SENSITIVE_PATTERNS_HOSTS#1", p.stdout)
        self.assertNotIn("lab-host-7", p.stdout)

    def test_default_inside_reference_is_used_when_unset(self) -> None:
        self.r.site('SENSITIVE_PATTERNS="${SENSITIVE_PATTERNS:-lab-host-7 /scratch/zed}"\n')
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertRegex(p.stdout, r"(?m)^site patterns: 2 applied")

    def test_command_substitution_cannot_run(self) -> None:
        self.r.site('SENSITIVE_PATTERNS="$(hostname) /scratch/zed"\n')
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 2, p.stdout)
        self.assertIn("SENSITIVE_PATTERNS", p.stdout)
        self.assertRegex(p.stdout, r"(?m)^site patterns: ")

    def test_too_short_site_pattern_cannot_run(self) -> None:
        self.r.site('SENSITIVE_PATTERNS="ab"\n')
        p = self.r.scan("--staged")
        self.assertEqual(p.returncode, 2, p.stdout)
        self.assertRegex(p.stdout, r"(?m)^site patterns: ")


class CouldNotRun(unittest.TestCase):
    """Exit 2 means the scan did not run; the site line is still printed."""

    def test_not_a_git_repository(self) -> None:
        r = Repo(self)
        shutil.rmtree(r.root / ".git")
        p = r.scan("--staged")
        self.assertEqual(p.returncode, 2, p.stdout + p.stderr)
        self.assertIn("could not run", p.stdout + p.stderr)
        self.assertRegex(p.stdout, r"(?m)^site patterns: ")

    def test_bad_cohort_regex(self) -> None:
        r = Repo(self)
        r.conf(PUB_SCAN_COHORT_PATTERNS="sub-(")
        r.git("add", "-A")
        p = r.scan("--staged")
        self.assertEqual(p.returncode, 2, p.stdout)

    def test_no_mode(self) -> None:
        r = Repo(self)
        self.assertEqual(r.scan().returncode, 2)


class PushMode(unittest.TestCase):
    """Pre-push scans every commit being pushed: paths, content, messages and identities."""

    def setUp(self) -> None:
        self.r = Repo(self)
        self.r.write("README.md", "base\n")
        self.base = self.r.add_commit("base")
        # A bare "remote" that already has the base commit.
        self.remote = self.r.tmp / "remote.git"
        subprocess.run(["git", "init", "-q", "--bare", str(self.remote)], env=self.r.env,
                       check=True)
        self.r.git("remote", "add", "origin", str(self.remote))
        self.r.git("push", "-q", "origin", "main")

    def _push(self, tip: str, remote_sha: str | None = None) -> subprocess.CompletedProcess[str]:
        line = f"refs/heads/main {tip} refs/heads/main {remote_sha or self.base}\n"
        return self.r.scan("--push", "origin", stdin=line)

    def test_clean_push(self) -> None:
        self.r.write("a.txt", "fine\n")
        tip = self.r.add_commit("clean")
        p = self._push(tip)
        self.assertEqual(p.returncode, 0, p.stdout)
        self.assertIn("1 commit", p.stdout)
        self.assertRegex(p.stdout, r"(?m)^site patterns: unmeasured")

    def test_hit_added_then_removed_is_still_caught(self) -> None:
        self.r.write("a.txt", f"{SUBJ}\n")
        self.r.add_commit("add")
        self.r.write("a.txt", "fine\n")
        tip = self.r.add_commit("remove")
        p = self._push(tip)
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertIn("subject-code", p.stdout)

    def test_commit_message_is_scanned(self) -> None:
        self.r.write("a.txt", "fine\n")
        tip = self.r.add_commit(f"fix {SES} handling")
        p = self._push(tip)
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertIn("session-date", p.stdout)
        self.assertIn("message", p.stdout)

    def test_author_identity_must_be_allowed_noreply(self) -> None:
        self.r.write("a.txt", "fine\n")
        self.r.env["GIT_AUTHOR_EMAIL"] = "someone@lab.example.org"
        tip = self.r.add_commit("x")
        p = self._push(tip)
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertIn("author-email", p.stdout)
        self.assertNotIn("someone@lab.example.org", p.stdout)

    def test_other_noreply_author_is_a_hit(self) -> None:
        self.r.write("a.txt", "fine\n")
        self.r.env["GIT_COMMITTER_EMAIL"] = OTHER
        tip = self.r.add_commit("x")
        p = self._push(tip)
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertIn("noreply-other", p.stdout)

    def test_commits_already_on_the_remote_are_not_rescanned(self) -> None:
        self.r.write(f"sub-{SUBJ}.txt", "x\n")
        old = self.r.add_commit("old")
        self.r.git("push", "-q", "origin", "main")
        self.r.write("a.txt", "fine\n")
        tip = self.r.add_commit("new")
        p = self._push(tip, remote_sha=old)
        self.assertEqual(p.returncode, 0, p.stdout)

    def test_new_branch_scans_only_commits_not_on_the_remote(self) -> None:
        self.r.git("checkout", "-q", "-b", "feat")
        self.r.write("a.txt", f"{SUBJ}\n")
        tip = self.r.add_commit("x")
        p = self.r.scan("--push", "origin",
                        stdin=f"refs/heads/feat {tip} refs/heads/feat {ZERO}\n")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertIn("1 commit", p.stdout)

    def test_deletion_is_ignored(self) -> None:
        p = self.r.scan("--push", "origin", stdin=f"(delete) {ZERO} refs/heads/x {self.base}\n")
        self.assertEqual(p.returncode, 0, p.stdout)
        self.assertIn("0 commits", p.stdout)


class ReportMode(unittest.TestCase):
    """AC 4.2: full-tree per-pattern hit counts over paths and content, plus unscanned binaries."""

    def setUp(self) -> None:
        self.r = Repo(self)
        self.r.conf(PUB_SCAN_ALLOWED_AUTHORS=AUTHOR, PUB_SCAN_COHORT_PATTERNS=r"sub-COHORTA\d+")
        self.r.write("src/a.py", "x = 1\n")
        self.r.write("fig.png", b"\x89PNG\x00\x00")

    def test_clean_tree_lists_every_pattern_with_zero(self) -> None:
        self.r.add_commit()
        p = self.r.scan("--report")
        self.assertEqual(p.returncode, 0, p.stdout)
        for pid in ("subject-code", "session-date", "user-home", "noreply-other", "cohort[1]"):
            self.assertRegex(p.stdout, rf"(?m)^{pid.replace('[', r'\[').replace(']', r'\]')}"
                                       r"\s+0\s+0$")
        self.assertIn("binary files not scanned: 1", p.stdout)
        self.assertIn("  fig.png", p.stdout)
        self.assertRegex(p.stdout, r"(?m)^site patterns: unmeasured")

    def test_counts_paths_and_content_separately(self) -> None:
        self.r.write(f"d/sub-{SUBJ}.txt", f"{SUBJ} {SUBJ}\n")
        self.r.write("e.txt", "sub-COHORTA7\n")
        self.r.add_commit()
        p = self.r.scan("--report")
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertRegex(p.stdout, r"(?m)^subject-code\s+1\s+2$")
        self.assertRegex(p.stdout, r"(?m)^cohort\[1\]\s+0\s+1$")
        self.assertNotIn(SUBJ, p.stdout)

    def test_report_of_a_named_revision(self) -> None:
        clean = self.r.add_commit()
        self.r.write("x.txt", f"{SUBJ}\n")
        self.r.add_commit()
        self.assertEqual(self.r.scan("--report", "--rev", clean).returncode, 0)
        self.assertEqual(self.r.scan("--report").returncode, 1)

    def test_report_of_a_directory(self) -> None:
        snap = self.r.tmp / "snapshot"
        (snap / "sub").mkdir(parents=True)
        (snap / "sub" / "a.txt").write_text("/home/somebody/x\n")
        (snap / "b.bin").write_bytes(b"\x00")
        p = self.r.scan("--report", "--dir", str(snap))
        self.assertEqual(p.returncode, 1, p.stdout)
        self.assertRegex(p.stdout, r"(?m)^user-home\s+0\s+1$")
        self.assertIn("  b.bin", p.stdout)

    def test_json_report(self) -> None:
        self.r.write("x.txt", f"{SUBJ}\n")
        self.r.add_commit()
        self.r.site('SENSITIVE_PATTERNS="/scratch/zed"\n')
        out = self.r.tmp / "report.json"
        p = self.r.scan("--report", "--json", str(out))
        self.assertEqual(p.returncode, 1, p.stdout)
        data = json.loads(out.read_text())
        counts = {row["id"]: (row["paths"], row["content"]) for row in data["patterns"]}
        self.assertEqual(counts["subject-code"], (0, 1))
        self.assertEqual(counts["site:SENSITIVE_PATTERNS#1"], (0, 0))
        self.assertEqual(data["site"], {"state": "applied", "count": 1,
                                        "reason": data["site"]["reason"]})
        self.assertEqual(data["binaries"], ["fig.png"])
        self.assertNotIn(SUBJ, out.read_text())
        self.assertNotIn("/scratch/zed", out.read_text())


class SelfScan(unittest.TestCase):
    """The scanner's own source must pass its built-in patterns (it is published too)."""

    def test_scanner_source_is_clean(self) -> None:
        r = Repo(self)
        snap = r.tmp / "snap"
        snap.mkdir()
        shutil.copy(SCANNER, snap / SCANNER.name)
        p = r.scan("--report", "--dir", str(snap))
        self.assertEqual(p.returncode, 0, p.stdout)


@unittest.skipUnless(shutil.which("bash"), "bash not available")
class HookWiring(unittest.TestCase):
    """The toolkit hooks run the scanner when hpc/project.conf sets PUB_SCAN=1."""

    def setUp(self) -> None:
        self.r = Repo(self)
        (self.r.root / "hooks").mkdir()
        (self.r.root / "hpc").mkdir(exist_ok=True)
        for src, dst in ((PRE_COMMIT, "hooks/pre-commit"), (PRE_PUSH, "hooks/pre-push"),
                         (SCANNER, "hpc/check_pub_repo.py")):
            shutil.copy(src, self.r.root / dst)
            os.chmod(self.r.root / dst, 0o755)
        self.r.conf(PUB_SCAN="1", PUB_SCAN_ALLOWED_AUTHORS=AUTHOR)
        self.r.git("config", "core.hooksPath", "hooks")
        # No gitleaks/conda on the hook's PATH: the hook must not need them for this gate.
        self.r.env["PATH"] = "/usr/bin:/bin"
        self.r.env["PUB_SCAN_PYTHON"] = sys.executable

    def _commit(self) -> subprocess.CompletedProcess[str]:
        self.r.git("add", "-A")
        return subprocess.run(["git", "commit", "-q", "-m", "c"], cwd=self.r.root,
                              env=self.r.env, capture_output=True, text=True)

    def test_pre_commit_passes_clean_commit_with_empty_home(self) -> None:
        self.r.write("a.txt", "fine\n")
        p = self._commit()
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertRegex(p.stdout + p.stderr, r"(?m)^site patterns: unmeasured")

    def test_pre_commit_blocks_a_hit(self) -> None:
        self.r.write("a.txt", f"{SUBJ}\n")
        p = self._commit()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("subject-code", p.stdout + p.stderr)

    def test_pre_commit_off_without_opt_in(self) -> None:
        self.r.conf(PUB_SCAN_ALLOWED_AUTHORS=AUTHOR)
        self.r.write("a.txt", f"{SUBJ}\n")
        p = self._commit()
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertNotIn("site patterns", p.stdout + p.stderr)

    def test_pre_commit_refuses_when_scanner_missing(self) -> None:
        (self.r.root / "hpc" / "check_pub_repo.py").unlink()
        self.r.write("a.txt", "fine\n")
        p = self._commit()
        self.assertEqual(p.returncode, 1, p.stdout + p.stderr)
        self.assertIn("check_pub_repo.py", p.stdout + p.stderr)

    def test_pre_push_blocks_a_hit_before_tests(self) -> None:
        self.r.write("README.md", "base\n")
        self.r.git("add", "-A")
        self.r.git("commit", "-q", "--no-verify", "-m", "base")
        remote = self.r.tmp / "remote.git"
        subprocess.run(["git", "init", "-q", "--bare", str(remote)], env=self.r.env, check=True)
        self.r.git("remote", "add", "origin", str(remote))
        self.r.git("push", "-q", "--no-verify", "origin", "main")
        self.r.write("a.txt", f"{SUBJ}\n")
        self.r.git("add", "-A")
        self.r.git("commit", "-q", "--no-verify", "-m", "x")
        p = subprocess.run(["git", "push", "origin", "main"], cwd=self.r.root, env=self.r.env,
                           capture_output=True, text=True)
        self.assertNotEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("subject-code", p.stdout + p.stderr)
        self.assertRegex(p.stdout + p.stderr, r"(?m)^site patterns: unmeasured")


if __name__ == "__main__":
    unittest.main()
