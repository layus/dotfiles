{ config, pkgs, lib, ... }:

# The daemons of the sway session, as systemd user units: systemd restarts them
# when they crash, logs them to the journal (journalctl --user -u waybar), and
# stops them with the session. home-manager restarts those that changed upon
# activation.
#
# sway starts sway-session.target, once its environment is imported, see
# ../sway.nix. Applications with windows are started there too, as they depend
# on workspaces.

let
  # Substitute a command by its store path, so that a new version of it changes
  # the unit, and restarts it.
  substituteConfig = name: file: from: to:
    let template = builtins.readFile file; in
    assert lib.hasInfix from template;
    pkgs.writeText name (builtins.replaceStrings [ from ] [ to ] template);

  waybarConfig = substituteConfig "waybar-config" ../dotfiles/waybar/config
    ''"exec": "nix-update '' ''"exec": "${config.services.nix-update.package}/bin/nix-update '';
  wayDisplaysConfig = substituteConfig "way-displays-cfg.yaml" ../dotfiles/way-displays/cfg.yaml
    "CALLBACK_CMD: notify-send " "CALLBACK_CMD: ${pkgs.libnotify}/bin/notify-send ";

  mkService = { after ? [ ], restart }: description: command: {
    Unit = {
      Description = description;
      PartOf = [ "graphical-session.target" ];
      After = [ "graphical-session.target" ] ++ after;
      ConditionEnvironment = "WAYLAND_DISPLAY";
    };
    Service = {
      ExecStart = command;
      Restart = restart;
      # Slow enough to never hit the start limit (5 starts in 10s).
      RestartSec = 3;
      # Spare the programs opened from the bar or the tray. One of them is the
      # terminal of nix-update, which may be the one restarting us.
      KillMode = "process";
    };
    Install.WantedBy = [ "graphical-session.target" ];
  };

  sessionService = mkService { restart = "always"; };

  # These have a "quit" entry in their menu, which should work.
  trayService = mkService { restart = "on-failure"; after = [ "waybar.service" ]; };
in
{
  config = lib.mkIf config.custom.graphical {
    systemd.user.services = {
      way-displays = sessionService "Display configuration"
        "${pkgs.way-displays}/bin/way-displays --config ${wayDisplaysConfig}";
      waybar = sessionService "Status bar"
        "${pkgs.waybar}/bin/waybar --config ${waybarConfig} --style ${../dotfiles/waybar/style.css}";
      # default is 5700:3500
      gammastep = sessionService "Color temperature adjuster"
        "${pkgs.gammastep}/bin/gammastep -l 50.6:4.32 -t 5700:4500";

      nm-applet = trayService "NetworkManager applet"
        "${pkgs.networkmanagerapplet}/bin/nm-applet --indicator";
      udiskie = trayService "Removable disks applet"
        "${pkgs.udiskie}/bin/udiskie --tray --appindicator -A";
      # Same name as the unit shipped with blueman, which D-Bus activates.
      blueman-applet = trayService "Bluetooth applet"
        "${pkgs.blueman}/bin/blueman-applet";
      pasystray = trayService "PulseAudio applet"
        "${pkgs.pasystray}/bin/pasystray";
    };
  };
}
