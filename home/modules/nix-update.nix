{ config, pkgs, lib, ... }:

let
  cfg = config.services.nix-update;

  nixUpdatePkg = cfg.package;

  hasNixos = builtins.elem "os" cfg.targets;
  hasHm = builtins.elem "hm" cfg.targets;
  motdScope =
    if hasNixos && hasHm then "both"
    else if hasNixos then "os"
    else "hm";

in
{

  options.services.nix-update = {
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = pkgs.nix-update.override {
        flakeDir = cfg.flakeDir;
        autoApply = cfg.autoApply && hasHm;
      };
      defaultText = lib.literalMD "nix-update, set up with the options below";
      description = "The nix-update command, for other modules to refer to.";
    };

    targets = lib.mkOption {
      type = lib.types.listOf (lib.types.enum [ "os" "hm" ]);
      default = [ "hm" ];
      description = "Which targets to build/monitor. Set to [ \"os\" \"hm\" ] on NixOS machines.";
    };

    flakeDir = lib.mkOption {
      type = lib.types.str;
      default = "${config.home.homeDirectory}/.config/nixpkgs";
      description = "Path to the flake directory.";
    };

    autoApply = lib.mkEnableOption ''
      automatic activation of home-manager builds. In a sway session, the
      update is applied the next time the screen is locked; elsewhere, right
      after the build'';

    calendar = lib.mkOption {
      type = lib.types.str;
      default = "daily";
      description = "systemd OnCalendar expression for the update timer.";
    };
  };

  config = lib.mkMerge [
    {
      # Always make the nix-update command available
      home.packages = [ nixUpdatePkg ];

    }

    (lib.mkIf (cfg.targets != [ ]) {
      home.file.".ssh/rc".text = ''
        #!/bin/sh
        # X11 forwarding (sshd skips default xauth when ~/.ssh/rc exists)
        if read proto cookie && [ -n "$DISPLAY" ]; then
          if [ "$(echo "$DISPLAY" | cut -c1-10)" = "localhost:" ]; then
            echo "add unix:$(echo "$DISPLAY" | cut -c11-) $proto $cookie"
          else
            echo "add $DISPLAY $proto $cookie"
          fi | xauth -q -
        fi

        # Only print the banner for interactive (pty) sessions: stdout of
        # ~/.ssh/rc is sent to the client and would corrupt git/scp/rsync.
        if [ -n "$SSH_TTY" ]; then
          uptime 2>/dev/null
          ${nixUpdatePkg}/bin/nix-update ${motdScope} motd 2>/dev/null
        fi
      '';
      home.file.".ssh/rc".executable = true;
    })

    (lib.mkIf hasNixos {
      # NixOS updater service + timer
      systemd.user.services.nix-update-os = {
        Unit.Description = "Build NixOS config update in background";
        Service = {
          Type = "oneshot";
          ExecStart = "${nixUpdatePkg}/bin/nix-update os build";
          Nice = 19;
          IOSchedulingClass = "idle";
        };
      };

      systemd.user.timers.nix-update-os = {
        Unit.Description = "Timer for background NixOS config builds";
        Timer = {
          OnCalendar = cfg.calendar;
          Persistent = true;
          RandomizedDelaySec = "30min";
        };
        Install.WantedBy = [ "timers.target" ];
      };
    })

    (lib.mkIf hasHm {
      # Home-manager updater service + timer
      systemd.user.services.nix-update-hm = {
        Unit.Description = "Build home-manager config update in background";
        Service = {
          Type = "oneshot";
          ExecStart = "${nixUpdatePkg}/bin/nix-update hm build";
          Nice = 19;
          IOSchedulingClass = "idle";
        } // lib.optionalAttrs cfg.autoApply {
          # Not OnSuccess=: it needs systemd 249, Ubuntu 20.04 has 245.
          ExecStartPost = "${config.systemd.user.systemctlPath} --user start --no-block nix-update-hm-apply.service";
        };
      };

      systemd.user.timers.nix-update-hm = {
        Unit.Description = "Timer for background home-manager config builds";
        Timer = {
          OnCalendar = cfg.calendar;
          Persistent = true;
          RandomizedDelaySec = "30min";
        };
        Install.WantedBy = [ "timers.target" ];
      };
    })

    (lib.mkIf hasHm {
      # Delete old generations and replaced builds, with the store paths only
      # they used. The system profile is handled by services.nix-update.gc in
      # nixos/common/nix-update.nix.
      systemd.user.services.nix-update-hm-gc = {
        Unit.Description = "Delete old home-manager generations";
        Service = {
          Type = "oneshot";
          ExecStart = "${nixUpdatePkg}/bin/nix-update hm gc";
        };
      };

      systemd.user.timers.nix-update-hm-gc = {
        Unit.Description = "Timer for deleting old home-manager generations";
        Timer = {
          OnCalendar = "daily";
          Persistent = true;
          RandomizedDelaySec = "30min";
        };
        Install.WantedBy = [ "timers.target" ];
      };
    })

    (lib.mkIf (hasHm && cfg.autoApply) {
      # Started after each background build, and by lock-screen.nix on each
      # screen lock. Does nothing unless an update is ready
      # and the moment is right.
      systemd.user.services.nix-update-hm-apply = {
        Unit = {
          Description = "Apply the home-manager update if the screen is locked";
          # This service runs the activation, which must not restart it.
          X-SwitchMethod = "keep-old";
        };
        Service = {
          Type = "oneshot";
          ExecStart = "${nixUpdatePkg}/bin/nix-update hm auto-apply";
        };
      };
    })
  ];
}
