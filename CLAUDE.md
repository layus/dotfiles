# NixOS / home-manager configuration

- Build and apply with `nix-update` only (see the `nix-update` skill). Never
  with `./bootstrap`, `nixos-rebuild` or `home-manager`. `./bootstrap` is for
  fresh machines, or when `nix-update` itself is broken.
- Claude cannot activate the NixOS config in any way: it needs sudo. Commit,
  run `nix-update os build`, then ask the user to run `nix-update os switch`.
  Same for `nix-update os gc`. Home-manager (`hm`) needs no sudo.
- The committed `flake.lock` is outdated by design: it is the known-good
  version for `./bootstrap`. `nix-update` uses the latest inputs without
  writing them back. Do not bump it, and do not flag it as a problem.
- Hence `nix eval .#...` shows older versions than the machines run. Use it to
  check that options evaluate, not to find out versions or predict a
  downgrade. `nix-update <os|hm> build` checks against the real inputs.
