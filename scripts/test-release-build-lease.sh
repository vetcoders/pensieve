#!/usr/bin/env bash
# The release must hold the source SwiftPM cache for its whole run.
#
# The final provenance check re-fingerprints the source checkout's resolved
# dependency checkouts (Pensieve/.build/checkouts), but the compiler works in a
# temporary snapshot, so nothing else keeps a file open in the source cache. The
# machine's free-space sweeper (`cleanup --ensure-free`) keeps a build output only
# while some process holds a file inside it (global `lsof`) and retired it
# mid-release on 2026-11-20: "SwiftPM checkouts are missing" at the last step.
#
# This executes the release's lease block in a fixture and asks lsof — the same
# oracle the sweeper uses — whether this shell now holds a file inside .build.
# No Swift compiler, signing, network, or production artifacts are touched.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/pensieve-build-lease.XXXXXX")"
fixture="$(cd "$fixture" && pwd -P)"
trap 'rm -rf "$fixture"' EXIT

sed -n '/^    # BEGIN source build lease$/,/^    # END source build lease$/p' \
    "$SCRIPT_DIR/build-release.sh" > "$fixture/lease.sh"
[[ -s "$fixture/lease.sh" ]] || { printf 'FAIL: no source build lease block in build-release.sh\n' >&2; exit 1; }

die() { printf '%s\n' "$*" >&2; exit 1; }
# lsof -Fn prints one "n<path>" line per open file; true when one lies inside $1.
lists_file_inside() {
    /usr/bin/awk -v p="$1/" 'substr($0, 2, length(p)) == p { found = 1 } END { exit !found }'
}

# A cleaned source package: no .build at all yet (the --clean path).
PKG_DIR="$fixture/Pensieve"
mkdir -p "$PKG_DIR/MLXService"
(
    # shellcheck disable=SC1091
    source "$fixture/lease.sh"
    # `$$` names the parent shell inside a subshell and bash 3.2 has no BASHPID:
    # the subshell's own pid is the parent pid of a command it execs.
    self="$(/bin/sh -c 'echo "$PPID"')"
    /usr/sbin/lsof -n -w -Fn -p "$self" | lists_file_inside "$PKG_DIR/.build" \
        || die "FAIL: the lease block holds no open file inside $PKG_DIR/.build"
    /usr/sbin/lsof -n -w -Fn -p "$self" | lists_file_inside "$PKG_DIR/MLXService/.build" \
        || die "FAIL: the lease block holds no open file inside $PKG_DIR/MLXService/.build"
    # swift, codesign and friends inherit the hold. Asked about a live child, not
    # about lsof itself: lsof closes inherited descriptors when it starts.
    /bin/sleep 5 &
    child=$!
    inherited=0
    /usr/sbin/lsof -n -w -Fn -p "$child" | lists_file_inside "$PKG_DIR/.build" || inherited=$?
    /usr/sbin/lsof -n -w -Fn -p "$child" | lists_file_inside "$PKG_DIR/MLXService/.build" || inherited=$?
    kill "$child" 2>/dev/null || true
    wait "$child" 2>/dev/null || true
    [[ "$inherited" == 0 ]] || die "FAIL: a child process of the release does not inherit the hold"
)
# The hold ends with the process that took it: nothing outlives the release.
if /usr/sbin/lsof -n -w -Fn -p "$$" | lists_file_inside "$PKG_DIR/.build"; then
    die "FAIL: the hold leaked into the caller after the release subshell ended"
fi
if /usr/sbin/lsof -n -w -Fn -p "$$" | lists_file_inside "$PKG_DIR/MLXService/.build"; then
    die "FAIL: the MLXService hold leaked into the caller after the release subshell ended"
fi

# A symlinked .build (or MLXService/.build) is refused, like every other release cleanup of that path.
rm -rf "$PKG_DIR/.build" "$PKG_DIR/MLXService/.build"
mkdir -p "$fixture/elsewhere"
ln -s "$fixture/elsewhere" "$PKG_DIR/.build"
# shellcheck disable=SC1091
if (source "$fixture/lease.sh") 2>/dev/null; then
    die "FAIL: the lease block accepted a symlinked SwiftPM build root"
fi
rm -f "$PKG_DIR/.build"
ln -s "$fixture/elsewhere" "$PKG_DIR/MLXService/.build"
# shellcheck disable=SC1091
if (source "$fixture/lease.sh") 2>/dev/null; then
    die "FAIL: the lease block accepted a symlinked MLXService SwiftPM build root"
fi

# Ordering: the hold is taken before the source graph is resolved and before the
# snapshot is cut, so no gap exists between the last swift process in the source
# package and the final fingerprint.
python3 - "$SCRIPT_DIR/build-release.sh" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text()
lease = text.index("# BEGIN source build lease")
resolve = text.index('swift package resolve --package-path "$PKG_DIR"')
snapshot_call = text.index("\n    create_release_snapshot\n")
final_fingerprint = text.index("Could not re-fingerprint the source checkout after the snapshot build.")
assert lease < resolve < snapshot_call < final_fingerprint, (lease, resolve, snapshot_call, final_fingerprint)
PY

printf 'PASS: release holds the source SwiftPM cache (lsof-visible, inherited, scoped, no symlink, ordered)\n'
