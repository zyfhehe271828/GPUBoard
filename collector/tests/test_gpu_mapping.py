"""Check the GPU index mapping without connecting to the training host."""
import runpy
import subprocess
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

COLLECTOR = Path(__file__).resolve().parents[1] / "monitor_web_thermal.py"
if __name__ == "__main__" and len(sys.argv) > 1 and not sys.argv[1].startswith("-"):
    COLLECTOR = Path(sys.argv.pop(1))


class GPUMappingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.env = {"__name__": "test_collector"}
        exec(runpy.run_path(str(COLLECTOR))["COLLECTOR"], cls.env)

    def sample(self, visible, rows=None):
        nodes = "".join(
            f"<gpu><uuid>GPU-{i}</uuid><minor_number>{3-i}</minor_number>"
            f"<utilization><gpu_util>{i * 10} %</gpu_util></utilization></gpu>"
            for i in visible
        )
        results = [SimpleNamespace(stdout=f"<root><attached_gpus>4</attached_gpus>{nodes}</root>")]
        if rows is not None:
            results.append(rows if isinstance(rows, Exception) else SimpleNamespace(stdout=rows))
        with patch.object(subprocess, "run", side_effect=results) as run:
            gpus = self.env["gpu_status"]()
            self.assertEqual(run.call_count, len(results))
        self.assertEqual([gpu["index"] for gpu in gpus], list(range(4)))
        for gpu in gpus:
            self.assertEqual(gpu["available"], gpu["util"] is not None)
        return [gpu["util"] for gpu in gpus]

    def test_full_sample(self):
        self.assertEqual(self.sample(range(4)), [0, 10, 20, 30])

    def test_partial_sample_preserves_driver_indices(self):
        self.assertEqual(self.sample([3, 1], "1, GPU-1\n3, GPU-3"), [None, 10, None, 30])
        self.assertEqual(self.sample([0, 2], "2, GPU-2\n0, GPU-0"), [0, None, 20, None])

    def test_replaced_and_ambiguous_cards(self):
        self.assertEqual(self.sample([1, 3], "1, GPU-1\n3, GPU-9"), [None, 10, None, None])
        self.assertEqual(self.sample([1, 3], "1, GPU-1\n1, GPU-3"), [None] * 4)

    def test_timeout_or_no_cards(self):
        self.assertEqual(self.sample([1, 3], subprocess.TimeoutExpired("nvidia-smi", 2)), [None] * 4)
        self.assertEqual(self.sample([]), [None] * 4)


if __name__ == "__main__":
    unittest.main()
