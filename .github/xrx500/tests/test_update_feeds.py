#!/usr/bin/env python3
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class UpdateFeedsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.env = os.environ.copy()
        self.env.update({
            "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": "safe.bareRepository",
            "GIT_CONFIG_VALUE_0": "explicit",
            "GIT_AUTHOR_NAME": "Feed test",
            "GIT_AUTHOR_EMAIL": "feed@example.invalid",
            "GIT_COMMITTER_NAME": "Feed test",
            "GIT_COMMITTER_EMAIL": "feed@example.invalid",
        })
        self.repo = root / "feed"
        self.repo.mkdir()
        self.git("init", "-q", "--initial-branch=main")
        (self.repo / "package").write_text("first\n")
        self.git("add", "package")
        self.commit("first", "2024-01-01T00:00:00Z")
        self.first = self.git("rev-parse", "HEAD")
        (self.repo / "package").write_text("second\n")
        self.git("add", "package")
        self.commit("second", "2024-02-01T00:00:00Z")
        self.second = self.git("rev-parse", "HEAD")

        self.ci = root / "ci"
        (self.ci / "scripts").mkdir(parents=True)
        shutil.copy2(ROOT / "scripts/update-feeds.sh", self.ci / "scripts")
        self.conf = self.ci / "feeds.conf"
        self.conf.write_text(f"src-git example {self.repo}^{self.second}\n")
        self.snapshot = root / "snapshot"
        self.snapshot.mkdir()
        (self.snapshot / "version.buildinfo").write_text("r1-abcdef1234\n")

    def git(self, *args, env=None, input=None):
        return subprocess.run(
            ["git", "-C", str(self.repo), *args], env=env or self.env,
            input=input, text=True, capture_output=True, check=True).stdout.strip()

    def commit(self, message, date):
        env = self.env | {"GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date}
        self.git("commit", "-q", "-m", message, env=env)

    def run_update(self, *args):
        return subprocess.run(
            ["bash", str(self.ci / "scripts/update-feeds.sh"), *map(str, args)],
            cwd=self.repo, env=self.env, text=True, capture_output=True)

    def snapshot_at(self, commit):
        (self.snapshot / "feeds.buildinfo").write_text(
            f"src-git example https://example.invalid/feed.git^{commit}\n")

    def test_snapshot_pin_with_explicit_bare_repository_policy(self):
        self.snapshot_at(self.first)
        result = self.run_update("--snapshot", self.snapshot)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"src-git example {self.repo}^{self.first}\n",
                      self.conf.read_text())

    def test_date_pin_with_explicit_bare_repository_policy(self):
        result = self.run_update("2024-01-15T00:00:00Z")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"src-git example {self.repo}^{self.first}\n",
                      self.conf.read_text())

    def test_snapshot_pin_rejects_a_commit_outside_default_branch(self):
        tree = self.git("rev-parse", "HEAD^{tree}")
        other = self.git("commit-tree", tree, input="unrelated\n")
        self.git("update-ref", "refs/heads/other", other)
        self.snapshot_at(other)
        before = self.conf.read_text()
        result = self.run_update("--snapshot", self.snapshot)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not on the default branch", result.stderr)
        self.assertEqual(self.conf.read_text(), before)


if __name__ == "__main__":
    unittest.main()
