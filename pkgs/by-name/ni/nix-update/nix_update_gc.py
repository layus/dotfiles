"""Prune old generations of the profiles that nix-update activates.

Kept in each profile: the current generation, the one before it, the ones that
are booted or running, and everything created during the last week.  This is
what `nix-collect-garbage --delete-older-than` lacks: it may delete the booted
generation, and it never sees another user's home-manager profile.

`nix-update os gc` (root) handles the system profile, refreshes the boot menu
so that it lists no deleted generation, and then collects the store.
`nix-update hm gc` (user) handles the home-manager profiles; the store is left
to the next `os gc`, or to `--collect`.
"""

from __future__ import annotations

import getpass
import os
import re
import subprocess
import time
from pathlib import Path

from nix_update_lib import NixUpdateError

KEEP_DAYS = 7
SYSTEM_PROFILE = Path("/nix/var/nix/profiles/system")


def generations(profile: Path) -> dict[int, Path]:
    """Generation number -> link, for a profile."""
    pattern = re.compile(re.escape(profile.name) + r"-(\d+)-link")
    return {
        int(m[1]): p
        for p in (profile.parent.iterdir() if profile.parent.is_dir() else ())
        if (m := pattern.fullmatch(p.name)) and p.is_symlink()
    }


def to_delete(profile: Path, in_use: set[Path], keep_days: int, now: float) -> list[int]:
    """Generations of `profile` that the retention policy does not keep."""
    gens = generations(profile)
    current = next(
        (n for n, link in gens.items() if profile.is_symlink() and os.readlink(profile) in (link.name, str(link))),
        None,
    )
    if current is None:
        return []  # not a profile we understand: leave it alone
    keep = {current}
    keep.update(sorted(n for n in gens if n < current)[-1:])
    for n, link in gens.items():
        if link.resolve() in in_use or link.lstat().st_mtime > now - keep_days * 86400:
            keep.add(n)
    return sorted(set(gens) - keep)


def _run(cmd: list[str], dry_run: bool) -> None:
    print(("would run: " if dry_run else "running: ") + " ".join(cmd), flush=True)
    if not dry_run and (rc := subprocess.run(cmd, check=False).returncode) != 0:
        raise NixUpdateError(f"Command failed ({rc}): {' '.join(cmd)}")


def _prune(profile: Path, in_use: set[Path], keep_days: int, dry_run: bool) -> bool:
    old = to_delete(profile, in_use, keep_days, time.time())
    print(f"{profile}: {len(generations(profile))} generations, {len(old)} to delete")
    if old:
        _run(["nix-env", "--profile", str(profile), "--delete-generations", *map(str, old)], dry_run)
    return bool(old)


def cmd_gc(target: str, *, dry_run: bool, collect: bool, keep_days: int = KEEP_DAYS) -> int:
    if target == "os":
        if os.getuid() != 0 and not dry_run:
            raise NixUpdateError("os gc must run as root (or with --dry-run)")
        in_use = {Path(p).resolve() for p in ("/run/booted-system", "/run/current-system")}
        if _prune(SYSTEM_PROFILE, in_use, keep_days, dry_run):
            _run([f"{SYSTEM_PROFILE}/bin/switch-to-configuration", "boot"], dry_run)
        collect = True
    elif target == "hm":
        state = Path(os.environ.get("XDG_STATE_HOME", str(Path.home() / ".local/state")))
        in_use = {(state / "home-manager/gcroots/current-home").resolve()}
        for base in (state / "nix/profiles", Path("/nix/var/nix/profiles/per-user") / getpass.getuser()):
            for name in ("home-manager", "profile"):
                if (base / name).is_symlink():
                    _prune(base / name, in_use, keep_days, dry_run)
        # Roots left by old versions, which called the "os" target "nixos".
        for stale in (state / "nix-update/result-nixos", state / "nix/gcroots/nix-update-nixos"):
            if stale.is_symlink():
                print(f"{'would remove' if dry_run else 'removing'} stale root {stale}")
                if not dry_run:
                    stale.unlink()
    else:
        raise NixUpdateError("gc requires a single target: os or hm")
    if collect:
        _run(["nix-store", "--gc", "--quiet"], dry_run)
    return 0
