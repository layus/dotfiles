{ config, lib, pkgs, ... }:

{
  home.username = "gmaudoux";
  home.stateVersion = "21.11";

  services.nix-update.autoApply = true;
}
