"""Prune old generations of the profiles that nix-update activates.

Kept in each profile: the current generation, the one before it, the ones that
are booted or running, and everything created during the last week.  This is
what `nix-collect-garbage --delete-older-than` lacks: it may delete the booted
generation, and it never sees another user's home-manager profile.

`nix-update os gc` (root) handles the system profile, and refreshes the boot
menu so that it lists no deleted generation.  `nix-update hm gc` (user) handles
the home-manager profiles, and the builds (hm and os) that a newer build
replaced before they were activated.

This is not a full store collection: only the closures of what gets removed are
deleted, minus the paths still in use.  Unrelated paths survive even if they
have no root, e.g. development builds, and so does everything they refer to.
"""

from __future__ import annotations

import errno
import getpass
import os
import re
import subprocess
import time
from pathlib import Path

from nix_update_lib import NixUpdateError

KEEP_DAYS = 7
SYSTEM_PROFILE = Path("/nix/var/nix/profiles/system")
# How long to wait for another activation to finish, in seconds.
LOCK_TIMEOUT = 600
LOCK_RETRY = 5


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


def _refresh_boot_menu(dry_run: bool) -> None:
    """Drop the deleted generations from the boot menu.

    switch-to-configuration fails with EAGAIN while another one runs.  That is
    common: a switch that changes our timer may start us right away.
    """
    cmd = [f"{SYSTEM_PROFILE}/bin/switch-to-configuration", "boot"]
    print(("would run: " if dry_run else "running: ") + " ".join(cmd), flush=True)
    if dry_run:
        return
    deadline = time.monotonic() + LOCK_TIMEOUT
    while (rc := subprocess.run(cmd, check=False).returncode) == errno.EAGAIN and time.monotonic() < deadline:
        print("another activation is running, waiting for it", flush=True)
        time.sleep(LOCK_RETRY)
    if rc != 0:
        raise NixUpdateError(f"Command failed ({rc}): {' '.join(cmd)}")


def _closure(roots: list[Path]) -> list[str]:
    valid = [str(r.resolve()) for r in roots if r.exists()]
    if not valid:
        return []
    proc = subprocess.run(["nix-store", "--query", "--requisites", *valid], check=False, text=True, stdout=subprocess.PIPE)
    if proc.returncode != 0:
        raise NixUpdateError("Could not list the paths to collect; nothing was deleted.")
    return proc.stdout.splitlines()


def _delete_paths(paths: list[str], dry_run: bool) -> None:
    """Delete those of `paths` that nothing uses any more."""
    # Paths may be gone already, e.g. after an interrupted run.
    paths = [p for p in paths if os.path.lexists(p)]
    print(f"{'would check' if dry_run else 'checking'} {len(paths)} store paths, deleting the unused ones", flush=True)
    if paths and not dry_run:
        rc = subprocess.run(
            ["nix", "--extra-experimental-features", "nix-command", "store", "delete", "--stdin", "--skip-alive"],
            input="\n".join(paths) + "\n", text=True, check=False,
        ).returncode
        if rc != 0:
            raise NixUpdateError(f"nix store delete failed ({rc}); will retry at the next gc.")


def _remove(state_dir: Path, plan: dict[Path, list[int]], stale: list[Path], dry_run: bool) -> None:
    """Remove generations and stale roots, then the store paths only they used."""
    roots = [generations(profile)[n] for profile, old in plan.items() for n in old] + stale

    # Once the roots are gone, nothing tells their paths from unrelated rootless
    # ones.  So list them first, on disk, to survive an interruption.
    pending = state_dir / "gc-pending"
    paths = set(_closure(roots))
    interrupted = pending.exists()
    if interrupted:
        paths.update(pending.read_text(encoding="utf-8").split())
    if not paths and not roots:
        return
    if not dry_run:
        state_dir.mkdir(parents=True, exist_ok=True)
        tmp = pending.with_suffix(".tmp")
        tmp.write_text("\n".join(sorted(paths)) + "\n", encoding="utf-8")
        tmp.replace(pending)

    for profile, old in plan.items():
        if old:
            _run(["nix-env", "--profile", str(profile), "--delete-generations", *map(str, old)], dry_run)
        # An interrupted run may have deleted generations but not refreshed the
        # menu.  Do it before deleting the store paths these entries boot.
        if profile == SYSTEM_PROFILE and (old or interrupted):
            _refresh_boot_menu(dry_run)
    for link in stale:
        print(f"{'would remove' if dry_run else 'removing'} root {link}")
        if not dry_run:
            link.unlink()

    _delete_paths(sorted(paths), dry_run)
    if not dry_run:
        pending.unlink()


def cmd_gc(target: str, *, dry_run: bool, keep_days: int = KEEP_DAYS) -> int:
    state = Path(os.environ.get("XDG_STATE_HOME", str(Path.home() / ".local/state")))
    stale: list[Path] = []
    if target == "os":
        if os.getuid() != 0 and not dry_run:
            raise NixUpdateError("os gc must run as root (or with --dry-run)")
        in_use = {Path(p).resolve() for p in ("/run/booted-system", "/run/current-system")}
        profiles = [SYSTEM_PROFILE]
    elif target == "hm":
        in_use = {(state / "home-manager/gcroots/current-home").resolve()}
        bases = (state / "nix/profiles", Path("/nix/var/nix/profiles/per-user") / getpass.getuser())
        profiles = [b / n for b in bases for n in ("home-manager", "profile") if (b / n).is_symlink()]
        # Replaced builds, and roots left by old versions, which called the
        # "os" target "nixos".
        stale = sorted((state / "nix/gcroots").glob("nix-update-superseded-*"))
        old_roots = (state / "nix-update/result-nixos", state / "nix/gcroots/nix-update-nixos")
        stale += [p for p in old_roots if p.is_symlink()]
    else:
        raise NixUpdateError("gc requires a single target: os or hm")

    plan = {p: to_delete(p, in_use, keep_days, time.time()) for p in profiles}
    for profile, old in plan.items():
        print(f"{profile}: {len(generations(profile))} generations, {len(old)} to delete")
    _remove(state / "nix-update", plan, stale, dry_run)
    return 0
