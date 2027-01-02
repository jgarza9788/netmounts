#!/usr/bin/env bash
# Set up Net Mounts: packages, a keyring for the passwords, the Pollen plugin, the app entry.
#   ./setup.sh                      check only; exit 1 if something required is missing
#   ./setup.sh --install            set up everything that is missing (dnf asks for sudo)
#   ./setup.sh --install --yes      the same, without dnf's question
#   ./setup.sh --install --dry-run  show the commands, change nothing
#   ./setup.sh --desktop            only add Net Mounts to your application list
# Safe to run again. It never replaces a keyring you already have, and never edits login (PAM) files.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd -P)"
plugin="jgarza/netmounts"
install=0 dry=0 desktop=0 yes=()
for arg in "$@"; do
  case "$arg" in
    --install) install=1 ;;
    --dry-run) dry=1 ;;
    --desktop) desktop=1 ;;
    -y|--yes) yes=(-y) ;;
    -h|--help) sed -n '2,8s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) echo "unknown option: $arg (see --help)" >&2; exit 2 ;;
  esac
done
if ((EUID == 0)); then
  echo "Run this as your normal user, not with sudo: the keyring and the plugin belong to you." >&2
  exit 2
fi

problems=0   # required things that are missing
say()     { printf '  %-8s %-13s %s\n' "$1" "$2" "$3"; }
bad()     { say MISSING "$1" "$2"; problems=$((problems + 1)); }
heading() { printf '\n%s\n' "$1"; }
have()    { command -v "$1" >/dev/null 2>&1; }
run() {
  printf '  +'; printf ' %q' "$@"; echo
  ((dry)) || "$@"
}

# ── Packages ────────────────────────────────────────────────────────────────
# name | command or file to look for | Fedora package | required? | why
deps=(
  "gio|gio|glib2|required|mounting (the default backend)"
  "secret-tool|secret-tool|libsecret|required|reading and saving passwords"
  "xdg-open|xdg-open|xdg-utils|required|opening a mounted folder"
  "ssh|ssh|openssh-clients|required|SFTP"
  "gvfs SFTP|/usr/share/gvfs/mounts/sftp.mount|gvfs|required|SFTP"
  "python3|python3|python3|required|the window"
  "gvfs SMB|/usr/share/gvfs/mounts/smb.mount|gvfs-smb|optional|SMB shares"
  "gvfs NFS|/usr/share/gvfs/mounts/nfs.mount|gvfs-nfs|optional|NFS shares"
  "sshfs|sshfs|fuse-sshfs|optional|SFTP as a real folder in ~/Mounts"
  "fusermount3|fusermount3|fuse3|optional|unmounting sshfs"
  "notify-send|notify-send|libnotify|optional|notification after mounting at login"
  "ip|ip|iproute|optional|noticing a lost network route"
  "ss|ss|iproute|optional|noticing a share that stopped answering"
  "ping|ping|iputils|optional|telling a server that is off from a blocked port"
  "showmount|showmount|nfs-utils|optional|listing NFS exports"
  "icons|/usr/share/icons/Adwaita/index.theme|adwaita-icon-theme|optional|the window's icons"
)
missing=()

check_packages() {
  heading "Packages"
  missing=()
  local d name probe pkg level why
  for d in "${deps[@]}"; do
    IFS='|' read -r name probe pkg level why <<<"$d"
    if [[ "$probe" == /* && -e "$probe" ]] || { [[ "$probe" != /* ]] && have "$probe"; }; then
      say ok "$name" "$why"
    else
      missing+=("$pkg")
      if [[ "$level" == required ]]; then bad "$name" "$why (package $pkg)"
      else say optional "$name" "not installed: $why (package $pkg)"; fi
    fi
  done
  if python3 -c 'import gi; gi.require_version("Gtk","4.0"); gi.require_version("Adw","1"); from gi.repository import Gtk, Adw' 2>/dev/null; then
    say ok "GTK" "the window"
  else
    say optional "GTK" "not installed: the window; the panel is used instead (packages gtk4 libadwaita python3-gobject-base)"
    missing+=(gtk4 libadwaita python3-gobject-base)
  fi
}

install_packages() {
  ((${#missing[@]})) || return 0
  local pkgs
  mapfile -t pkgs < <(printf '%s\n' "${missing[@]}" | sort -u)
  heading "Installing packages"
  if ! have dnf; then
    echo "  No dnf here. Install these with your package manager (Fedora names; yours may differ):"
    echo "    ${pkgs[*]}"
    return 1
  fi
  run sudo dnf install "${yes[@]}" "${pkgs[@]}"
}

# ── Keyring ─────────────────────────────────────────────────────────────────
secrets=org.freedesktop.secrets
bus_names() { busctl --user --no-pager --no-legend list 2>/dev/null; }

# Prints the process that provides the keyring, "activatable" if it starts on demand, or nothing.
keyring_provider() {
  bus_names | awk -v n="$secrets" '$1 == n { print ($3 == "-" ? "activatable" : $3) }'
}

has_oo7_unit() { systemctl --user cat oo7-daemon.service >/dev/null 2>&1; }

# Is a PAM module that unlocks this keyring installed, and does the login screen use it?
check_unlock_at_login() {
  local module dm="" file="" d
  case "$1" in
    oo7*) module=pam_oo7.so ;;
    gnome-keyring*) module=pam_gnome_keyring.so ;;
    *) return ;;
  esac
  dm="$(systemctl show -p Id --value display-manager.service 2>/dev/null)"
  dm="${dm%.service}"
  case "$dm" in gdm) dm=gdm-password ;; ""|display-manager) dm=login ;; esac
  for d in /etc/pam.d /usr/lib/pam.d; do   # a file in /etc wins
    [[ -r "$d/$dm" ]] && { file="$d/$dm"; break; }
  done
  if [[ ! -e /usr/lib64/security/$module && ! -e /usr/lib/security/$module && -z "$(compgen -G "/usr/lib/*/security/$module")" ]]; then
    say WARNING "login unlock" "$module is not installed, so the keyring stays locked after login"
  elif [[ -n "$file" ]] && grep -Eq "^-?session.*$module" "$file" && grep -Eq "^-?auth.*$module" "$file"; then
    say ok "login unlock" "$file unlocks it with your login password"
  else
    say WARNING "login unlock" "${file:-the login screen} doesn't use $module. See Keyring in README.md"
  fi
}

check_keyring() {
  heading "Keyring (for passwords)"
  if ! have busctl; then
    say WARNING keyring "busctl is missing, so this can't be checked"
    return
  fi
  local provider locked
  provider="$(keyring_provider)"
  if [[ -z "$provider" ]]; then
    bad keyring "no keyring service is running, so passwords can't be saved"
    return
  fi
  say ok keyring "$provider"
  [[ "$provider" == activatable ]] && return
  locked="$(busctl --user get-property $secrets /org/freedesktop/secrets/aliases/default org.freedesktop.Secret.Collection Locked 2>/dev/null)"
  case "$locked" in
    "b false") say ok unlocked "passwords can be read now" ;;
    "b true") say WARNING locked "you are asked for its password the first time it is used" ;;
    *) say WARNING "no keyring" "it is created when you save the first password" ;;
  esac
  check_unlock_at_login "$provider"
}

install_keyring() {
  have busctl || return 0
  local provider pkgs=() p
  provider="$(keyring_provider)"
  # Another keyring (gnome-keyring, KWallet, KeePassXC) is already in charge: leave it alone.
  [[ -n "$provider" && "$provider" != oo7* ]] && return 0
  if have rpm; then
    for p in oo7-daemon pam_oo7 gcr3; do rpm -q "$p" >/dev/null 2>&1 || pkgs+=("$p"); done
  fi
  [[ -n "$provider" ]] && ((${#pkgs[@]} == 0)) && return 0

  heading "Setting up the keyring (oo7)"
  if ((${#pkgs[@]})); then
    # oo7-daemon: the keyring. pam_oo7: unlocks it at login. gcr3: its password window.
    if ! have dnf; then echo "  Install oo7 (daemon and PAM module) and gcr 3 with your package manager."; return 1; fi
    run sudo dnf install "${yes[@]}" "${pkgs[@]}" || return 1
  elif ! has_oo7_unit; then
    echo "  Install and start a keyring service (oo7, gnome-keyring or KWallet), then run this again."
    return 1
  fi
  if [[ -z "$provider" ]]; then
    run systemctl --user daemon-reload
    run systemctl --user enable --now oo7-daemon.service || return 1
    echo "  If you are asked to choose a keyring password, use your LOGIN password."
    echo "  Only then can it unlock by itself when you log in."
  fi
}

# ── Pollen ────────────────────────────────────────────────────────────────
# "<id> <version> enabled|disabled", or nothing when no source has the plugin.
plugin_line() {
  pollen-msg plugin-list 2>/dev/null | python3 -c '
import json, sys
for p in json.load(sys.stdin):
    if p["id"] == sys.argv[1]: print(p["id"], p["version"], "enabled" if p["enabled"] else "disabled")
' "$plugin" 2>/dev/null
}

check_pollen() {
  heading "Pollen"
  if [[ "$(uname -m)" != x86_64 ]] && ! "$here/bin/mountsctl" list >/dev/null 2>&1; then
    bad helper "the included bin/mountsctl is for x86_64; run ./build.sh (needs Rust)"
  elif ! "$here/bin/mountsctl" list >/dev/null 2>&1; then
    bad helper "bin/mountsctl doesn't run; try ./build.sh (needs Rust)"
  else
    say ok helper "bin/mountsctl runs"
  fi
  if ! have pollen-msg; then bad pollen "not installed"; return; fi
  if ! pollen-msg plugin-source-list >/dev/null 2>&1; then
    bad pollen "installed, but not running in this session"
    return
  fi
  local line
  line="$(plugin_line)"
  case " $line " in
    *" enabled "*) say ok plugin "$line" ;;
    "  ") bad plugin "Pollen doesn't know $plugin yet" ;;
    *) bad plugin "$plugin is not enabled" ;;
  esac
  if [[ -e "$entry" ]]; then say ok "app entry" "Net Mounts is in your application list"
  else say optional "app entry" "not in your application list (./setup.sh --desktop)"; fi
}

install_pollen() {
  have pollen-msg && pollen-msg plugin-source-list >/dev/null 2>&1 || return 0
  local line folder
  line="$(plugin_line)"
  [[ " $line " == *" enabled "* ]] && return 0   # enabling again would reload it
  heading "Adding the plugin to Pollen"
  if [[ -z "$line" ]]; then
    # A source is a folder of plugins, so it is the folder this one is in.
    folder="$(dirname "$here")"
    if [[ "$(basename "$folder")" != pollen-plugins ]]; then
      echo "  Pollen loads a folder of plugins. Move this one there, then run setup.sh again:"
      printf '    mkdir -p ~/.local/share/pollen-plugins && mv %q ~/.local/share/pollen-plugins/netmounts\n' "$here"
      return 1
    fi
    run pollen-msg plugin-source-add netmounts path "$folder" || return 1
    ((dry)) || sleep 2   # let Pollen read the new source
  fi
  run pollen-msg plugin-enable "$plugin"
}

# ── Application list ────────────────────────────────────────────────────────
entry="${XDG_DATA_HOME:-$HOME/.local/share}/applications/io.github.jgarza9788.netmounts.desktop"
add_entry() {
  if ((dry)); then echo "  + write $entry"; return; fi
  mkdir -p "$(dirname "$entry")" || return 1
  cat > "$entry" <<END || return 1
[Desktop Entry]
Type=Application
Name=Net Mounts
Comment=Mount SMB, SFTP and NFS network shares
Exec="$here/bin/netmounts-window"
Icon=folder-remote
Categories=Utility;Network;
Keywords=mount;unmount;smb;sftp;nfs;nas;network;share;
StartupWMClass=io.github.jgarza9788.netmounts
END
  echo "  added $entry"
}

if ((desktop)); then add_entry; exit; fi

check_packages
if ((install)); then
  failed=0
  install_packages || failed=1
  install_keyring || failed=1
  install_pollen || failed=1
  if [[ ! -e "$entry" ]]; then heading "Adding it to your application list"; add_entry || failed=1; fi
  if ((dry)); then heading "Dry run: nothing was changed."; exit 0; fi
  heading "Checking again"
  problems=0
  check_packages
fi
check_keyring
check_pollen

echo
if ((problems)); then
  echo "$problems required item(s) missing."
  ((install)) || echo "Set everything up with:  $0 --install"
  exit 1
fi
if ((install && failed)); then
  echo "Net Mounts can run, but a step above failed."
  exit 1
fi
echo "Ready. Add the Net Mounts widget to your bar in Pollen's Settings, or search the launcher for \"mounts\"."
if ((${#missing[@]})) && ! ((install)); then echo "For the optional items:  $0 --install"; fi
exit 0
