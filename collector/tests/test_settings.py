"""Check out-of-tree defaults and offline previews without reading the local deployment."""
import json
import runpy
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

ROOT = Path(__file__).resolve().parents[1]
MODULE = runpy.run_path(str(ROOT / "monitor_web_thermal.py"))
read_settings = MODULE["read_settings"]


class SettingsTests(unittest.TestCase):
    def test_example_and_missing_settings(self):
        self.assertEqual(read_settings(ROOT / "settings.example.json"), {"host": "gpu-server", "output": ""})
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(read_settings(Path(tmp) / "settings.local.json"), {})

    def test_bad_or_unexpected_fields_are_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "settings.local.json"
            for value in ([], {"unknown": True}, {"host": 5}, {"output": "bad\0path"}):
                with self.subTest(value=value):
                    config.write_text(json.dumps(value), encoding="utf-8")
                    with self.assertRaises(ValueError):
                        read_settings(config)

    def test_cli_overrides_local_values_without_ssh(self):
        main = MODULE["main"]
        args = ["monitor_web_thermal.py", "--host", "example", "--output", "/runs", "--once"]
        collector = MagicMock()
        collector.return_value.snapshot = {}
        overrides = {"read_settings": lambda _: {"host": "other", "output": "/old"}, "Collector": collector}
        with patch.dict(main.__globals__, overrides), patch.object(sys, "argv", args), patch("builtins.print"):
            main()
            collector.assert_called_once_with("example", "/runs", 5)
            collector.return_value.collect.assert_called_once_with(once=True)

    def test_no_output_directory_skips_legacy_scan(self):
        env = {"__name__": "test"}
        exec(MODULE["COLLECTOR"], env)
        with patch.dict(env, {"gpu_status": lambda: [], "planned_jobs": self.fail, "read_json": self.fail}):
            snapshot = env["sample"]("")
        self.assertEqual(snapshot["jobs"], [])
        self.assertEqual([device["index"] for device in snapshot["gpus"]], [0, 1, 2, 3])

    def test_preview_is_synthetic_and_keeps_different_units_separate(self):
        with patch.object(sys, "path", [str(ROOT), *sys.path]):
            preview = runpy.run_path(str(ROOT / "preview.py"))["Preview"]
        data = preview.read()["data"]
        self.assertEqual(data["hostname"], "gpu-demo")
        self.assertEqual(len(data["gpus"]), 4)
        self.assertEqual([j["unit"] for j in data["jobs"]], ["epoch", "iteration"])
        self.assertIsNone(data["percent"])


if __name__ == "__main__":
    unittest.main()
