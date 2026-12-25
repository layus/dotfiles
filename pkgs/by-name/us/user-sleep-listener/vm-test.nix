# Suspends a virtual machine to test home/modules/user-sleep.nix together with
# the listener, against the real logind and systemd. See package.nix.
{ testers, coreutils, home-manager }:

let
  bin = "${coreutils}/bin";
in
testers.runNixOSTest {
  name = "user-sleep";
  globalTimeout = 600;

  nodes.machine = { lib, ... }: {
    imports = [ "${home-manager.src}/nixos" ];

    users.users.alice = { isNormalUser = true; uid = 1000; linger = true; };
    security.polkit.enable = true; # Lets users take inhibitors.

    # Shared folders prevent the machine from suspending.
    virtualisation.sharedDirectories = lib.mkForce { };
    virtualisation.mountHostNixStore = false;
    virtualisation.useNixStoreImage = true;
    virtualisation.writableStore = true;
    boot.kernelParams = [ "mem_sleep_default=s2idle" ];

    home-manager.useGlobalPkgs = true;
    home-manager.users.alice = {
      imports = [ ../../../../home/modules/user-sleep.nix ];
      home.stateVersion = "26.05";
      services.user-sleep.enable = true;

      systemd.user.services = {
        tunnel = {
          Unit = { PartOf = [ "awake.target" ]; After = [ "awake.target" ]; };
          Service = {
            ExecStartPre = "${bin}/echo TUNNEL-UP";
            ExecStart = "${bin}/sleep infinity";
            ExecStopPost = "${bin}/echo TUNNEL-DOWN";
          };
          Install.WantedBy = [ "awake.target" ];
        };
        once = {
          Unit.Before = [ "sleep.target" ];
          Service = { Type = "oneshot"; ExecStart = "${bin}/echo ONE-SHOT"; };
          Install.WantedBy = [ "sleep.target" ];
        };
        stuck = {
          Unit = { Before = [ "sleep.target" ]; ConditionPathExists = "/tmp/stuck"; };
          Service = { Type = "oneshot"; ExecStart = "${bin}/sleep 600"; };
          Install.WantedBy = [ "sleep.target" ];
        };
      };
    };
  };

  testScript = ''
    import re

    USER = "systemctl --user -M alice@.host "
    UNITS = "tunnel.service awake.target user-sleep-listener.service"
    EVENTS = "TUNNEL-UP|TUNNEL-DOWN|ONE-SHOT|suspend entry|suspend exit"


    def suspend():
        """Suspend and resume, and return what happened, in order."""
        cursor = machine.succeed(
            "journalctl -n0 --show-cursor | sed -n 's/^-- cursor: //p'").strip()
        journal = f"journalctl -o short-precise --after-cursor='{cursor}'"
        # QEMU cannot wake up from s2idle. In this mode, the kernel suspends all
        # devices, and then resumes by itself after 5 seconds.
        machine.succeed("echo platform > /sys/power/pm_test")
        machine.execute("systemctl suspend", check_return=False)
        machine.wait_until_succeeds(f"{journal} | grep 'PM: suspend exit'", timeout=90)
        machine.sleep(6)
        machine.fail(f"{journal} | grep 'Failed to put system to sleep'")
        machine.succeed(USER + "is-active " + UNITS)
        machine.fail(USER + "is-active sleep.target")
        output = machine.succeed(f"{journal} | grep -E '{EVENTS}|user-sleep-listener'")
        print(output)
        return re.findall(EVENTS, output)


    def check(events):
        assert sorted(events[:2]) == ["ONE-SHOT", "TUNNEL-DOWN"], events
        assert events[2:] == ["suspend entry", "suspend exit", "TUNNEL-UP"], events


    machine.wait_for_unit("multi-user.target")
    machine.wait_until_succeeds(USER + "is-active " + UNITS, timeout=60)

    with subtest("two consecutive suspends"):
        check(suspend())
        check(suspend())

    with subtest("listener killed, then suspend"):
        machine.succeed(USER + "kill --signal=KILL user-sleep-listener.service")
        machine.sleep(4)
        check(suspend())

    with subtest("logind restarted, then suspend"):
        machine.succeed("systemctl restart systemd-logind")
        machine.sleep(5)
        check(suspend())

    with subtest("a stuck unit does not prevent sleep, nor the resume"):
        machine.succeed("touch /tmp/stuck")
        check(suspend())
        machine.succeed("rm /tmp/stuck", USER + "stop stuck.service")
        check(suspend())

    with subtest("listener killed while going to sleep"):
        # Something else has to delay sleep, for the listener to restart in time.
        machine.succeed(
            "systemd-run --unit=other systemd-inhibit --what=sleep --mode=delay "
            "/run/current-system/sw/bin/sleep 600",
            "systemd-run --on-active=2 --timer-property=AccuracySec=100ms "
            + USER + "kill --signal=KILL user-sleep-listener.service",
        )
        events = suspend()
        # sleep.target is started twice, and so is the one-shot.
        assert events.count("ONE-SHOT") == 2, events
        assert events.count("TUNNEL-DOWN") == 1, events
        assert events[-3:] == ["suspend entry", "suspend exit", "TUNNEL-UP"], events
  '';
}
