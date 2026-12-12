#!/usr/bin/env bash
# Contract tests for `make release-local NOTARIZE=true`, the local lane that
# notarizes without publishing.
#
# A notarized DMG used to exist only in the publishing lane (`make release`,
# `make notarize`), which also creates a GitHub release marked latest. This
# test pins the separation: NOTARIZE selects `build-release.sh --no-publish`,
# the default stays a signed .app only, a bad value fails before the gates, and
# the internal release shelf follows the publishing condition.
#
# It also pins that a DMG reused for publishing is verified by the app inside
# the image, not by dist/Pensieve.app alone.
#
# Self-contained: `make -n`, `--help`, and the reused-DMG block run against a
# hdiutil shim and a stub verifier — no build, no codesign, no real mount, no
# keychain, no network. Belongs in `make gates` (see the test-scripts target).
#
# Usage: ./scripts/test-release-local-notarize.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
RELEASE_SCRIPT="$SCRIPT_DIR/build-release.sh"

C_GREEN='\033[32m'
C_RED='\033[31m'
C_RESET='\033[0m'
FAILURES=0

pass() { printf "%b  ok%b  %s\n" "$C_GREEN" "$C_RESET" "$1"; }
fail() {
    printf "%bFAIL%b  %s\n      %s\n" "$C_RED" "$C_RESET" "$1" "$2"
    FAILURES=$((FAILURES + 1))
}

# The release-local recipe line(s) that `make -n` prints for a NOTARIZE value.
# The gates run this test from inside `make release-local NOTARIZE=true`, and
# make hands its command-line variables to every child through MAKEFLAGS. Clear
# them, and any NOTARIZE in the environment, so each case sees only its own
# arguments.
dry_run() {
    env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u NOTARIZE \
        make --no-print-directory -n -C "$REPO_ROOT" release-local "$@" 2>&1
}

DEFAULT_OUT="$(dry_run)"
if grep -q 'build-release.sh --no-notarize --no-dmg' <<<"$DEFAULT_OUT" \
    && ! grep -q 'build-release.sh --no-publish' <<<"$DEFAULT_OUT"; then
    pass "release-local without NOTARIZE stays a signed .app only"
else
    fail "release-local without NOTARIZE stays a signed .app only" \
        "make -n printed no '--no-notarize --no-dmg' call, or a '--no-publish' one"
fi

FALSE_OUT="$(dry_run NOTARIZE=false)"
if grep -q 'build-release.sh --no-notarize --no-dmg' <<<"$FALSE_OUT"; then
    pass "NOTARIZE=false is the default lane"
else
    fail "NOTARIZE=false is the default lane" \
        "make -n printed no '--no-notarize --no-dmg' call"
fi

TRUE_OUT="$(dry_run NOTARIZE=true)"
if grep -q 'build-release.sh --no-publish$' <<<"$TRUE_OUT" \
    && ! grep -q 'build-release.sh --no-notarize' <<<"$TRUE_OUT"; then
    pass "NOTARIZE=true runs the notarized lane with --no-publish"
else
    fail "NOTARIZE=true runs the notarized lane with --no-publish" \
        "make -n printed no bare '--no-publish' call, or still a '--no-notarize' one"
fi

if BAD_OUT="$(dry_run NOTARIZE=yes)"; then
    fail "an unknown NOTARIZE value is refused" "make -n release-local NOTARIZE=yes exited 0"
elif grep -q 'NOTARIZE must be true or false, got: yes' <<<"$BAD_OUT" \
    && ! grep -q 'swift test' <<<"$BAD_OUT"; then
    pass "an unknown NOTARIZE value is refused before the gates"
else
    fail "an unknown NOTARIZE value is refused before the gates" \
        "missing the NOTARIZE error, or the gates' recipes were reached: $BAD_OUT"
fi

if HELP_OUT="$("$RELEASE_SCRIPT" --no-publish --help 2>&1)" \
    && grep -q -- '--no-publish' <<<"$HELP_OUT" \
    && grep -q -- '--publish' <<<"$HELP_OUT" \
    && grep -q -- '--publish-only' <<<"$HELP_OUT"; then
    pass "build-release.sh accepts --publish, --publish-only, and --no-publish and documents them"
else
    fail "build-release.sh accepts --publish, --publish-only, and --no-publish and documents them" \
        "'--help' failed or the help text does not name --publish / --publish-only / --no-publish"
fi

if grep -q '^DO_PUBLISH=0$' "$RELEASE_SCRIPT"; then
    pass "build-release.sh defaults to DO_PUBLISH=0 (make release is local-only)"
else
    fail "build-release.sh defaults to DO_PUBLISH=0 (make release is local-only)" \
        "DO_PUBLISH=0 default missing from build-release.sh"
fi

PUBLISH_DRY="$(env -u MAKEFLAGS -u MFLAGS -u MAKELEVEL -u NOTARIZE \
    make --no-print-directory -n -C "$REPO_ROOT" publish 2>&1)"
if grep -q 'build-release.sh --publish' <<<"$PUBLISH_DRY"; then
    pass "make publish invokes build-release.sh --publish / --publish-only"
else
    fail "make publish invokes build-release.sh --publish / --publish-only" \
        "make -n publish did not reference build-release.sh --publish: $PUBLISH_DRY"
fi

if "$RELEASE_SCRIPT" --no-publsh >/dev/null 2>&1; then
    fail "a misspelled flag is still refused" "'--no-publsh' was accepted"
else
    pass "a misspelled flag is still refused"
fi

# The internal shelf copy must sit behind the same guard as the page stamp and
# the GitHub publish, so a --no-publish run cannot land on the team shelf.
UNGUARDED_SHELF="$(awk '
    /^if \(\( PUBLISHES_DMG \)\); then$/ { guard = 1; next }
    /^fi$/ { guard = 0; next }
    /INTERNAL_DIR=/ { if (!guard) printf "%d: %s\n", NR, $0 }
' "$RELEASE_SCRIPT")"
SHELF_LINES="$(grep -c 'INTERNAL_DIR=' "$RELEASE_SCRIPT" || true)"
if [[ "$SHELF_LINES" != "0" && -z "$UNGUARDED_SHELF" ]]; then
    pass "the internal release shelf sits behind the publishing guard"
else
    fail "the internal release shelf sits behind the publishing guard" \
        "INTERNAL_DIR assignments: $SHELF_LINES; unguarded: ${UNGUARDED_SHELF:-none}"
fi

# ─── Reused DMG content verification ──────────────────────────────────────
# --publish-only (and --publish when it selects reuse) used to trust a DMG at
# the versioned path on its signature and staple alone, while provenance was
# checked only on dist/Pensieve.app. The block below must verify the app INSIDE
# the image and always detach. Exercised against a hdiutil shim on PATH: image
# "files" are fixture directories, nothing is mounted, signed or sent anywhere,
# and the provenance verifier is a stub recording which bundle it was given.
REUSE_FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/pensieve-reused-dmg-test.XXXXXX")"
REUSE_FIXTURE="$(cd "$REUSE_FIXTURE" && pwd -P)"
trap 'chmod -R u+w "$REUSE_FIXTURE" 2>/dev/null; rm -rf "$REUSE_FIXTURE"' EXIT
sed -n '/^# BEGIN reused DMG content verification$/,/^# END reused DMG content verification$/p' \
    "$RELEASE_SCRIPT" > "$REUSE_FIXTURE/reuse.sh"
mkdir -p "$REUSE_FIXTURE/bin" "$REUSE_FIXTURE/tmp"
cat > "$REUSE_FIXTURE/bin/hdiutil" <<'SHIM'
#!/bin/bash
# Fake hdiutil: an "image" is a directory whose contents attach copies in.
printf '%s\n' "$1" >> "$FAKE_HDIUTIL_LOG"
case "$1" in
    isencrypted)
        printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>encrypted</key><%s/></dict></plist>\n' \
            "${FAKE_ENCRYPTED:-false}"
        ;;
    attach)
        shift
        mountpoint="" image=""
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -mountpoint) mountpoint="$2"; shift ;;
                -*) ;;
                *) image="$1" ;;
            esac
            shift
        done
        [ -n "$mountpoint" ] && [ -d "$image" ] || exit 1
        cp -R "$image"/. "$mountpoint"/
        ;;
    detach)
        [ -z "${FAKE_DETACH_FAIL:-}" ] || exit 1
        find "$2" -mindepth 1 -maxdepth 1 -exec rm -rf {} +
        ;;
    *) exit 2 ;;
esac
SHIM
chmod +x "$REUSE_FIXTURE/bin/hdiutil"

make_image() {  # make_image NAME VERDICT [symlink]
    local image="$REUSE_FIXTURE/$1"
    mkdir -p "$image"
    if [[ "${3:-}" == symlink ]]; then
        mkdir -p "$REUSE_FIXTURE/dist/Pensieve.app/Contents"
        printf 'ok\n' > "$REUSE_FIXTURE/dist/Pensieve.app/Contents/VERDICT"
        ln -s "$REUSE_FIXTURE/dist/Pensieve.app" "$image/Pensieve.app"
    else
        mkdir -p "$image/Pensieve.app/Contents"
        printf '%s\n' "$2" > "$image/Pensieve.app/Contents/VERDICT"
    fi
    ln -s /Applications "$image/Applications"
    printf '%s\n' "$image"
}

# run_reuse IMAGE — runs the extracted block; sets REUSE_STATUS, REUSE_VERIFIED
# (bundle paths given to the verifier) and REUSE_CALLS (hdiutil verbs).
run_reuse() {
    : > "$REUSE_FIXTURE/hdiutil.log"
    : > "$REUSE_FIXTURE/verified.log"
    REUSE_STATUS=0
    (
        # shellcheck disable=SC2329,SC2317 # called by the sourced block
        warn() { :; }
        # shellcheck disable=SC2329,SC2317
        verify_release_bundle_provenance() {
            printf '%s\n' "$2" >> "$REUSE_FIXTURE/verified.log"
            [[ "$(cat "$2/Contents/VERDICT" 2>/dev/null)" == ok ]]
        }
        # shellcheck disable=SC2034 # read by the sourced block
        APP_NAME="Pensieve"
        export PATH="$REUSE_FIXTURE/bin:$PATH"
        export TMPDIR="$REUSE_FIXTURE/tmp"
        export FAKE_HDIUTIL_LOG="$REUSE_FIXTURE/hdiutil.log"
        export FAKE_ENCRYPTED="${FAKE_ENCRYPTED:-false}"
        export FAKE_DETACH_FAIL="${FAKE_DETACH_FAIL:-}"
        # shellcheck disable=SC1091
        source "$REUSE_FIXTURE/reuse.sh"
        verify_reused_dmg_contents "$1" "test phase"
    ) || REUSE_STATUS=$?
    REUSE_VERIFIED="$(cat "$REUSE_FIXTURE/verified.log")"
    REUSE_CALLS="$(tr '\n' ' ' < "$REUSE_FIXTURE/hdiutil.log")"
    REUSE_LEFTOVER="$(ls -A "$REUSE_FIXTURE/tmp")"
}

if [[ ! -s "$REUSE_FIXTURE/reuse.sh" ]]; then
    fail "build-release.sh carries the reused-DMG content verification block" \
        "no '# BEGIN/END reused DMG content verification' block found"
else
    run_reuse "$(make_image good ok)"
    if (( REUSE_STATUS == 0 )) && [[ "$REUSE_VERIFIED" == "$REUSE_FIXTURE/tmp/pensieve-reused-dmg."*"/Pensieve.app" \
        && "$REUSE_CALLS" == "isencrypted attach detach " && -z "$REUSE_LEFTOVER" ]]; then
        pass "a reused DMG is verified by the app inside the image, then detached"
    else
        fail "a reused DMG is verified by the app inside the image, then detached" \
            "status=$REUSE_STATUS verified='$REUSE_VERIFIED' calls='$REUSE_CALLS' leftover='$REUSE_LEFTOVER'"
    fi

    run_reuse "$(make_image stale stale)"
    if (( REUSE_STATUS != 0 )) && [[ -n "$REUSE_VERIFIED" \
        && "$REUSE_CALLS" == "isencrypted attach detach " && -z "$REUSE_LEFTOVER" ]]; then
        pass "a DMG whose app fails provenance is refused and still detached"
    else
        fail "a DMG whose app fails provenance is refused and still detached" \
            "status=$REUSE_STATUS verified='$REUSE_VERIFIED' calls='$REUSE_CALLS' leftover='$REUSE_LEFTOVER'"
    fi

    run_reuse "$(make_image linked ok symlink)"
    if (( REUSE_STATUS != 0 )) && [[ -z "$REUSE_VERIFIED" \
        && "$REUSE_CALLS" == "isencrypted attach detach " && -z "$REUSE_LEFTOVER" ]]; then
        pass "a DMG whose Pensieve.app is a symlink out of the image is refused"
    else
        fail "a DMG whose Pensieve.app is a symlink out of the image is refused" \
            "status=$REUSE_STATUS verified='$REUSE_VERIFIED' calls='$REUSE_CALLS' leftover='$REUSE_LEFTOVER'"
    fi

    FAKE_ENCRYPTED=true run_reuse "$(make_image encrypted ok)"
    if (( REUSE_STATUS != 0 )) && [[ -z "$REUSE_VERIFIED" \
        && "$REUSE_CALLS" == "isencrypted " && -z "$REUSE_LEFTOVER" ]]; then
        pass "an encrypted DMG is refused before attach (no passphrase prompt)"
    else
        fail "an encrypted DMG is refused before attach (no passphrase prompt)" \
            "status=$REUSE_STATUS verified='$REUSE_VERIFIED' calls='$REUSE_CALLS' leftover='$REUSE_LEFTOVER'"
    fi

    FAKE_DETACH_FAIL=1 run_reuse "$(make_image stuck ok)"
    if (( REUSE_STATUS != 0 )) && [[ -n "$REUSE_VERIFIED" && -n "$REUSE_LEFTOVER" ]]; then
        pass "a DMG that will not detach fails the run even when its app verifies"
    else
        fail "a DMG that will not detach fails the run even when its app verifies" \
            "status=$REUSE_STATUS verified='$REUSE_VERIFIED' leftover='$REUSE_LEFTOVER'"
    fi
fi

# The check must sit on the one reuse path (explicit --publish-only and the
# automatic reuse both set PUBLISH_ONLY), before the stable alias, the page
# stamp and the GitHub upload.
if python3 - "$RELEASE_SCRIPT" <<'PY'
from pathlib import Path
import sys
text = Path(sys.argv[1]).read_text()
auto = text.index("\n    PUBLISH_ONLY=1\n")
branch = text.index("\nif (( PUBLISH_ONLY )); then\n    [[ -f \"$DMG_PATH\" ]]")
call = text.index('    verify_reused_dmg_contents "$DMG_PATH"')
reuse_ok = text.index('ok "Publish-only: reusing existing')
alias = text.index('cp -f "$DMG_PATH" "$DMG_STABLE_PATH"')
stamp = text.index('landing_page_stamp_checksum "$LANDING_PAGE"')
upload = text.index("    publish_notarized_github_release \\\n")
assert auto < branch < call < reuse_ok < alias < stamp < upload, (auto, branch, call, reuse_ok, alias, stamp, upload)
PY
then
    pass "reused-DMG verification runs on the reuse path before alias, stamp and upload"
else
    fail "reused-DMG verification runs on the reuse path before alias, stamp and upload" \
        "verify_reused_dmg_contents is missing or ordered after a publishing step"
fi

if (( FAILURES )); then
    printf "%b%d release-local NOTARIZE contract check(s) failed%b\n" "$C_RED" "$FAILURES" "$C_RESET"
    exit 1
fi
printf "%brelease-local NOTARIZE contract: all checks passed%b\n" "$C_GREEN" "$C_RESET"
