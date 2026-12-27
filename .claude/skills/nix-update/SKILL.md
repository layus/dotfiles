---
name: nix-update
description: Build and apply NixOS / home-manager updates in this repo with the nix-update command. Use whenever asked to rebuild, switch, apply, or activate the system or home configuration.
---

# Applying configuration changes with nix-update

This repo uses a custom `nix-update` tool (source: `pkgs/by-name/ni/nix-update/`)
to build and activate the NixOS and home-manager configurations.

## Usage

```
nix-update <os|hm|both> [build|apply|switch|status|waybar] [--rebuild]
```

- `os` = NixOS system config, `hm` = home-manager, `both` = both.
- `build`  — build the configuration (no activation).
- `apply`  — activate the **last built** result. For `os` this is boot
  activation (`switch-to-configuration boot`).
- `switch` — like `apply`, but `os` is switched live
  (`switch-to-configuration switch`). For `hm` it is identical to `apply`.
- `--rebuild` (with `apply`/`switch`) — build from the current commit first,
  then activate.
- `status` — show state of the last build.

**`apply`/`switch` do NOT build by default.** They activate whatever the last
build produced, which may be a stale build made by the background timer
before your commit. After changing the config, always pass `--rebuild`.

Typical commands:

```sh
nix-update hm switch --rebuild   # build current commit and activate home-manager
nix-update os switch --rebuild   # build current commit and switch NixOS live
nix-update os apply --rebuild    # build current commit, activate NixOS at next boot
nix-update both build            # build everything without activating
nix-update hm switch             # activate the already-built (e.g. timer) result
```

## IMPORTANT: commit BEFORE applying

`nix-update` refuses to **activate** from a dirty git tree:

- A build from a dirty tree is marked "non-activatable"; `apply` will fail
  with "build was from a dirty tree - refusing to activate. Commit and
  rebuild first."
- Some operations abort outright with "Flake directory has uncommitted
  changes. Commit first."

So the workflow when changing this config is always:

1. Edit the configuration.
2. Optionally `nix-update <target> build` to test the build (works dirty,
   with a warning).
3. `git add` + `git commit` (a nixpkgs-fmt pre-commit hook runs; if it
   reformats files, re-add and commit again).
4. `nix-update <target> switch --rebuild` (or plain `switch`/`apply` if a
   build was already made after the commit). For `os` (and `both`), Claude
   cannot do this step, as it needs sudo: run `nix-update os build`, then ask
   the user to run `nix-update os switch`.
5. Verify the change actually landed (e.g. inspect the generated file);
   `applied successfully` only means *some* build was activated.

## The committed flake.lock is old on purpose

The committed `flake.lock` is a known-good version for bootstrapping, not what
the machines run. `nix-update` bumps nixpkgs, homeManager and nixvim to their
latest version in a copy of the flake at each build; the bumped lock is never
written back to the repo. So:

- An old `flake.lock` is not a problem: do not report it, and do not update or
  commit it unless asked.
- Plain `nix eval .#...` / `nix build .#...` use that old lock. Fine to check
  that options evaluate, but the versions they show (kernel, packages, nixos
  release) are not what will be installed. A gap with the running system is
  expected, and is not a downgrade.
- To check a change against the real inputs, use `nix-update <target> build`.
  To see real versions, look at `nix-update <target> status` or the running
  system.

## ./bootstrap is not for applying changes

`./bootstrap <hm|os|both>` (formerly `./rebuild`) builds from the committed
lock, for a fresh machine (see `seed`) or when `nix-update` itself is broken.
Never use it, or suggest it, in any other case.

## Automation

Systemd user timers `nix-update-os` / `nix-update-hm` (see
`home/modules/nix-update.nix`, option `services.nix-update.targets`)
periodically run builds in the background; pending updates show up in the
waybar/motd status.

With `services.nix-update.autoApply` (hm only), `nix-update-hm-apply` runs
`nix-update hm auto-apply` after each background build and on each screen lock.
It activates a `ready` build only while swaylock is running, or right away when
no sway session is running. It then checks that the login shell still works
and rolls back to the previous generation if not. Failures show as `failed`; logs are in
`journalctl --user -u nix-update-hm-apply`.

`nix-update <os|hm> gc [--dry-run]` deletes old generations, keeping the
current, previous and booted ones and everything from the last week. Only
store paths of the removed generations (and replaced builds) are deleted, not
other rootless paths. `os gc` needs root. Timers: `nix-update-hm-gc` (user) and
`nix-update-os-gc` (system, `services.nix-update.gc` in
`nixos/common/nix-update.nix`).
