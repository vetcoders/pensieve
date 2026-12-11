#!/usr/bin/env bash
# Contract test for verify_macho_sdk_header in scripts/build-release.sh.
# Ensures LC_BUILD_VERSION minos 15.0 + sdk >= 26 is enforced on macOS 26+ SDK hosts,
# preventing Swift Build #1887 (sdk 15.0 pre-Tahoe compatibility fallback).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_SCRIPT="$SCRIPT_DIR/build-release.sh"
FIXTURE="$(mktemp -d "${TMPDIR:-/tmp}/pensieve-macho-sdk.XXXXXX")"
trap 'rm -rf "$FIXTURE"' EXIT

sed -n '/^verify_macho_sdk_header() {$/,/^}$/p' "$RELEASE_SCRIPT" > "$FIXTURE/fn.sh"
[[ -s "$FIXTURE/fn.sh" ]] || {
    printf 'FAIL: verify_macho_sdk_header not found in %s\n' "$RELEASE_SCRIPT" >&2
    exit 1
}

touch "$FIXTURE/Pensieve"

run_case() {
    local host_sdk="$1" vtool_body="$2"
    (
        set -euo pipefail
        ok() { :; }
        die() { printf '%s\n' "$*" >&2; exit 1; }
        xcrun() {
            if [[ "$*" == "--sdk macosx --show-sdk-version" ]]; then
                printf '%s\n' "$host_sdk"
                return 0
            fi
            if [[ "$1" == "vtool" && "$2" == "-show-build" ]]; then
                printf '%s\n' "$vtool_body"
                return 0
            fi
            return 1
        }
        # shellcheck disable=SC1090
        source "$FIXTURE/fn.sh"
        verify_macho_sdk_header "$FIXTURE/Pensieve"
    )
}

GOOD_TAHOE_HEADER='Load command 11
      cmd LC_BUILD_VERSION
  cmdsize 32
 platform MACOS
    minos 15.0
      sdk 27.2
   ntools 1'

BAD_BUG1887_HEADER='Load command 11
      cmd LC_BUILD_VERSION
  cmdsize 32
 platform MACOS
    minos 15.0
      sdk 15.0
   ntools 1'

BAD_MINOS_BUMP_HEADER='Load command 11
      cmd LC_BUILD_VERSION
  cmdsize 32
 platform MACOS
    minos 26.0
      sdk 27.2
   ntools 1'

EMPTY_HEADER='Load command 1
      cmd LC_SEGMENT_64'

run_case "27.2" "$GOOD_TAHOE_HEADER"
run_case "15.4" "$BAD_BUG1887_HEADER"

if run_case "27.2" "$BAD_BUG1887_HEADER" 2>/dev/null; then
    printf 'FAIL: sdk 15.0 on host SDK 27.2 must be rejected\n' >&2
    exit 1
fi

if run_case "27.2" "$BAD_MINOS_BUMP_HEADER" 2>/dev/null; then
    printf 'FAIL: minos 26.0 must be rejected (deployment target must stay 15.0)\n' >&2
    exit 1
fi

if run_case "27.2" "$EMPTY_HEADER" 2>/dev/null; then
    printf 'FAIL: missing LC_BUILD_VERSION must be rejected\n' >&2
    exit 1
fi

printf 'PASS: Mach-O LC_BUILD_VERSION minos=15.0 and sdk>=26 gate verified\n'
