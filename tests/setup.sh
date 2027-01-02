#!/usr/bin/env bash
# Tests setup.sh against fake dnf, systemctl, busctl, rpm and pollen-msg. Changes nothing real.
set -uo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd -P)"
t="$(mktemp -d)"; trap 'rm -rf "${t:?}"' EXIT
mkdir -p "$t/fake" "$t/pollen-plugins" "$t/elsewhere"
for d in pollen-plugins elsewhere; do
  mkdir -p "$t/$d/netmounts/bin"; cp "$repo/setup.sh" "$t/$d/netmounts/"
  printf '#!/bin/sh\nexit 0\n' > "$t/$d/netmounts/bin/mountsctl"; chmod +x "$t/$d/netmounts/bin/mountsctl"
done
fake() { { echo '#!/usr/bin/env bash'; echo "S='$t/state'; L='$t/calls'"; cat; } > "$t/fake/$1"; chmod +x "$t/fake/$1"; }
fake sudo <<'E'
echo "sudo $*" >> "$L"; "$@"
E
fake dnf <<'E'
[[ -e $S/dnf-fails ]] && exit 1; touch "$S/oo7-installed"
E
fake rpm <<'E'
[[ -e $S/oo7-installed ]]
E
fake systemctl <<'E'
echo "systemctl $*" >> "$L"
case "$*" in *"enable --now oo7"*) echo oo7-daemon > "$S/provider" ;; *" cat oo7"*) [[ -e $S/oo7-installed ]] ;; esac
E
fake busctl <<'E'
case "$*" in
  *list*) [[ -e $S/provider ]] || exit 0
    p=$(cat "$S/provider"); if [[ $p == activatable ]]; then echo "org.freedesktop.secrets - - - (activatable) - - -"; else echo "org.freedesktop.secrets 1 $p me :1.1 - - -"; fi ;;
  *Locked*) echo "b false" ;;
esac
E
fake pollen-msg <<'E'
echo "pollen-msg $*" >> "$L"
[[ -e $S/not-running ]] && exit 1
case "$*" in
  *"source-add"*) echo disabled > "$S/plugin" ;;
  *plugin-enable*) echo enabled > "$S/plugin" ;;
  *plugin-list*) printf '[{"id":"a/b","version":"1.0","enabled":true}'
    [[ -e $S/plugin ]] && printf ',{"id":"jgarza/netmounts","version":"1.0","enabled":%s}' "$([[ $(cat "$S/plugin") == enabled ]] && echo true || echo false)"
    echo ']' ;;
esac
exit 0
E
fails=0
reset() { rm -rf "${t:?}/state" "${t:?}/calls" "${t:?}/data"; mkdir -p "$t/state"; : > "$t/calls"; }
setup() { local d=$1; shift; out="$(PATH="$t/fake:$PATH" XDG_DATA_HOME="$t/data" bash "$t/$d/netmounts/setup.sh" "$@" 2>&1)"; rc=$?; calls="$(cat "$t/calls")"; }
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; echo "$out" | sed 's/^/     | /'; echo "$calls" | sed 's/^/     > /'; fails=1; fi; }
p=pollen-plugins

reset; setup $p
check "checking a fresh system fails and says how to fix it" '[[ $rc == 1 && $out == *--install* && $out == *"no keyring service"* ]]'
check "checking changes nothing" '[[ $calls != *sudo* && $calls != *"enable"* && $calls != *"source-add"* && ! -e $t/data ]]'
reset; setup $p --install --dry-run
check "a dry run shows the steps" '[[ $rc == 0 && $out == *oo7-daemon*pam_oo7*gcr3* && $out == *"plugin-source-add netmounts path"* ]]'
check "a dry run changes nothing" '[[ $calls != *sudo* && $calls != *"enable"* && $calls != *"source-add"* && ! -e $t/data ]]'
reset; setup $p --install --yes
check "a fresh install ends ready" '[[ $rc == 0 && $out == *Ready.* ]]'
check "it installs and starts the keyring" '[[ $calls == *"dnf install -y"*oo7-daemon* && $calls == *"systemctl --user enable --now oo7-daemon.service"* ]]'
check "it adds and enables the plugin" '[[ $calls == *"source-add netmounts path $t/$p"* && $calls == *"plugin-enable jgarza/netmounts"* ]]'
check "it adds the app entry" '[[ -e $t/data/applications/io.github.jgarza9788.netmounts.desktop ]]'
: > "$t/calls"; setup $p --install --yes
check "running it again does nothing to the keyring or plugin" '[[ $rc == 0 && $calls != *"oo7-daemon pam"* && $calls != *"enable --now"* && $calls != *"plugin-enable"* ]]'
for other in gnome-keyring-d kwalletd6 activatable; do
  reset; echo $other > "$t/state/provider"; setup $p --install --yes
  check "an existing keyring is left alone ($other)" '[[ $rc == 0 && $calls != *oo7* ]]'
done
reset; touch "$t/state/dnf-fails"; setup $p --install --yes
check "a failed package install is reported" '[[ $rc == 1 && $out != *Ready.* && $calls != *"enable --now"* ]]'
reset; touch "$t/state/not-running"; setup $p --install --yes
check "Pollen not running is reported" '[[ $rc == 1 && $out == *"not running"* ]]'
reset; setup elsewhere --install --yes
check "a folder Pollen can't load is explained" '[[ $rc == 1 && $out == *"mv "* && $calls != *"source-add"* ]]'
reset; setup $p --nonsense
check "an unknown option is refused" '[[ $rc == 2 ]]'
exit $fails
