#!/usr/bin/env bash
# Run one script from the policy's sandbox root inside bubblewrap, so a gated
# run can TEST a script it wrote without being able to do anything with it.
#
#   sandbox-run.sh FILE [ARGS...]
#
# The gate allows this only by its exact path, only with FILE under the
# policy's "root", and only when the policy entry has "mode": "sandboxed".
# This script checks all of that again itself: it must never rely on the gate
# having run, because a call that reaches it some other way gets no sandbox
# otherwise.
#
# Inside the box:
#   * no network (all namespaces unshared, so abstract sockets are gone too)
#   * the whole filesystem read-only
#   * /run and /tmp replaced by empty tmpfs. /run is the important one: the
#     user D-Bus socket lives there, and `systemd-run --user` over that bus
#     would run a command OUTSIDE the box. Docker's socket and the ssh/gpg
#     agents live there too. A read-only bind does not stop connect().
#   * ~/.ssh, ~/.aws, ~/.gnupg, ~/.config/gh, ~/.docker masked, and the Claude
#     credentials file replaced by /dev/null
#   * the policy's "scratch" directory replaced by a throwaway copy, so the
#     script sees its normal paths and every write it makes is discarded
#   * empty environment except HOME, PATH, LANG and SELFRUN=1
#   * 60 s wall clock, 16 KB of output
#
# Fails closed: if bwrap is missing or any check fails, nothing runs.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
POLICY="${BASH_GATE_POLICY:-$HERE/../policy/default.json}"
LIMIT_S=60
# Tests may lower the limit, never raise it.
if [[ "${SANDBOX_LIMIT_S:-}" =~ ^[0-9]+$ ]] && [ "$SANDBOX_LIMIT_S" -lt "$LIMIT_S" ]; then LIMIT_S=$SANDBOX_LIMIT_S; fi
LIMIT_BYTES=16384

die() { echo "sandbox-run: $*" >&2; exit 2; }

[ $# -ge 1 ] || die "usage: sandbox-run.sh FILE [ARGS...]"
command -v bwrap >/dev/null || die "bwrap not installed. Nothing ran."

# root and scratch come from the policy, never from the caller.
read -r ROOT SCRATCH < <(python3 -I - "$POLICY" <<'PY'
import json, os, sys
try:
    spec = json.load(open(sys.argv[1]))["commands"]["sandbox-run.sh"]
    assert spec.get("mode") == "sandboxed"
    root = os.path.realpath(os.path.expanduser(spec["root"]))
    scratch = os.path.realpath(os.path.expanduser(spec["scratch"]))
    assert " " not in root + scratch
    print(root, scratch)
except Exception:
    print("- -")
PY
)
[ "$ROOT" != "-" ] && [ -d "$ROOT" ] && [ -d "$SCRATCH" ] || die "policy has no valid sandboxed entry. Nothing ran."

FILE="$(realpath -e -- "$1" 2>/dev/null)" || die "no such file: $1"
shift
[ -f "$FILE" ] || die "not a regular file: $FILE"
case "$FILE" in "$ROOT"/*) ;; *) die "$FILE is outside the sandbox root $ROOT. Nothing ran." ;; esac

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cp -a -- "$SCRATCH" "$TMP/scratch"

args=(
  --ro-bind / /
  --dev /dev --proc /proc
  --tmpfs /run --tmpfs /tmp
  --bind "$TMP/scratch" "$SCRATCH"
  --unshare-all --die-with-parent --new-session
  --clearenv
  --setenv HOME "$HOME" --setenv PATH /usr/local/bin:/usr/bin:/bin
  --setenv LANG C.UTF-8 --setenv SELFRUN 1
  --chdir "$SCRATCH"
)
for d in .ssh .aws .gnupg .config/gh .docker; do
  [ -d "$HOME/$d" ] && args+=(--tmpfs "$HOME/$d")
done
[ -e "$HOME/.claude/.credentials.json" ] && args+=(--ro-bind /dev/null "$HOME/.claude/.credentials.json")

set +e
timeout --kill-after=5 "$LIMIT_S" bwrap "${args[@]}" -- bash "$FILE" "$@" >"$TMP/out" 2>&1
rc=$?
set -e

head -c "$LIMIT_BYTES" "$TMP/out"
size=$(stat -c %s "$TMP/out")
[ "$size" -gt "$LIMIT_BYTES" ] && echo "[sandbox] output cut at $LIMIT_BYTES of $size bytes"
[ "$rc" -eq 124 ] && echo "[sandbox] killed after ${LIMIT_S}s"
echo "[sandbox] exit $rc. No network, filesystem read-only, writes under $SCRATCH discarded."
exit 0
