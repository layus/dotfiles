{ config, lib, pkgs, ... }:

{
  home.username = "layus";
  home.stateVersion = "21.11";

  # Remote-only machine: auto-apply checks that ssh logins still work, and rolls
  # back otherwise.
  services.nix-update.autoApply = true;
}
