"""An interrupted build must not stay "building" forever."""

import json
import os
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from nix_update_lib import load_state, process_id

HERE = Path(__file__).resolve().parent

# Runs a build whose body is given as argument, without needing nix.
BUILDER = """
import sys, time
from pathlib import Path
from types import SimpleNamespace
from nix_update_lib import App, NixUpdateError, raise_on_signals

class FakeApp(App):
    def __init__(self):
        pass
    def resolve_target(self, target):
        return SimpleNamespace(state_file=Path(sys.argv[1]))
    def _build_one_unguarded(self, target):
        self.write_state(self.resolve_target(target), "building")
        print("started", flush=True)
        exec(sys.argv[2])

raise_on_signals()
FakeApp()._build_one("hm")
"""


class InterruptedBuild(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state_file = Path(tmp.name) / "state.json"

    def build(self, body):
        proc = subprocess.Popen(
            [sys.executable, "-c", BUILDER, str(self.state_file), body],
            env={**os.environ, "PYTHONPATH": str(HERE)},
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        )
        self.addCleanup(proc.stdout.close)
        self.assertEqual(proc.stdout.readline(), "started\n")
        return proc

    def on_disk(self):
        return json.loads(self.state_file.read_text())

    def test_signals_are_recorded(self):
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            with self.subTest(sig=sig):
                proc = self.build("time.sleep(60)")
                self.assertEqual(load_state(self.state_file)["status"], "building")
                proc.send_signal(sig)
                self.assertNotEqual(proc.wait(10), 0)
                self.assertEqual(self.on_disk()["status"], "failed")
                self.assertIn("interrupted", self.on_disk()["error"])

    def test_unexpected_error_is_recorded(self):
        self.build("raise OSError('disk full')").wait(10)
        self.assertEqual(self.on_disk()["status"], "failed")
        self.assertIn("OSError: disk full", self.on_disk()["error"])

    def test_killed_build_is_reported_as_failed(self):
        proc = self.build("time.sleep(60)")
        proc.kill()
        proc.wait(10)
        self.assertEqual(self.on_disk()["status"], "building")
        self.assertEqual(load_state(self.state_file)["status"], "failed")

    def test_reused_pid_and_old_state_files(self):
        for extra in ({"builder": f"{os.getpid()}:1"}, {}):
            with self.subTest(extra=extra):
                self.state_file.write_text(json.dumps({"status": "building", **extra}))
                self.assertEqual(load_state(self.state_file)["status"], "failed")

    def test_live_process(self):
        self.state_file.write_text(json.dumps({"status": "building", "builder": process_id(os.getpid())}))
        self.assertEqual(load_state(self.state_file)["status"], "building")


if __name__ == "__main__":
    unittest.main()
