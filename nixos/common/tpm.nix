{ pkgs, ... }:
{
  security.tpm2.enable = true;
  security.tpm2.pkcs11.enable = true; # expose /run/current-system/sw/lib/libtpm2_pkcs11.so
  security.tpm2.tctiEnvironment.enable = true; # TPM2TOOLS_TCTI and TPM2_PKCS11_TCTI env variables
  #users.users.YOUR_USER.extraGroups = [ "tss" ]; # tss group has access to TPM devices

  users.groups.uhid = { };
  # Load uhid at boot: until the module is loaded, /dev/uhid is only a static
  # node (root:root 0600) and the udev rule below never applies, so tpm-fido
  # gets EACCES instead of triggering the module autoload.
  boot.kernelModules = [ "uhid" ];
  services.udev.extraRules = ''
    KERNEL=="uhid", SUBSYSTEM=="misc", GROUP="uhid", MODE="0660"
  '';
  services.udev.packages = with pkgs; [ libfido2 ];
  #users.users.YOUR_USER.extraGroups = [ "uhid" ]; # uhid group has access to UHID device
}
