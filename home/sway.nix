# Nix template for sway config file

{ lib
, blueman
, brightnessctl
, dbus
, dmenu
, element-desktop
, firefox
, gammastep
, grim
, imagemagick
, jq
, way-displays
, mako
, networkmanagerapplet
, pasystray
, pulseaudio
, slack
, slurp
, sway
, swayidle
, swaylock-effects
, systemd
, alacritty
, thunderbird
, udiskie
, waybar
, wl-clipboard
, writeScript
, writeShellScript
, writeShellScriptBin
, writeTextFile
, zim
}:

let
  # Wayland apps have only app_id to match upon
  slackSelector = ''[app_id="^[Ss]lack$"]'';
  zimSelector = ''[app_id="^[Zz]im$"]'';
  elementSelector = ''[app_id="^element-desktop$"]'';
  thunderbirdSelector = ''[app_id="^[Tt]hunderbird$"]'';
  firefoxSelector = ''[app_id="[Ff]irefox$"]'';

  swaymsgPath = lib.getExe' sway "swaymsg";
  swaynagPath = lib.getExe' sway "swaynag";

  # These scripts form an extra indirection but save so much on string escape hell.
  # They need to be named like the wrapped executable to make the pkill trick in execAlwaysScript work.
  swaylockScript = writeShellScriptBin "swaylock" ''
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
    bg=$(${imagemagick}/bin/magick "$src" -gravity NorthEast -crop 1x1+0+0 +repage -format '%[pixel:p{0,0}]' info:)
    images=()
    while read -r name width height pct; do
      img="$cache/''${width}x$height-$pct.png"
      if [ "$src" -nt "$img" ]; then
        # The source image is authored at 2x density: show it 1:1 on scale-2
        # outputs and downscale proportionally elsewhere, so it keeps the same
        # logical size everywhere. The source's background is semi-transparent;
        # flatten padding and image over black alike so they render
        # identically in swaylock.
        ${imagemagick}/bin/magick -size "''${width}x$height" "xc:$bg" \( "$src" -resize "$pct%" \) -gravity NorthWest -composite -background black -alpha remove -alpha off "$img"
      fi
      images+=(--image "$name:$img")
    done < <(${swaymsgPath} -t get_outputs | ${jq}/bin/jq -r '.[] | "\(.name) \(.current_mode.width) \(.current_mode.height) \(.scale * 50)"')

    # Indicator colors sampled from the fox gradient in the lock image:
    # ff690c deep orange, ff9b1d orange, ffc836 golden, f7d541 pale yellow.
    ${swaylock-effects}/bin/swaylock --ignore-empty-password --daemonize --clock "''${images[@]}" --scaling=fill --indicator-radius 100 \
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
    ${systemd}/bin/systemctl --user start --no-block nix-update-hm-apply.service 2>/dev/null || true
  '';

  swayidleScript = writeShellScriptBin "swayidle" ''
    exec ${swayidle}/bin/swayidle -w before-sleep ${swaylockScript}/bin/swaylock timeout 600 '${swaymsgPath} "output * dpms off"' resume '${swaymsgPath} "output * dpms on"'
  '';

  scratchOnce = writeScript "sway-scratch-once" ''
    #! /usr/bin/env nix-shell
    #! nix-shell -i python -p python3 python3Packages.i3ipc

    import i3ipc
    from time import strftime, gmtime
    from pprint import pprint
    import sys

    title = sys.argv[1]
    print("Starting for", title, file = sys.stderr)

    i3 = i3ipc.Connection()

    def on_window(i3, e):
        if e.change != "new": return

        app_id = e.container.app_id
        clazz = e.container.ipc_data.get("window_properties", {}).get("class")
        width = e.container.ipc_data.get("geometry", {}).get("width", 0)
        print(f"New container appeared: {app_id} {clazz} {width}", file = sys.stderr)

        if app_id != title:
            print(f"{app_id} is not for us, we are looking for {title}", file = sys.stderr)
            return

        selector = f"[app_id={title}]" if (app_id == title) else f"[class={title}]" 
        i3.command(f"{selector} move scratchpad, resize set 1520 800, move to position center")
        i3.main_quit()

    i3.on('window', on_window)

    print("Ready to scratch", title, flush=True)
    print("Ready to scratch", title, file = sys.stderr)
    i3.main()
  '';


  execScript = writeShellScript "sway-exec-apps" ''
    # Every log below -- and every `&> ~/.cache/sway/*.log` that sway runs on our
    # behalf -- redirects into this directory.  A missing directory makes the
    # redirect fail, which silently kills the app before it ever execs.
    mkdir -p ~/.cache/sway

    exec &>~/.cache/sway/sway-exec-apps.log
    set -x

    # XXX: Not really needed here. But prevents race conditions with exec-always-apps
    ${dbus}/bin/dbus-update-activation-environment --systemd --all
    ${systemd}/bin/systemctl --user restart pipewire.service

    function run () {
      local filter=$1; shift
      echo "Executing $@"
      ${swaymsgPath} -- "exec_always $@ &> ~/.cache/sway/$filter.log"
    }
    function execAndScratch () {
      local filter=$1; shift

      ${scratchOnce} "$filter" | { read; run "$filter" "$@"; } &
    }

    # default is 5700:3500
    run gammastep ${gammastep}/bin/gammastep -l 50.6:4.32 -t 5700:4500
    run Slack     ${slack}/bin/slack
    execAndScratch zim      ${zim}/bin/zim
    execAndScratch element-desktop ${element-desktop}/bin/element-desktop --password-store=gnome-libsecret
    #execAndScratch "Microsoft Teams - Preview" $-{teams}/bin/teams

    #exec /usr/lib/polkit-gnome/polkit-gnome-authentication-agent-1
    #exec dropboxd
    #exec transmission-gtk -m

    # Setup workspace 1.
    # TODO exec $ {i3}/bin/i3-msg 'workspace --no-auto-back-and-forth 1; append_layout ~/.i3/workspace1'
    ${swaymsgPath} "workspace --no-auto-back-and-forth \"1'\", exec ${firefox}/bin/firefox"
    ${swaymsgPath} "workspace --no-auto-back-and-forth 1, exec ${thunderbird}/bin/thunderbird"
    ${swaymsgPath} "workspace --no-auto-back-and-forth 1"

    sleep 10  # why ?
    wait
    exit 0
  '';

  execAlwaysScript = writeShellScript "sway-exec-always-apps" ''
    # See execScript: without this, the redirects below leave every tray app dead
    # while swaymsg still cheerfully reports success.
    mkdir -p ~/.cache/sway

    exec &>~/.cache/sway/sway-exec-always-apps.log
    set -x

    # Work around dbus and systemd not being _aware_ of sway-defined vars.
    #${systemd}/bin/systemctl --user import-environment DISPLAY WAYLAND_DISPLAY SWAYSOCK
    #${dbus}/bin/dbus-update-activation-environment --systemd DISPLAY WAYLAND_DISPLAY SWAYSOCK
    # XXX: We should be able to identify the variables that should be imported.
    #      There is no need to import everything.
    ${dbus}/bin/dbus-update-activation-environment --systemd --all

    # greetd execs sway directly (no `systemctl --user start sway-session.target`
    # a la programs.sway's config.d/nixos.conf, which this config replaces
    # wholesale via /etc/sway/config). Without it graphical-session.target
    # never activates, so xdg-desktop-portal*.service fail with "Dependency
    # failed" (Requisite=graphical-session.target) and screencast/screenshot
    # requests from Firefox etc. silently die. sway-session.target BindsTo=
    # graphical-session.target, so starting it pulls the latter up too.
    ${systemd}/bin/systemctl --user start sway-session.target

    # These apps are restarted on each sway startup
    # It is a bit redundant to call swaymsg here, but it ensures that the app starts in background.
    # Does it ? This script already starts in background itself...
    function exec_always () {
      local bin=$1
      shift
      name=$(basename "$bin")

      echo "Running $bin"
      pkill "$name"
      swaymsg -- "exec_always $bin $@ &> ~/.cache/sway/$name.log"
    }

    # These services have little state, we can restart them to get the most recent version.
    exec_always ${networkmanagerapplet}/bin/nm-applet --indicator
    exec_always ${udiskie}/bin/udiskie --tray --appindicator -A
    exec_always ${waybar}/bin/waybar
    # breaks exec_always ${swayidleScript}/bin/swayidle
    exec_always ${blueman}/bin/blueman-applet
    exec_always ${pasystray}/bin/pasystray
    exec_always ${way-displays}/bin/way-displays

    wait
    exit 0
  '';

  config = ''
    # i3 config file (v4.4)
    # vim: ft=i3

    # This file was generated by nix. Do not edit.

    workspace_auto_back_and_forth yes

    set $mod Mod4

    # font for window titles. ISO 10646 = Unicode
    #font xft:Ubuntu 10
    #font xft:Consolas 10
    font Cantarell 11
    titlebar_border_thickness 1
    titlebar_padding 1 1
    default_border normal 1
    default_floating_border normal 1
    #-misc-fixed-medium-r-normal--13-120-75-75-C-70-iso10646-1
    #font -misc-ubuntu mono-medium-r-normal-*-0-*-*-*-*-*-iso10646-1
    #font -ibm-courier-medium-r-normal-*-*-120-100-100-m-0-iso10646-1

    # Use "Pause" as locking action
    bindsym Pause           exec "${swaylockScript}/bin/swaylock"
    bindsym XF86Sleep       exec "${swaylockScript}/bin/swaylock"
    bindsym Shift+Pause     exec "${swaylockScript}/bin/swaylock; exec ${systemd}/bin/systemctl hibernate"
    bindsym Shift+XF86Sleep exec "${swaylockScript}/bin/swaylock; exec ${systemd}/bin/systemctl hibernate"
    bindsym $mod+w          exec $HOME/bin/nm_toggle
    bindsym Ctrl+Space      exec pkill -USR2 -n handy

    for_window [app_id="^[Aa]lacritty$"]       border pixel 1

    for_window [title="Oz Browser"]         floating enable
    for_window [title="Super Hexagon"]      floating enable
    for_window [title="^SpaceChem$"]        floating enable
    for_window [class="Gnuplot"]            floating enable
    for_window [class="FLTK"]               floating enable
    for_window [class="Gtkdialog"]          floating enable
    for_window [app_id="zenity"]            floating enable, move absolute position 900 px 700 px
    #for_window [title="Notification Microsoft Teams"] floating enable, move position 20 20
    #no_focus   [title="Notification Microsoft Teams"]
    for_window [window_role="CallWindow"]   floating enable
    for_window [title="^EMV-CAP Password$"] floating enable
    #for_window [class="Graphviz"]           floating enable
    #for_window [title="^Eclipse"]           floating enable
    #for_window [title="^client"]            floating enable
    #for_window [instance="sun-awt-X11-XFramePeer"] floating enable, move absolute position center
    for_window [title="(?i)Netbeans"]       floating disable

    for_window [app_id="firefox" title="(?i)^Picture-in-Picture$"] floating enable, sticky enable, border none
    for_window [app_id="firefox" title="— Sharing Indicator$"] floating enable, sticky enable, border none

    assign ${thunderbirdSelector} → 1
    assign ${slackSelector} → 2

    exec_always ${execAlwaysScript}
    exec ${execScript}
    exec ${swaymsgPath} -t subscribe '["shutdown"]' && ${systemd}/bin/systemctl --user stop sway-session.target

    ### Key bindings

    ${let captureProcess = area: builtins.concatStringsSep " | " [
      ''${grim}/bin/grim ${area} -''
      ''tee ~/images/captures/$(date +'%Y-%m-%d-%H%M%S_grim.png')''
      ''${wl-clipboard}/bin/wl-copy''
    ]; in ''
      bindsym Print exec ${captureProcess ""}
      bindsym Shift+Print exec ${captureProcess ''-g "$(${slurp}/bin/slurp)"''}
    ''}
    # Use sound actions...
    # correction : volumeicon handle this. See under.
    #exec volumeicon
    bindsym XF86AudioRaiseVolume  exec ${pulseaudio}/bin/pactl set-sink-volume @DEFAULT_SINK@ +5%
    bindsym XF86AudioLowerVolume  exec ${pulseaudio}/bin/pactl set-sink-volume @DEFAULT_SINK@ -5%
    bindsym XF86AudioMute         exec ${pulseaudio}/bin/pactl set-sink-mute @DEFAULT_SINK@ toggle
    bindsym XF86AudioMicMute      exec ${pulseaudio}/bin/pactl set-source-mute @DEFAULT_SOURCE@ toggle

    bindsym XF86MonBrightnessDown exec ${brightnessctl}/bin/brightnessctl s 10%-
    bindsym XF86MonBrightnessUp   exec ${brightnessctl}/bin/brightnessctl s +10%
    #bindsym XF86WLAN              exec gksu rfkill block all


    # Use Mouse+$mod to drag floating windows to their wanted position
    floating_modifier $mod

    # mouse warping (default: "output")
    mouse_warping none

    # start a terminal
    #bindsym $mod+Return exec i3-sensible-terminal
    bindsym $mod+Return exec ${alacritty}/bin/alacritty
    bindsym $mod+o exec ${alacritty}/bin/alacritty -e bash -c 'vim $(fd . $HOME --hidden | fzf)'

    # kill focused window
    bindsym $mod+Shift+C kill

    # start dmenu (a program launcher)
    #bindsym $mod+p exec "pkill dmenu; exec ${dmenu}/bin/dmenu_run -f -i"
    bindsym $mod+p exec ${alacritty}/bin/alacritty --class launcher -e bash -c 'compgen -c | sort -u | fzf --no-extended --print-query | tail -n1 | xargs -r ${swaymsgPath} -t command exec'
    for_window [app_id="^launcher$"] floating enable, border pixel 5

    # restart mako
    bindsym $mod+Shift+z exec ${mako}/bin/makoctl restore

    # change focus
    bindsym $mod+h focus left
    bindsym $mod+j focus down
    bindsym $mod+k focus up
    bindsym $mod+l focus right

    # alternatively, you can use the cursor keys:
    bindsym $mod+Left focus left
    bindsym $mod+Down focus down
    bindsym $mod+Up focus up
    bindsym $mod+Right focus right

    # move focused window
    bindsym $mod+Shift+H move left
    bindsym $mod+Shift+J move down
    bindsym $mod+Shift+K move up
    bindsym $mod+Shift+L move right

    # alternatively, you can use the cursor keys:
    bindsym $mod+Shift+Left move left
    bindsym $mod+Shift+Down move down
    bindsym $mod+Shift+Up move up
    bindsym $mod+Shift+Right move right

    # split in horizontal orientation
    bindsym $mod+b split h

    # split in vertical orientation
    bindsym $mod+v split v

    bindsym $mod+e layout toggle split

    # enter fullscreen mode for the focused container
    bindsym $mod+f fullscreen
    bindsym $mod+Shift+F fullscreen global

    # change container layout (stacked, tabbed, default)
    bindsym $mod+s layout stacking
    bindsym $mod+t layout tabbed
    bindsym $mod+d layout default

    # toggle tiling / floating
    bindsym $mod+Shift+space floating toggle

    # change focus between tiling / floating windows
    bindsym $mod+space focus mode_toggle

    # focus the parent container
    bindsym $mod+a focus parent

    # focus the child container
    bindsym $mod+q focus child

    # switch to workspace
    bindsym  $mod+twosuperior workspace 0
    bindcode $mod+10 workspace 1
    bindcode $mod+11 workspace 2
    bindcode $mod+12 workspace 3
    bindcode $mod+13 workspace 4
    bindcode $mod+14 workspace 5
    bindcode $mod+15 workspace 6
    bindcode $mod+16 workspace 7
    bindcode $mod+17 workspace 8
    bindcode $mod+18 workspace 9
    bindcode $mod+19 workspace 10

    #bindcode $mod+F? workspace "0'"
    bindsym $mod+F1 workspace "1'"
    bindsym $mod+F2 workspace "2'"
    bindsym $mod+F3 workspace "3'"
    bindsym $mod+F4 workspace "4'"
    bindsym $mod+F5 workspace "5'"
    bindsym $mod+F6 workspace "6'"
    bindsym $mod+F7 workspace "7'"
    bindsym $mod+F8 workspace "8'"
    bindsym $mod+F9 workspace "9'"
    bindsym $mod+F10 workspace "10'"


    # Move to Workspaces
    bindsym  $mod+Shift+twosuperior move workspace 0
    bindcode $mod+Shift+10 move workspace 1
    bindcode $mod+Shift+11 move workspace 2
    bindcode $mod+Shift+12 move workspace 3
    bindcode $mod+Shift+13 move workspace 4
    bindcode $mod+Shift+14 move workspace 5
    bindcode $mod+Shift+15 move workspace 6
    bindcode $mod+Shift+16 move workspace 7
    bindcode $mod+Shift+17 move workspace 8
    bindcode $mod+Shift+18 move workspace 9
    bindcode $mod+Shift+19 move workspace 10

    #bindcode $mod+Shift+F? workspace "0'"
    bindsym $mod+Shift+F1 move workspace "1'"
    bindsym $mod+Shift+F2 move workspace "2'"
    bindsym $mod+Shift+F3 move workspace "3'"
    bindsym $mod+Shift+F4 move workspace "4'"
    bindsym $mod+Shift+F5 move workspace "5'"
    bindsym $mod+Shift+F6 move workspace "6'"
    bindsym $mod+Shift+F7 move workspace "7'"
    bindsym $mod+Shift+F8 move workspace "8'"
    bindsym $mod+Shift+F9 move workspace "9'"
    bindsym $mod+Shift+F10 move workspace "10'"


    # reload the configuration file
    #bindsym $mod+Shift+W reload
    # restart i3 inplace (preserves your layout/session, can be used to upgrade i3)
    bindsym $mod+Shift+R restart
    # exit sway (logs you out), after confirmation
    bindsym $mod+Shift+E exec ${swaynagPath} -t warning -m 'Exit sway? This ends your Wayland session.' -Z 'Yes, exit sway' '${swaymsgPath} exit'

    ### Shortcuts for scratchpad easy access ###

    # Priviledged zim shortcut
    bindsym $mod+z ${zimSelector} scratchpad show

    mode "scratch" {
        bindsym z ${zimSelector}        scratchpad show, mode "default"
        bindsym s ${slackSelector}      scratchpad show, mode "default"
        bindsym e ${elementSelector}    scratchpad show, mode "default"
        bindsym g                       scratchpad show, mode "default"
        bindsym $mod+g                  scratchpad show, mode "default"
        bindsym n                       scratchpad show, mode "scratch-iterate"

        # back to normal: Enter or Escape
        bindsym Return mode "default"
        bindsym Escape mode "default"
    }

    mode "scratch-iterate" {
        bindsym n                       scratchpad show, scratchpad show
        # fake "scratch"
        bindsym g                       scratchpad show, mode "default"
        bindsym $mod+g                  scratchpad show, mode "default"
        # back to normal: Enter or Escape
        bindsym Return mode "default"
        bindsym Escape mode "default"
    }

    bindsym $mod+g mode "scratch"
    bindsym $mod+Shift+G move scratchpad

    # resize window (you can also use the mouse for that)
    mode "resize" {
        # These bindings trigger as soon as you enter the resize mode

        # They resize the border in the direction you pressed, e.g.
        # when pressing left, the window is resized so that it has
        # more space on its left

        bindsym j resize shrink left 10 px or 10 ppt
        bindsym Shift+J resize grow   left 10 px or 10 ppt

        bindsym k resize shrink down 10 px or 10 ppt
        bindsym Shift+K resize grow   down 10 px or 10 ppt

        bindsym l resize shrink up 10 px or 10 ppt
        bindsym Shift+L resize grow   up 10 px or 10 ppt

        bindsym semicolon resize shrink right 10 px or 10 ppt
        bindsym Shift+colon resize grow   right 10 px or 10 ppt

        # same bindings, but for the arrow keys
        bindsym Left resize shrink left 10 px or 10 ppt
        bindsym Shift+Left resize grow   left 10 px or 10 ppt

        bindsym Down resize shrink down 10 px or 10 ppt
        bindsym Shift+Down resize grow   down 10 px or 10 ppt

        bindsym Up resize shrink up 10 px or 10 ppt
        bindsym Shift+Up resize grow   up 10 px or 10 ppt

        bindsym Right resize shrink right 10 px or 10 ppt
        bindsym Shift+Right resize grow   right 10 px or 10 ppt

        # back to normal: Enter or Escape
        bindsym Return mode "default"
        bindsym Escape mode "default"
    }

    bindsym $mod+r mode "resize"

    seat * {
        edge_resistance 200
    }

    output * bg ~/.config/sway/background.png fill #6699cc

    input * {
        tap enabled
        drag_lock disabled
        middle_emulation enabled
        xkb_numlock enabled
        xkb_layout "be"
        xkb_options "eurosign:e,caps:none"
    }

    input "1386:884:Wacom_Intuos_S_Pen" {
        map_to_region 31 553 1168 826
    }

    # HiDPi screen needs bigger cursor :-).
    seat * xcursor_theme Adwaita 24

    workspace  0 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace  1 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace  2 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace  3 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace  4 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace  5 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace  6 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace  7 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace  8 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace  9 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8
    workspace 10 output eDP-1 DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8

    workspace  "0'" output DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8 eDP-1
    workspace  "1'" output DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8 eDP-1
    workspace  "2'" output DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8 eDP-1
    workspace  "3'" output DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8 eDP-1
    workspace  "4'" output DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8 eDP-1
    workspace  "5'" output DP-1 DP-2 DP-3 DP-4 DP-5 DP-6 DP-7 DP-8 eDP-1
    workspace  "6'" output DP-8 DP-7 DP-6 DP-5 DP-4 DP-3 DP-2 DP-1 eDP-1
    workspace  "7'" output DP-8 DP-7 DP-6 DP-5 DP-4 DP-3 DP-2 DP-1 eDP-1
    workspace  "8'" output DP-8 DP-7 DP-6 DP-5 DP-4 DP-3 DP-2 DP-1 eDP-1
    workspace  "9'" output DP-8 DP-7 DP-6 DP-5 DP-4 DP-3 DP-2 DP-1 eDP-1
    workspace "10'" output DP-8 DP-7 DP-6 DP-5 DP-4 DP-3 DP-2 DP-1 eDP-1
  '';

in
writeTextFile {
  name = "sway-config";
  text = config;
  destination = "/etc/sway/config";
}
