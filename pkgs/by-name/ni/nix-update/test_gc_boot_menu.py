"""gc must refresh the boot menu, even when another activation is running."""

import tempfile
import unittest
from pathlib import Path
from unittest import mock

import nix_update_gc as gc
from nix_update_lib import NixUpdateError


class BootMenu(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.log = self.dir / "log"
        self.profile = self.dir / "system"
        (self.profile / "bin").mkdir(parents=True)
        for patch in (
            mock.patch.object(gc, "SYSTEM_PROFILE", self.profile),
            mock.patch.object(gc, "LOCK_RETRY", 0),
        ):
            patch.start()
            self.addCleanup(patch.stop)

    def script(self, body):
        path = self.profile / "bin/switch-to-configuration"
        path.write_text(f'#!/bin/sh\necho "$1" >> {self.log}\n{body}\n')
        path.chmod(0o755)

    def calls(self):
        return self.log.read_text().split() if self.log.exists() else []

    def test_waits_for_the_lock(self):
        self.script(f'[ "$(wc -l < {self.log})" -ge 3 ] || exit 11')
        gc._refresh_boot_menu(False)
        self.assertEqual(self.calls(), ["boot"] * 3)

    def test_gives_up_on_the_lock(self):
        self.script("exit 11")
        with mock.patch.object(gc, "LOCK_TIMEOUT", 0), self.assertRaises(NixUpdateError):
            gc._refresh_boot_menu(False)

    def test_other_failures_are_not_retried(self):
        self.script("exit 1")
        with self.assertRaises(NixUpdateError):
            gc._refresh_boot_menu(False)
        self.assertEqual(self.calls(), ["boot"])

    def test_refreshes_after_an_interrupted_run(self):
        self.script("exit 0")
        pending = self.dir / "gc-pending"
        pending.write_text("/nix/store/gone\n")
        gc._remove(self.dir, {self.profile: []}, [], False)
        self.assertEqual(self.calls(), ["boot"])
        self.assertFalse(pending.exists())

    def test_nothing_to_do(self):
        self.script("exit 0")
        gc._remove(self.dir, {self.profile: []}, [], False)
        self.assertEqual(self.calls(), [])


if __name__ == "__main__":
    unittest.main()
