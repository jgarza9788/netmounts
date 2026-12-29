#!/usr/bin/env bash
# Unmounting a share whose server stopped answering must come back and offer Force unmount.
# Programs that look at such a share can't even be killed, so this mounts a real FUSE folder that
# never answers. Sandboxed: a private user and mount namespace, temp dirs, a fake gio. Takes about 35 s.
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "${1:-}" != inside ]]; then
  unshare -Urm true 2>/dev/null && [[ -w /dev/fuse ]] || { echo "skipped: needs unprivileged user namespaces and /dev/fuse"; exit 0; }
  t="$(mktemp -d)"; trap 'rm -rf "${t:?}"' EXIT
  T="$t" CTL="${MOUNTSCTL_BIN:-$here/bin/mountsctl}" unshare -Urm bash "$here/tests/stuck.sh" inside
  exit
fi

export T HOME="$T/home" PATH="$T/bin:$PATH" MOUNTSCTL_NO_SYSTEMD=1 MOUNTSCTL_GVFS_DIR="$T/gvfs"
export MOUNTSCTL_RUN_DIR="$T/run" MOUNTSCTL_CONFIG_DIR="$T/config" MOUNTSCTL_LOG_DIR="$T/log"
export SHARE="$T/gvfs/sftp:host=127.0.0.1,port=1,user=jo"   # nothing listens on port 1
mkdir -p "$T/bin" "$HOME" "$SHARE"
cat > "$T/bin/gio" <<'E'
#!/usr/bin/env bash
[[ -n "${GIO_HANGS:-}" ]] && exec stat "$SHARE/x"
echo "gio: File system is busy" >&2; exit 1
E
chmod +x "$T/bin/gio"
python3 -I - "$SHARE" <<'P' &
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
fuse=$!; trap 'kill $fuse 2>/dev/null' EXIT   # ends the mount, which frees whatever is stuck on it
for _ in $(seq 50); do grep -q "^stuck " /proc/self/mounts && break; sleep .1; done
grep -q "^stuck " /proc/self/mounts || { echo "FAIL  couldn't mount the test folder"; exit 1; }

fails=0
check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; echo "      ${out:0:420}"; fails=$((fails+1)); fi; }
printf '{"name":"nas","protocol":"sftp","host":"127.0.0.1","port":1,"user":"jo","path":"/","backend":"gio"}' | "$CTL" save >/dev/null

GIO_HANGS=1 timeout -k 1 50 "$CTL" unmount nas > "$T/hang" 2>&1 & hang=$!
out="$(timeout -k 1 20 "$CTL" unmount nas 2>&1)"
check "a busy share that doesn't answer: unmount returns" '[[ "$out" == *\"error\"* ]]'
check "it says the server is the problem and offers Force" '[[ "$out" == *" is in use, but its server stopped answering"*"Force unmount"* ]]'
wait $hang; out="$(cat "$T/hang")"
check "gio itself gets stuck and can't be killed: unmount still returns" '[[ "$out" == *" is in use"*"Force unmount"* ]]'
check "the log says the same" 'grep -q "Problem: could not unmount: it is in use, but its server stopped answering" "$T/log/mounts.log"'
echo; if ((fails)); then echo "$fails check(s) failed"; exit 1; fi; echo "all stuck-share checks passed"
