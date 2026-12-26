#!/usr/bin/env bash
# Check (and optionally install) what Net Mounts needs.
#   ./setup.sh           check only, exit 1 if a required dependency is missing
#   ./setup.sh --install install missing packages with dnf (asks for sudo)
#   ./setup.sh --desktop add Net Mounts to your application list (no sudo)
set -uo pipefail

if [[ "${1:-}" == "--desktop" ]]; then
  here="$(cd "$(dirname "$0")" && pwd)"
  file="${XDG_DATA_HOME:-$HOME/.local/share}/applications/io.github.jgarza9788.netmounts.desktop"
  mkdir -p "$(dirname "$file")"
  cat > "$file" <<EOF
[Desktop Entry]
Type=Application
Name=Net Mounts
Comment=Mount SMB, SFTP and NFS network shares
Exec="$here/bin/netmounts-window"
Icon=folder-remote
Categories=Utility;Network;
Keywords=mount;unmount;smb;sftp;nfs;nas;network;share;
StartupWMClass=io.github.jgarza9788.netmounts
EOF
  echo "added $file"
  exit 0
fi

install=0
[[ "${1:-}" == "--install" ]] && install=1

missing_pkgs=()
required_missing=0

# name | command to look for | Fedora package | required? | why
deps=(
  "gio|gio|glib2|required|mount/unmount via GVfs (default backend)"
  "secret-tool|secret-tool|libsecret|required|passwords in the keyring"
  "ssh|ssh|openssh-clients|required|SFTP through gio"
  "python3|python3|python3|optional|the window, and the uninstall script"
  "gvfs SFTP|/usr/share/gvfs/mounts/sftp.mount|gvfs|required|SFTP backend of gio"
  "gvfs SMB|/usr/share/gvfs/mounts/smb.mount|gvfs-smb|optional|SMB shares"
  "gvfs NFS|/usr/share/gvfs/mounts/nfs.mount|gvfs-nfs|optional|NFS shares"
  "sshfs|sshfs|fuse-sshfs|optional|sshfs backend (FUSE) for SFTP"
  "fusermount3|fusermount3|fuse3|optional|unmounting sshfs"
  "notify-send|notify-send|libnotify|optional|notification after mounting at login"
  "fuser|fuser|psmisc|optional|naming what keeps a mount busy"
)

for d in "${deps[@]}"; do
  IFS='|' read -r name probe pkg level why <<<"$d"
  if [[ "$probe" == /* ]]; then [[ -e "$probe" ]] && ok=1 || ok=0
  else command -v "$probe" >/dev/null 2>&1 && ok=1 || ok=0; fi
  if ((ok)); then
    printf '  ok       %-12s %s\n' "$name" "$why"
  else
    printf '  MISSING  %-12s %s  [%s, package: %s]\n' "$name" "$why" "$level" "$pkg"
    missing_pkgs+=("$pkg")
    [[ "$level" == required ]] && required_missing=1
  fi
done

if python3 -c 'import gi; gi.require_version("Gtk","4.0"); gi.require_version("Adw","1"); from gi.repository import Gtk, Adw' 2>/dev/null; then
  echo "  ok       GTK window   the tiled window"
else
  echo "  MISSING  GTK window   the tiled window (the panel is used instead)  [optional, packages: gtk4 libadwaita python3-gobject]"
  missing_pkgs+=(gtk4 libadwaita python3-gobject)
fi

if command -v busctl >/dev/null 2>&1; then
  if busctl --user --no-pager --no-legend list 2>/dev/null | grep -q '^org\.freedesktop\.secrets '; then
    echo "  ok       keyring      a Secret Service is available"
  else
    echo "  WARNING  keyring      no Secret Service is running, so passwords can't be stored (see Keyring in README.md)"
  fi
fi

if ((${#missing_pkgs[@]} == 0)); then
  echo "All dependencies present."
  exit 0
fi

mapfile -t missing_pkgs < <(printf '%s\n' "${missing_pkgs[@]}" | sort -u)
if ! command -v dnf >/dev/null 2>&1; then
  echo
  echo "Install these with your package manager (Fedora names; yours may differ): ${missing_pkgs[*]}"
  exit $required_missing
fi
if ((install)); then
  sudo dnf install "${missing_pkgs[@]}"
  exit $?
fi

echo
echo "Install with:  sudo dnf install ${missing_pkgs[*]}"
echo "or run:        $0 --install"
exit $required_missing
