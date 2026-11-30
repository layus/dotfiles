{ lib, pkgs, ... }:
{
  hardware.sane.brscan5 = {
    enable = true;

    netDevices.brother-scanner = {
      model = "ADS-1700W";
      # Resolved via mDNS, so it survives DHCP/network renumbering.
      nodename = "BR5CF3705DEABB.local";
    };
  };

  # nixpkgs' sane module now requires extraBackends to set
  # passthru.saneBackendNames, but brscan5 (libsane-brother5) does not yet.
  # The brscan5 module adds pkgs.brscan5 itself, so replace it here.
  # passthru does not change the derivation: no rebuild.
  # Drop this once nixpkgs' brscan5 sets saneBackendNames.
  hardware.sane.extraBackends = lib.mkForce [
    (pkgs.brscan5.overrideAttrs (old: {
      passthru = (old.passthru or { }) // { saneBackendNames = [ "brother5" ]; };
    }))
  ];
}
