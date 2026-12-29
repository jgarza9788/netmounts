#!/usr/bin/env bash
# Mounting at login while the keyring is still locked (a lingering user's services start at boot):
# it must wait without logging errors, and connections without a password must not wait.
# Sandboxed: temp config + log dirs, fake tools, no systemd, no real hosts or keyring.
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
ctl="${MOUNTSCTL_BIN:-$here/bin/mountsctl}"
t="$(mktemp -d)"; trap 'rm -rf "${t:?}"' EXIT
mkdir -p "$t/bin" "$t/home" "$t/gvfs"
export T="$t" HOME="$t/home" PATH="$t/bin:$PATH" MOUNTSCTL_NO_SYSTEMD=1 MOUNTSCTL_GVFS_DIR="$t/gvfs"
export MOUNTSCTL_RUN_DIR="$t/run" MOUNTSCTL_CONFIG_DIR="$t/config" MOUNTSCTL_LOG_DIR="$t/log"
fake() { { echo '#!/usr/bin/env bash'; cat; } > "$t/bin/$1"; chmod +x "$t/bin/$1"; }
fake busctl <<'E'
case "$*" in *Locked*) [[ -e $T/unlocked ]] && echo "b false" || echo "b true" ;; esac
E
fake secret-tool <<'E'
case "$1" in store) cat >/dev/null ;; lookup) [[ -e $T/unlocked ]] && echo pw ;; esac
E
fake notify-send <<'E'
echo "$*" >> "$T/notify"
E
fake gio <<'E'
echo "$*" >> "$T/gio"
E

fails=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; fails=$((fails+1)); fi; }
port=$((20000 + RANDOM % 20000))
save() { printf '{"name":"%s","protocol":"smb","port":'$port',"host":"127.0.0.1","user":"%s","path":"%s","backend":"gio","autostart":true%s}' "$1" "$2" "$1" "$3" | "$ctl" save >/dev/null; }
save secret jo ',"password":"pw"'
save gone jo ',"password":"pw"'
save open "" ',"guest":true'

"$ctl" autostart-run > "$t/out" & pid=$!
sleep 2
check "a connection without a password doesn't wait" 'grep -q "/open" "$t/gio"'
check "one with a password waits" '! grep -q "/secret" "$t/gio" && kill -0 $pid'
check "the app says what they are waiting for" '"$ctl" list | grep -q "\"last_error\":\"the keyring is locked, so this is mounted when you unlock it"'
python3 -c 'import socket,time
s=socket.create_server(("127.0.0.1",'$port')); time.sleep(4)' & sleep .5
check "Why? says so too, not that mounting should work" '"$ctl" check secret | grep -q "\"problem\":\"the server answers, but the keyring"'
"$ctl" autostart disable gone >/dev/null
sleep 3
touch "$t/unlocked"
wait $pid
check "it mounts once the keyring is unlocked" 'grep -q "/secret" "$t/gio"'
check "one turned off during the wait is left alone" '! grep -q "/gone" "$t/gio" "$t/out"'
check "both are reported as mounted" 'grep -q "2 mounted at login" "$t/notify"'
check "waiting logs no errors" '! grep -q ERROR "$t/log/mounts.log"'

# Errors about a locked keyring: said once however often it retries, and gone when it is unlocked.
rm "$t/unlocked"; : > "$t/log/mounts.log"; rm -rf "$t/gvfs"; mkdir "$t/gvfs"
error() { "$ctl" list | python3 -c 'import json,sys
print(next(c["last_error"] for c in json.load(sys.stdin)["connections"] if c["id"]=="secret"))'; }
"$ctl" mount secret >/dev/null
check "a locked keyring is reported" '[[ "$(error)" == *"may be locked"* ]]'
touch "$t/unlocked"
check "the report goes away once it is unlocked" '[[ "$(error)" == None ]]'
fake secret-tool <<'E'
exit 1
E
out="$("$ctl" mount secret)"
check "a password that is missing isn't blamed on a locked keyring" '[[ "$out" == *"has no password for this connection"* && "$(error)" == *"has no password"* ]]'
fake busctl <<'E'
exit 1
E
: > "$t/log/mounts.log"; timeout 8 "$ctl" autostart-run >/dev/null
check "retries don't repeat the same error in the log" '(( $(grep -c "ERROR.*secret" "$t/log/mounts.log") == 1 ))'
echo; if ((fails)); then echo "$fails check(s) failed"; cat "$t/out" "$t/gio" "$t/log/mounts.log"; exit 1; fi; echo "all keyring checks passed"
