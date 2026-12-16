#!/bin/bash
# omarchy-ubuntu installer
# Installs packages, the JetBrainsMono Nerd Font and a GDM session entry,
# then symlinks configs and scripts from this repo. Safe to run again.
#
#   ./install.sh               full install
#   ./install.sh --links-only  only refresh symlinks (used by "Update > This setup")
#   ./install.sh --wallpaper-engine
#                              only add Wallpaper Engine support: installs build packages
#                              and compiles linux-wallpaperengine (about 2-10 minutes)

set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
THEME="purple-catppuccin"
STATE_DIR="$HOME/.config/omarchy-ubuntu"
LINKS_ONLY=false
[[ ${1:-} == "--links-only" ]] && LINKS_ONLY=true
WALLPAPER_ENGINE=false
[[ ${1:-} == "--wallpaper-engine" ]] && WALLPAPER_ENGINE=true

bold() { printf '\033[1;35m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m! %s\033[0m\n' "$*"; }
die() { printf '\033[1;31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

if ! $LINKS_ONLY && [[ $EUID -eq 0 ]]; then
  die "Run as your normal user (the script uses sudo when it needs to)."
fi

# Packages that must exist for the setup to work
REQUIRED=(
  hyprland hyprlock hypridle
  waybar fuzzel mako-notifier swaybg
  grim slurp wl-clipboard cliphist
  brightnessctl playerctl pamixer pavucontrol wireplumber
  jq gawk libxkbcommon-tools libnotify-bin upower xdg-utils xdg-user-dirs
  alacritty btop blueman network-manager network-manager-gnome power-profiles-daemon
  yaru-theme-gtk yaru-theme-icon
  xdg-desktop-portal-gtk
  curl xz-utils fontconfig
  python3-gi gir1.2-gtk-4.0 gir1.2-gtk4layershell-1.0
)

# Nice to have: installed when Ubuntu has them, skipped otherwise
OPTIONAL=(
  xdg-desktop-portal-hyprland
  swayosd
  hyprpicker
  hyprsunset
  satty
  flameshot
  fonts-noto-color-emoji
)

# For --wallpaper-engine: what linux-wallpaperengine needs to compile, and ffmpeg for stills.
# libjack-jackd2-dev is there so apt doesn't pick libjack-dev, which would replace the
# libjack-jackd2-0 that Waybar uses.
RENDERER_PACKAGES=(
  build-essential cmake git pkg-config ffmpeg jq
  libjack-jackd2-dev libxrandr-dev libxinerama-dev libxcursor-dev libxi-dev libgl-dev
  libglew-dev freeglut3-dev libsdl2-dev liblz4-dev zlib1g-dev libavcodec-dev libavformat-dev
  libavutil-dev libswscale-dev libxxf86vm-dev libglm-dev libglfw3-dev libmpv-dev libpulse-dev
  libfftw3-dev libfreetype-dev libdbus-1-dev libwayland-dev wayland-protocols libegl-dev
  libgmp-dev libpng-dev
)
RENDERER_URL="https://github.com/Almamu/linux-wallpaperengine.git"
RENDERER_COMMIT="a0ddce586e9ff12e9d31ca6b103f6036cc1b68fe"
RENDERER_DIR="$HOME/.local/share/omarchy-ubuntu/linux-wallpaperengine"

# Only one graphical polkit agent is needed; take the first one available.
# hyprpolkitagent first: polkit-gnome segfaults when it shows its dialog under Hyprland.
POLKIT_AGENTS=(hyprpolkitagent polkit-gnome policykit-1-gnome mate-polkit lxpolkit)

# Hyprland's helper dialogs (hyprland-dialog, update/ANR popups). Ubuntu 26.04 still
# ships them under the older name hyprland-qtutils; take whichever exists
GUIUTILS=(hyprland-guiutils hyprland-qtutils)

available() { [[ -n $(apt-cache policy "$1" 2>/dev/null | awk '/Candidate:/ && $2 != "(none)" {print $2}') ]]; }

install_packages() {
  bold "==> Enabling the universe repository"
  sudo add-apt-repository -y universe >/dev/null
  sudo apt-get update -qq

  local missing=() to_install=() pkg
  for pkg in "${REQUIRED[@]}"; do
    if available "$pkg"; then
      to_install+=("$pkg")
    else
      missing+=("$pkg")
    fi
  done
  for pkg in hyprland waybar fuzzel; do
    available "$pkg" || die "$pkg isn't available in apt. This setup needs Ubuntu 26.04 with universe enabled."
  done
  ((${#missing[@]})) && warn "Not in apt, so some features won't work until installed another way: ${missing[*]}"

  for pkg in "${OPTIONAL[@]}"; do
    if available "$pkg"; then
      to_install+=("$pkg")
    else
      warn "Skipping optional package (not in apt): $pkg"
    fi
  done

  for pkg in "${POLKIT_AGENTS[@]}"; do
    if available "$pkg"; then
      to_install+=("$pkg")
      break
    fi
  done

  local found=false
  for pkg in "${GUIUTILS[@]}"; do
    if available "$pkg"; then
      to_install+=("$pkg")
      found=true
      break
    fi
  done
  $found || warn "Not in apt: ${GUIUTILS[*]} (Hyprland's popup dialogs won't show)"

  # Remember every package this run adds, dependencies included (installed list before vs
  # after), so their login-autostart entries can be kept out of GNOME and
  # `uninstall.sh --packages` can purge exactly these and nothing else
  local before
  before=$(installed_package_list)

  bold "==> Installing ${#to_install[@]} packages"
  sudo apt-get install -y "${to_install[@]}"

  record_new_packages "$before"
}

# Add the packages installed since $1 (an installed_package_list) to the list
record_new_packages() {
  mkdir -p "$STATE_DIR"
  LC_ALL=C comm -13 <(echo "$1") <(installed_package_list) >>"$STATE_DIR/installed-packages"
  LC_ALL=C sort -u -o "$STATE_DIR/installed-packages" "$STATE_DIR/installed-packages"
  sed -i '/^$/d' "$STATE_DIR/installed-packages"
}

installed_package_list() {
  dpkg-query -W -f='${db:Status-Abbrev} ${binary:Package}\n' | awk '$1 == "ii" {print $2}' | LC_ALL=C sort
}

# linux-wallpaperengine isn't packaged for Ubuntu, so compile a known-good commit and keep
# only the files it needs to run
install_wallpaper_engine() {
  if [[ $(cat "$RENDERER_DIR/commit" 2>/dev/null) == "$RENDERER_COMMIT" ]]; then
    bold "==> linux-wallpaperengine is already installed"
    return
  fi

  local pkg missing=() before
  for pkg in "${RENDERER_PACKAGES[@]}"; do
    [[ $(dpkg-query -W -f='${db:Status-Abbrev}' "$pkg" 2>/dev/null) == ii* ]] || missing+=("$pkg")
  done
  if ((${#missing[@]})); then
    bold "==> Installing what linux-wallpaperengine needs to compile"
    sudo apt-get update -qq
    if apt-get -s install "${missing[@]}" | grep '^Remv'; then
      die "apt would remove the packages above to install these, so nothing was changed."
    fi
    before=$(installed_package_list)
    sudo apt-get install -y "${missing[@]}"
    record_new_packages "$before"
  fi

  local build="$HOME/.cache/omarchy-ubuntu/build" log="$HOME/.cache/omarchy-ubuntu/build.log" file
  bold "==> Compiling linux-wallpaperengine (log: $log)"
  rm -rf "$build"
  mkdir -p "$build/src"
  {
    git -C "$build/src" init -q &&
      git -C "$build/src" fetch -q --depth 1 "$RENDERER_URL" "$RENDERER_COMMIT" &&
      git -C "$build/src" checkout -q FETCH_HEAD &&
      git -C "$build/src" submodule update -q --init --recursive --depth 1 &&
      cmake -S "$build/src" -B "$build/out" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$build/install" &&
      cmake --build "$build/out" -j "$(nproc)" &&
      cmake --install "$build/out" --strip &&
      strip --strip-unneeded "$build/install/libcef.so"
  } >"$log" 2>&1 || die "It didn't compile. The last lines of $log say why; the rest of the setup still works."

  rm -rf "$RENDERER_DIR"
  mkdir -p "$RENDERER_DIR/lib"
  for file in linux-wallpaperengine liblinux-wallpaperengine-lib.so libcef.so libEGL.so libGLESv2.so \
    icudtl.dat resources.pak chrome_100_percent.pak chrome_200_percent.pak v8_context_snapshot.bin locales; do
    cp -r "$build/install/$file" "$RENDERER_DIR/"
  done
  cp -P "$build"/install/lib/libkissfft-float.so* "$RENDERER_DIR/lib/"
  cp "$build/src/LICENSE" "$RENDERER_DIR/"
  if ldd "$RENDERER_DIR/linux-wallpaperengine" | grep 'not found'; then
    die "linux-wallpaperengine is missing the libraries above."
  fi
  echo "$RENDERER_COMMIT" >"$RENDERER_DIR/commit"
  rm -rf "$build"
}

# Setup > Defaults changes ~/.config/mimeapps.list, which GNOME reads too.
# Keep the original once so uninstall.sh can put it back.
save_mimeapps() {
  local list="$HOME/.config/mimeapps.list"
  mkdir -p "$STATE_DIR"
  [[ -e $STATE_DIR/mimeapps.list.orig || -e $STATE_DIR/mimeapps.list.none ]] && return
  if [[ -f $list ]]; then
    cp -p "$list" "$STATE_DIR/mimeapps.list.orig"
  else
    touch "$STATE_DIR/mimeapps.list.none"
  fi
}

# Some new packages (blueman, polkit agents, ...) drop a file in /etc/xdg/autostart,
# which GNOME would start at login. Hyprland ignores those files (it uses autostart.conf),
# so hide each one with a per-user override. GNOME then behaves exactly as before.
keep_autostart_out_of_gnome() {
  [[ -f $STATE_DIR/installed-packages ]] || return 0
  local pkg file name override
  while read -r pkg; do
    [[ -z $pkg ]] && continue
    dpkg -L "$pkg" 2>/dev/null | grep -E '^/etc/xdg/autostart/.+\.desktop$' || true
  done <"$STATE_DIR/installed-packages" | sort -u | while read -r file; do
    [[ -f $file ]] || continue
    # Already excluded from GNOME by the package itself?
    if grep -qE '^NotShowIn=.*GNOME' "$file" ||
      { grep -q '^OnlyShowIn=' "$file" && ! grep -qE '^OnlyShowIn=.*GNOME' "$file"; }; then
      continue
    fi
    name=$(basename "$file")
    override="$HOME/.config/autostart/$name"
    [[ -e $override ]] && continue
    mkdir -p "$HOME/.config/autostart"
    printf '[Desktop Entry]\nType=Application\nName=%s (hidden by omarchy-ubuntu)\nHidden=true\n' "$name" >"$override"
    echo "$override" >>"$STATE_DIR/autostart-overrides"
    warn "Kept $name from starting in GNOME"
  done
}

# waybar, mako and hypridle ship systemd user services that their packages enable for
# graphical-session.target. GNOME reaches that target, so they'd start inside GNOME.
# Hyprland starts them itself from autostart.conf, so mask the services for this user.
USER_UNITS=(waybar.service mako.service hypridle.service hyprpolkitagent.service)
keep_user_units_out_of_gnome() {
  local unit
  for unit in "${USER_UNITS[@]}"; do
    # Already masked (by you or an earlier run)? Then leave it, and don't record it,
    # so uninstall.sh only unmasks what this script masked
    [[ $(readlink "$HOME/.config/systemd/user/$unit" 2>/dev/null) == /dev/null ]] && continue
    if systemctl --user mask "$unit" >/dev/null 2>&1; then
      echo "$unit" >>"$STATE_DIR/masked-units"
      warn "Kept $unit from starting in GNOME"
    fi
  done
}

install_font() {
  if fc-list | grep -qi "JetBrainsMono Nerd Font"; then
    bold "==> JetBrainsMono Nerd Font already installed"
    return
  fi
  bold "==> Installing JetBrainsMono Nerd Font"
  local dir="$HOME/.local/share/fonts/JetBrainsMonoNerd"
  mkdir -p "$dir"
  curl -fsSL "https://github.com/ryanoasis/nerd-fonts/releases/latest/download/JetBrainsMono.tar.xz" |
    tar -xJ -C "$dir"
  fc-cache -f >/dev/null
  mkdir -p "$STATE_DIR"
  echo "$dir" >"$STATE_DIR/font-installed"
}

install_session() {
  bold "==> Adding \"Hyprland (Omarchy Ubuntu)\" to the login screen"
  sudo install -m 755 "$REPO/session/omu-session" /usr/local/bin/omu-session
  sudo install -m 644 "$REPO/session/omarchy-ubuntu.desktop" /usr/share/wayland-sessions/omarchy-ubuntu.desktop
}

# Brightness keys (brightnessctl, SwayOSD) write /sys/class/backlight/*/brightness,
# which Ubuntu's udev rules only open to the "video" group. Takes effect at next login.
grant_backlight_access() {
  id -nG "$USER" | tr ' ' '\n' | grep -qx video && return
  bold "==> Adding $USER to the video group (brightness keys)"
  sudo usermod -aG video "$USER"
  mkdir -p "$STATE_DIR"
  touch "$STATE_DIR/added-to-video-group"
}

# Symlink $1 -> $2, moving anything already at $2 to a timestamped backup
link() {
  local src="$1" dst="$2"
  if [[ -L $dst && $(readlink "$dst") == "$src" ]]; then
    return
  fi
  if [[ -e $dst || -L $dst ]]; then
    mv "$dst" "$dst.bak-$STAMP"
    warn "Backed up $dst -> $dst.bak-$STAMP"
  fi
  mkdir -p "$(dirname "$dst")"
  ln -s "$src" "$dst"
}

link_files() {
  bold "==> Linking configs into ~/.config"
  local dir
  for dir in "$REPO"/config/*/; do
    dir="${dir%/}"
    link "$dir" "$HOME/.config/$(basename "$dir")"
  done
  touch "$REPO/config/hypr/local.conf"

  # Virtual machines: hardware cursors usually show up invisible or offset
  if systemd-detect-virt --vm --quiet 2>/dev/null && ! grep -q no_hardware_cursors "$REPO/config/hypr/local.conf"; then
    bold "==> Virtual machine detected: turning off hardware cursors"
    printf '\n# Added by install.sh: running in a VM\ncursor {\n    no_hardware_cursors = true\n}\n' >>"$REPO/config/hypr/local.conf"
  fi

  bold "==> Linking scripts into ~/.local/bin"
  local script
  for script in "$REPO"/bin/*; do
    link "$script" "$HOME/.local/bin/$(basename "$script")"
  done

  bold "==> Activating the $THEME theme"
  local state="$HOME/.config/omarchy-ubuntu/current"
  mkdir -p "$state"
  ln -sfn "$REPO/themes/$THEME" "$state/theme"
  if [[ ! -e $state/background ]]; then
    ln -sfn "$REPO/themes/$THEME/backgrounds/1-ascii-hands.png" "$state/background"
    echo fit >"$state/background-mode"
  fi
}

verify_config() {
  if command -v Hyprland >/dev/null && Hyprland --help 2>&1 | grep -q -- --verify-config; then
    bold "==> Checking the Hyprland config"
    PATH="$HOME/.local/bin:$PATH" Hyprland --verify-config -c "$HOME/.config/hypr/hyprland.conf" ||
      warn "Hyprland reported config problems (see above). Run 'hyprctl configerrors' after logging in."
  fi
}

if $WALLPAPER_ENGINE; then
  install_wallpaper_engine
  bold "==> Done. Press Super + Ctrl + Space, then L, to choose wallpapers for the picker."
  exit 0
fi

if ! $LINKS_ONLY; then
  install_packages
  keep_autostart_out_of_gnome
  keep_user_units_out_of_gnome
  install_font
  install_session
  grant_backlight_access
fi
save_mimeapps
link_files
$LINKS_ONLY || verify_config

bold "==> Done"
if ! $LINKS_ONLY; then
  cat <<'EOF'

Next:
  1. Log out.
  2. On the login screen, click your name, then the gear icon (bottom right),
     and pick "Hyprland (Omarchy Ubuntu)".
  3. Log in. Super + K lists every shortcut; Super + Space opens the menu.

GNOME is untouched: pick "Ubuntu" on the login screen to go back.
To remove this setup later: ./uninstall.sh
EOF
fi
