#!/usr/bin/env python3
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class ShardConfigTest(unittest.TestCase):
    def test_disabled_mesa_llvm_does_not_select_llvm_packages(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            info = root / "packageinfo"
            info.write_text(
                "Source-Makefile: package/llvm/Makefile\n"
                "Build-Depends: llvm/host\n"
                "Package: libclang\nRepository: video\n@@\n"
                "Source-Makefile: package/mesa/Makefile\n"
                "Build-Depends: MESA_TARGET_LLVM:llvm\n"
                "Package: libmesa\nRepository: video\n@@\n"
                "Source-Makefile: package/qt/Makefile\n"
                "Package: qt\nRepository: video\nDepends: +libmesa\n@@\n")
            weights = root / "weights"
            weights.write_text("llvm src 6000\n")
            out = root / "plan"
            subprocess.run(
                ["python3", str(ROOT / "scripts/plan-shards.py"), str(info),
                 str(out), "--shards", "2", "--cores", "1",
                 "--weights", str(weights), "--config", str(ROOT / "shard.config")],
                check=True, capture_output=True, text=True)
            qt_owner = next(p for p in out.glob("shard-*.list")
                            if "qt" in p.read_text().splitlines())
            selected = qt_owner.with_suffix(".packages").read_text().splitlines()
            self.assertIn("libmesa", selected)
            self.assertNotIn("libclang", selected)
            self.assertTrue(any("llvm" in p.read_text().splitlines()
                                for p in out.glob("shard-*.list")))

    def test_disabled_settings_must_remain_disabled_after_defconfig(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            policy = root / "policy"
            config = root / "config"
            policy.write_text("# CONFIG_MESA_USE_LLVM is not set\n"
                              "# CONFIG_MESA_TARGET_LLVM is not set\n")
            script = ROOT / "scripts/check-shard-config.sh"
            for value, expected in (("", 0), ("# CONFIG_MESA_TARGET_LLVM is not set\n", 0),
                                    ("CONFIG_MESA_TARGET_LLVM=y\n", 1),
                                    ("CONFIG_MESA_TARGET_LLVM=m\n", 1)):
                with self.subTest(value=value):
                    config.write_text(value)
                    result = subprocess.run(
                        ["bash", str(script), str(policy), str(config)],
                        capture_output=True, text=True)
                    self.assertEqual(result.returncode, expected, result.stderr)

    def test_disabled_hyphenated_packages_must_remain_disabled(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            policy = root / "policy"
            config = root / "config"
            policy.write_text("# CONFIG_PACKAGE_libvulkan-imagination is not set\n")
            script = ROOT / "scripts/check-shard-config.sh"
            for value, expected in (("# CONFIG_PACKAGE_libvulkan-imagination is not set\n", 0),
                                        ("CONFIG_PACKAGE_libvulkan-imagination=y\n", 1),
                                        ("CONFIG_PACKAGE_libvulkan-imagination=m\n", 1)):
                    with self.subTest(value=value):
                        config.write_text(value)
                        result = subprocess.run(
                            ["bash", str(script), str(policy), str(config)],
                            capture_output=True, text=True)
                        self.assertEqual(result.returncode, expected, result.stderr)


if __name__ == "__main__":
    unittest.main()
