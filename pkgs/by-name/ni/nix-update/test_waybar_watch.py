"""The waybar watcher must not leave its inotifywait behind."""

import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent

WATCHER = """
import importlib.util, sys
from pathlib import Path
from nix_update_lib import raise_on_signals

spec = importlib.util.spec_from_file_location("nix_update", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

class FakeApp(module.App):
    def __init__(self):
        pass
    def _waybar_file(self, scope):
        return Path(sys.argv[2])
    def _waybar_line(self, scope):
        return "{}\\n"

raise_on_signals()
FakeApp()._waybar_watch("hm")
"""


def children(pid):
    return [int(p) for p in Path(f"/proc/{pid}/task/{pid}/children").read_text().split()]


def alive(pid):
    try:
        return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError:
        return False


@unittest.skipUnless(shutil.which("inotifywait") and shutil.which("setpriv"), "needs inotifywait and setpriv")
class WaybarWatch(unittest.TestCase):
    def test_helper_dies_with_the_watcher(self):
        for sig in (signal.SIGTERM, signal.SIGKILL):
            with self.subTest(sig=sig), tempfile.TemporaryDirectory() as tmp:
                proc = subprocess.Popen(
                    [sys.executable, "-c", WATCHER, str(HERE / "nix-update.py"), f"{tmp}/hm.json"],
                    env={**os.environ, "PYTHONPATH": str(HERE)}, stdout=subprocess.PIPE,
                )
                self.addCleanup(proc.stdout.close)
                self.addCleanup(proc.kill)
                self.assertEqual(proc.stdout.readline(), b"{}\n")
                time.sleep(0.5)  # setpriv has turned into inotifywait by then
                (helper,) = children(proc.pid)
                self.assertTrue(alive(helper))
                proc.send_signal(sig)
                proc.wait(10)
                for _ in range(50):
                    if not alive(helper):
                        break
                    time.sleep(0.1)
                self.assertFalse(alive(helper))


if __name__ == "__main__":
    unittest.main()
