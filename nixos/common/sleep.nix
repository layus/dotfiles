{ ... }:
{

  # Keep logind's hands off the power key: no poweroff on a short press, no
  # reboot on a long one.  The key is left to the compositor to bind (or not).
  services.logind.settings.Login = {
    HandlePowerKey = "ignore";
    HandlePowerKeyLongPress = "ignore";
  };

  # For user units that care about sleep, see home/modules/user-sleep.nix.

}
