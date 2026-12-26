{ config
, pkgs
, lib
, ...
}:
let
  pubkeyFile = ../dotfiles/ssh/pubkeys + "/${config.custom.hostname}_ecdsa.pub";
  hasPubkey = builtins.pathExists pubkeyFile;
in
{
  config = lib.mkMerge [
    {
      # Let Home Manager install and manage itself.
      programs.home-manager.enable = true;

      # Home Manager needs a bit of information about you and the
      # paths it should manage.
      home.username = lib.mkDefault "layus";
      home.homeDirectory = lib.mkDefault "/home/${config.home.username}";

      # This value determines the Home Manager release that your
      # configuration is compatible with. This helps avoid breakage
      # when a new Home Manager release introduces backwards
      # incompatible changes.
      #
      # You can update Home Manager without changing this value. See
      # the Home Manager release notes for a list of state version
      # changes in each release.
      home.stateVersion = lib.mkDefault "21.11";

      home.sessionPath = [ "$HOME/.local/bin" ];

      home.activation = {
        mySymlinks = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          [ -e .terminfo -o -L .terminfo ] || run ln -sn $VERBOSE_ARG .nix-profile/share/terminfo .terminfo
          [ -e .config/home-manager -o -L .config/home-manager ] || run ln -sn $VERBOSE_ARG ../.config/nixpkgs .config/home-manager
        '';
      };

      programs.git = {
        enable = true;
        package = pkgs.gitFull;
        settings.user.name = lib.mkDefault "Guillaume @layus Maudoux";
        settings.user.email = lib.mkDefault "layus.on@gmail.com";
        includes = [{ path = ../gitconfig.inc; }];
        lfs.enable = true;
      };

      nixpkgs.config =
        (import ../dotfiles/nixpkgs-config.nix)
        // {
          allowUnfreePredicate = pkg: builtins.trace "Using unfree package ${lib.getName pkg}." true;
        };
      xdg.configFile."nixpkgs/config.nix".source = ../dotfiles/nixpkgs-config.nix;

      programs.helix.enable = true;
      programs.helix.languages = {
        haskell = {
          language-server = {
            command = "haskell-language-server";
            args = [ ];
          };
        };
      };

      programs.ssh.enable = true;
      programs.ssh.enableDefaultConfig = false;
      home.file.".ssh/config".text = lib.mkOrder 999 (builtins.readFile ../dotfiles/ssh/config);
      home.file.".ssh/pubkeys" = {
        source = ../dotfiles/ssh/pubkeys;
        recursive = true;
      };
      # Read-only companion to ~/.ssh/known_hosts, which stays writable for
      # everything ssh learns the usual way. See the file's header.
      home.file.".ssh/known_hosts.pinned".source = ../dotfiles/ssh/known_hosts;
      home.file.".ssh/id_ecdsa.pub" = lib.mkIf hasPubkey {
        source = pubkeyFile;
        force = true;
      };

      xdg.userDirs = {
        enable = true;
        createDirectories = true;
        setSessionVariables = true;
        desktop = "$HOME";
        documents = "$HOME/documents";
        download = "$HOME/downloads";
        music = "$HOME/documents/music";
        pictures = "$HOME/images";
        publicShare = "$HOME/documents/public";
        templates = "$HOME/documents/templates";
        videos = "$HOME/documents";
        extraConfig = {
          PROJECTS = "$HOME/projects";
          PRINT_SCREEN = "$HOME/images/captures";
        };
      };
    }

    # Graphical defaults
    (lib.mkIf config.custom.graphical {
      wayland.windowManager.sway.enable = true;
      wayland.windowManager.sway.wrapperFeatures = {
        base = true; # not too sure.
        gtk = true;
      };

      xdg.configFile."sway/config" = {
        source = lib.mkForce "${pkgs.sway-config}/etc/sway/config";
        # home-manager's sway module reloads sway when this file changes, and
        # home.activation.reloadSway below does it too, also for other files.
        # Two back-to-back reloads run sway-exec-always-apps twice concurrently;
        # the second pkill can miss the waybar the first just spawned, leaving
        # two bars. Keep only the latter.
        onChange = lib.mkForce "";
      };

      services.lock-screen.enable = true;

      home.sessionVariables.NIXOS_OZONE_WL = "1";

      # GTK4 defaults to the "wayland" IM module, which needs an input method
      # (ibus/fcitx) running; without one, dead keys of the "be" layout (^ ¨ ` ´)
      # do nothing. Use GTK's built-in compose/dead-key handling instead.
      # Set it in GSettings, not gtk-4.0/settings.ini: once xdg-desktop-portal
      # runs, GTK takes this key from the portal, overriding settings.ini.
      dconf.settings."org/gnome/desktop/interface".gtk-im-module = "gtk-im-context-simple";

      # Kanshi exists only as a systemd user service.
      # I prefer to start it from sway config, as it ensures a proper restart/reload
      #services.kanshi.enable = true;
      xdg.configFile."kanshi" = {
        source = ../dotfiles/kanshi;
        recursive = true;
      };

      nixpkgs.overlays = [
        (self: super: {
          sway-config = super.callPackage ../sway.nix { };
          # Spell checking without the hspell provider, which always offers
          # Hebrew. Scoped to the apps below rather than overriding enchant
          # globally (that would rebuild half the desktop).
          enchant-nohspell = super.enchant.override { withHspell = false; };
          # apostrophe 3.4 is stuck on python 3.12, which sphinx no longer
          # supports: take it from an older nixpkgs. 3.5 moves to python 3.14
          # (https://github.com/NixOS/nixpkgs/pull/576276). Once the assertion
          # fails, go back to super.apostrophe and super.libspelling here.
          apostrophe = assert super.apostrophe.version == "3.4";
            let
              goodPkgs = import
                (builtins.fetchTarball {
                  url = "https://github.com/NixOS/nixpkgs/archive/04906337b6d53e8bb0eaf0470ae9f070a4d4eb55.tar.gz";
                  sha256 = "sha256-lME2lHoDHAaSHP3/okgiVoJ0icVEvsQH8LeU3We7tcc=";
                })
                { system = super.stdenv.hostPlatform.system; };
            in
            goodPkgs.apostrophe.override {
              libspelling = goodPkgs.libspelling.override {
                enchant = goodPkgs.enchant.override { withHspell = false; };
              };
            };
          # The French hunspell dictionary is named "fr-toutesvariantes", which
          # spell-check UIs show as "French (TOUTESVARIANTES)". Expose it as fr_BE.
          hunspell-dict-fr_BE = super.runCommand "hunspell-dict-fr_BE" { } ''
            mkdir -p $out/share/hunspell
            for ext in aff dic; do
              ln -s ${super.hunspellDicts.fr-any}/share/hunspell/fr-toutesvariantes.$ext \
                $out/share/hunspell/fr_BE.$ext
            done
          '';
          # Mixed French + English. Hunspell can't combine two affix files, so
          # keep the French one and append the English word list, fully
          # expanded (unmunch) into plain words that need no affix rules.
          hunspell-dict-frenglish = super.runCommand "hunspell-dict-frenglish" { } ''
            fr=${super.hunspellDicts.fr-any}/share/hunspell/fr-toutesvariantes
            en=${super.hunspellDicts.en_GB-ise}/share/hunspell/en_GB
            mkdir -p $out/share/hunspell
            cp $fr.aff $out/share/hunspell/frenglish.aff
            { tail -n +2 $fr.dic; ${super.hunspell.bin}/bin/unmunch $en.dic $en.aff 2>/dev/null | sort -u; } > body
            { wc -l < body; cat body; } > $out/share/hunspell/frenglish.dic
          '';
          zim = super.zim.overrideAttrs (oldAttrs: {
            propagatedBuildInputs = oldAttrs.propagatedBuildInputs or [ ] ++ [ self.python3Packages.babel ];
            # Typelibs for plugins; the wrapper only exposes those of buildInputs.
            buildInputs = oldAttrs.buildInputs or [ ] ++ [
              # Spell checker plugin.
              (self.gspell.override { enchant = self.enchant-nohspell; })
              # Tray icon plugin: StatusNotifierItem (waybar tray) needs
              # AppIndicator3; otherwise it falls back to X11-only Gtk.StatusIcon.
              self.libappindicator-gtk3
            ];
            preFixup =
              oldAttrs.preFixup
                or ""
              + ''
                makeWrapperArgs+=(--set LC_ALL fr_BE.UTF-8)
              '';
          });
          # TODO: do not use pinned versions without version checks !
          #sway = super.sway.overrideAttrs (_: {
          #  src = self.fetchFromGitHub {
          #    owner = "swaywm";
          #    repo = "sway";
          #    rev = "master";
          #    hash = "sha256-0gZP2Pe2LsMzScKKRL/q98ERJQuqxa1Swwi9DY/KCvg=";
          #  };
          #});
        })
      ];

      xdg.configFile."waybar" = {
        source = ../dotfiles/waybar;
        recursive = true;
      };

      xdg.configFile."way-displays/cfg.yaml".source = ../dotfiles/way-displays/cfg.yaml;

      programs.alacritty.enable = true;
      xdg.configFile."alacritty/alacritty.toml".source = ../dotfiles/alacritty.toml;

      programs.firefox = {
        enable = true;
        configPath = ".mozilla/firefox";
        profiles.default = {
          userChrome = builtins.readFile ../dotfiles/userChrome.css;
        };
        package = pkgs.wrapFirefox pkgs.firefox-unwrapped {
          extraPolicies = {
            ExtensionSettings = { };
          };
        };
      };

      services.mako.enable = true;
      xdg.configFile."mako/config".source = ../dotfiles/mako;

      programs.obs-studio = {
        enable = true;
        plugins = [ pkgs.obs-studio-plugins.wlrobs ];
      };

      services.activitywatch = {
        enable = false; # temporarily disabled: aw-webui build is broken
        watchers = {
          aw-watcher-window-wayland = {
            package = pkgs.aw-watcher-window-wayland;
            settings = {
              poll_time = 5;
            };
          };
        };
      };


      #programs.vscode = {
      #  enable = true;
      #  package = {pname = "vscodium"; } // pkgs.vscode-with-extensions.override {
      #    vscode = pkgs.vscodium;
      #    vscodeExtensions = with pkgs.vscode-extensions; [
      #      # Some example extensions...
      #      vscodevim.vim
      #      yzhang.markdown-all-in-one
      #      jnoortheen.nix-ide
      #      brettm12345.nixfmt-vscode
      #      ms-vsliveshare.vsliveshare
      #    ];
      #  };
      #};

      # Reload sway once the new files are in place, but only when something that a
      # reload picks up has changed: it also restarts waybar and the tray apps.
      # sway/config holds the store paths of all these programs, so it changes with
      # them. nix-update is there for the waybar modules, which keep it running.
      home.activation.reloadSway = lib.hm.dag.entryAfter [ "linkGeneration" "installPackages" ] ''
        swayReloadNeeded() {
          [[ -v oldGenPath ]] || return 0
          local f
          for f in home-files/.config/{sway,waybar,way-displays} home-path/bin/nix-update; do
            diff -rq "$oldGenPath/$f" "$newGenPath/$f" &>/dev/null || return 0
          done
          return 1
        }
        if [ -n "''${WAYLAND_DISPLAY:-}" ] && command -v swaymsg &>/dev/null && swayReloadNeeded; then
          $DRY_RUN_CMD swaymsg reload || true
        fi
      '';
    })
  ];
}
