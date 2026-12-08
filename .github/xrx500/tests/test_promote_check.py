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
        print("1\\tsuccess\\tbuild")
    elif "/artifacts?" in endpoint:
        if os.environ["CASE"] == "timeout":
            print("openwrt-r1-intel-mips-xrx500-report")
    else:
        raise SystemExit("unexpected endpoint: " + endpoint)
elif args[:2] == ["run", "download"]:
    dest = Path(args[args.index("-D") + 1])
    dest.mkdir(parents=True, exist_ok=True)
    if args[args.index("-n") + 1] == "xrx500-pending":
        (dest / "pending.json").write_text(json.dumps({
            "ci_next": "candidate", "prefix": "", "next": "main"}))
    else:
        (dest / "failed.txt").write_text("shard-04 ran out of time\\n")
else:
    raise SystemExit("unexpected gh arguments: " + repr(args))
"""


class PromoteFailureTest(unittest.TestCase):
    def test_failure_reports_reason_with_and_without_extra_fields(self):
        for case, message, extra in (
            ("missing", "The build has no report artifact.", None),
            ("timeout", "A package shard ran out of time, so packages are missing.",
             "LOG=report/failed.txt"),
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


if __name__ == "__main__":
    unittest.main()
