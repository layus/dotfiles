{ config, pkgs, lib, ... }:

# Locks the screen before sleeping, or on demand with
#
#   systemctl --user start lock-screen.service
#
# The service is active for as long as the screen is locked, so that starting it
# again does nothing. Always lock through it: two lockers would compete.

let
  cfg = config.services.lock-screen;

  lockScript = pkgs.writeShellScript "lock-screen" ''
    # Make it look like i3lock. The symlink is unmanaged so the image can be
    # swapped without a rebuild.
    #
    # swaylock has no gravity/anchor option (and nixpkgs ships the jirutka fork
    # of swaylock-effects, which removed --effect-compose), so anchor northwest
    # ourselves: per output, paste the image at the top-left of a canvas at the
    # output's resolution, padded with the image's own background color.
    # Composites are cached per resolution and refreshed when the symlink
    # target changes.
    src=/home/layus/.config/sway/lockscreen.png
    cache=''${XDG_CACHE_HOME:-$HOME/.cache}/swaylock
    mkdir -p "$cache"
    bg=$(${pkgs.imagemagick}/bin/magick "$src" -gravity NorthEast -crop 1x1+0+0 +repage -format '%[pixel:p{0,0}]' info:)
    images=()
    while read -r name width height pct; do
      img="$cache/''${width}x$height-$pct.png"
      if [ "$src" -nt "$img" ]; then
        # The source image is authored at 2x density: show it 1:1 on scale-2
        # outputs and downscale proportionally elsewhere, so it keeps the same
        # logical size everywhere. The source's background is semi-transparent;
        # flatten padding and image over black alike so they render
        # identically in swaylock.
        ${pkgs.imagemagick}/bin/magick -size "''${width}x$height" "xc:$bg" \( "$src" -resize "$pct%" \) -gravity NorthWest -composite -background black -alpha remove -alpha off "$img"
      fi
      images+=(--image "$name:$img")
    done < <(${lib.getExe' pkgs.sway "swaymsg"} -t get_outputs | ${pkgs.jq}/bin/jq -r '.[] | "\(.name) \(.current_mode.width) \(.current_mode.height) \(.scale * 50)"')

    # Indicator colors sampled from the fox gradient in the lock image:
    # ff690c deep orange, ff9b1d orange, ffc836 golden, f7d541 pale yellow.
    ${pkgs.swaylock-effects}/bin/swaylock --ignore-empty-password --daemonize --clock "''${images[@]}" --scaling=fill --indicator-radius 100 \
      --ring-color ff9b1d \
      --ring-ver-color ffc836 \
      --ring-wrong-color ff690c \
      --key-hl-color f7d541 \
      --line-color 00000000 \
      --inside-color 00000088 \
      --separator-color 00000000 || exit

    # --daemonize returns once the screen is locked: a good time to apply a
    # pending home-manager update (see modules/nix-update.nix). The unit only
    # exists with services.nix-update.autoApply.
    ${pkgs.systemd}/bin/systemctl --user start --no-block nix-update-hm-apply.service 2>/dev/null || true
  '';
in
{
  options.services.lock-screen.enable =
    lib.mkEnableOption "locking the screen before sleep";

  config = lib.mkIf cfg.enable {
    services.user-sleep.enable = true;

    systemd.user.services.lock-screen = {
      Unit = {
        Description = "Lock the screen";
        Before = [ "sleep.target" ];
        ConditionEnvironment = "WAYLAND_DISPLAY";
        # Updates are applied while the screen is locked (see nix-update.nix).
        # They must not kill the locker.
        X-SwitchMethod = "keep-old";
      };
      Service = {
        Type = "forking";
        Environment = "PATH=${lib.makeBinPath [ pkgs.coreutils ]}";
        # Returns once the screen is locked, and leaves swaylock running.
        ExecStart = "${lockScript}";
        # The session is locked by now, but the lock screen may not be drawn yet.
        ExecStartPost = "${pkgs.coreutils}/bin/sleep 0.5";
      };
      Install.WantedBy = [ "sleep.target" ];
    };
  };
}
