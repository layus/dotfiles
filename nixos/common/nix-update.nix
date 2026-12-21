# Unattended daily NixOS upgrade through nix-update.
#
# Replaces `system.autoUpgrade`: nix-update fast-forwards the checkout, bumps
# the tracked inputs in a self-contained copy of the flake, builds it, verifies
# it rebuilds from its embedded sources, and switches to it.  Unlike a plain
# `nixos-rebuild --override-input ...`, the result carries the verified git rev
# that the config-integrity activation check (see ../default.nix) requires.
{ config, lib, pkgs, ... }:

let
  cfg = config.services.nix-update;

  nixUpdatePkg = pkgs.nix-update.override {
    flakeDir = cfg.flakeDir;
  };
in
{
  options.services.nix-update = {
    autoUpgrade = lib.mkEnableOption "daily build and switch of this system with nix-update";

    user = lib.mkOption {
      type = lib.types.str;
      default = "layus";
      description = "User owning the flake checkout; nix-update runs as this user.";
    };

    flakeDir = lib.mkOption {
      type = lib.types.str;
      default = "${config.users.users.${cfg.user}.home}/.config/nixpkgs";
      defaultText = lib.literalExpression ''"''${config.users.users.''${cfg.user}.home}/.config/nixpkgs"'';
      description = "Path to the flake checkout.";
    };

    gc = {
      enable = lib.mkEnableOption ''
        deletion of old system generations, with the store paths only they
        used. Keeps the current, previous and booted generations, and
        everything from the last week. Unlike `nix.gc`, leaves unrelated
        rootless paths alone'';

      dates = lib.mkOption {
        type = lib.types.str;
        default = "weekly";
        description = "systemd OnCalendar expression for the garbage collection timer.";
      };
    };

    dates = lib.mkOption {
      type = lib.types.str;
      default = "04:40";
      description = "systemd OnCalendar expression for the upgrade timer.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.gc.enable {
      systemd.services.nix-update-os-gc = {
        description = "Delete old system generations";
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${nixUpdatePkg}/bin/nix-update os gc";
          Nice = 19;
          IOSchedulingClass = "idle";
        };
        startAt = cfg.gc.dates;
      };

      systemd.timers.nix-update-os-gc.timerConfig = {
        Persistent = true;
        RandomizedDelaySec = "30min";
      };
    })

    (lib.mkIf cfg.autoUpgrade {
      systemd.services.nix-update-os = {
        description = "Build and switch to the latest NixOS configuration (nix-update)";

        # Never interrupt ourselves while switching.
        restartIfChanged = false;
        unitConfig.X-StopOnRemoval = false;

        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];

        # nix-update invokes `sudo` for the activation steps.
        path = [ "/run/wrappers" ];

        # No interactive git credential prompts.  (Without an SSH key, nix-update
        # itself falls back to fetching the public upstream over HTTPS.)
        environment.GIT_TERMINAL_PROMPT = "0";

        serviceConfig = {
          Type = "oneshot";
          User = cfg.user;
          ExecStart = "${nixUpdatePkg}/bin/nix-update os switch --rebuild";
          Nice = 19;
          IOSchedulingClass = "idle";
        };

        startAt = cfg.dates;
      };

      systemd.timers.nix-update-os.timerConfig = {
        Persistent = true;
        RandomizedDelaySec = "30min";
      };

      # The exact commands nix-update runs through sudo when activating.
      security.sudo.extraRules = [{
        users = [ cfg.user ];
        commands = map
          (command: { inherit command; options = [ "NOPASSWD" ]; })
          [
            "${pkgs.nix}/bin/nix-env --profile /nix/var/nix/profiles/system --set /nix/store/*"
            "/nix/store/*/bin/switch-to-configuration switch"
            "/nix/store/*/bin/switch-to-configuration boot"
          ];
      }];
    })
  ];
}
