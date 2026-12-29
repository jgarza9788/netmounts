#!/usr/bin/env bash
# Logging in to a real (throwaway) SMB server with the real gio. Runs in a sandbox with its own
# message bus and keyring, so nothing of yours is used or changed.
# Needs bwrap, dbus-broker, gvfs-smb and a server: Samba, installed or unpacked in SAMBA_ROOT
# (dnf download samba --resolve; rpm2cpio ... | cpio -idm), or else Python's impacket
# (PYTHON=/path/to/venv/bin/python), which skips a few checks.
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "${1:-}" != inside ]]; then
  over=() samba=1
  if [[ -n "${SAMBA_ROOT:-}" ]]; then over=(--overlay-src "$SAMBA_ROOT/usr" --overlay-src /usr --ro-overlay /usr)
  elif ! command -v smbd >/dev/null; then
    samba=0
    "${PYTHON:=python3}" -c 'import impacket' 2>/dev/null || { echo "skipped: needs Samba, or impacket (pip install impacket in a venv, then PYTHON=...)"; exit 0; }
  fi
  t="$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/nm.XXXX")"; trap 'rm -rf "${t:?}"' EXIT
  mkdir -p "$t"/{run,files/{media/Movies,"My Files",open/Public},home,bin,keys,samba}; chmod 700 "$t/run"; echo hi > "$t/files/media/readme.txt"
  echo "jo:x:$(id -u):$(id -g)::$t/home:/bin/sh" | cat - /etc/passwd > "$t/passwd"  # Samba wants a real user
  bwrap --dev-bind / / "${over[@]}" --ro-bind "$t/passwd" /etc/passwd --proc /proc --unshare-pid --die-with-parent \
    env T="$t" SAMBA="$samba" PYTHON="${PYTHON:-python3}" CTL="${MOUNTSCTL_BIN:-$here/bin/mountsctl}" bash "$here/tests/smb.sh" inside
  exit
fi

real_run="$XDG_RUNTIME_DIR" real_bus="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"  # dbus-broker looks for systemd there
port=$((20000 + RANDOM % 20000))
export HOME="$T/home" XDG_RUNTIME_DIR="$T/run" DBUS_SESSION_BUS_ADDRESS="unix:path=$T/run/bus" GVFS_DISABLE_FUSE=1 GVFS_REMOTE_VOLUME_MONITOR_IGNORE=1 GIO_USE_VOLUME_MONITOR=unix
export MOUNTSCTL_CONFIG_DIR="$T/config" MOUNTSCTL_LOG_DIR="$T/log" MOUNTSCTL_NO_SYSTEMD=1 MOUNTSCTL_GVFS_DIR="$T/none"
cat > "$T/bin/secret-tool" <<'K'
#!/usr/bin/env bash
f="$T/keys/${!#}"
case "$1" in store) cat > "$f" ;; lookup) cat "$f" 2>/dev/null ;; clear) rm -f "$f" ;; esac
K
chmod +x "$T/bin/secret-tool"; export T PATH="$T/bin:$PATH"
systemd-socket-activate -E "XDG_RUNTIME_DIR=$real_run" -E "DBUS_SESSION_BUS_ADDRESS=$real_bus" -l "$T/run/bus" dbus-broker-launch --scope user >"$T/bus.log" 2>&1 &
sleep .5
/usr/libexec/gvfsd --no-fuse >"$T/gvfsd.log" 2>&1 &
if ((SAMBA)); then
  s="$T/samba"
  { printf '[global]\nworkgroup = WORK\nserver role = standalone server\nsmb ports = %s\ninterfaces = 127.0.0.1\nbind interfaces only = yes\n' "$port"
    printf '%s = '"$s"'\n' "private dir" "state directory" "cache directory" "lock directory" "pid directory" "ncalrpc dir"
    printf 'passdb backend = tdbsam\nmap to guest = Bad User\nguest account = jo\nload printers = no\ndisable spoolss = yes\nlog file = %s/smb.log\n' "$T"
    for n in media "My Files"; do printf '[%s]\npath = %s\n' "$n" "$T/files/$n"; done
    printf '[open]\npath = %s\nguest ok = yes\n' "$T/files/open"; } > "$s/smb.conf"
  printf 's3cret pw\ns3cret pw\n' | pdbedit -s "$s/smb.conf" -a -t -u jo >"$T/server.log" 2>&1
  smbd -F -s "$s/smb.conf" --no-process-group >>"$T/server.log" 2>&1 &
else
  "$PYTHON" -I "$here/tests/smb-server.py" "$T" "$port" >"$T/server.log" 2>&1 &
fi
for _ in $(seq 50); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && break; sleep .1; done; sleep .5

fails=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; echo "      ${out:0:420}"; fails=$((fails+1)); fi; }
form() { printf '{"name":"%s","protocol":"smb","host":"127.0.0.1","port":%s,"backend":"gio","path":"%s"%s}' "$1" "$port" "$2" "$3"; }
ctl() { timeout 40 "$CTL" "$@"; }
mounted() { gio mount -l | grep -q "smb://.*127.0.0.1"; }
# mounts and unmounts NAME PATH LOGIN
round() { form "$1" "$2" "$3" | ctl save >/dev/null; out="$(ctl mount "$1")"
  check "$1: mounts" '[[ "$out" == *"\"mounted\":true"* ]] && mounted'
  out="$(ctl unmount "$1"; gio mount -l)"; check "$1: unmounts" '[[ "$out" == *"\"mounted\":false"* ]] && ! mounted'; gio mount -s smb 2>/dev/null; }
pw=',"password":"s3cret pw"'
login=',"user":"jo"'"$pw"

out="$(form m media "$login" | ctl test)"; check "a user and password log in" '[[ "$out" == *"\"ok\":true"* ]]'
check "a test leaves nothing mounted" '! mounted'
out="$(form m media ',"user":"jo","password":"wrong"' | ctl test)"
check "a wrong password is named" '[[ "$out" == *"\"ok\":false"* && "$out" == *authentication* ]]'
round stored "My Files" "$login"
round domain media ',"domain":"WORK"'"$login"
if ((SAMBA)); then
  round subfolder media/Movies "$login"
  round guest open ',"guest":true'
  out="$(form m nosuch "$login" | ctl test)"
  check "a share that doesn't exist isn't blamed on the password" '[[ "$out" == *"\"ok\":false"* && "$out" == *"wasn'"'"'t found"* ]]'
  out="$(form m media/nosuch "$login" | ctl test)"
  check "neither is a folder that doesn't exist" '[[ "$out" == *"\"ok\":false"* && "$out" == *"wasn'"'"'t found"* ]]'
  out="$(form "" "" "$login" | ctl browse)"; check "browse lists the shares" '[[ "$out" == *"\"path\":\"media\""* && "$out" == *"\"path\":\"My Files\""* ]]'
  out="$(form "" media "$login" | ctl browse)"; check "browse looks inside a share" '[[ "$out" == *"\"path\":\"media/Movies\""* && "$out" != *readme* ]]'
  check "browsing leaves nothing mounted" '! mounted'
fi
check "no password is in the config or log" '! grep -rqs "s3cret" "$T/config" "$T/log"'
echo; if ((fails)); then echo "$fails check(s) failed"; [[ -n "${VERBOSE:-}" ]] && { tail -n 40 "$T/log/mounts.log"; for f in gvfsd server smb; do echo "-- $f"; tail -n8 "$T/$f.log"; done; }; exit 1; fi; echo "all SMB checks passed"
