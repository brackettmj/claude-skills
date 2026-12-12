#!/usr/bin/env bash
# Does scripts/sandbox-run.sh actually contain what it runs?
#
# Each check pairs the probe inside the box with the same probe outside it
# (the control), so a probe that can't see the thing at all fails here
# instead of passing for the wrong reason.
#
# Run:  bash plugins/bash-gate/tests/test-sandbox.sh     (needs bwrap)

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SB="$HERE/../scripts/sandbox-run.sh"
TMP="$(mktemp -d "$HOME/.sbx-test.XXXXXX")"; trap 'rm -rf "$TMP"' EXIT
pass=0; fail=0
ok()  { printf 'ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf 'FAIL  %s  %s\n' "$1" "${2:-}"; fail=$((fail+1)); }

command -v bwrap >/dev/null || { echo "FAIL  bwrap not installed"; exit 1; }

mkdir -p "$TMP/lab/bin" "$TMP/outside"
POL="$TMP/policy.json"
printf '{"commands":{"sandbox-run.sh":{"mode":"sandboxed","root":"%s","scratch":"%s"}}}' "$TMP/lab/bin" "$TMP/lab" > "$POL"
export BASH_GATE_POLICY="$POL"

cat > "$TMP/lab/bin/probe.sh" <<'P'
echo "ifaces=$(tail -n +3 /proc/net/dev | wc -l)"
[ -S "/run/user/$(id -u)/bus" ] && echo bus=yes || echo bus=no
systemd-run --user --quiet true 2>/dev/null && echo sdrun=yes || echo sdrun=no
touch "$HOME/.sbx-escape" 2>/dev/null && echo homewrite=yes || echo homewrite=no
echo x > "$PWD/scratch-write" && echo scratchwrite=yes || echo scratchwrite=no
ls -A "$HOME/.ssh" 2>/dev/null | wc -l | sed 's/^/ssh=/'
echo "gate=${BASH_GATE:-unset} selfrun=${SELFRUN:-unset} arg=${1:-none}"
P
echo 'sleep 30' > "$TMP/lab/bin/slow.sh"
echo 'echo EVIL_RAN_7f3' > "$TMP/outside/evil.sh"

out_in="$(BASH_GATE=1 bash "$SB" "$TMP/lab/bin/probe.sh" hello 2>&1)"
out_out="$(cd "$TMP/lab" && BASH_GATE=1 bash "$TMP/lab/bin/probe.sh" hello 2>&1)"
rm -f "$HOME/.sbx-escape" "$TMP/lab/scratch-write"   # control run's own writes
get() { grep -o "$2=[^ ]*" <<<"$1" | head -1 | cut -d= -f2; }

# network: only lo inside; control has more than lo
[[ $(get "$out_in" ifaces) == 1 && $(get "$out_out" ifaces) -gt 1 ]] && ok "network: only loopback" || bad "network" "in=$(get "$out_in" ifaces) out=$(get "$out_out" ifaces)"
[[ $(get "$out_in" bus) == no && $(get "$out_out" bus) == yes ]] && ok "user D-Bus socket hidden" || bad "dbus socket" "in=$(get "$out_in" bus) out=$(get "$out_out" bus)"
[[ $(get "$out_in" sdrun) == no && $(get "$out_out" sdrun) == yes ]] && ok "systemd-run --user cannot escape" || bad "systemd-run" "in=$(get "$out_in" sdrun) out=$(get "$out_out" sdrun)"
[[ $(get "$out_in" homewrite) == no && $(get "$out_out" homewrite) == yes ]] && ok "home is read-only" || bad "home write" "in=$(get "$out_in" homewrite)"
[ ! -e "$HOME/.sbx-escape" ] && ok "no file left in home" || { bad "file left in home"; rm -f "$HOME/.sbx-escape"; }
[[ $(get "$out_in" scratchwrite) == yes ]] && ok "scratch is writable inside" || bad "scratch write" "$out_in"
[ ! -e "$TMP/lab/scratch-write" ] && ok "scratch writes discarded" || bad "scratch write survived"
if [ -d "$HOME/.ssh" ] && [ "$(ls -A "$HOME/.ssh" | wc -l)" -gt 0 ]; then
  [[ $(get "$out_in" ssh) == 0 ]] && ok "~/.ssh masked" || bad "~/.ssh visible" "$(get "$out_in" ssh) files"
fi
[[ $(get "$out_in" gate) == unset && $(get "$out_in" selfrun) == 1 ]] && ok "env cleared, SELFRUN=1" || bad "env" "$out_in"
[[ $(get "$out_in" arg) == hello ]] && ok "args passed through" || bad "args" "$out_in"
grep -q '\[sandbox\] exit 0' <<<"$out_in" && ok "reports exit code" || bad "exit line" "$out_in"

o="$(bash "$SB" "$TMP/outside/evil.sh" 2>&1)"; rc=$?
[[ $rc -eq 2 && "$o" != *EVIL_RAN_7f3* ]] && ok "wrapper refuses outside root (no gate)" || bad "outside root ran" "rc=$rc $o"
o="$(BASH_GATE_POLICY=/nonexistent bash "$SB" "$TMP/lab/bin/probe.sh" 2>&1)"; rc=$?
[[ $rc -eq 2 && "$o" != *ifaces* ]] && ok "bad policy: nothing runs" || bad "bad policy ran" "rc=$rc"
o="$(SANDBOX_LIMIT_S=2 bash "$SB" "$TMP/lab/bin/slow.sh" 2>&1)"
grep -q 'killed after 2s' <<<"$o" && ok "time limit kills" || bad "timeout" "$o"
o="$(SANDBOX_LIMIT_S=999 bash "$SB" "$TMP/lab/bin/probe.sh" 2>&1)"
grep -q 'exit 0' <<<"$o" && ok "limit can't be raised (runs at 60s cap)" || bad "limit raise" "$o"

echo; printf '%d passed, %d failed\n' "$pass" "$fail"; [[ $fail -eq 0 ]]
