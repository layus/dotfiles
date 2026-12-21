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
   build was already made after the commit).
5. Verify the change actually landed (e.g. inspect the generated file);
   `applied successfully` only means *some* build was activated.

## Bootstrap fallback

If `nix-update` itself is broken or not installed, use `./rebuild <hm|nixos|both>`
at the repo root. It reuses the same library but always builds from the
committed flake.lock (tracked inputs are not updated).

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
