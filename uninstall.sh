#!/usr/bin/env bash
# Remove what Net Mounts created on this system, step by step, asking first.
#
#   ./uninstall.sh              interactive uninstall (asks before every step)
#   ./uninstall.sh --dry-run    show what would happen, change nothing
#   ./uninstall.sh --clean      only delete build output (helper/target, bin/mountsctl)
#   ./uninstall.sh --yes        answer yes to every question (still prints warnings)
#
# It NEVER removes packages (sshfs, gvfs...) and NEVER deletes the plugin folder
# itself; it prints the command for that at the end.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
ctl="$here/bin/mountsctl"
cfg_dir="${MOUNTSCTL_CONFIG_DIR:-$HOME/.config/netmounts}"
cfg="$cfg_dir/connections.toml"
mount_root="${MOUNTSCTL_MOUNT_ROOT:-$HOME/Mounts}"
unit="jgarza-netmounts-autostart.service"
unit_file="$HOME/.config/systemd/user/$unit"
service="jgarza.netmounts"
state_dir="${MOUNTSCTL_LOG_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/netmounts}"

dry=0 yes=0 clean_only=0
for a in "$@"; do
  case "$a" in
    --dry-run) dry=1 ;;
    --yes|-y) yes=1 ;;
    --clean) clean_only=1 ;;
    -h|--help) sed -n 2,11p "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown option: $a (try --help)"; exit 2 ;;
  esac
done

bold=$'\e[1m' red=$'\e[31m' yel=$'\e[33m' dim=$'\e[2m' off=$'\e[0m'
((dry)) && echo "${yel}DRY RUN — nothing will be changed.${off}"

# ask "question" -> 0 if yes
ask() {
  ((dry)) && { echo "  ${dim}[dry-run] would ask: $1${off}"; return 0; }
  ((yes)) && return 0
  local r; read -r -p "  $1 [y/N] " r; [[ "$r" == [yY]* ]]
}
# do_it cmd... -> runs unless dry-run
do_it() { if ((dry)); then echo "  ${dim}[dry-run] $*${off}"; else "$@"; fi; }
step() { echo; echo "${bold}== $1${off}"; }
warn() { echo "  ${red}WARNING:${off} $*"; }

ids=()
if [[ -f "$cfg" ]]; then
  mapfile -t ids < <(python3 - "$cfg" <<'PY' 2>/dev/null
import sys, tomllib
for c in tomllib.load(open(sys.argv[1], "rb")).get("connection", []):
    print(c.get("id", ""))
PY
)
  if ((${#ids[@]} == 0)); then
    mapfile -t ids < <(sed -n 's/^id *= *"\(.*\)"/\1/p' "$cfg")
  fi
fi

# ── Clean build output ──────────────────────────────────────────────────────
clean_build() {
  step "Build output"
  echo "  Deletes helper/target (compiled Rust) and bin/mountsctl."
  echo "  Safe: ./build.sh recreates both. The plugin stops working until you rebuild."
  if [[ ! -d "$here/helper/target" && ! -e "$ctl" ]]; then echo "  nothing to clean."; return; fi
  if ask "Delete build output?"; then
    do_it rm -rf "$here/helper/target" "$ctl"
    echo "  done."
  else echo "  skipped."; fi
}

if ((clean_only)); then clean_build; exit 0; fi

echo "${bold}Net Mounts uninstall${off}"
echo "Connections found: ${#ids[@]}${ids[*]:+ (${ids[*]})}"
echo "This undoes what the plugin set up. Each step asks first. Packages are never removed."

# ── 1. Unmount ──────────────────────────────────────────────────────────────
step "1/6  Unmount saved connections"
echo "  Unmounts every saved connection that is currently mounted."
warn "apps using these mounts (file manager, editors, running copies) will lose access;"
echo "           an unmount can fail or interrupt a transfer in progress."
if ((${#ids[@]})) && [[ -x "$ctl" ]]; then
  if ask "Unmount all saved connections?"; then
    for id in "${ids[@]}"; do
      echo "  unmount $id"
      do_it "$ctl" unmount "$id" >/dev/null || echo "    (could not unmount $id — close anything using it and retry)"
    done
  else echo "  skipped (later steps may then leave mounts behind)."; fi
else echo "  nothing to do (no connections, or bin/mountsctl not built)."; fi

# ── 2. Autostart unit ───────────────────────────────────────────────────────
step "2/6  Mount-at-login service"
echo "  Disables and deletes $unit_file"
if [[ -f "$unit_file" ]]; then
  if ask "Remove the autostart service?"; then
    do_it systemctl --user disable --now "$unit" 2>/dev/null
    do_it rm -f "$unit_file"
    do_it systemctl --user daemon-reload
    echo "  done."
  else echo "  skipped."; fi
else echo "  not installed."; fi

# ── 3. Keyring passwords ────────────────────────────────────────────────────
step "3/6  Saved passwords (keyring)"
echo "  Deletes the passwords stored in your keyring for: ${ids[*]:-(none)}"
warn "this cannot be undone. You will have to re-enter passwords if you reinstall."
echo "  Only entries with service=$service are touched; other keyring items are left alone."
if ((${#ids[@]})); then
  if ask "Delete stored passwords?"; then
    for id in "${ids[@]}"; do
      do_it secret-tool clear service "$service" id "$id"
    done
    echo "  done."
  else echo "  skipped."; fi
else echo "  nothing to do."; fi

# ── 4. Config ───────────────────────────────────────────────────────────────
step "4/6  Saved connections (config)"
echo "  Deletes $cfg_dir (names, hosts, users, paths — no passwords)."
warn "this cannot be undone."
if [[ -d "$cfg_dir" ]]; then
  if ask "Delete the config folder?"; then
    if ((dry)); then echo "  ${dim}[dry-run] would back up to ~/jgarza-netmounts-connections.<date>.toml${off}"
    elif [[ -f "$cfg" ]]; then
      bak="$HOME/jgarza-netmounts-connections.$(date +%Y%m%d-%H%M%S).toml"
      cp "$cfg" "$bak" && echo "  backup saved: $bak"
    fi
    do_it rm -rf "$cfg_dir"
    echo "  done."
  else echo "  skipped."; fi
else echo "  not present."; fi

# ── 5. Log and state ────────────────────────────────────────────────────────
step "5/6  Log and saved errors"
echo "  Deletes mounts.log, mounts.log.old, last-errors.json and its lock from $state_dir"
echo "  (they name your hosts and users). Other files there are left alone."
if [[ -e "$state_dir/mounts.log" || -e "$state_dir/mounts.log.old" || -e "$state_dir/last-errors.json" ]]; then
  if ask "Delete the log and saved errors?"; then
    do_it rm -f "$state_dir/mounts.log" "$state_dir/mounts.log.old" "$state_dir/last-errors.json" "$state_dir/last-errors.lock"
    do_it rmdir "$state_dir" 2>/dev/null
    echo "  done."
  else echo "  skipped."; fi
else echo "  not present."; fi

# ── 6. Mountpoints ──────────────────────────────────────────────────────────
step "6/6  sshfs mountpoint folders"
echo "  Removes EMPTY folders under $mount_root (rmdir only; never deletes files)."
echo "  A folder that is still mounted or has content is left in place."
if [[ -d "$mount_root" ]]; then
  if ask "Remove empty mountpoint folders?"; then
    for id in "${ids[@]}"; do
      mp="$mount_root/$id"
      if mountpoint -q "$mp" 2>/dev/null; then echo "  $mp is still mounted — left alone"
      elif [[ -d "$mp" ]]; then do_it rmdir "$mp" 2>/dev/null && echo "  removed $mp" || echo "  $mp not empty — left alone"; fi
    done
    do_it rmdir "$mount_root" 2>/dev/null
  else echo "  skipped."; fi
else echo "  not present."; fi

desktop="${XDG_DATA_HOME:-$HOME/.local/share}/applications/io.github.jgarza9788.netmounts.desktop"
if [[ -f "$desktop" ]]; then
  step "Application list entry"
  if ask "Delete $desktop?"; then do_it rm -f "$desktop"; echo "  done."; else echo "  skipped."; fi
fi

clean_build

echo
echo "${bold}Finished.${off} Not removed (do it yourself if you want):"
echo "  - the plugin folder:  rm -rf '$here'   ${red}(deletes this script and the source)${off}"
echo "  - packages:           sudo dnf remove fuse-sshfs   (gvfs, libsecret etc. are shared with other apps)"
echo "  - disable it in Noctalia: noctalia msg plugins disable jgarza/netmounts"
