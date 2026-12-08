#!/usr/bin/env python3
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/failure-bundle.sh"


class FailureBundleTest(unittest.TestCase):
    def test_collects_flattened_single_artifact_and_nested_artifacts(self):
        for layout in ("flat-check", "flat-push", "nested"):
            with self.subTest(layout=layout), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                incoming = root / "in"
                incoming.mkdir()
                check = incoming if layout == "flat-check" else incoming / "xrx500-state"
                push = incoming if layout == "flat-push" else incoming / "xrx500-push-state"
                if layout != "flat-push":
                    check.mkdir(exist_ok=True)
                    (check / "failure.env").write_text(
                        "CLASS=transient\nSTAGE=promote\nMESSAGE=timeout\n"
                        "LOG=report/failed.txt\n")
                    (check / "pending.json").write_text(
                        json.dumps({"next": "main", "ci_next": "candidate"}))
                    (check / "report").mkdir()
                    (check / "report/failed.txt").write_text("timed out\n")
                if layout != "flat-check":
                    push.mkdir(exist_ok=True)
                    (push / "failure.env").write_text(
                        "CLASS=lease\nSTAGE=push\nMESSAGE=moved\nLOG=push.log\n")
                    (push / "push.log").write_text("lease rejected\n")
                bundle = root / "bundle"
                subprocess.run(
                    ["bash", str(SCRIPT), "--collect", str(incoming), str(bundle)],
                    env=dict(os.environ, GITHUB_REPOSITORY="test/repo"),
                    check=True, capture_output=True, text=True)
                meta = json.loads((bundle / "meta.json").read_text())
                expected_stage = "promote" if layout == "flat-check" else "push"
                self.assertEqual(meta["stage"], expected_stage)
                self.assertEqual(meta["message"], "timeout" if layout == "flat-check"
                                 else "moved")
                self.assertTrue((bundle / "logs" / meta["failing"]["log"]).is_file())
                if layout != "flat-push":
                    self.assertEqual(meta["candidate"]["ci_next"], "candidate")


if __name__ == "__main__":
    unittest.main()
