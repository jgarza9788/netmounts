#!/usr/bin/env bash
# End to end against a real (throwaway) SFTP server and the real gio: trust a new server, browse,
# add several folders, drop and reconnect, set up a key (part "login"); mounts that drop (part "drop"); names, aliases
# and jump hosts from ~/.ssh/config (part "config"). Runs in a sandbox with its own ~/.ssh, message
# bus and keyring, so nothing of yours is used or changed.
# Needs bwrap, dbus-broker, gvfs and Python's asyncssh (PYTHON=/path/to/venv/bin/python).
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -z "${1:-}" ]]; then  # all parts side by side, each with its own sandbox and server
  logs="$(mktemp -d)"; trap 'rm -rf "${logs:?}"' EXIT; bad=0
  for part in login drop config; do { "$0" $part > "$logs/$part" 2>&1; echo $? > "$logs/$part.rc"; } & done; wait
  for part in login drop config; do echo "-- $part"; cat "$logs/$part"; [[ "$(cat "$logs/$part.rc")" == 0 ]] || bad=1; done; exit $bad
fi
if [[ "$1" != inside ]]; then
  "${PYTHON:=python3}" -c 'import asyncssh' 2>/dev/null || { echo "skipped: needs asyncssh (pip install asyncssh in a venv, then PYTHON=...)"; exit 0; }
  t="$(mktemp -d "${XDG_RUNTIME_DIR:-/tmp}/nm.XXXX")"; trap 'rm -rf "${t:?}"' EXIT  # a short path: ssh puts a socket in here
  mkdir -p "$t"/{ssh,run,files/{BB00/{images,Torrents},BB01,etc},home,bin,keys}; chmod 700 "$t/ssh" "$t/run"
  echo hi > "$t/files/readme.txt"
  real="$(getent passwd "$(id -u)" | cut -d: -f6)/.ssh"
  [[ -d "$real" ]] || { echo "skipped: no ~/.ssh to put the sandbox's own in front of"; exit 0; }
  bwrap --dev-bind / / --bind "$t/ssh" "$real" --tmpfs /etc/ssh/ssh_config.d --proc /proc --unshare-pid --die-with-parent \
    env T="$t" PART="$1" PYTHON="$PYTHON" CTL="${MOUNTSCTL_BIN:-$here/bin/mountsctl}" bash "$here/tests/sftp.sh" inside
  exit
fi

real_run="$XDG_RUNTIME_DIR" real_bus="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"  # dbus-broker looks for systemd there
port=$((20000 + RANDOM % 20000))
export XDG_RUNTIME_DIR="$T/run" DBUS_SESSION_BUS_ADDRESS="unix:path=$T/run/bus" GVFS_DISABLE_FUSE=1 GVFS_REMOTE_VOLUME_MONITOR_IGNORE=1 GIO_USE_VOLUME_MONITOR=unix
export MOUNTSCTL_CONFIG_DIR="$T/config" MOUNTSCTL_LOG_DIR="$T/log" MOUNTSCTL_NO_SYSTEMD=1 MOUNTSCTL_GVFS_DIR="$T/none"
unset SSH_AUTH_SOCK DISPLAY WAYLAND_DISPLAY
cat > "$T/bin/secret-tool" <<'K'
#!/usr/bin/env bash
f="$T/keys/${!#}"
case "$1" in store) cat > "$f" ;; lookup) cat "$f" 2>/dev/null ;; clear) rm -f "$f" ;; esac
K
chmod +x "$T/bin/secret-tool"; export T PATH="$T/bin:$PATH"
systemd-socket-activate -E "XDG_RUNTIME_DIR=$real_run" -E "DBUS_SESSION_BUS_ADDRESS=$real_bus" -l "$T/run/bus" dbus-broker-launch --scope user >"$T/bus.log" 2>&1 &
sleep .5
/usr/libexec/gvfsd --no-fuse >"$T/gvfsd.log" 2>&1 &
server() { "$PYTHON" -I "$here/tests/sftp-server.py" "$T" "$port" >> "$T/server.log" 2>&1 & srv=$!
  for _ in $(seq 50); do (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null && return; sleep .1; done; echo "server didn't start"; cat "$T/server.log"; exit 1; }
server; sleep .5

fails=0 out=""
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; echo "      ${out:0:420}"; fails=$((fails+1)); fi; }
get() { python3 -c 'import json,sys
r=json.loads(sys.argv[1]); print(eval(sys.argv[2]))' "$out" "$1"; }
form() { printf '{"name":"%s","protocol":"sftp","host":"127.0.0.1","port":%s,"user":"jo","backend":"gio"%s}' "$1" "$port" "$2"; }
state() { out="$("$CTL" list)"; get "next((c['mounted'],c['lost']) for c in r['connections'] if c['id']=='$1')"; }
pw=',"password":"s3cret pw"'

if [[ "$PART" == config ]]; then
ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/id_ed25519; mkdir -p "$T/home/.ssh"
ssh-keyscan -p "$port" 127.0.0.1 2>/dev/null > ~/.ssh/known_hosts
# The same server by a name from ~/.ssh/config, which also has its port and user.
printf 'Host thatnas\n  HostName 127.0.0.1\n  Port %s\n  User jo\n' "$port" > ~/.ssh/config
alias='{"id":"%s","name":"byname","protocol":"sftp","host":"thatnas","backend":"gio","path":"/BB00","password":"s3cret pw"}'
out="$(printf "$alias" "" | "$CTL" save)"; out="$("$CTL" mount byname)"
check "a name from the SSH config mounts, without a user in the connection" '[[ "$(get "r[\"connection\"][\"mounted\"]")" == True ]]'
out="$("$CTL" check byname)"; check "and can be checked, so it can reconnect" '[[ "$(get "r[\"steps\"][-1][\"text\"]")" == "SSH answers (port $port)" ]]'
"$CTL" unmount byname >/dev/null; "$CTL" delete byname >/dev/null

# HostKeyAlias: known_hosts has it under another name.
printf '  HostKeyAlias othername\n' >> ~/.ssh/config
ask() { printf '{"name":"%s","protocol":"sftp","host":"%s","backend":"gio","path":"/BB00"%s}' "$1" "$1" "$2" | timeout 60 "$CTL" "$3"; }
out="$(ask thatnas "$pw" test)"; get 'json.dumps(r["host_key"])' | "$CTL" trust >/dev/null
out="$(ask thatnas "$pw" test)"; check "trusting a server with a HostKeyAlias works" '[[ "$out" == *Connected* ]]'
rm ~/.ssh/config

cp ~/.ssh/id_ed25519.pub "$T/home/.ssh/authorized_keys"
# A second server, only reached through the first.
two="$T/two" port2=$((port + 1)); mkdir -p "$two/files/BB00/inside" "$two/home/.ssh"; cp "$T/home/.ssh/authorized_keys" "$two/home/.ssh/"
"$PYTHON" -I "$here/tests/sftp-server.py" "$two" "$port2" >"$two/log" 2>&1 & srv2=$!
printf 'Host gate\n  HostName 127.0.0.1\n  Port %s\n  User jo\nHost inner\n  HostName 127.0.0.1\n  Port %s\n  User jo\n  ProxyJump gate\n' "$port" "$port2" > ~/.ssh/config
for _ in $(seq 50); do (exec 3<>"/dev/tcp/127.0.0.1/$port2") 2>/dev/null && break; sleep .1; done
out="$(ask inner "" test)"; check "a new server behind a jump host shows its own key" '[[ "$(get "r[\"host_key\"][\"fingerprint\"]")" == "$(ssh-keygen -lf "$two/hostkey" | cut -d" " -f2)" ]]'
out="$(get 'json.dumps(r["host_key"])' | "$CTL" trust)"; check "and can be trusted" '[[ "$out" == *"\"ok\":true"* ]]'
ask inner "" save >/dev/null; out="$("$CTL" mount inner)"; check "and mounts" '[[ "$(get "r[\"connection\"][\"mounted\"]")" == True ]]'
out="$("$CTL" check inner)"; check "and can be checked" '[[ "$(get "r[\"steps\"][0][\"status\"]")" == ok ]]'
kill $srv2; wait $srv2 2>/dev/null; sleep 1.5; lines="$(grep -c ERROR "$T/log/mounts.log")"
out="$("$CTL" reconnect inner)"; check "when it is off, it waits without logging errors" '[[ "$(get "r[\"waiting\"]")" == *"through the jump host"* && "$(grep -c ERROR "$T/log/mounts.log")" == "$lines" ]]'
rm ~/.ssh/config

elif [[ "$PART" == drop ]]; then
ssh-keyscan -p "$port" 127.0.0.1 2>/dev/null > ~/.ssh/known_hosts
form "" "$pw,\"folders\":[\"/BB00\",\"/BB01\"]" | "$CTL" add >/dev/null
"$CTL" mount bb00 >/dev/null; "$CTL" mount bb01 >/dev/null; kill $srv; wait $srv 2>/dev/null; sleep 1.5
"$CTL" unmount bb00 >/dev/null; check "stopping one that dropped stops the others on that mount" '[[ "$(state bb01)" == "(False, False)" ]]'; server
"$CTL" mount bb00 >/dev/null; "$CTL" mount bb01 >/dev/null; "$CTL" delete bb01 >/dev/null
check "deleting one leaves the mount to the other" '[[ "$(state bb00)" == "(True, False)" && "$out" != *bb01* ]]'
kill $srv; wait $srv 2>/dev/null; sleep 1.5; printf 'changed' > "$T/keys/bb00"; server
out="$("$CTL" reconnect bb00)"; check "a refused login ends the attempts" '[[ "$out" == *authentication* && "$(state bb00)" == "(False, False)" ]]'
printf 's3cret pw' > "$T/keys/bb00"

else
out="$(form "" "$pw,\"path\":\"\"" | timeout 40 "$CTL" browse)"
check "a new server is not trusted silently" '[[ "$(get "r[\"ok\"]")" == False && "$(get "r[\"host_key\"][\"fingerprint\"]")" == SHA256:* ]]'
print="$(get 'r["host_key"]["fingerprint"]')"
out="$(printf '{"host":"127.0.0.1","port":%s,"fingerprint":"SHA256:wrong"}' "$port" | "$CTL" trust)"
check "another fingerprint is refused" '[[ "$out" == *"different key"* && ! -s ~/.ssh/known_hosts ]]'
out="$(printf '{"host":"127.0.0.1","port":%s,"fingerprint":"%s"}' "$port" "$print" | "$CTL" trust)"
check "the confirmed fingerprint is trusted" '[[ "$out" == *"\"ok\":true"* ]] && ssh-keygen -F "[127.0.0.1]:$port" >/dev/null'

out="$(form "" ',"password":"nope","path":"/"' | "$CTL" browse)"
check "a wrong password is named, not called a network problem" '[[ "$(get "r[\"message\"]")" == authentication* ]]'
out="$(form "" "$pw,\"path\":\"\"" | "$CTL" browse)"
check "browse lists the folders, not the files" '[[ "$(get "[f[\"path\"] for f in r[\"folders\"]]")" == "['"'/BB00', '/BB01', '/etc'"']" ]]'
out="$(form "" "$pw,\"path\":\"/BB00\"" | "$CTL" browse)"
check "browse goes into a folder" '[[ "$(get "[f[\"path\"] for f in r[\"folders\"]]")" == "['"'/BB00/images', '/BB00/Torrents'"']" ]]'
check "browsing leaves nothing mounted" '! gio mount -l | grep -q "127.0.0.1"'
out="$(form "" ',"password":"s3cret pw","path":"/BB00"' | "$CTL" test)"
check "test works" '[[ "$out" == *Connected* ]]'

out="$(form "" "$pw,\"folders\":[\"/BB00\",\"/BB01\"]" | "$CTL" add)"
check "two folders become two connections" '[[ "$(get "[c[\"id\"] for c in r[\"added\"]]")" == "['"'bb00', 'bb01'"']" ]]'
out="$(form "" "$pw,\"folders\":[\"/BB00\"]" | "$CTL" add)"
check "a folder isn't added twice" '[[ "$out" == *"already in your list"* ]]'
out="$(form "" ',"copyPasswordFrom":"bb00","path":"/"' | "$CTL" browse)"
check "browse marks saved folders" '[[ "$(get "r[\"folders\"][0][\"saved_as\"]")" == BB00 ]]'

out="$("$CTL" mount bb00)"; check "mount" '[[ "$(get "r[\"connection\"][\"mounted\"]")" == True ]]'
out="$("$CTL" mount bb01)"; check "connections that share the mount are named" '[[ "$(get "r[\"connection\"][\"shared_with\"]")" == "['"'BB00'"']" ]]'
kill $srv; wait $srv 2>/dev/null; sleep 1.5
check "a dropped mount is noticed" '[[ "$(state bb00)" == "(False, True)" ]]'
out="$("$CTL" reconnect bb00)"
check "while the server is down it waits, and says why" '[[ "$(get "r[\"waiting\"]")" == *"isn'"'"'t running there"* ]]'
before="$(grep -c ERROR "$T/log/mounts.log")"; "$CTL" reconnect bb00 >/dev/null
check "waiting doesn't fill the log" '[[ "$(grep -c ERROR "$T/log/mounts.log")" == "$before" ]]'
out="$("$CTL" mount bb00)"; check "a failed Mount doesn't end the waiting" '[[ "$out" == *error* && "$(state bb00)" == "(False, True)" ]]'
out="$("$CTL" check bb00)"; check "check shows the failing step" '[[ "$(get "r[\"steps\"][-1][\"status\"]")" == bad ]]'
server
out="$("$CTL" check bb00)"; check "check notices the server is back" '[[ "$out" == *"answers now"* ]]'
out="$("$CTL" reconnect bb00)"; check "it reconnects when the server is back" '[[ "$(state bb00)" == "(True, False)" ]]'
"$CTL" unmount bb00 >/dev/null
check "unmounting one forgets the others on that mount" '[[ "$(state bb00) $(state bb01)" == "(False, False) (False, False)" ]]'
out="$("$CTL" reconnect bb01)"; check "an unmounted one isn't brought back" '[[ "$out" == *skipped* ]] && ! gio mount -l | grep -q "127.0.0.1"'

out="$(form "" ',"password":"nope"' | "$CTL" setup-key)"
check "key setup with a wrong password fails clearly" '[[ "$(get "r[\"message\"]")" == authentication* ]]'
out="$(form "BB00" ',"id":"bb00","path":"/BB00"' | "$CTL" setup-key)"
check "key setup with the stored password" '[[ "$(get "r[\"updated\"]")" == "['"'BB00', 'BB01'"']" ]]'
check "the stored password is gone" '[[ ! -e "$T/keys/bb00" ]] && "$CTL" list | grep -q "\"has_password\":false"'
out="$("$CTL" mount bb00)"; check "it mounts with the key alone" '[[ "$(get "r[\"connection\"][\"mounted\"]")" == True ]]'
out="$(form "" '' | "$CTL" setup-key)"
check "a second setup changes nothing" '[[ "$out" == *"\"ok\":true"* && "$(wc -l < "$T/home/.ssh/authorized_keys")" == 1 ]]'
check "no password is in the config or log" '! grep -rqs "s3cret" "$T/config" "$T/log" "$T/run/netmounts"'
out="$(timeout 10 "$CTL" ssh bb00 </dev/null 2>&1)"; check "ssh starts in a terminal session" '[[ "$out" == *"Connecting to jo@127.0.0.1"* ]]'
fi

echo; if ((fails)); then echo "$fails check(s) failed"; for f in gvfsd bus server; do echo "-- $f"; tail -n5 "$T/$f.log"; done; exit 1; fi; echo "all SFTP checks passed"
