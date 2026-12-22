#!/usr/bin/env python3
import json
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/compare-packages.py"


def run(baseline, current, base_failed="", cur_failed="", options=()):
    with tempfile.TemporaryDirectory() as tmp:
        dirs = {}
        for name, rows in (("base", baseline), ("cur", current)):
            d = Path(tmp, name)
            d.mkdir()
            (d / "failed.txt").write_text(base_failed if name == "base" else cur_failed)
            if rows is not None:
                (d / "packages.tsv").write_text("".join(
                    "packages/%s-1.apk\tshard-01\t%s\t%s\n" % (n, n, s) for n, s in rows))
            dirs[name] = d
        out = Path(tmp, "out")
        proc = subprocess.run(["python3", SCRIPT, "--offline", *options,
                               dirs["base"], dirs["cur"], out],
                              capture_output=True, text=True)
        return proc.returncode, json.loads((out / "regression.json").read_text())


class CompareTest(unittest.TestCase):
    def test_image_gate_reports_but_does_not_block_shard_losses(self):
        code, result = run(
            [("zlog", "zlog"), ("clamav", "clamav")], [("zlog1.2", "zlog")],
            cur_failed="shard-07: ERROR: package/feeds/packages/clamav failed to build.\n",
            options=("--images-only",))
        self.assertEqual(code, 0)
        self.assertEqual(result["target_failures"], [])
        self.assertEqual(result["new_failures"][0]["source"], "package/feeds/packages/clamav")
        self.assertEqual(result["missing"][0]["package"], "zlog")

    def test_image_gate_blocks_target_build_and_download_failures(self):
        for kind in ("build", "download"):
            with self.subTest(kind=kind):
                code, result = run(
                    [], [],
                    cur_failed=f"target: ERROR: package/network/foo failed to {kind}.\n",
                    options=("--images-only",))
                self.assertEqual(code, 1)
                self.assertEqual(result["target_failures"],
                                 [{"source": "package/network/foo", "kind": kind}])

    def test_image_gate_blocks_target_failure_without_baseline(self):
        code, result = run(
            None, [], cur_failed="target: ERROR: package/network/foo failed to build.\n",
            options=("--images-only",))
        self.assertEqual(code, 1)
        self.assertFalse(result["baseline"])
        self.assertEqual(result["target_failures"][0]["source"], "package/network/foo")

    def test_suffix_and_source_do_not_prove_a_rename(self):
        code, result = run([("zlog", "zlog")], [("zlog1.2", "zlog")])
        self.assertEqual(code, 1)
        self.assertEqual(result["missing"][0]["package"], "zlog")

    def test_one_new_package_cannot_replace_multiple_packages(self):
        code, result = run([("foo", "src"), ("foo1", "src")], [("foo12", "src")])
        self.assertEqual(code, 1)
        self.assertEqual([item["package"] for item in result["missing"]], ["foo", "foo1"])

    def test_other_suffix_or_source_is_missing(self):
        for current in ([("zlog-extra", "zlog")], [("zlog1.2", "other")], []):
            code, result = run([("zlog", "zlog")], current)
            self.assertEqual(code, 1)
            self.assertEqual(result["missing"][0]["package"], "zlog")


if __name__ == "__main__":
    unittest.main()
