#!/usr/bin/env bash
# Shares whose server stopped answering: they are noticed, listing and unmounting never hang on
# them, and Force unmount and Remount get rid of them. Programs that look at such a share can't even
# be killed, so this mounts real FUSE folders that never answer, and cuts a real TCP connection.
# Sandboxed: private user, mount and network namespaces, temp dirs, a fake gio. Takes about 35 s.
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "${1:-}" != inside ]]; then
  unshare -Urmn true 2>/dev/null && [[ -w /dev/fuse ]] || { echo "skipped: needs unprivileged user namespaces and /dev/fuse"; exit 0; }
  t="$(mktemp -d)"; trap 'rm -rf "${t:?}"' EXIT
  T="$t" CTL="${MOUNTSCTL_BIN:-$here/bin/mountsctl}" unshare -Urmn bash "$here/tests/stuck.sh" inside
  exit
fi

export T HOME="$T/home" PATH="$T/bin:$PATH" MOUNTSCTL_NO_SYSTEMD=1 MOUNTSCTL_GVFS_DIR="$T/gvfs"
export MOUNTSCTL_RUN_DIR="$T/run" MOUNTSCTL_CONFIG_DIR="$T/config" MOUNTSCTL_LOG_DIR="$T/log"
export MOUNTSCTL_MOUNT_ROOT="$T/mounts"
ip link set lo up
export SHARE="$T/gvfs/sftp:host=127.0.0.1,port=1,user=jo"   # nothing listens on port 1
mkdir -p "$T/bin" "$HOME" "$SHARE" "$T/mounts/"{dead,dead2,dead3}
cat > "$T/bin/gio" <<'E'
#!/usr/bin/env bash
[[ -n "${GIO_HANGS:-}" ]] && exec stat "$SHARE/x"
NFS="$T/gvfs/nfs:host=127.0.0.1,prefix=%2Fx"
case "$*" in
  *nfs://*) echo "$*" >> "$T/gio-nfs"
    case "$2" in -u) [[ "$3" == -f ]] && exec rmdir "$NFS" ;; *) exec mkdir "$NFS" ;; esac ;;
esac
echo "gio: File system is busy" >&2; exit 1
E
chmod +x "$T/bin/gio"
cat > "$T/fuse.py" <<'P'
import ctypes, os, struct, sys
fd = os.open("/dev/fuse", os.O_RDWR)
opts = f"fd={fd},rootmode=40000,user_id=0,group_id=0".encode()
if ctypes.CDLL(None, use_errno=True).mount(b"stuck", sys.argv[1].encode(), b"fuse", 0, opts):
    sys.exit(os.strerror(ctypes.get_errno()))
while True:
    req = os.read(fd, 1 << 20)
    _, op, unique = struct.unpack_from("<IIQ", req)
    if op == 26:  # INIT is the only request that gets an answer
        os.write(fd, struct.pack("<IiQ", 80, 0, unique) + struct.pack("<IIIIHHI", 7, 31, 0, 0, 0, 0, 4096).ljust(64, b"\0"))
P
trap 'kill $(jobs -p) 2>/dev/null' EXIT   # ends the mounts, which frees whatever is stuck on them
python3 -I "$T/fuse.py" "$SHARE" &
for d in dead dead2 dead3; do python3 -I "$T/fuse.py" "$T/mounts/$d" & done
for _ in $(seq 50); do (( $(grep -c "^stuck " /proc/self/mounts) == 4 )) && break; sleep .1; done
(( $(grep -c "^stuck " /proc/self/mounts) == 4 )) || { echo "FAIL  couldn't mount the test folders"; exit 1; }

fails=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; echo "      ${out:0:420}"; fails=$((fails+1)); fi; }
printf '{"name":"nas","protocol":"sftp","host":"127.0.0.1","port":1,"user":"jo","path":"/","backend":"gio"}' | "$CTL" save >/dev/null

GIO_HANGS=1 timeout -k 1 50 "$CTL" unmount nas > "$T/hang" 2>&1 & hang=$!
out="$(timeout -k 1 20 "$CTL" unmount nas 2>&1)"
check "a busy share that doesn't answer: unmount returns" '[[ "$out" == *\"error\"* ]]'
check "it says the server is the problem and offers Force" '[[ "$out" == *" is in use, but its server stopped answering"*"Force unmount"* ]]'
check "the reply lets the UI offer Force" '[[ "$out" == *"\"can_force\":true"* ]]'

# An sshfs folder that never answers. A process with even one thread frozen there would never exit.
get() { python3 -c 'import json,sys
c={c["id"]: c for c in json.loads(sys.argv[1])["connections"]}; print(eval(sys.argv[2]))' "$out" "$1" 2>&1; }
for d in dead dead2 dead3; do printf '{"name":"%s","protocol":"sftp","host":"127.0.0.1","port":1,"user":"jo","path":"/","backend":"sshfs"}' $d | "$CTL" save >/dev/null; done
out="$(timeout -k 1 5 "$CTL" list)"; rc=$?   # the app waits 6 s
check "listing ends in time although three folders are frozen" '[[ $rc == 0 && "$(get "c[\"dead\"][\"stale\"], c[\"dead\"][\"lost\"]")" == "(True, False)" ]]'
for _ in 1 2; do timeout -k 1 6 "$CTL" list >/dev/null; done
check "checking again doesn't pile up frozen processes" '(( $(pgrep -cf "^stat .*$T/mounts/dead$") == 1 ))'
out="$(printf '{"id":"dead","name":"dead","protocol":"sftp","host":"127.0.0.1","port":1,"user":"jo","path":"/","backend":"sshfs"}' | timeout -k 1 10 "$CTL" test)"; rc=$?
check "testing it ends too" '(( rc < 100 ))'

# gio: a real connection to a server in another network namespace, held by a stand-in for gvfsd's ssh.
unshare -n sleep 60 & other=$!
for _ in $(seq 50); do [[ "$(readlink /proc/$other/ns/net)" != "$(readlink /proc/self/ns/net)" ]] && break; sleep .1; done
ip link add veth0 type veth peer name veth1 netns $other
ip addr add 10.99.0.1/24 dev veth0; ip link set veth0 up
nsenter -t $other -n sh -c 'ip addr add 10.99.0.2/24 dev veth1; ip link set veth1 up'
nsenter -t $other -n python3 -Ic 'import socket
s=socket.create_server(("10.99.0.2",22)); c=s.accept()[0]
while c.recv(99): c.send(b"ok")' &
sleep .5
python3 -Ic 'import socket,time
c=socket.create_connection(("10.99.0.2",22))
while True: c.send(b"hi"); c.settimeout(None); c.recv(99); time.sleep(.2)' -oControlPath=/run/gvfsd-sftp/%C -l jo -s 10.99.0.2 sftp &
mkdir "$T/gvfs/sftp:host=10.99.0.2,user=jo"
printf '{"name":"live","protocol":"sftp","host":"10.99.0.2","user":"jo","path":"/","backend":"gio"}' | "$CTL" save >/dev/null
sleep 1; out="$("$CTL" list)"
check "a gio share in use counts as answering" '[[ "$(get "c[\"live\"][\"mounted\"], c[\"live\"][\"stale\"]")" == "(True, False)" ]]'
ip link set veth0 arp off; nsenter -t $other -n ip addr del 10.99.0.2/24 dev veth1   # packets now go nowhere
for _ in $(seq 20); do sleep 1; out="$("$CTL" list)"; [[ "$(get "c[\"live\"][\"stale\"]")" == True ]] && break; done
check "once the server stops answering it is noticed" '[[ "$(get "c[\"live\"][\"mounted\"], c[\"live\"][\"stale\"]")" == "(True, True)" ]]'
out="$(timeout 20 "$CTL" remount live)"
check "Remount waits for the server, and offers Force" '[[ "$out" == *"can'"'"'t remount yet"* && "$out" == *"\"can_force\":true"* && -d "$T/gvfs/sftp:host=10.99.0.2,user=jo" ]]'

wait $hang; out="$(cat "$T/hang")"
check "gio itself gets stuck and can't be killed: unmount still returns" '[[ "$out" == *" is in use"*"Force unmount"* ]]'
# Remount, once the server is back: the old mount has to go first.
mkdir -p "$T/gvfs/nfs:host=127.0.0.1,prefix=%2Fx/sub"; rmdir "$T/gvfs/nfs:host=127.0.0.1,prefix=%2Fx/sub"
python3 -Ic 'import socket; s=socket.create_server(("127.0.0.1",2049))
while True: s.accept()' & sleep .5
printf '{"name":"exp","protocol":"nfs","host":"127.0.0.1","path":"/x","backend":"gio"}' | "$CTL" save >/dev/null
(cd "$T/gvfs/nfs:host=127.0.0.1,prefix=%2Fx" && exec sleep 20) & user=$!; sleep .2
out="$("$CTL" remount exp)"
check "Remount asks first when programs use the folder" '[[ "$out" == *"in use by sleep"* && "$out" == *"\"can_force\":true"* ]] && ! grep -q -- "-f" "$T/gio-nfs"'
kill $user; wait $user 2>/dev/null; out="$("$CTL" remount exp)"
check "Remount replaces the mount" '[[ "$out" == *"\"mounted\":true"* && "$(cut -d" " -f1-3 "$T/gio-nfs" | tail -n3 | tr "\n" ";")" == "mount -u nfs://127.0.0.1/x;mount -u -f;mount nfs://127.0.0.1/x;" ]]'

check "the log says the same" 'grep -q "Problem: could not unmount: it is in use, but its server stopped answering" "$T/log/mounts.log"'
echo; if ((fails)); then echo "$fails check(s) failed"; exit 1; fi; echo "all stuck-share checks passed"
