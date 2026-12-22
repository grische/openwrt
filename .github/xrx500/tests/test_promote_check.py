#!/usr/bin/env python3
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/promote-check.sh"

GH = """\
#!/usr/bin/env python3
import json
import os
from pathlib import Path
import sys

args = sys.argv[1:]
if args[:1] == ["api"]:
    endpoint = next(a for a in args if a.startswith("repos/"))
    if endpoint == "repos/test/repo/actions/runs/123":
        print(json.dumps({"path": ".github/workflows/xrx500.yml",
                          "event": "workflow_dispatch",
                          "head_branch": "intel-mips-xrx500-ci-next",
                          "head_sha": "candidate",
                          "head_repository": {"full_name": "test/repo"},
                          "status": "completed", "conclusion": "success",
                          "display_title": "release"}))
    elif endpoint == "repos/test/repo":
        print("automation")
    elif "/actions/workflows/xrx500-update.yml/" in endpoint:
        print("456")
    elif "/git/ref/heads/" in endpoint:
        print("candidate")
    elif "/jobs?" in endpoint:
        if os.environ["CASE"] != "missing-target":
            print("1\\tsuccess\\tImages, kernel modules, SDK and ImageBuilder")
        print("2\\tsuccess\\tSign and assemble the download tree")
    elif endpoint.endswith("/actions/jobs/1"):
        print("Check the images")
    elif endpoint.endswith("/actions/jobs/2"):
        print("Assemble, index and sign")
        if os.environ["CASE"] != "missing-smoke":
            print("Build images with the ImageBuilder")
    elif "/artifacts?" in endpoint:
        if os.environ["CASE"] != "missing":
            print("openwrt-r1-intel-mips-xrx500-report")
    else:
        raise SystemExit("unexpected endpoint: " + endpoint)
elif args[:2] == ["run", "download"]:
    dest = Path(args[args.index("-D") + 1])
    dest.mkdir(parents=True, exist_ok=True)
    if args[args.index("-n") + 1] == "xrx500-pending":
        (dest / "pending.json").write_text(json.dumps({
            "ci_next": "candidate", "prefix": "", "next": "main",
            "snapshot": "r1", "base": "base"}))
    else:
        case = os.environ["CASE"]
        if case != "missing-report":
            failures = {
                "timeout": "shard-04 ran out of time\\n",
                "target-failure": "target: ERROR: package/network/foo failed to build.\\n",
                "optional-failure": "shard-07: ERROR: package/feeds/packages/clamav failed to build.\\n",
            }
            (dest / "failed.txt").write_text(failures.get(case, ""))
        (dest / "packages.tsv").write_text("packages/zlog1.2-1.apk\\tshard-01\\tzlog1.2\\tzlog\\n")
        (dest / "public-key.pem").write_text("wrong" if case == "wrong-key" else "key")
elif args[:2] == ["release", "download"]:
    dest = Path(args[args.index("-D") + 1])
    dest.mkdir(parents=True, exist_ok=True)
    (dest / "failed.txt").write_text("")
    (dest / "packages.tsv").write_text("packages/zlog-1.apk\\tshard-01\\tzlog\\tzlog\\n")
    (dest / "public-key.pem").write_text("key")
else:
    raise SystemExit("unexpected gh arguments: " + repr(args))
"""


class PromoteFailureTest(unittest.TestCase):
    def test_failure_reports_reason_with_and_without_extra_fields(self):
        for case, message, extra in (
            ("missing", "The build has no report artifact.", None),
            ("timeout", "A package shard ran out of time, so packages are missing.",
             "LOG=report/failed.txt"),
            ("missing-smoke", "The build did not complete the required image checks.", None),
            ("missing-target", "The build did not complete the required image checks.", None),
            ("missing-report", "The build report is incomplete.", None),
            ("wrong-key", "The build signed with another key than the last promoted build.",
             "LOG=report/public-key.pem"),
            ("target-failure", "The target build has failed packages.", "LOG=regression/regression.txt"),
        ):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                gh = root / "gh"
                gh.write_text(GH)
                gh.chmod(0o755)
                out = root / "out"
                env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}",
                           GITHUB_REPOSITORY="test/repo", CASE=case)
                result = subprocess.run(
                    ["bash", str(SCRIPT), "123", str(out)], env=env,
                    text=True, capture_output=True)
                self.assertEqual(result.returncode, 1)
                self.assertNotIn("unbound variable", result.stderr)
                values = subprocess.check_output(
                    ["bash", "-c",
                     'source "$1"; printf "%s\\n%s\\n" "$PROMOTE" "$REASON"',
                     "bash", str(out / "promote.env")], text=True)
                self.assertEqual(values, f"no\n{message}\n")
                failure = (out / "failure.env").read_text()
                self.assertIn("STAGE=promote\n", failure)
                if extra:
                    self.assertIn(extra + "\n", failure)

    def test_optional_package_regression_does_not_block_images(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            gh = root / "gh"
            gh.write_text(GH)
            gh.chmod(0o755)
            out = root / "out"
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}",
                       GITHUB_REPOSITORY="test/repo", CASE="optional-failure")
            result = subprocess.run(
                ["bash", str(SCRIPT), "123", str(out)], env=env,
                text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("PROMOTE=yes", (out / "promote.env").read_text())
            regression = (out / "regression/regression.txt").read_text()
            self.assertIn("clamav", regression)
            self.assertIn("zlog", regression)


if __name__ == "__main__":
    unittest.main()
