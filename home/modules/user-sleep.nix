{ config, pkgs, lib, ... }:

# Sleep and resume for user units.
#
# User units cannot depend on the system's sleep.target, so a small listener
# follows logind and switches between two user targets that exclude each other:
#
#   awake.target   active from login on, except while sleeping
#   sleep.target   reached before the machine sleeps, left on resume
#
# To run a service only while awake (stopped before sleep, started on resume):
#
#   Unit.PartOf = [ "awake.target" ];
#   Unit.After = [ "awake.target" ];
#   Install.WantedBy = [ "awake.target" ];
#
# After= is not optional: stop order is the reverse of start order, so this is
# what makes the machine wait for the service to be stopped.
#
# To run a command before sleeping, use a oneshot with
#
#   Unit.Before = [ "sleep.target" ];
#   Install.WantedBy = [ "sleep.target" ];
#
# If the command leaves something running, such as a screen locker, make it
# Type=forking instead. Do not add PartOf=sleep.target: it would be stopped on
# resume.
#
# All of this must fit in logind's InhibitDelayMaxSec= (5s by default), after
# which the machine sleeps regardless.

let
  cfg = config.services.user-sleep;
in
{
  options.services.user-sleep.enable =
    lib.mkEnableOption "awake.target and sleep.target for user units";

  config = lib.mkIf cfg.enable {
    systemd.user.targets.awake = {
      Unit.Description = "System is awake";
      Install.WantedBy = [ "default.target" ];
    };

    systemd.user.targets.sleep = {
      Unit = {
        Description = "System is going to sleep";
        Conflicts = [ "awake.target" ];
        After = [ "awake.target" ];
      };
    };

    systemd.user.services.user-sleep-listener = {
      Unit = {
        Description = "Switch between awake.target and sleep.target";
        # Never give up: without it, nothing follows sleep any more.
        StartLimitIntervalSec = 0;
      };
      Service = {
        ExecStart = lib.getExe pkgs.user-sleep-listener;
        Restart = "always";
        RestartSec = 1;
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}
