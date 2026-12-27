# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{ config, pkgs, lib, ... }:
with lib;

let
  cfg = config.custom;
in
{

  imports = [
    # Include the results of the hardware scan.
    ./hardware-configuration.nix
    ./wireguard.nix
    ../../common/fonts.nix
    ../../common/screencast.nix
    ../../common/sound.nix
    ../../common/bluetooth.nix
    ../../common/ssh.nix
    ../../common/nix-update.nix
    ../../common/epson.nix
    ../../common/brother.nix
    ../../common/tpm.nix
    ../../common/mptcpify.nix
    ../../common/sleep.nix
    #./fail.nix
  ];

  security.pam.loginLimits = [
    {
      domain = "*";
      item = "nofile";
      type = "soft";
      value = "unlimited";
    }
    # Lets sway switch itself to SCHED_RR (it resets its children to SCHED_OTHER).
    {
      domain = "layus";
      item = "rtprio";
      type = "-";
      value = "1";
    }
  ];

  services.udev.extraRules = ''
    # The default "none" scheduler ignores IO priorities; mq-deadline honours
    # them, so idle-class nix builds stop delaying interactive reads.
    ACTION=="add|change", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/scheduler}="mq-deadline"
    # EPSON ET-2850 Series — allow raw USB access for reinkpy
    SUBSYSTEM=="usb", ATTR{idVendor}=="04b8", ATTR{idProduct}=="118b", MODE="0660", GROUP="users", TAG+="uaccess"
  '';


  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;

  services.nix-update.gc.enable = true;
  #boot.cleanTmpDir = true;
  #boot.tmpOnTmpfd = true;
  boot.kernelPackages = pkgs.linuxPackages_latest;
  # buggy panel self refresh...
  boot.kernelParams = [ "i915.enable_psr=0" ];
  boot.kernelModules = [ "kvm-amd" "kvm-intel" ];

  # Mouse freezes under disk load: the compositor faults in swapped-out pages
  # and waits behind bulk writeback on the (DRAM-less, LUKS) NVMe.
  # zram takes swap first, so swap-ins are RAM-speed; /swapfile stays as overflow.
  zramSwap.enable = true;
  # Flush writeback in small batches instead of letting ~6 GB pile up.
  boot.kernel.sysctl = {
    "vm.dirty_bytes" = 256 * 1024 * 1024;
    "vm.dirty_background_bytes" = 64 * 1024 * 1024;

    # Debugging: about 1 suspend in 60 never resumes (black screen, blinking
    # power LED) and leaves no trace. Panic on kernel faults so that the log is
    # saved in EFI variables, and moved to /var/lib/systemd/pstore at next boot.
    "kernel.panic_on_oops" = 1;
    "kernel.softlockup_panic" = 1;
    "kernel.hardlockup_panic" = 1;
    "kernel.panic" = 10; # reboot 10s after a panic, instead of hanging
  };
  # Same hunt: log each suspend/resume step, and each device callback.
  systemd.tmpfiles.rules = [
    "w /sys/power/pm_debug_messages - - - - 1"
    "w /sys/power/pm_print_times - - - - 1"
  ];
  boot.extraModprobeConfig = "options kvm_intel nested=1";

  nix.package = pkgs.nixVersions.latest;
  nix.extraOptions = ''
    extra-experimental-features = nix-command flakes ca-derivations impure-derivations configurable-impure-env auto-allocate-uids cgroups recursive-nix
    builders-use-substitutes = true
    max-substitution-jobs = 64
    extra-system-features = recursive-nix
  '';
  # Builds keep a normal CPU share but don't preempt interactive tasks.
  nix.daemonCPUSchedPolicy = "batch";
  # Build IO only gets the disk when nobody else wants it (needs an ioprio-aware
  # scheduler, see the mq-deadline udev rule).
  nix.daemonIOSchedClass = "idle";
  nix.settings.trusted-users = [ "@wheel" ]; # or just your username
  nix.buildMachines = [
    # tweag remote builders
    {
      hostName = "build01.tweag.io";
      maxJobs = 24;
      sshUser = "nix";
      sshKey = "/root/.ssh/id-tweag-builder";
      system = "x86_64-linux";
      supportedFeatures = [ "big-parallel" "kvm" "nixos-test" ];
    }
    {
      hostName = "build02.tweag.io";
      maxJobs = 24;
      sshUser = "nix";
      sshKey = "/root/.ssh/id-tweag-builder";
      systems = [ "aarch64-darwin" "x86_64-darwin" ];
      supportedFeatures = [ "big-parallel" ];
    }
  ];

  networking.hostName = "uberwald"; # Define your hostname.
  networking.networkmanager.enable = true;
  systemd.services.NetworkManager-wait-online.enable = false; # disable due to bug https://github.com/NixOS/nixpkgs/issues/180175

  # Set your time zone. `null` allows dynamic changes.
  time.timeZone = null;

  # NetworkManager does DHCP itself. Do not enable useDHCP, globally or per
  # interface: it runs dhcpcd alongside NetworkManager on the same link.
  networking.useDHCP = false;

  # Configure network proxy if necessary
  # networking.proxy.default = "http://user:password@proxy:port/";
  # networking.proxy.noProxy = "127.0.0.1,localhost,internal.domain";

  hardware.bluetooth.enable = true;
  #hardware.video.hidpi.enable = true;
  hardware.graphics.enable = true;
  hardware.graphics.enable32Bit = true;
  hardware.graphics.extraPackages = with pkgs; [ intel-vaapi-driver libva-vdpau-driver intel-media-driver ];


  # Select internationalisation properties.
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_TIME = "fr_BE.UTF-8";
    LC_COLLATE = "fr_BE.UTF-8";
  };
  console = {
    keyMap = "be-latin1";
  };

  nixpkgs.config.allowUnfree = true;

  programs.sway.enable = true;

  programs.kdeconnect.enable = true;

  # Enable sound.
  # sound.enable = true;
  # hardware.pulseaudio.enable = true;

  programs.fish.enable = true;
  programs.zsh.enable = true;
  users.defaultUserShell = "/var/run/current-system/sw/bin/zsh";

  programs.nix-ld.enable = true;

  # Define a user account. Don't forget to set a password with ‘passwd’.
  users.users.layus = {
    isNormalUser = true;
    extraGroups = [
      "wheel" # sudo super-user
      "networkmanager" # set system-wide networks
      "docker" # start and use docker
      "wireshark" # root-less network captures
      "vboxusers" # vbox-related
      "adbusers" # Andoid debug bridge pivileges
      "input"
      "video" # brightness and leds control (brightnessctl)
      "libvirtd"
      "qemu-libvirtd"
      "tss" # access tpm (secure enclave)
      "uhid" # access fake usb device
      "ydotool" # access fake input device
    ];
    openssh.authorizedKeys.keys = builtins.attrValues {
      inherit (cfg.ssh.pubkeys)
        "ankh-morpork_ecdsa.pub"
        "klatch_ecdsa.pub"
        "uberwald_ecdsa.pub"
        ;
    };
  };

  #users.users.demo = {
  #  isNormalUser = true;
  #  extraGroups = [
  #    "wheel" "networkmanager" "input" "video"
  #  ];
  #};

  # List packages installed in system profile. To search, run:
  # $ nix search wget
  environment.systemPackages = with pkgs; [
    neovim
    alacritty.terminfo
    android-tools

    #pkgs.linuxPackages.nvidia_x11.bin
    #cudatoolkit
  ];

  # Some programs need SUID wrappers, can be configured further or are
  # started in user sessions.
  # programs.mtr.enable = true;
  # programs.gnupg.agent = {
  #   enable = true;
  #   enableSSHSupport = true;
  # };

  # List services that you want to enable:

  # Enable the OpenSSH daemon.
  services.openssh.enable = true;

  services.fwupd.enable = true;

  services.pcscd.enable = true;

  services.upower.enable = true;

  # Sway handles the sleep key, with modifiers (see home/sway.nix).
  services.logind.settings.Login.HandleSuspendKey = "ignore";

  services.earlyoom.enable = true;
  services.earlyoom.enableNotifications = true;
  services.earlyoom.extraArgs = [ "--ignore-root-user" "--sort-by-rss" "--avoid=[Ssway]" ];
  services.earlyoom.freeMemThreshold = 10;
  services.earlyoom.freeSwapThreshold = 90;
  # debugging
  services.earlyoom.enableDebugInfo = true;
  services.earlyoom.reportInterval = 1;

  services.gnome.gnome-keyring.enable = true; # fixes electron

  # Open ports in the firewall.
  # networking.firewall.allowedTCPPorts = [ ... ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "21.11"; # Did you read the comment?

  programs.wireshark.enable = true;

  services.greetd =
    let
      sway-session = pkgs.writeShellScript "sway-session" ''
        # Log to tmpfs: sway writes from its event loop, and a write that blocks
        # on the disk (dirty throttling, ext4 journal) freezes the cursor.
        sway --debug 2> "$XDG_RUNTIME_DIR/sway.errlog" > "$XDG_RUNTIME_DIR/sway.log"
      '';
    in
    {
      enable = true;
      settings = {
        default_session = {
          command = "${config.services.greetd.package}/bin/agreety --cmd ${sway-session}";
        };
        initial_session = {
          command = "${sway-session}";
          user = "layus";
        };
      };
    };
  systemd.services.greetd.restartIfChanged = false;
  systemd.services.greetd.stopIfChanged = false;
  systemd.services.greetd.reloadIfChanged = true;

  # services.thinkfan.enable = true; not really needed. Same as defaults.

  virtualisation.docker = {
    enable = true;
    daemon.settings = {
      "max-concurrent-downloads" = 20;
      "max-concurrent-uploads" = 5;
    };
    # enableNvidia = true;
  };
  virtualisation.libvirtd.enable = true;

  services.openvpn.servers = {
    vpn = {
      autoStart = false;
      config = "config /etc/nixos/vpn.ovpn";
    };
  };

  services.mptcpify.enable = true;

  services.postgresql = {
    enable = true;
    package = pkgs.postgresql_16;
  };

  services.cockroachdb = {
    enable = true;
    insecure = true;
  };
  systemd.services.cockroachdb.serviceConfig = {
    ExecStart = lib.mkForce
      "${pkgs.cockroachdb}/bin/cockroach start-single-node --logtostderr --store=/var/lib/cockroachdb --http-addr=localhost:8080 --listen-addr=localhost:26257 --insecure";
    Type = lib.mkForce "simple";
  };
}
