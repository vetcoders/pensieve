#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "$0")" && pwd -P)"

# Git exports repository-local variables such as GIT_DIR to hooks. Without
# scrubbing them, `git -C "$FIXTURE_ROOT/..." init` still targets the caller's
# real repository and a pre-push test can commit fixture files onto the branch
# it is supposed to validate. Clear every local-repository override before any
# helper or fixture Git command runs; `-C` can then provide the only repository
# context.
while IFS= read -r git_local_environment_name; do
  [[ -n "$git_local_environment_name" ]] \
    && unset "$git_local_environment_name"
done < <(/usr/bin/git rev-parse --local-env-vars 2>/dev/null)
unset git_local_environment_name

HOST_REPO_ROOT="$(cd -P "$SCRIPT_DIR/.." && pwd -P)"
HOST_HEAD_BEFORE="$(/usr/bin/git -C "$HOST_REPO_ROOT" rev-parse HEAD)"
HOST_STATUS_BEFORE="$(
  /usr/bin/git -C "$HOST_REPO_ROOT" status --porcelain=v1 --untracked-files=all
)"

# shellcheck source=scripts/lib/isolated-app.sh
source "$SCRIPT_DIR/lib/isolated-app.sh"

# unlock_build_keychain() — the Developer ID identity this suite signs its
# fixtures with lives in the dedicated build keychain, and `make gates` runs
# long before build-release.sh (the other caller) would unlock it. Sourced for
# the opportunistic, NON-FATAL unlock only; preflight_build_keychain is the
# release lane's strict gate and is deliberately not called here.
# shellcheck source=scripts/lib/build-keychain.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/build-keychain.sh"

FIXTURE_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/pensieve-isolated-app-test.XXXXXX")"
FIXTURE_ROOT="$(cd -P "$FIXTURE_ROOT" && pwd -P)"
SOURCE_APP="$FIXTURE_ROOT/source/Pensieve.app"
OWNER_ROOT="$FIXTURE_ROOT/owner"
STAGED_APP="$OWNER_ROOT/PensieveManual.app"
SUPPORT_DIR="$OWNER_ROOT/state"
MANIFEST="$OWNER_ROOT/identity.plist"
EXECUTABLE_NAME="PensieveManual"
SOURCE_COMMIT=""
SOURCE_ENTITLEMENTS="$FIXTURE_ROOT/source-entitlements.plist"
PROVENANCE_REPO="$FIXTURE_ROOT/provenance-repo"
TRUSTED_SIGNING_IDENTITY=""
LSREGISTER_PATH="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
TEST_STUB_LAUNCHSERVICES="${PENSIEVE_TEST_STUB_LAUNCHSERVICES:-0}"
TEST_LAUNCHSERVICES_QUERY_CALLS=0
TEST_LAUNCHSERVICES_UNREGISTER_CALLS=0
TEST_LAUNCHSERVICES_LAST_QUERY_ID=""
TEST_LAUNCHSERVICES_LAST_UNREGISTER_ID=""
TEST_LAUNCHSERVICES_LAST_UNREGISTER_PATH=""
case "$TEST_STUB_LAUNCHSERVICES" in
  0|1) ;;
  *)
    printf '[isolated-app test FAIL] PENSIEVE_TEST_STUB_LAUNCHSERVICES must be 0 or 1\n' >&2
    exit 2
    ;;
esac

# The default lane exercises the real LaunchServices database. Its full dump can
# be unusually expensive on a machine with a large or unhealthy registration
# store, so the contract-only lane may replace only these two integration seams.
# Product code is unchanged; all manifest, filesystem and late-writer checks
# still run. The dedicated registration test below is skipped in that lane.
if [[ "$TEST_STUB_LAUNCHSERVICES" == "1" ]]; then
  isolated_app_launchservices_registration_exists() {
    [[ "$#" -eq 1 ]] || return 2
    isolated_app_assert_owned_id "$1" || return 2
    TEST_LAUNCHSERVICES_QUERY_CALLS=$((TEST_LAUNCHSERVICES_QUERY_CALLS + 1))
    TEST_LAUNCHSERVICES_LAST_QUERY_ID="$1"
    return 1
  }

  isolated_app_unregister_launchservices_identity() {
    [[ "$#" -eq 2 ]] || return 1
    isolated_app_assert_owned_id "$1" || return 1
    isolated_app_assert_bundle_path "$2" || return 1
    [[ -d "$2" ]] || return 1
    TEST_LAUNCHSERVICES_UNREGISTER_CALLS=$((TEST_LAUNCHSERVICES_UNREGISTER_CALLS + 1))
    TEST_LAUNCHSERVICES_LAST_UNREGISTER_ID="$1"
    TEST_LAUNCHSERVICES_LAST_UNREGISTER_PATH="$2"
    return 0
  }
fi
BUNDLE_ID=""
KEYCHAIN_SERVICE=""
RECENTS_RACE_ID=""
RECENTS_RACE_PATH=""
CLEANUP_BUNDLE_ID=""
CLEANUP_APP=""
CLEANUP_SUPPORT=""
DEFAULTS_RACE_ID=""
NAMESPACE_RACE_ID=""
NAMESPACE_RACE_SUPPORT=""
NAMESPACE_RACE_KEYCHAIN_SERVICE=""
NAMESPACE_RACE_HOME=""
RECENTS_WRITER_PID=""
DEFAULTS_WRITER_PID=""
NAMESPACE_WRITER_PID=""
DARWIN_CACHE_WRITER_PID=""
LAUNCHSERVICES_WRITER_PID=""
TEST_DARWIN_CACHE_PATH=""
TEST_DARWIN_TEMP_PATH=""
TEST_CLEANUP_TRAP_PROBE="${PENSIEVE_TEST_CLEANUP_TRAP_PROBE:-0}"

cleanup() {
  local original_status="$?"
  local cleanup_status=0
  local step_status=0
  trap - EXIT INT TERM
  set +e
  for writer_pid in \
    "$RECENTS_WRITER_PID" "$DEFAULTS_WRITER_PID" \
    "$NAMESPACE_WRITER_PID" "$DARWIN_CACHE_WRITER_PID" \
    "$LAUNCHSERVICES_WRITER_PID"
  do
    if [[ "$writer_pid" =~ ^[1-9][0-9]*$ ]]; then
      /bin/kill "$writer_pid" >/dev/null 2>&1 || true
      wait "$writer_pid" >/dev/null 2>&1 || true
    fi
  done
  if [[ -n "$BUNDLE_ID" && -d "$STAGED_APP" ]] \
    && [[ "$(type -t isolated_app_unregister_launchservices_identity 2>/dev/null)" \
      == "function" ]]; then
    isolated_app_unregister_launchservices_identity "$BUNDLE_ID" "$STAGED_APP" \
      >/dev/null 2>&1
    step_status=$?
    if [[ "$cleanup_status" -eq 0 && "$step_status" -ne 0 ]]; then
      cleanup_status="$step_status"
    fi
  fi
  if [[ -n "$CLEANUP_BUNDLE_ID" && -d "$CLEANUP_APP" ]]; then
    isolated_app_unregister_launchservices_identity \
      "$CLEANUP_BUNDLE_ID" "$CLEANUP_APP" >/dev/null 2>&1
    step_status=$?
    if [[ "$cleanup_status" -eq 0 && "$step_status" -ne 0 ]]; then
      cleanup_status="$step_status"
    fi
  fi
  if [[ -n "$RECENTS_RACE_PATH" ]]; then
    /bin/rm -f -- "$RECENTS_RACE_PATH"
    step_status=$?
    if [[ "$cleanup_status" -eq 0 && "$step_status" -ne 0 ]]; then
      cleanup_status="$step_status"
    fi
  fi
  if [[ -n "$DEFAULTS_RACE_ID" ]]; then
    isolated_app_reset_defaults_domain "$DEFAULTS_RACE_ID" >/dev/null 2>&1
    step_status=$?
    if [[ "$cleanup_status" -eq 0 && "$step_status" -ne 0 ]]; then
      cleanup_status="$step_status"
    fi
  fi
  if [[ -n "$NAMESPACE_RACE_ID" && -n "$NAMESPACE_RACE_SUPPORT" \
    && -n "$NAMESPACE_RACE_KEYCHAIN_SERVICE" && -n "$NAMESPACE_RACE_HOME" ]]; then
    HOME="$NAMESPACE_RACE_HOME" \
      isolated_app_remove_known_profile_state_once \
      "$NAMESPACE_RACE_ID" "$NAMESPACE_RACE_SUPPORT" \
      "$NAMESPACE_RACE_KEYCHAIN_SERVICE" >/dev/null 2>&1
    step_status=$?
    if [[ "$cleanup_status" -eq 0 && "$step_status" -ne 0 ]]; then
      cleanup_status="$step_status"
    fi
  fi
  if [[ -n "$TEST_DARWIN_CACHE_PATH" ]]; then
    /bin/rm -R -- "$TEST_DARWIN_CACHE_PATH" >/dev/null 2>&1
    step_status=$?
    if [[ "$cleanup_status" -eq 0 && "$step_status" -ne 0 ]]; then
      cleanup_status="$step_status"
    fi
  fi
  if [[ -n "$TEST_DARWIN_TEMP_PATH" ]]; then
    /bin/rm -R -- "$TEST_DARWIN_TEMP_PATH" >/dev/null 2>&1
    step_status=$?
    if [[ "$cleanup_status" -eq 0 && "$step_status" -ne 0 ]]; then
      cleanup_status="$step_status"
    fi
  fi
  if [[ -d "$FIXTURE_ROOT" ]]; then
    # Fixtures intentionally include read-only snapshots and Git objects.
    # Reuse the bounded cleanup primitive so an attached terminal never turns
    # their removal into an interactive `override …?` prompt.
    isolated_app_remove_exact_path "$FIXTURE_ROOT" "isolated-app test fixture root"
    step_status=$?
    if [[ "$cleanup_status" -eq 0 && "$step_status" -ne 0 ]]; then
      cleanup_status="$step_status"
    fi
  fi
  if [[ "$original_status" -ne 0 ]]; then
    exit "$original_status"
  fi
  exit "$cleanup_status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# A tiny recursive lane proves the EXIT trap's status contract without running
# any product, LaunchServices or signing fixtures. The parent deliberately
# makes the fixture's parent non-writable so final cleanup fails; it then owns
# removal of the probe capsule after observing the child status.
if [[ "$TEST_CLEANUP_TRAP_PROBE" == "1" ]]; then
  cleanup_probe_outer="$FIXTURE_ROOT"
  cleanup_probe_parent="$cleanup_probe_outer/non-writable-parent"
  FIXTURE_ROOT="$cleanup_probe_parent/fixture"
  /bin/mkdir -p "$FIXTURE_ROOT"
  /bin/chmod 500 "$cleanup_probe_parent"
  printf '%s\n' "$cleanup_probe_outer"
  exit "${PENSIEVE_TEST_CLEANUP_TRAP_BODY_STATUS:-0}"
fi

fail() {
  printf '[isolated-app test FAIL] %s\n' "$*" >&2
  exit 1
}

pass() {
  printf '[isolated-app test PASS] %s\n' "$*"
}

skip() {
  printf '[isolated-app test SKIP] %s\n' "$*"
}

assert_cleanup_trap_status_contract() {
  local body_status expected_status actual_status probe_output probe_root
  for body_status in 0 37; do
    if probe_output="$(
      PENSIEVE_TEST_CLEANUP_TRAP_PROBE=1 \
      PENSIEVE_TEST_CLEANUP_TRAP_BODY_STATUS="$body_status" \
      PENSIEVE_TEST_STUB_LAUNCHSERVICES=1 \
      /bin/bash "$SCRIPT_DIR/test-isolated-app.sh" 2>/dev/null
    )"; then
      actual_status=0
    else
      actual_status=$?
    fi
    probe_root="${probe_output%%$'\n'*}"
    [[ -n "$probe_root" && -d "$probe_root/non-writable-parent" ]] \
      || fail "cleanup-trap probe did not report its retained fixture root"
    /bin/chmod 700 "$probe_root/non-writable-parent"
    /bin/rm -R -- "$probe_root"
    if [[ "$body_status" -eq 0 ]]; then
      [[ "$actual_status" -ne 0 ]] \
        || fail "a cleanup failure was hidden behind a successful test body"
    else
      expected_status="$body_status"
      [[ "$actual_status" -eq "$expected_status" ]] \
        || fail "cleanup replaced body status $expected_status with $actual_status"
    fi
  done
  pass "EXIT trap exposes cleanup failure and preserves an earlier body failure"
}

assert_cleanup_trap_status_contract

READONLY_DMG_STAGING="$FIXTURE_ROOT/release/dist/dmg-staging"
/bin/mkdir -p "$READONLY_DMG_STAGING/Pensieve.app/Contents/Resources/Fixture.bundle"
printf '%s\n' 'immutable snapshot resource' \
  >"$READONLY_DMG_STAGING/Pensieve.app/Contents/Resources/Fixture.bundle/Fixture.txt"
# Keep both the copied resource and its parent directory read-only. A cleanup
# that unlocks directories but not files succeeds non-interactively only when
# stdin is not a terminal; this contract remains valid when run from a TTY.
/bin/chmod -R a-w "$READONLY_DMG_STAGING/Pensieve.app/Contents/Resources/Fixture.bundle"
build_provenance_cleanup_dmg_staging "$READONLY_DMG_STAGING" \
  || fail "read-only DMG staging cleanup failed"
[[ ! -e "$READONLY_DMG_STAGING" ]] \
  || fail "read-only DMG staging cleanup left copied bundle bytes behind"

UNOWNED_CLEANUP_ROOT="$FIXTURE_ROOT/not-dmg-staging"
/bin/mkdir -p "$UNOWNED_CLEANUP_ROOT"
if build_provenance_cleanup_dmg_staging "$UNOWNED_CLEANUP_ROOT" \
  >/dev/null 2>&1; then
  fail "DMG staging cleanup accepted a path outside dist/dmg-staging"
fi
[[ -d "$UNOWNED_CLEANUP_ROOT" ]] \
  || fail "rejected DMG staging cleanup mutated the unrelated directory"
/bin/rm -R -- "$UNOWNED_CLEANUP_ROOT"

SYMLINK_CLEANUP_PARENT="$FIXTURE_ROOT/symlink-release/dist"
SYMLINK_CLEANUP_TARGET="$FIXTURE_ROOT/symlink-target"
/bin/mkdir -p "$SYMLINK_CLEANUP_PARENT" "$SYMLINK_CLEANUP_TARGET"
/bin/ln -s "$SYMLINK_CLEANUP_TARGET" "$SYMLINK_CLEANUP_PARENT/dmg-staging"
if build_provenance_cleanup_dmg_staging "$SYMLINK_CLEANUP_PARENT/dmg-staging" \
  >/dev/null 2>&1; then
  fail "DMG staging cleanup followed a symlinked staging root"
fi
[[ -d "$SYMLINK_CLEANUP_TARGET" ]] \
  || fail "rejected symlink cleanup mutated its referent"
/bin/rm "$SYMLINK_CLEANUP_PARENT/dmg-staging"
/bin/rm -R -- "$FIXTURE_ROOT/symlink-release" "$SYMLINK_CLEANUP_TARGET"
pass "read-only DMG staging cleanup is exact, bounded and symlink-safe"

READONLY_SWIFTPM_BUILD="$FIXTURE_ROOT/release/Pensieve/.build"
/bin/mkdir -p "$READONLY_SWIFTPM_BUILD/checkouts/GRDB.swift"
printf '%s\n' 'immutable dependency checkout resource' \
  >"$READONLY_SWIFTPM_BUILD/checkouts/GRDB.swift/CODE_OF_CONDUCT.md"
/bin/chmod -R a-w "$READONLY_SWIFTPM_BUILD/checkouts"
build_provenance_cleanup_swiftpm_build_cache "$READONLY_SWIFTPM_BUILD" \
  || fail "read-only SwiftPM build cache cleanup failed"
[[ ! -e "$READONLY_SWIFTPM_BUILD" ]] \
  || fail "read-only SwiftPM build cache cleanup left dependency bytes behind"

UNOWNED_BUILD_ROOT="$FIXTURE_ROOT/not-swiftpm-build"
/bin/mkdir -p "$UNOWNED_BUILD_ROOT"
if build_provenance_cleanup_swiftpm_build_cache "$UNOWNED_BUILD_ROOT" \
  >/dev/null 2>&1; then
  fail "SwiftPM build cache cleanup accepted a path outside Pensieve/.build"
fi
[[ -d "$UNOWNED_BUILD_ROOT" ]] \
  || fail "rejected SwiftPM build cache cleanup mutated the unrelated directory"
/bin/rm -R -- "$UNOWNED_BUILD_ROOT"

SYMLINK_BUILD_PARENT="$FIXTURE_ROOT/symlink-release/Pensieve"
SYMLINK_BUILD_TARGET="$FIXTURE_ROOT/symlink-build-target"
/bin/mkdir -p "$SYMLINK_BUILD_PARENT" "$SYMLINK_BUILD_TARGET"
/bin/ln -s "$SYMLINK_BUILD_TARGET" "$SYMLINK_BUILD_PARENT/.build"
if build_provenance_cleanup_swiftpm_build_cache "$SYMLINK_BUILD_PARENT/.build" \
  >/dev/null 2>&1; then
  fail "SwiftPM build cache cleanup followed a symlinked build root"
fi
[[ -d "$SYMLINK_BUILD_TARGET" ]] \
  || fail "rejected symlink cleanup mutated its referent"
/bin/rm "$SYMLINK_BUILD_PARENT/.build"
/bin/rm -R -- "$FIXTURE_ROOT/symlink-release" "$SYMLINK_BUILD_TARGET"
pass "read-only SwiftPM build cache cleanup is exact, bounded and symlink-safe"

# The .app layout stage runs on top of whatever a previous release left in
# dist/. SwiftPM ships Bundle.module resources read-only, so the stale bundle
# carries r--r--r-- files inside r-xr-xr-x directories: deleting those children
# needs write permission on the PARENT, which a plain `rm -R` never restores.
# Model both modes and prove the retire step needs no terminal.
READONLY_STALE_APP="$FIXTURE_ROOT/release/dist/Pensieve.app"
STALE_APP_ASSETS="$READONLY_STALE_APP/Contents/Resources/Pensieve_Pensieve.bundle"
/bin/mkdir -p "$STALE_APP_ASSETS/Assets.xcassets/ic_format_italic_18pt.imageset"
printf '%s\n' 'stale bundled sample' >"$STALE_APP_ASSETS/sample.md"
printf '%s\n' 'stale imageset payload' \
  >"$STALE_APP_ASSETS/Assets.xcassets/ic_format_italic_18pt.imageset/ic.png"
/bin/chmod -R a-w "$STALE_APP_ASSETS"
build_provenance_cleanup_app_bundle "$READONLY_STALE_APP" </dev/null \
  || fail "read-only stale app bundle cleanup failed"
[[ ! -e "$READONLY_STALE_APP" ]] \
  || fail "read-only stale app bundle cleanup left bundle bytes behind"
# The layout stage must be able to proceed straight into a fresh bundle.
/bin/mkdir -p "$READONLY_STALE_APP/Contents/MacOS" \
  || fail "retired app bundle path did not accept a fresh layout"
/bin/rm -R -- "$FIXTURE_ROOT/release/dist"

# The MAS lane owns dist/mas/Pensieve.app; refusing it would break
# `make release-appstore` at exactly the same stage.
MAS_STALE_APP="$FIXTURE_ROOT/release/dist/mas/Pensieve.app"
/bin/mkdir -p "$MAS_STALE_APP/Contents/Resources"
printf '%s\n' 'stale MAS resource' >"$MAS_STALE_APP/Contents/Resources/sample.md"
/bin/chmod -R a-w "$MAS_STALE_APP/Contents/Resources"
build_provenance_cleanup_app_bundle "$MAS_STALE_APP" </dev/null \
  || fail "read-only stale MAS app bundle cleanup failed"
[[ ! -e "$MAS_STALE_APP" ]] \
  || fail "read-only stale MAS app bundle cleanup left bundle bytes behind"
/bin/rm -R -- "$FIXTURE_ROOT/release/dist"

UNOWNED_APP_BUNDLE="$FIXTURE_ROOT/Applications/Pensieve.app"
/bin/mkdir -p "$UNOWNED_APP_BUNDLE/Contents"
if build_provenance_cleanup_app_bundle "$UNOWNED_APP_BUNDLE" \
  >/dev/null 2>&1; then
  fail "app bundle cleanup accepted a path outside a dist app bundle"
fi
[[ -d "$UNOWNED_APP_BUNDLE/Contents" ]] \
  || fail "rejected app bundle cleanup mutated the unrelated bundle"
/bin/rm -R -- "$FIXTURE_ROOT/Applications"

SYMLINK_APP_PARENT="$FIXTURE_ROOT/symlink-release/dist"
SYMLINK_APP_TARGET="$FIXTURE_ROOT/symlink-app-target"
/bin/mkdir -p "$SYMLINK_APP_PARENT" "$SYMLINK_APP_TARGET"
/bin/ln -s "$SYMLINK_APP_TARGET" "$SYMLINK_APP_PARENT/Pensieve.app"
if build_provenance_cleanup_app_bundle "$SYMLINK_APP_PARENT/Pensieve.app" \
  >/dev/null 2>&1; then
  fail "app bundle cleanup followed a symlinked bundle root"
fi
[[ -d "$SYMLINK_APP_TARGET" ]] \
  || fail "rejected symlink cleanup mutated its referent"
/bin/rm "$SYMLINK_APP_PARENT/Pensieve.app"
/bin/rm -R -- "$FIXTURE_ROOT/symlink-release" "$SYMLINK_APP_TARGET"
pass "read-only stale app bundle cleanup is exact, bounded and symlink-safe"

# `--clean` retires the whole lane output directory, and that directory holds
# the same read-only .app. Model a stale release output — read-only files inside
# read-only directories, plus the loose logs a previous run leaves — and prove
# the clean path retires it with no terminal available.
READONLY_DIST="$FIXTURE_ROOT/release/dist"
STALE_DIST_BUNDLE="$READONLY_DIST/Pensieve.app/Contents/Resources/Pensieve_Pensieve.bundle"
/bin/mkdir -p "$STALE_DIST_BUNDLE/Assets.xcassets/ic_format_italic_18pt.imageset"
printf '%s\n' 'stale bundled sample' >"$STALE_DIST_BUNDLE/sample.md"
printf '%s\n' 'stale imageset payload' \
  >"$STALE_DIST_BUNDLE/Assets.xcassets/ic_format_italic_18pt.imageset/ic.png"
printf '%s\n' 'stale build log' >"$READONLY_DIST/swift-build.log"
/bin/chmod -R a-w "$STALE_DIST_BUNDLE"
build_provenance_cleanup_dist_directory "$READONLY_DIST" </dev/null \
  || fail "read-only dist cleanup failed"
[[ ! -e "$READONLY_DIST" ]] \
  || fail "read-only dist cleanup left release output bytes behind"
# --clean proceeds straight into `mkdir -p "$DIST_DIR"`.
/bin/mkdir -p "$READONLY_DIST" \
  || fail "retired dist path did not accept a fresh release output directory"
/bin/rm -R -- "$READONLY_DIST"

# `--clean --appstore` computes dist/mas as its output root; refusing it would
# break `make release-appstore` at exactly the same stage.
MAS_DIST="$FIXTURE_ROOT/release/dist/mas"
/bin/mkdir -p "$MAS_DIST/Pensieve.app/Contents/Resources"
printf '%s\n' 'stale MAS resource' \
  >"$MAS_DIST/Pensieve.app/Contents/Resources/sample.md"
/bin/chmod -R a-w "$MAS_DIST/Pensieve.app/Contents/Resources"
build_provenance_cleanup_dist_directory "$MAS_DIST" </dev/null \
  || fail "read-only MAS dist cleanup failed"
[[ ! -e "$MAS_DIST" ]] \
  || fail "read-only MAS dist cleanup left release output bytes behind"
/bin/rm -R -- "$READONLY_DIST"

UNOWNED_DIST_ROOT="$FIXTURE_ROOT/not-dist"
/bin/mkdir -p "$UNOWNED_DIST_ROOT"
if build_provenance_cleanup_dist_directory "$UNOWNED_DIST_ROOT" \
  >/dev/null 2>&1; then
  fail "dist cleanup accepted a path outside an exact dist output root"
fi
[[ -d "$UNOWNED_DIST_ROOT" ]] \
  || fail "rejected dist cleanup mutated the unrelated directory"
/bin/rm -R -- "$UNOWNED_DIST_ROOT"

SYMLINK_DIST_PARENT="$FIXTURE_ROOT/symlink-release"
SYMLINK_DIST_TARGET="$FIXTURE_ROOT/symlink-dist-target"
/bin/mkdir -p "$SYMLINK_DIST_PARENT" "$SYMLINK_DIST_TARGET"
/bin/ln -s "$SYMLINK_DIST_TARGET" "$SYMLINK_DIST_PARENT/dist"
if build_provenance_cleanup_dist_directory "$SYMLINK_DIST_PARENT/dist" \
  >/dev/null 2>&1; then
  fail "dist cleanup followed a symlinked release output root"
fi
[[ -d "$SYMLINK_DIST_TARGET" ]] \
  || fail "rejected symlink cleanup mutated its referent"
/bin/rm "$SYMLINK_DIST_PARENT/dist"
/bin/rm -R -- "$SYMLINK_DIST_PARENT" "$SYMLINK_DIST_TARGET"
pass "read-only dist cleanup is exact, bounded and symlink-safe"

assert_plist_value() {
  local plist="$1"
  local key="$2"
  local expected="$3"
  local actual
  actual="$(isolated_app_plist_value "$plist" "$key")" \
    || fail "could not read $key from $plist"
  [[ "$actual" == "$expected" ]] \
    || fail "$key expected [$expected], got [$actual]"
}

downgrade_manifest_to_schema4() {
  local manifest="$1"
  local key
  /usr/bin/plutil -replace schemaVersion -integer 4 -- "$manifest"
  for key in \
    darwinUserCacheDirectory darwinUserTempDirectory \
    darwinWebKitCacheGPUPath darwinWebKitCacheNetworkingPath \
    darwinWebKitCacheWebContentPath darwinWebKitTempGPUPath \
    darwinWebKitTempNetworkingPath darwinWebKitTempWebContentPath
  do
    /usr/bin/plutil -remove "$key" -- "$manifest"
  done
}

make_source_fixture() {
  local plist="$SOURCE_APP/Contents/Info.plist"
  /bin/mkdir -p \
    "$SOURCE_APP/Contents/MacOS" \
    "$SOURCE_APP/Contents/Frameworks" \
    "$SOURCE_APP/Contents/Resources"
  printf '%s\n' 'int main(void) { return 0; }' \
    | /usr/bin/clang -x c -o "$SOURCE_APP/Contents/MacOS/Pensieve" - \
    || fail "could not compile the synthetic Mach-O fixture"
  printf '%s\n' 'int codescribe_fixture(void) { return 1; }' \
    | /usr/bin/clang -dynamiclib -x c \
      -o "$SOURCE_APP/Contents/Frameworks/libcodescribe_ffi.dylib" - \
    || fail "could not compile the synthetic FFI fixture"
  /usr/bin/plutil -create xml1 -- "$plist"
  /usr/bin/plutil -insert CFBundlePackageType -string APPL -- "$plist"
  /usr/bin/plutil -insert CFBundleExecutable -string Pensieve -- "$plist"
  /usr/bin/plutil -insert CFBundleIdentifier -string io.vetcoders.pensieve -- "$plist"
  /usr/bin/plutil -insert CFBundleName -string Pensieve -- "$plist"
  /usr/bin/plutil -insert CFBundleDisplayName -string Pensieve -- "$plist"
  /usr/bin/plutil -insert CFBundleShortVersionString -string 0.0.0 -- "$plist"
  /usr/bin/plutil -insert CFBundleVersion -string 1 -- "$plist"
  /usr/bin/plutil -insert PensieveBuildCommit -string "$SOURCE_COMMIT" -- "$plist"
  printf '%s\n' 'sealed app resource' >"$SOURCE_APP/Contents/Resources/Fixture.txt"
  /usr/bin/plutil -create xml1 -- "$SOURCE_ENTITLEMENTS"
  /usr/libexec/PlistBuddy \
    -c 'Add :com.apple.security.device.audio-input bool true' "$SOURCE_ENTITLEMENTS" \
    >/dev/null
  sign_source_fixture -
}

sign_source_fixture() {
  local identity="$1"
  local input_digest main_digest ffi_digest embedded_manifest
  /usr/bin/codesign --force --sign "$identity" --timestamp=none --options runtime \
    --entitlements "$SOURCE_ENTITLEMENTS" \
    "$SOURCE_APP/Contents/MacOS/Pensieve" >/dev/null 2>&1 \
    || fail "could not sign the main source fixture"
  /usr/bin/codesign --force --sign "$identity" --timestamp=none --options runtime \
    "$SOURCE_APP/Contents/Frameworks/libcodescribe_ffi.dylib" >/dev/null 2>&1 \
    || fail "could not sign the source FFI fixture"
  input_digest="$(build_provenance_runtime_input_digest "$PROVENANCE_REPO" release)" \
    || fail "could not refresh the synthetic runtime digest"
  main_digest="$(build_provenance_normalized_macho_digest \
    "$SOURCE_APP/Contents/MacOS/Pensieve")" || fail "could not rehash the main fixture"
  ffi_digest="$(build_provenance_normalized_macho_digest \
    "$SOURCE_APP/Contents/Frameworks/libcodescribe_ffi.dylib")" \
    || fail "could not rehash the FFI fixture"
  embedded_manifest="$(build_provenance_bundle_manifest_path "$SOURCE_APP")"
  build_provenance_write_manifest \
    "$embedded_manifest" "$SOURCE_COMMIT" "$input_digest" release release arm64 \
    "$main_digest" "$ffi_digest" '2026-08-11T00:00:00Z' \
    || fail "could not refresh the synthetic embedded provenance"
  /usr/bin/codesign --force --sign "$identity" --timestamp=none --options runtime \
    --entitlements "$SOURCE_ENTITLEMENTS" "$SOURCE_APP" >/dev/null 2>&1 \
    || fail "could not sign the source fixture"
  /usr/bin/codesign --verify --deep --strict "$SOURCE_APP" >/dev/null 2>&1 \
    || fail "source fixture signature is invalid"
}

refresh_source_provenance() {
  local source_version source_build
  source_version="$(/usr/bin/git -C "$PROVENANCE_REPO" \
    show "$SOURCE_COMMIT:VERSION" | /usr/bin/tr -d '[:space:]')" \
    || fail "could not read the synthetic source version"
  source_build="$(/usr/bin/git -C "$PROVENANCE_REPO" \
    rev-list --count "$SOURCE_COMMIT")" \
    || fail "could not read the synthetic source build number"
  isolated_app_plist_set_string \
    "$SOURCE_APP/Contents/Info.plist" PensieveBuildCommit "$SOURCE_COMMIT" \
    || fail "could not refresh the synthetic source commit"
  isolated_app_plist_set_string \
    "$SOURCE_APP/Contents/Info.plist" CFBundleShortVersionString "$source_version" \
    || fail "could not refresh the synthetic source version"
  isolated_app_plist_set_string \
    "$SOURCE_APP/Contents/Info.plist" CFBundleVersion "$source_build" \
    || fail "could not refresh the synthetic source build number"
  sign_source_fixture "${TRUSTED_SIGNING_IDENTITY:--}"
}

codesign_entitlements_json() {
  local bundle="$1"
  /usr/bin/codesign -d --entitlements :- "$bundle" 2>/dev/null \
    | /usr/bin/plutil -convert json -o - -- - 2>/dev/null
}

assert_hardened_runtime() {
  local bundle="$1"
  /usr/bin/codesign -d --verbose=4 "$bundle" 2>&1 \
    | /usr/bin/grep -E 'flags=.*runtime' >/dev/null
}

run_certless_cleanup_tests() {
  local cleanup_owner byhost_dir byhost_path container_path scripts_path
  local owner_real owner_alias outside_support support_link manifest_target manifest_link
  local reservation_owner reservation_app reservation_support reservation_manifest
  local reservation_id reservation_service reservation_preferences reservation_darwin_cache
  local reservation_darwin_temp reservation_darwin_gpu reservation_darwin_temp_networking
  local reservation_partial final_partial interrupted_owner interrupted_manifest
  local interrupted_partial interrupted_unknown orphan_owner orphan_manifest orphan_partial
  local owner_unknown readonly_tree
  local recents_race_home darwin_fixture_root darwin_cache_root darwin_temp_root
  local darwin_id darwin_service darwin_support darwin_home darwin_temp_gpu
  local darwin_temp_webcontent darwin_cache_gpu
  local darwin_cache_networking darwin_symlink_target darwin_role
  local darwin_metadata_reader_definition darwin_user_directory_definition protected_error
  local report_error_definition
  local legacy_reservation_owner legacy_reservation_manifest
  local legacy_finalized_owner legacy_finalized_manifest legacy_cache_root legacy_cache_gpu
  local legacy_temp_root legacy_temp_gpu legacy_notice legacy_cleanup_status

  readonly_tree="$FIXTURE_ROOT/read-only-isolated-tree"
  /bin/mkdir -p "$readonly_tree/nested/.git/objects/aa"
  printf 'immutable staged resource\n' >"$readonly_tree/nested/resource.txt"
  printf 'immutable Git object\n' >"$readonly_tree/nested/.git/objects/aa/fixture"
  /bin/chmod -R a-w "$readonly_tree"
  isolated_app_remove_exact_path "$readonly_tree" "read-only isolated fixture" \
    || fail "isolated cleanup could not retire a read-only staged tree"
  [[ ! -e "$readonly_tree" ]] \
    || fail "isolated cleanup left read-only staged bytes behind"
  pass "isolated cleanup retires immutable staged resources without prompting"

  owner_real="$FIXTURE_ROOT/path-guards-owner"
  owner_alias="$FIXTURE_ROOT/path-guards-owner-alias"
  outside_support="$FIXTURE_ROOT/path-guards-outside-support"
  support_link="$owner_real/support"
  manifest_target="$owner_real/manifest-target.plist"
  manifest_link="$owner_real/identity.plist"
  /bin/mkdir "$owner_real" "$outside_support"
  /bin/ln -s "$owner_real" "$owner_alias"
  /bin/ln -s "$outside_support" "$support_link"
  printf 'fixture\n' >"$manifest_target"
  /bin/ln -s "$manifest_target" "$manifest_link"
  if isolated_app_assert_canonical_directory "$owner_alias" "owner alias" >/dev/null 2>&1; then
    fail "a symlinked owner root passed the canonical owner guard"
  fi
  if isolated_app_assert_canonical_directory /private/tmp "foreign owner root" \
    >/dev/null 2>&1; then
    fail "a directory owned by another uid passed the owner-root guard"
  fi
  if isolated_app_assert_support_path "$support_link" >/dev/null 2>&1; then
    fail "a symlinked support root passed the support-path guard"
  fi
  if isolated_app_assert_direct_owned_path \
    "$owner_real" "$manifest_link" "manifest alias" >/dev/null 2>&1; then
    fail "a symlinked manifest passed the direct-owned-path guard"
  fi
  pass "owner, support and manifest symlink escapes are rejected before mutation"

  if isolated_app_write_manifest >/dev/null 2>&1; then
    fail "the retired single-phase manifest API became usable again"
  fi
  pass "single-phase manifest publication remains a hard failure"

  CLEANUP_BUNDLE_ID="$(isolated_app_generate_bundle_id smoke)" \
    || fail "could not generate a certless cleanup identity"
  cleanup_owner="$FIXTURE_ROOT/certless-cleanup-owner"
  CLEANUP_APP="$cleanup_owner/PensieveCleanup.app"
  CLEANUP_SUPPORT="$cleanup_owner/support"
  /bin/mkdir "$cleanup_owner" "$CLEANUP_SUPPORT"
  /usr/bin/ditto "$SOURCE_APP" "$CLEANUP_APP"
  isolated_app_plist_set_string \
    "$CLEANUP_APP/Contents/Info.plist" CFBundleIdentifier "$CLEANUP_BUNDLE_ID"
  /usr/bin/codesign --force --sign - --timestamp=none --options runtime \
    "$CLEANUP_APP" >/dev/null 2>&1 \
    || fail "could not sign the certless LaunchServices fixture"

  RECENTS_RACE_ID="$(isolated_app_generate_bundle_id smoke)" \
    || fail "could not generate a recent-documents race identity"
  # This is a synthetic daemon race, not a LaunchServices integration test.
  # Keep its fake SharedFileList inside the fixture HOME so the script neither
  # mutates the operator's real Recent Documents nor depends on terminal/TCC
  # access to that protected Library subtree. A command-scoped HOME preserves
  # the production path derivation without leaking the fixture into later
  # defaults, Keychain or LaunchServices checks.
  recents_race_home="$FIXTURE_ROOT/recents-race-home"
  /bin/mkdir -p "$recents_race_home"
  RECENTS_RACE_PATH="$(HOME="$recents_race_home" \
    isolated_app_recent_documents_path "$RECENTS_RACE_ID")" \
    || fail "could not derive the recent-documents race path"
  /bin/mkdir -p "$(/usr/bin/dirname "$RECENTS_RACE_PATH")"
  printf 'initial daemon write\n' >"$RECENTS_RACE_PATH"
  (
    /bin/sleep 0.25
    printf 'late daemon write\n' >"$RECENTS_RACE_PATH"
  ) &
  RECENTS_WRITER_PID=$!
  HOME="$recents_race_home" \
    isolated_app_retire_recent_documents "$RECENTS_RACE_ID" \
    || fail "recent-documents retirement did not survive a late daemon write"
  wait "$RECENTS_WRITER_PID"
  RECENTS_WRITER_PID=""
  [[ ! -e "$RECENTS_RACE_PATH" ]] \
    || fail "late recent-documents write survived the quiet-period cleanup"
  pass "recent-documents cleanup survives an exact late writer"

  DEFAULTS_RACE_ID="$(isolated_app_generate_bundle_id smoke)" \
    || fail "could not generate a defaults race identity"
  (
    /bin/sleep 0.25
    /usr/bin/defaults write "$DEFAULTS_RACE_ID" Pensieve.workspace.rootBookmarks \
      -string 'late-writer'
  ) &
  DEFAULTS_WRITER_PID=$!
  isolated_app_reset_defaults_domain "$DEFAULTS_RACE_ID" \
    || fail "defaults retirement did not survive a late cfprefsd write"
  wait "$DEFAULTS_WRITER_PID"
  DEFAULTS_WRITER_PID=""
  isolated_app_defaults_domain_is_empty "$DEFAULTS_RACE_ID" \
    || fail "late defaults write survived the quiet-period cleanup"
  pass "defaults cleanup survives an exact late writer"

  NAMESPACE_RACE_ID="$(isolated_app_generate_bundle_id smoke)" \
    || fail "could not generate a namespace race identity"
  NAMESPACE_RACE_KEYCHAIN_SERVICE="$NAMESPACE_RACE_ID.completion-provider"
  NAMESPACE_RACE_SUPPORT="$FIXTURE_ROOT/namespace-race-support"
  # As above, these are synthetic filesystem payloads. Exercise the complete
  # ByHost/Containers/Application Scripts coordinate set under a fixture HOME;
  # the dedicated defaults, Keychain and LaunchServices tests keep using their
  # real system APIs with UUID-owned identities.
  NAMESPACE_RACE_HOME="$FIXTURE_ROOT/namespace-race-home"
  /bin/mkdir -p "$NAMESPACE_RACE_HOME"
  byhost_dir="$(HOME="$NAMESPACE_RACE_HOME" \
    isolated_app_byhost_preferences_directory "$NAMESPACE_RACE_ID")"
  byhost_path="$byhost_dir/$NAMESPACE_RACE_ID.fixture.plist"
  container_path="$(HOME="$NAMESPACE_RACE_HOME" \
    isolated_app_container_path "$NAMESPACE_RACE_ID")"
  scripts_path="$(HOME="$NAMESPACE_RACE_HOME" \
    isolated_app_application_scripts_path "$NAMESPACE_RACE_ID")"
  /bin/mkdir -p "$NAMESPACE_RACE_SUPPORT" "$byhost_dir" "$container_path" "$scripts_path"
  printf 'state\n' >"$NAMESPACE_RACE_SUPPORT/state"
  printf 'state\n' >"$byhost_path"
  printf 'state\n' >"$container_path/state"
  printf 'state\n' >"$scripts_path/state"
  (
    /bin/sleep 0.25
    /bin/mkdir -p "$container_path"
    printf 'late state\n' >"$container_path/late-state"
  ) &
  NAMESPACE_WRITER_PID=$!
  HOME="$NAMESPACE_RACE_HOME" \
    isolated_app_retire_known_profile_namespace \
    "$NAMESPACE_RACE_ID" "$NAMESPACE_RACE_SUPPORT" \
    "$NAMESPACE_RACE_KEYCHAIN_SERVICE" \
    || fail "bounded namespace retirement did not survive a late helper write"
  wait "$NAMESPACE_WRITER_PID"
  NAMESPACE_WRITER_PID=""
  HOME="$NAMESPACE_RACE_HOME" \
    isolated_app_known_profile_namespace_is_empty \
    "$NAMESPACE_RACE_ID" "$NAMESPACE_RACE_SUPPORT" \
    "$NAMESPACE_RACE_KEYCHAIN_SERVICE" \
    || fail "known UUID namespace was not empty after its quiet-period census"
  pass "bounded namespace cleanup covers ByHost, Containers and Application Scripts"

  darwin_fixture_root="$FIXTURE_ROOT/darwin-webkit-fixture"
  darwin_cache_root="$darwin_fixture_root/C"
  darwin_temp_root="$darwin_fixture_root/T"
  darwin_home="$darwin_fixture_root/home"
  darwin_support="$darwin_fixture_root/support"
  darwin_symlink_target="$darwin_fixture_root/symlink-target"
  /bin/mkdir -p \
    "$darwin_cache_root" "$darwin_temp_root" "$darwin_home" \
    "$darwin_support" "$darwin_symlink_target"
  darwin_id="$(isolated_app_generate_bundle_id smoke)" \
    || fail "could not generate a Darwin WebKit cleanup identity"
  darwin_service="$darwin_id.completion-provider"
  darwin_temp_gpu="$(isolated_app_darwin_webkit_path \
    "$darwin_id" "$darwin_temp_root" GPU)"
  darwin_temp_webcontent="$(isolated_app_darwin_webkit_path \
    "$darwin_id" "$darwin_temp_root" WebContent)"
  darwin_cache_gpu="$(isolated_app_darwin_webkit_path \
    "$darwin_id" "$darwin_cache_root" GPU)"
  darwin_cache_networking="$(isolated_app_darwin_webkit_path \
    "$darwin_id" "$darwin_cache_root" Networking)"

  isolated_app_darwin_webkit_temp_metadata_is_protected 700 1048576 folders \
    || fail "the observed OS-managed Darwin WebKit metadata shape was rejected"
  for darwin_metadata_case in \
    "755 1048576 folders" \
    "700 0 folders" \
    "700 1048576 unexpected"
  do
    # shellcheck disable=SC2086
    if isolated_app_darwin_webkit_temp_metadata_is_protected \
      $darwin_metadata_case; then
      fail "an ordinary or malformed Darwin WebKit metadata shape was accepted"
    fi
  done

  /bin/mkdir "$darwin_temp_gpu"
  if isolated_app_darwin_webkit_temp_shells_are_valid \
    "$darwin_id" "$darwin_temp_root" >/dev/null 2>&1; then
    fail "an ordinary empty directory was misclassified as an OS-managed temp shell"
  fi
  /bin/rm -R -- "$darwin_temp_gpu"

  # The rootless/SF_NOUNLINK bits cannot be forged by an ordinary test process.
  # Replace only the metadata reader inside this test process so the real
  # filesystem validator, payload check, snapshot, count and role derivation
  # all execute against deterministic directories.
  darwin_metadata_reader_definition="$(
    declare -f isolated_app_darwin_webkit_temp_shell_metadata
  )"
  isolated_app_darwin_webkit_temp_shell_metadata() {
    case "${1:-}" in
      "$darwin_temp_root"/com.apple.WebKit.*+"$darwin_id") ;;
      *) return 2 ;;
    esac
    printf '%s|700|1048576|folders\n' "$(/usr/bin/id -u)"
  }
  /bin/mkdir "$darwin_temp_gpu"
  [[ "$(isolated_app_darwin_webkit_temp_shell_snapshot \
    "$darwin_id" "$darwin_temp_root")" == "1|GPU" ]] \
    || fail "a protected empty Darwin WebKit temp shell failed the full validator"
  [[ "$(isolated_app_darwin_webkit_temp_shell_count \
    "$darwin_id" "$darwin_temp_root")" == "1" \
    && "$(isolated_app_darwin_webkit_temp_shell_roles \
      "$darwin_id" "$darwin_temp_root")" == "GPU" ]] \
    || fail "protected Darwin WebKit temp-shell count and roles drifted"
  printf 'unexpected payload\n' >"$darwin_temp_gpu/payload"
  if protected_error="$(isolated_app_darwin_webkit_temp_shells_are_valid \
    "$darwin_id" "$darwin_temp_root" 2>&1)"; then
    fail "a protected non-empty Darwin WebKit temp shell passed the fail-closed census"
  fi
  [[ "$protected_error" == *"Darwin WebKit temp shell is not empty"* ]] \
    || fail "the protected non-empty fixture did not reach the payload guard"
  /bin/rm -R -- "$darwin_temp_gpu"
  eval "$darwin_metadata_reader_definition"

  /bin/ln -s "$darwin_symlink_target" "$darwin_temp_webcontent"
  if isolated_app_darwin_webkit_temp_shells_are_valid \
    "$darwin_id" "$darwin_temp_root" >/dev/null 2>&1; then
    fail "a symlinked Darwin WebKit temp shell passed the fail-closed census"
  fi
  /bin/rm -- "$darwin_temp_webcontent"
  [[ "$(isolated_app_darwin_webkit_temp_shell_count \
    "$darwin_id" "$darwin_temp_root")" == "0" ]] \
    || fail "an absent Darwin WebKit temp namespace reported retained shells"
  [[ -z "$(isolated_app_darwin_webkit_temp_shell_roles \
    "$darwin_id" "$darwin_temp_root")" ]] \
    || fail "an absent Darwin WebKit temp namespace reported retained roles"
  darwin_notice="$(isolated_app_report_retained_darwin_webkit_temp_shells \
    "$darwin_id" "$darwin_temp_root" 1 GPU 2>&1)" \
    || fail "operator-facing retained-shell reporting rejected a valid fact set"
  [[ "$darwin_notice" == *"retained 1 empty OS-managed WebKit temp shell(s) (GPU)"* ]] \
    || fail "operator-facing retained-shell reporting hid the exact count and role"
  report_error_definition="$(declare -f isolated_app_error)"
  isolated_app_error() {
    return 1
  }
  isolated_app_report_retained_darwin_webkit_temp_shells \
    "$darwin_id" "$darwin_temp_root" 1 GPU \
    || fail "a failed notice writer turned informational reporting into failure"
  eval "$report_error_definition"
  pass "Darwin WebKit temp validation reaches metadata and payload guards"

  /bin/mkdir -p "$darwin_cache_gpu"
  printf 'initial cache payload\n' >"$darwin_cache_gpu/payload"
  (
    /bin/sleep 0.25
    /bin/mkdir -p "$darwin_cache_networking"
    printf 'late cache payload\n' >"$darwin_cache_networking/payload"
  ) &
  DARWIN_CACHE_WRITER_PID=$!
  HOME="$darwin_home" isolated_app_retire_known_profile_namespace \
    "$darwin_id" "$darwin_support" "$darwin_service" \
    "$ISOLATED_APP_KEYCHAIN_ACCOUNT" "$darwin_cache_root" "$darwin_temp_root" \
    || fail "Darwin WebKit cache retirement did not survive a late helper write"
  wait "$DARWIN_CACHE_WRITER_PID"
  DARWIN_CACHE_WRITER_PID=""
  isolated_app_darwin_webkit_cache_is_empty "$darwin_id" "$darwin_cache_root" \
    || fail "late Darwin WebKit cache payload survived quiet-period cleanup"
  pass "Darwin WebKit C state is removable and included in the quiet census"

  if [[ "$TEST_STUB_LAUNCHSERVICES" == "0" ]]; then
    "$LSREGISTER_PATH" -f "$CLEANUP_APP" >/dev/null 2>&1 \
      || fail "could not register the certless cleanup bundle"
    (
      /bin/sleep 0.25
      "$LSREGISTER_PATH" -f "$CLEANUP_APP" >/dev/null 2>&1
    ) &
    LAUNCHSERVICES_WRITER_PID=$!
    isolated_app_unregister_launchservices_identity \
      "$CLEANUP_BUNDLE_ID" "$CLEANUP_APP" \
      || fail "LaunchServices retirement did not survive a late registration"
    wait "$LAUNCHSERVICES_WRITER_PID"
    LAUNCHSERVICES_WRITER_PID=""
    if isolated_app_launchservices_registration_exists "$CLEANUP_BUNDLE_ID"; then
      fail "late LaunchServices registration survived the quiet-period cleanup"
    fi
    pass "LaunchServices cleanup survives an exact late registration"
  else
    isolated_app_unregister_launchservices_identity \
      "$CLEANUP_BUNDLE_ID" "$CLEANUP_APP" \
      || fail "the LaunchServices seam rejected its exact UUID-owned bundle"
    if isolated_app_launchservices_registration_exists "$CLEANUP_BUNDLE_ID"; then
      fail "the LaunchServices seam reported a synthetic registration"
    fi
    [[ "$TEST_LAUNCHSERVICES_UNREGISTER_CALLS" == "1" \
      && "$TEST_LAUNCHSERVICES_QUERY_CALLS" == "1" \
      && "$TEST_LAUNCHSERVICES_LAST_UNREGISTER_ID" == "$CLEANUP_BUNDLE_ID" \
      && "$TEST_LAUNCHSERVICES_LAST_UNREGISTER_PATH" == "$CLEANUP_APP" \
      && "$TEST_LAUNCHSERVICES_LAST_QUERY_ID" == "$CLEANUP_BUNDLE_ID" ]] \
      || fail "the LaunchServices seam did not receive the exact expected arguments"
    skip "real LaunchServices integration is disabled in the contract-only lane"
  fi
  /bin/rm -R -- "$CLEANUP_APP"
  CLEANUP_APP=""
  CLEANUP_BUNDLE_ID=""

  reservation_owner="$FIXTURE_ROOT/reservation-cleanup-owner"
  reservation_app="$reservation_owner/PensieveReservation.app"
  reservation_support="$reservation_owner/support"
  reservation_manifest="$reservation_owner/identity.plist"
  reservation_id="$(isolated_app_generate_bundle_id smoke)" \
    || fail "could not generate a reservation cleanup identity"
  reservation_service="$reservation_id.completion-provider"
  /bin/mkdir "$reservation_owner"
  isolated_app_reserve_manifest \
    "$reservation_manifest" "$reservation_owner" "$SOURCE_APP" \
    "$reservation_app" PensieveReservation "$reservation_id" \
    "Pensieve Reservation" "$reservation_support" "$reservation_service" \
    "$SOURCE_COMMIT" \
    || fail "could not publish a cleanup reservation before staging"
  isolated_app_validate_reservation "$reservation_manifest" "$reservation_owner" \
    || fail "a freshly published reservation did not validate"
  reservation_darwin_cache="$(isolated_app_manifest_value \
    "$reservation_manifest" darwinUserCacheDirectory)"
  reservation_darwin_temp="$(isolated_app_manifest_value \
    "$reservation_manifest" darwinUserTempDirectory)"
  [[ "$reservation_darwin_cache" == "$(isolated_app_darwin_user_directory cache)" \
    && "$reservation_darwin_temp" == "$(isolated_app_darwin_user_directory temp)" ]] \
    || fail "reservation manifest did not pin exact Darwin C/T roots"
  for darwin_role in GPU Networking WebContent; do
    [[ "$(isolated_app_manifest_value \
      "$reservation_manifest" "darwinWebKitCache${darwin_role}Path")" \
      == "$(isolated_app_darwin_webkit_path \
        "$reservation_id" "$reservation_darwin_cache" "$darwin_role")" ]] \
      || fail "reservation manifest did not pin the Darwin C $darwin_role coordinate"
    [[ "$(isolated_app_manifest_value \
      "$reservation_manifest" "darwinWebKitTemp${darwin_role}Path")" \
      == "$(isolated_app_darwin_webkit_path \
        "$reservation_id" "$(isolated_app_darwin_user_directory temp)" "$darwin_role")" ]] \
      || fail "reservation manifest did not pin the Darwin T $darwin_role coordinate"
  done
  pass "schema-6 cleanup authority pins exact Darwin C/T WebKit coordinates"

  legacy_reservation_owner="$FIXTURE_ROOT/legacy-schema-4-reservation-owner"
  legacy_reservation_manifest="$legacy_reservation_owner/identity.plist"
  /bin/mkdir "$legacy_reservation_owner"
  isolated_app_reserve_manifest \
    "$legacy_reservation_manifest" "$legacy_reservation_owner" "$SOURCE_APP" \
    "$legacy_reservation_owner/PensieveLegacyReservation.app" PensieveLegacyReservation \
    "$reservation_id" "Pensieve Legacy Reservation" \
    "$legacy_reservation_owner/support" "$reservation_service" "$SOURCE_COMMIT" \
    || fail "could not publish a dedicated schema-4 reservation fixture"
  downgrade_manifest_to_schema4 "$legacy_reservation_manifest"
  isolated_app_validate_cleanup_manifest \
    "$legacy_reservation_manifest" "$legacy_reservation_owner" \
    || fail "an authentic schema-4 reservation lost cleanup authority"
  if isolated_app_validate_reservation \
    "$legacy_reservation_manifest" "$legacy_reservation_owner" >/dev/null 2>&1; then
    fail "a schema-4 reservation was accepted as current finalization authority"
  fi
  if isolated_app_verify_bundle_from_manifest \
    "$legacy_reservation_manifest" "$legacy_reservation_owner" >/dev/null 2>&1; then
    fail "a schema-4 reservation was accepted as launch authority"
  fi
  isolated_app_cleanup_manifest \
    "$legacy_reservation_manifest" "$legacy_reservation_owner" \
    || fail "cleanup could not retire an authentic schema-4 reservation"
  [[ ! -e "$legacy_reservation_owner" && -e "$reservation_manifest" ]] \
    || fail "schema-4 reservation cleanup damaged current cleanup authority"
  isolated_app_validate_reservation "$reservation_manifest" "$reservation_owner" \
    || fail "schema-4 cleanup damaged the current schema-6 reservation"
  pass "authentic schema-4 reservations retain cleanup-only compatibility"

  # CI and certificate-free hosts must also exercise legacy *finalized*
  # authority, including its schema-4 getconf branch. Use synthetic canonical
  # C/T roots under this test's fixture instead of writing into the operator's
  # real Darwin directories. Stub only getconf resolution and the OS metadata
  # reader: public cleanup, exact-path deletion, the real temp-shell census and
  # the payload guard all remain load-bearing.
  legacy_finalized_owner="$FIXTURE_ROOT/legacy-schema-4-finalized-owner"
  legacy_finalized_manifest="$legacy_finalized_owner/identity.plist"
  /bin/mkdir "$legacy_finalized_owner"
  isolated_app_reserve_manifest \
    "$legacy_finalized_manifest" "$legacy_finalized_owner" "$SOURCE_APP" \
    "$legacy_finalized_owner/PensieveLegacyFinalized.app" PensieveLegacyFinalized \
    "$reservation_id" "Pensieve Legacy Finalized" \
    "$legacy_finalized_owner/support" "$reservation_service" "$SOURCE_COMMIT" \
    || fail "could not publish a dedicated schema-4 finalized fixture"
  /usr/bin/plutil -replace manifestState -string finalized -- "$legacy_finalized_manifest"
  /usr/bin/plutil -insert sourceRuntimeInputSHA256 -string \
    0000000000000000000000000000000000000000000000000000000000000000 \
    -- "$legacy_finalized_manifest"
  /usr/bin/plutil -insert sourceMainExecutableNormalizedSHA256 -string \
    1111111111111111111111111111111111111111111111111111111111111111 \
    -- "$legacy_finalized_manifest"
  /usr/bin/plutil -insert sourceFFILibraryNormalizedSHA256 -string \
    2222222222222222222222222222222222222222222222222222222222222222 \
    -- "$legacy_finalized_manifest"
  /usr/bin/plutil -insert sourceTeamIdentifier -string \
    "$ISOLATED_APP_TRUSTED_TEAM_IDENTIFIER" -- "$legacy_finalized_manifest"
  /usr/bin/plutil -insert finalizedAt -string 2026-08-12T00:00:00Z \
    -- "$legacy_finalized_manifest"
  downgrade_manifest_to_schema4 "$legacy_finalized_manifest"
  isolated_app_validate_cleanup_manifest \
    "$legacy_finalized_manifest" "$legacy_finalized_owner" \
    || fail "a certificate-free schema-4 finalized manifest lost cleanup authority"
  if isolated_app_validate_manifest \
    "$legacy_finalized_manifest" "$legacy_finalized_owner" >/dev/null 2>&1; then
    fail "a schema-4 finalized manifest passed current manifest validation"
  fi
  if isolated_app_finalize_manifest \
    "$legacy_finalized_manifest" "$legacy_finalized_owner" >/dev/null 2>&1; then
    fail "a schema-4 finalized manifest passed the public finalizer"
  fi
  legacy_cache_root="$FIXTURE_ROOT/legacy-darwin-webkit/C"
  legacy_temp_root="$FIXTURE_ROOT/legacy-darwin-webkit/T"
  /bin/mkdir -p "$legacy_cache_root" "$legacy_temp_root"
  legacy_cache_gpu="$(isolated_app_darwin_webkit_path \
    "$reservation_id" "$legacy_cache_root" GPU)"
  legacy_temp_gpu="$(isolated_app_darwin_webkit_path \
    "$reservation_id" "$legacy_temp_root" GPU)"
  /bin/mkdir -p "$legacy_cache_gpu"
  /bin/mkdir -p "$legacy_temp_gpu"
  printf 'legacy WebKit cache payload\n' >"$legacy_cache_gpu/payload"
  darwin_user_directory_definition="$(
    declare -f isolated_app_darwin_user_directory
  )"
  darwin_metadata_reader_definition="$(
    declare -f isolated_app_darwin_webkit_temp_shell_metadata
  )"
  isolated_app_darwin_user_directory() {
    case "${1:-}" in
      cache) printf '%s\n' "$legacy_cache_root" ;;
      temp) printf '%s\n' "$legacy_temp_root" ;;
      *) return 1 ;;
    esac
  }
  isolated_app_darwin_webkit_temp_shell_metadata() {
    [[ "${1:-}" == "$legacy_temp_gpu" ]] || return 2
    printf '%s|700|1048576|folders\n' "$(/usr/bin/id -u)"
  }
  if legacy_notice="$(isolated_app_cleanup_manifest \
    "$legacy_finalized_manifest" "$legacy_finalized_owner" 2>&1)"; then
    legacy_cleanup_status=0
  else
    legacy_cleanup_status=$?
  fi
  eval "$darwin_user_directory_definition"
  eval "$darwin_metadata_reader_definition"
  [[ "$legacy_cleanup_status" -eq 0 ]] \
    || fail "schema-4 finalized cleanup failed after retiring its manifest"
  [[ ! -e "$legacy_finalized_owner" && ! -e "$legacy_cache_gpu" \
    && -d "$legacy_temp_gpu" && -e "$reservation_manifest" ]] \
    || fail "schema-4 cleanup did not retire exact Darwin C state and only its authority"
  [[ "$legacy_notice" == *"retained 1 empty OS-managed WebKit temp shell(s) (GPU)"* ]] \
    || fail "full cleanup did not wire retained-shell facts to its operator notice"
  /bin/rmdir "$legacy_temp_gpu"
  isolated_app_validate_reservation "$reservation_manifest" "$reservation_owner" \
    || fail "schema-4 finalized cleanup damaged current schema-6 authority"
  pass "schema-4 finalized cleanup uses getconf C and best-effort retained-shell reporting"

  reservation_darwin_gpu="$(isolated_app_manifest_value \
    "$reservation_manifest" darwinWebKitCacheGPUPath)"
  /usr/bin/plutil -replace darwinWebKitCacheGPUPath \
    -string "$FIXTURE_ROOT/tampered-darwin-cache" -- "$reservation_manifest"
  if isolated_app_validate_reservation \
    "$reservation_manifest" "$reservation_owner" >/dev/null 2>&1; then
    fail "reservation validation accepted a tampered Darwin WebKit coordinate"
  fi
  /usr/bin/plutil -replace darwinWebKitCacheGPUPath \
    -string "$reservation_darwin_gpu" -- "$reservation_manifest"
  isolated_app_validate_reservation "$reservation_manifest" "$reservation_owner" \
    || fail "restoring a pinned Darwin WebKit coordinate did not restore authority"
  pass "Darwin WebKit manifest-coordinate tampering fails closed"

  reservation_darwin_temp_networking="$(isolated_app_manifest_value \
    "$reservation_manifest" darwinWebKitTempNetworkingPath)"
  TEST_DARWIN_TEMP_PATH="$reservation_darwin_temp_networking"
  /bin/mkdir "$reservation_darwin_temp_networking"
  printf 'unexpected temp payload\n' >"$reservation_darwin_temp_networking/payload"
  if isolated_app_cleanup_manifest \
    "$reservation_manifest" "$reservation_owner" >/dev/null 2>&1; then
    fail "manifested cleanup accepted a non-empty Darwin WebKit temp shell"
  fi
  [[ -e "$reservation_manifest" && -d "$reservation_darwin_temp_networking" ]] \
    || fail "failed Darwin temp-shell validation retired cleanup authority or OS state"
  /bin/rm -R -- "$reservation_darwin_temp_networking"
  TEST_DARWIN_TEMP_PATH=""
  isolated_app_validate_reservation "$reservation_manifest" "$reservation_owner" \
    || fail "Darwin temp-shell rejection damaged cleanup authority"
  pass "unexpected Darwin T state preserves both the shell and cleanup authority"
  if isolated_app_verify_bundle_from_manifest \
    "$reservation_manifest" "$reservation_owner" >/dev/null 2>&1; then
    fail "bundle verification accepted an unfinalized cleanup reservation"
  fi
  pass "an unfinalized reservation grants cleanup authority but never launch authority"

  /bin/mkdir "$reservation_support" "${reservation_app%.app}.partial.app"
  final_partial="$(isolated_app_manifest_partial_path "$reservation_manifest" final)"
  printf 'interrupted finalization\n' >"$final_partial"
  reservation_preferences="$(isolated_app_manifest_value \
    "$reservation_manifest" preferencesPath)"
  /usr/bin/plutil -replace preferencesPath \
    -string "$FIXTURE_ROOT/tampered-preferences.plist" -- "$reservation_manifest"
  if isolated_app_validate_cleanup_manifest \
    "$reservation_manifest" "$reservation_owner" >/dev/null 2>&1; then
    fail "cleanup validation accepted a reservation with tampered derived coordinates"
  fi
  if isolated_app_cleanup_manifest \
    "$reservation_manifest" "$reservation_owner" >/dev/null 2>&1; then
    fail "cleanup mutated state under a tampered reservation"
  fi
  [[ -e "$reservation_manifest" && -d "$reservation_support" \
    && -d "${reservation_app%.app}.partial.app" && -e "$final_partial" ]] \
    || fail "tamper rejection changed reservation-owned state"
  /usr/bin/plutil -replace preferencesPath -string "$reservation_preferences" \
    -- "$reservation_manifest"
  owner_unknown="$reservation_owner/unexpected-owner-child"
  printf 'not cleanup-owned\n' >"$owner_unknown"
  if isolated_app_cleanup_manifest "$reservation_manifest" "$reservation_owner" \
    >/dev/null 2>&1; then
    fail "manifested cleanup hid an unknown owner-capsule child"
  fi
  [[ -e "$reservation_manifest" && -e "$owner_unknown" ]] \
    || fail "unknown-child rejection retired cleanup authority or foreign bytes"
  /bin/rm -- "$owner_unknown"
  owner_finder="$reservation_owner/.DS_Store"
  # A live Finder can beat this fixture to the name (it did on a desktop
  # session, 2026-11-27). Its real view-state file is exactly the case the
  # cleanup tolerates below, so make room for the hostile directory instead of
  # failing the suite on the host's own metadata.
  if [[ -f "$owner_finder" && ! -L "$owner_finder" ]]; then
    /bin/rm -- "$owner_finder"
  fi
  /bin/mkdir "$owner_finder"
  if isolated_app_cleanup_manifest "$reservation_manifest" "$reservation_owner" \
    >/dev/null 2>&1; then
    fail "manifested cleanup accepted a directory named like Finder metadata"
  fi
  [[ -e "$reservation_manifest" && -d "$owner_finder" ]] \
    || fail "Finder-named directory rejection retired cleanup authority or its bytes"
  /bin/rmdir -- "$owner_finder"
  # Finder may write view state into the capsule while a run is in flight.
  printf 'finder view state\n' >"$owner_finder"
  isolated_app_cleanup_manifest "$reservation_manifest" "$reservation_owner" \
    || fail "valid reservation cleanup failed"
  reservation_partial="$(isolated_app_manifest_partial_path \
    "$reservation_manifest" reservation)"
  [[ ! -e "$reservation_owner" && ! -e "$reservation_manifest" \
    && ! -e "$reservation_support" && ! -e "${reservation_app%.app}.partial.app" \
    && ! -e "$reservation_partial" && ! -e "$final_partial" ]] \
    || fail "reservation cleanup left partial or profile residue"
  pass "reservation cleanup rejects tampering and retires only its exact partial capsule"

  interrupted_owner="$FIXTURE_ROOT/interrupted-reservation-owner"
  interrupted_manifest="$interrupted_owner/identity.plist"
  interrupted_partial="$(isolated_app_manifest_partial_path \
    "$interrupted_manifest" reservation)"
  /bin/mkdir "$interrupted_owner"
  printf 'interrupted reservation publication\n' >"$interrupted_partial"
  interrupted_unknown="$interrupted_owner/unexpected-child"
  printf 'not cleanup-owned\n' >"$interrupted_unknown"
  if isolated_app_cleanup_manifest "$interrupted_manifest" "$interrupted_owner" \
    >/dev/null 2>&1; then
    fail "missing-manifest cleanup hid an unknown owner-capsule child"
  fi
  [[ -e "$interrupted_partial" && -e "$interrupted_unknown" ]] \
    || fail "missing-manifest census mutated bytes before rejecting an unknown child"
  /bin/rm -- "$interrupted_unknown"
  printf 'finder view state\n' >"$interrupted_owner/.DS_Store"
  isolated_app_cleanup_manifest "$interrupted_manifest" "$interrupted_owner" \
    || fail "cleanup could not retire a lone interrupted reservation temporary"
  [[ ! -e "$interrupted_owner" && ! -e "$interrupted_partial" ]] \
    || fail "interrupted reservation cleanup left a partial manifest"

  orphan_owner="$FIXTURE_ROOT/missing-authority-owner"
  orphan_manifest="$orphan_owner/identity.plist"
  orphan_partial="$orphan_owner/PensieveOrphan.partial.app"
  /bin/mkdir -p "$orphan_partial"
  if isolated_app_cleanup_manifest "$orphan_manifest" "$orphan_owner" \
    >/dev/null 2>&1; then
    fail "cleanup accepted staged residue without cleanup authority"
  fi
  [[ -d "$orphan_partial" ]] \
    || fail "missing-authority cleanup mutated an unauthenticated partial bundle"
  /bin/rm -R -- "$orphan_owner"
  pass "owner-capsule census preserves authority and partials until every child is known"
}

# Source provenance is exercised in a disposable repository with the complete
# runtime-input shape consumed by build-provenance.sh. Smoke-harness edits are
# deliberately outside that shape.
/bin/mkdir -p \
  "$PROVENANCE_REPO/scripts/lib" \
  "$PROVENANCE_REPO/Pensieve/Sources" \
  "$PROVENANCE_REPO/Pensieve/Resources" \
  "$PROVENANCE_REPO/Pensieve/scripts" \
  "$PROVENANCE_REPO/Pensieve/Vendor/codescribe-ffi/release"
printf '%s\n' '0.0.0' >"$PROVENANCE_REPO/VERSION"
cat >"$PROVENANCE_REPO/Pensieve/Package.swift" <<'SWIFT'
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
  name: "Fixture",
  targets: [.target(name: "Fixture", path: "Sources")]
)
SWIFT
printf '%s\n' '{"pins":[],"version":2}' >"$PROVENANCE_REPO/Pensieve/Package.resolved"
printf '%s\n' '// committed product source' >"$PROVENANCE_REPO/Pensieve/Sources/Fixture.swift"
printf '%s\n' 'resource' >"$PROVENANCE_REPO/Pensieve/Resources/Fixture.txt"
/usr/bin/plutil -create xml1 -- \
  "$PROVENANCE_REPO/Pensieve/Resources/Pensieve.entitlements"
/usr/libexec/PlistBuddy \
  -c 'Add :com.apple.security.device.audio-input bool true' \
  "$PROVENANCE_REPO/Pensieve/Resources/Pensieve.entitlements" >/dev/null
printf '%s\n' '# package script fixture' >"$PROVENANCE_REPO/Pensieve/scripts/fixture.sh"
printf '%s\n' '# release recipe fixture' >"$PROVENANCE_REPO/scripts/build-release.sh"
/bin/cp "$SCRIPT_DIR/lib/build-provenance.sh" \
  "$PROVENANCE_REPO/scripts/lib/build-provenance.sh"
printf '%s\n' '# bundle identity recipe fixture' \
  >"$PROVENANCE_REPO/scripts/lib/bundle-identity.sh"
printf '%s\n' '# build keychain recipe fixture' \
  >"$PROVENANCE_REPO/scripts/lib/build-keychain.sh"
printf '%s\n' '# rpath recipe fixture' >"$PROVENANCE_REPO/scripts/lib/rpath-hygiene.sh"
printf '%s\n' '# landing page recipe fixture' >"$PROVENANCE_REPO/scripts/lib/landing-page.sh"
printf '%s\n' 'int codescribe_ffi_input(void) { return 1; }' \
  | /usr/bin/clang -dynamiclib -x c \
    -o "$PROVENANCE_REPO/Pensieve/Vendor/codescribe-ffi/release/libcodescribe_ffi.dylib" - \
  || fail "could not compile the codescribe runtime-input FFI fixture"
/usr/bin/git -C "$PROVENANCE_REPO" init -q
/usr/bin/git -C "$PROVENANCE_REPO" add .
/usr/bin/git -C "$PROVENANCE_REPO" \
  -c user.name='Pensieve Fixture' \
  -c user.email='fixture@invalid.example' \
  -c commit.gpgsign=false \
  commit -q -m 'fixture source'
SOURCE_COMMIT="$(/usr/bin/git -C "$PROVENANCE_REPO" rev-parse HEAD)"
make_source_fixture
/bin/mkdir -p "$OWNER_ROOT"

# Pin the dependency-checkout boundary itself. Git status is intentionally
# blind to assume-unchanged entries; the provenance helper must still compare
# compiler-visible bytes and symlink targets with the exact tree objects.
DEPENDENCY_CHECKOUT="$FIXTURE_ROOT/dependency-checkout"
/bin/mkdir -p "$DEPENDENCY_CHECKOUT"
printf '%s\n' 'committed dependency bytes' >"$DEPENDENCY_CHECKOUT/source.swift"
/bin/ln -s source.swift "$DEPENDENCY_CHECKOUT/current.swift"
/usr/bin/git -C "$DEPENDENCY_CHECKOUT" init -q
/usr/bin/git -C "$DEPENDENCY_CHECKOUT" add .
/usr/bin/git -C "$DEPENDENCY_CHECKOUT" \
  -c user.name='Pensieve Fixture' \
  -c user.email='fixture@invalid.example' \
  -c commit.gpgsign=false \
  commit -q -m 'dependency fixture'
build_provenance_git_checkout_digest "$DEPENDENCY_CHECKOUT" >/dev/null \
  || fail "a clean dependency checkout failed exact-byte provenance"
/usr/bin/git -C "$DEPENDENCY_CHECKOUT" update-index --assume-unchanged source.swift
printf '%s\n' 'hidden replacement bytes' >"$DEPENDENCY_CHECKOUT/source.swift"
if build_provenance_git_checkout_digest "$DEPENDENCY_CHECKOUT" >/dev/null 2>&1; then
  fail "dependency bytes hidden by assume-unchanged passed exact checkout provenance"
fi
/usr/bin/git -C "$DEPENDENCY_CHECKOUT" update-index --no-assume-unchanged source.swift
/usr/bin/git -C "$DEPENDENCY_CHECKOUT" checkout -q -- source.swift
/usr/bin/git -C "$DEPENDENCY_CHECKOUT" update-index --assume-unchanged current.swift
/bin/rm "$DEPENDENCY_CHECKOUT/current.swift"
/bin/ln -s missing.swift "$DEPENDENCY_CHECKOUT/current.swift"
if build_provenance_git_checkout_digest "$DEPENDENCY_CHECKOUT" >/dev/null 2>&1; then
  fail "dependency symlink hidden by assume-unchanged passed exact checkout provenance"
fi
/usr/bin/git -C "$DEPENDENCY_CHECKOUT" update-index --no-assume-unchanged current.swift
/usr/bin/git -C "$DEPENDENCY_CHECKOUT" checkout -q -- current.swift
pass "dependency checkout provenance ignores Git clean bits and seals real bytes and symlinks"

isolated_app_assert_supported_source_bundle "$SOURCE_APP" \
  || fail "the canonical non-sandboxed source shape was rejected"

WRONG_SOURCE_ID_APP="$FIXTURE_ROOT/wrong-source-id.app"
/usr/bin/ditto "$SOURCE_APP" "$WRONG_SOURCE_ID_APP"
isolated_app_plist_set_string \
  "$WRONG_SOURCE_ID_APP/Contents/Info.plist" CFBundleIdentifier \
  io.vetcoders.pensieve.manual.r00000000000000000000000000000000
/usr/bin/codesign --force --sign - --timestamp=none --options runtime \
  "$WRONG_SOURCE_ID_APP" >/dev/null 2>&1
if isolated_app_assert_supported_source_bundle "$WRONG_SOURCE_ID_APP" \
  >/dev/null 2>&1; then
  fail "an already rewritten smoke identity was accepted as a source bundle"
fi

SANDBOX_SOURCE_APP="$FIXTURE_ROOT/sandbox-source.app"
SANDBOX_ENTITLEMENTS="$FIXTURE_ROOT/sandbox-entitlements.plist"
/usr/bin/ditto "$SOURCE_APP" "$SANDBOX_SOURCE_APP"
/usr/bin/plutil -create xml1 -- "$SANDBOX_ENTITLEMENTS"
/usr/libexec/PlistBuddy -c 'Add :com.apple.security.app-sandbox bool true' \
  "$SANDBOX_ENTITLEMENTS" >/dev/null
/usr/bin/codesign --force --sign - --timestamp=none --options runtime \
  --entitlements "$SANDBOX_ENTITLEMENTS" \
  "$SANDBOX_SOURCE_APP/Contents/MacOS/Pensieve" >/dev/null 2>&1
/usr/bin/codesign --force --sign - --timestamp=none --options runtime \
  --entitlements "$SANDBOX_ENTITLEMENTS" "$SANDBOX_SOURCE_APP" >/dev/null 2>&1
SANDBOX_ACTUAL_ENTITLEMENTS="$FIXTURE_ROOT/sandbox-actual-entitlements.plist"
/usr/bin/codesign -d --entitlements :- \
  "$SANDBOX_SOURCE_APP/Contents/MacOS/Pensieve" \
  >"$SANDBOX_ACTUAL_ENTITLEMENTS" 2>/dev/null \
  || fail "could not read the sandbox fixture's actual main-executable entitlements"
[[ "$(/usr/libexec/PlistBuddy \
  -c 'Print :com.apple.security.app-sandbox' "$SANDBOX_ACTUAL_ENTITLEMENTS")" == "true" ]] \
  || fail "the sandbox fixture main executable was not actually sandboxed"
if isolated_app_assert_supported_source_bundle "$SANDBOX_SOURCE_APP" \
  >/dev/null 2>&1; then
  fail "a sandboxed App Store source was accepted by the Developer ID cleanup lane"
fi
pass "source staging accepts only canonical non-sandboxed Pensieve product bundles"

# An ad-hoc or foreign source is rejected before any historical/dirty override
# can be considered. Self-integrity is tested independently so CI does not need
# access to the operator's Developer ID key.
isolated_app_verify_embedded_provenance "$SOURCE_APP" \
  || fail "self-consistent embedded provenance was rejected"

# A mounted DMG under mktemp is commonly named through `/var`, while `pwd -P`
# resolves that same path through `/private/var`. Auxiliary provenance must be
# a property of the bundle bytes, not of the spelling used to reach them.
SOURCE_ALIAS_PARENT="$FIXTURE_ROOT/source-alias"
/bin/ln -s "$FIXTURE_ROOT/source" "$SOURCE_ALIAS_PARENT"
SOURCE_AUXILIARY_DIGEST="$(build_provenance_bundle_auxiliary_digest \
  "$SOURCE_APP" \
  "$SOURCE_APP/Contents/MacOS/Pensieve" \
  "$SOURCE_APP/Contents/Frameworks/libcodescribe_ffi.dylib")" \
  || fail "could not hash the canonical source-bundle spelling"
ALIAS_AUXILIARY_DIGEST="$(build_provenance_bundle_auxiliary_digest \
  "$SOURCE_ALIAS_PARENT/Pensieve.app" \
  "$SOURCE_ALIAS_PARENT/Pensieve.app/Contents/MacOS/Pensieve" \
  "$SOURCE_ALIAS_PARENT/Pensieve.app/Contents/Frameworks/libcodescribe_ffi.dylib")" \
  || fail "could not hash the aliased source-bundle spelling"
[[ "$ALIAS_AUXILIARY_DIGEST" == "$SOURCE_AUXILIARY_DIGEST" ]] \
  || fail "filesystem aliases changed the sealed auxiliary bundle digest"
pass "bundle provenance is invariant across canonical and aliased paths"

# `xcrun stapler` adds one exact Apple-owned ticket at Contents/CodeResources
# after signing. It must not look like product drift, while the similarly named
# resources directory and every other app-owned payload remain sealed.
STAPLED_SHAPE_APP="$FIXTURE_ROOT/stapled-shape.app"
/usr/bin/ditto "$SOURCE_APP" "$STAPLED_SHAPE_APP"
printf '%s\n' 'opaque synthetic stapler ticket' \
  >"$STAPLED_SHAPE_APP/Contents/CodeResources"
isolated_app_verify_embedded_provenance "$STAPLED_SHAPE_APP" \
  || fail "the exact Apple stapler-ticket path invalidated embedded provenance"
printf '%s\n' 'tampered app resource' \
  >"$STAPLED_SHAPE_APP/Contents/Resources/Fixture.txt"
if isolated_app_verify_embedded_provenance "$STAPLED_SHAPE_APP" >/dev/null 2>&1; then
  fail "stapler-ticket normalization also excluded an app-owned resource"
fi
pass "provenance normalizes only the exact Apple stapler ticket"

if isolated_app_assert_source_provenance \
  "$PROVENANCE_REPO" "$SOURCE_APP" 1 1 >/dev/null 2>&1; then
  fail "an ad-hoc source passed the fixed TeamIdentifier gate"
fi
pass "source provenance rejects ad-hoc/foreign signing before all overrides"

MISSING_MANIFEST_APP="$FIXTURE_ROOT/missing-manifest.app"
/usr/bin/ditto "$SOURCE_APP" "$MISSING_MANIFEST_APP"
/bin/rm -f "$(build_provenance_bundle_manifest_path "$MISSING_MANIFEST_APP")"
if isolated_app_verify_embedded_provenance "$MISSING_MANIFEST_APP" >/dev/null 2>&1; then
  fail "a source without embedded provenance passed self-integrity"
fi
pass "missing embedded provenance is never accepted"

WRONG_PAYLOAD_APP="$FIXTURE_ROOT/wrong-payload.app"
/usr/bin/ditto "$SOURCE_APP" "$WRONG_PAYLOAD_APP"
printf '%s\n' 'int main(void) { return 9; }' \
  | /usr/bin/clang -x c -o "$WRONG_PAYLOAD_APP/Contents/MacOS/Pensieve" - \
  || fail "could not replace the copied executable fixture"
if isolated_app_verify_embedded_provenance "$WRONG_PAYLOAD_APP" >/dev/null 2>&1; then
  fail "copied provenance accepted different executable bytes"
fi
pass "copied provenance cannot authenticate a different executable"

WRONG_FFI_APP="$FIXTURE_ROOT/wrong-ffi.app"
/usr/bin/ditto "$SOURCE_APP" "$WRONG_FFI_APP"
printf '%s\n' 'int codescribe_fixture(void) { return 9; }' \
  | /usr/bin/clang -dynamiclib -x c \
    -o "$WRONG_FFI_APP/Contents/Frameworks/libcodescribe_ffi.dylib" - \
  || fail "could not replace the copied Codescribe fixture"
if ffi_verification="$(isolated_app_verify_embedded_provenance "$WRONG_FFI_APP" 2>&1)"; then
  fail "copied provenance accepted different Codescribe FFI bytes"
fi
[[ "$ffi_verification" == *"embedded codescribe-ffi payload does not match the manifest"* ]] \
  || fail "unexpected error while verifying the substituted Codescribe FFI: $ffi_verification"
pass "copied provenance cannot authenticate a different Codescribe FFI payload"

NORMALIZED_BEFORE="$(build_provenance_normalized_macho_digest \
  "$SOURCE_APP/Contents/MacOS/Pensieve")"
NORMALIZED_APP="$FIXTURE_ROOT/normalized-rename.app"
/usr/bin/ditto "$SOURCE_APP" "$NORMALIZED_APP"
/bin/mv "$NORMALIZED_APP/Contents/MacOS/Pensieve" \
  "$NORMALIZED_APP/Contents/MacOS/PensieveRenamed"
isolated_app_plist_set_string \
  "$NORMALIZED_APP/Contents/Info.plist" CFBundleExecutable PensieveRenamed
/usr/bin/codesign --force --sign - --timestamp=none --options runtime \
  --entitlements "$SOURCE_ENTITLEMENTS" \
  "$NORMALIZED_APP/Contents/MacOS/PensieveRenamed" >/dev/null 2>&1
/usr/bin/codesign --force --sign - --timestamp=none --options runtime \
  --entitlements "$SOURCE_ENTITLEMENTS" "$NORMALIZED_APP" >/dev/null 2>&1
NORMALIZED_AFTER="$(build_provenance_normalized_macho_digest \
  "$NORMALIZED_APP/Contents/MacOS/PensieveRenamed")"
[[ "$NORMALIZED_BEFORE" == "$NORMALIZED_AFTER" ]] \
  || fail "identity rename/re-sign changed the normalized payload digest"
isolated_app_verify_embedded_provenance "$NORMALIZED_APP" \
  || fail "embedded provenance did not survive identity rename/re-sign"
pass "normalized payload provenance survives executable rename and re-signing"

# The trusted lane needs an identity this session can actually SIGN with, which
# is not what `security find-identity` answers: the Developer ID certificate is
# public and stays listed out of a LOCKED keychain, because only the private key
# is sealed. Qualifying the lane on the listing alone is exactly how `make gates`
# died on "could not sign the main source fixture" over SSH — the identity lives
# in the dedicated build keychain, which build-release.sh unlocks, and the gates
# run long before any release lane does.
#
# So: unlock first (opportunistic and non-fatal — this is a test suite, not the
# release gate), then qualify on a real trial signature.
#
# But the certless override is decided BEFORE any of that. A run that has
# declared it wants no certificate must not reach the operator's real security
# session at all — no keychain unlock, no identity listing, no `security` call
# whatsoever. Unlocking first and only then noticing the flag left an explicitly
# certificate-free run mutating the state of a real keychain for nothing.
#
# The unlock stays unconditional on the branch that can still enter the trusted
# lane: unlock_build_keychain already returns 0 when no dedicated build keychain
# exists, so an extra existence check here would only duplicate its contract.
TEST_TRUSTED_LANE_KEYCHAIN_UNLOCKS=0
TEST_TRUSTED_LANE_IDENTITY_LOOKUPS=0
if [[ "${PENSIEVE_TEST_FORCE_CERTLESS:-0}" == "1" ]]; then
  # The cleanup/profile assertions deliberately have no certificate dependency.
  # This test-only lane keeps them runnable on a developer machine that happens
  # to have a Developer ID identity while provenance/staging is reviewed apart.
  TRUSTED_SIGNING_IDENTITY=""
  printf '[isolated-app test] PENSIEVE_TEST_FORCE_CERTLESS=1 — certless lane, the build keychain and signing identity stay untouched\n'
else
  BUILD_KEYCHAIN_UNLOCK_STATUS=0
  TEST_TRUSTED_LANE_KEYCHAIN_UNLOCKS=$((TEST_TRUSTED_LANE_KEYCHAIN_UNLOCKS + 1))
  unlock_build_keychain || BUILD_KEYCHAIN_UNLOCK_STATUS=$?
  if (( BUILD_KEYCHAIN_UNLOCK_STATUS == 0 )); then
    printf '[isolated-app test] build keychain unlocked (or absent) for this session\n'
  else
    printf '[isolated-app test] build keychain not unlocked (status %d) — signing may be unavailable\n' \
      "$BUILD_KEYCHAIN_UNLOCK_STATUS"
  fi

  TEST_TRUSTED_LANE_IDENTITY_LOOKUPS=$((TEST_TRUSTED_LANE_IDENTITY_LOOKUPS + 1))
  TRUSTED_SIGNING_IDENTITY="$(/usr/bin/security find-identity -v -p codesigning 2>/dev/null \
    | /usr/bin/awk -F'"' -v team="($ISOLATED_APP_TRUSTED_TEAM_IDENTIFIER)" \
      'index($0, team) && /Developer ID Application:/ { print $2; exit }')"
fi

# The counters record what actually ran, not what the source looks like: moving
# either call back in front of the flag check fails this assertion instead of
# silently touching the operator's keychain again. Both `security` invocations
# on this path — the unlock inside unlock_build_keychain and the find-identity
# listing above — are covered, and they are the only two the certless lane could
# ever reach.
if [[ "${PENSIEVE_TEST_FORCE_CERTLESS:-0}" == "1" ]]; then
  (( TEST_TRUSTED_LANE_KEYCHAIN_UNLOCKS == 0 )) \
    || fail "the certless lane unlocked the real build keychain"
  (( TEST_TRUSTED_LANE_IDENTITY_LOOKUPS == 0 )) \
    || fail "the certless lane listed the real signing identities"
  [[ -z "$TRUSTED_SIGNING_IDENTITY" ]] \
    || fail "the certless lane resolved a trusted signing identity"
  pass "the certless lane reaches no security call at all"
else
  (( TEST_TRUSTED_LANE_KEYCHAIN_UNLOCKS == 1 && TEST_TRUSTED_LANE_IDENTITY_LOOKUPS == 1 )) \
    || fail "the trusted lane did not resolve its identity exactly once"
  pass "the trusted lane resolves its identity behind exactly one keychain unlock"
fi

if [[ -n "$TRUSTED_SIGNING_IDENTITY" ]]; then
  # The trial signature. A throwaway Mach-O, `--timestamp=none` so nothing
  # reaches the network, and the failure is reported and DOWNGRADED to the
  # existing certless lane rather than failing the suite: a machine that lists
  # an identity it cannot use is a machine without one, as far as these
  # assertions are concerned. `security find-identity` said yes; only codesign
  # can say it meant it.
  #
  # This is not a new prompt surface — the trusted lane already drives codesign
  # with this identity dozens of times. It only moves the first attempt to a
  # cheap, self-describing place. Over SSH codesign fails closed with
  # errSecInternalComponent; in a GUI session where a panel could appear,
  # cancelling it now downgrades to the skip lane instead of failing a gate.
  SIGNING_PROBE="$FIXTURE_ROOT/signing-probe"
  SIGNING_PROBE_ERROR=""
  printf '%s\n' 'int main(void) { return 0; }' \
    | /usr/bin/clang -x c -o "$SIGNING_PROBE" - \
    || fail "could not compile the signing-capability probe"
  if ! SIGNING_PROBE_ERROR="$(/usr/bin/codesign --force --sign "$TRUSTED_SIGNING_IDENTITY" \
    --timestamp=none "$SIGNING_PROBE" 2>&1)"; then
    printf '[isolated-app test SKIP] %s\n' \
      "Developer ID identity [$TRUSTED_SIGNING_IDENTITY] is listed but cannot sign in this session: ${SIGNING_PROBE_ERROR//$'\n'/ | }"
    TRUSTED_SIGNING_IDENTITY=""
  fi
  /bin/rm -f "$SIGNING_PROBE"
fi
if [[ -n "$TRUSTED_SIGNING_IDENTITY" ]]; then
  sign_source_fixture "$TRUSTED_SIGNING_IDENTITY"
  [[ "$(isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$SOURCE_APP")" == "$SOURCE_COMMIT" ]] \
    || fail "current clean trusted source provenance was rejected"
  pass "source provenance accepts the current clean trusted runtime input set"

  DEVELOPER_TO_ADHOC_APP="$FIXTURE_ROOT/normalized-developer-to-adhoc.app"
  DEVELOPER_NORMALIZED_BEFORE="$(build_provenance_normalized_macho_digest \
    "$SOURCE_APP/Contents/MacOS/Pensieve")"
  /usr/bin/ditto "$SOURCE_APP" "$DEVELOPER_TO_ADHOC_APP"
  /bin/mv "$DEVELOPER_TO_ADHOC_APP/Contents/MacOS/Pensieve" \
    "$DEVELOPER_TO_ADHOC_APP/Contents/MacOS/PensieveIsolated"
  isolated_app_plist_set_string \
    "$DEVELOPER_TO_ADHOC_APP/Contents/Info.plist" \
    CFBundleExecutable PensieveIsolated
  isolated_app_plist_set_string \
    "$DEVELOPER_TO_ADHOC_APP/Contents/Info.plist" \
    CFBundleIdentifier io.vetcoders.pensieve.manual.normalization
  /usr/bin/codesign --force --sign - --preserve-metadata=entitlements,flags,runtime \
    "$DEVELOPER_TO_ADHOC_APP" >/dev/null 2>&1 \
    || fail "could not ad-hoc re-sign the Developer ID normalization fixture"
  DEVELOPER_NORMALIZED_AFTER="$(build_provenance_normalized_macho_digest \
    "$DEVELOPER_TO_ADHOC_APP/Contents/MacOS/PensieveIsolated")"
  [[ "$DEVELOPER_NORMALIZED_BEFORE" == "$DEVELOPER_NORMALIZED_AFTER" ]] \
    || fail "Developer ID to ad-hoc re-signing changed the normalized payload digest"
  isolated_app_verify_embedded_provenance "$DEVELOPER_TO_ADHOC_APP" staged \
    || fail "embedded provenance did not survive Developer ID to ad-hoc re-signing"
  pass "normalized payload provenance survives Developer ID to ad-hoc re-signing"

  printf '%s\n' '// harness-only change' >"$PROVENANCE_REPO/scripts/ui-smoke.sh"
  [[ "$(isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$SOURCE_APP")" == "$SOURCE_COMMIT" ]] \
    || fail "harness-only dirt incorrectly invalidated runtime provenance"
  pass "harness-only dirt is outside the runtime-input freshness boundary"

  printf '%s\n' '// exact dirty runtime bytes' \
    >>"$PROVENANCE_REPO/Pensieve/Sources/Fixture.swift"
  refresh_source_provenance
  if isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$SOURCE_APP" >/dev/null 2>&1; then
    fail "dirty exact runtime bytes passed without the dirty override"
  fi
  [[ "$(isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$SOURCE_APP" 0 1 2>/dev/null)" == "$SOURCE_COMMIT" ]] \
    || fail "dirty override rejected the exact bytes sealed in the app"
  pass "dirty current bytes require an override and still match the sealed digest"

  /usr/bin/git -C "$PROVENANCE_REPO" checkout -q -- Pensieve/Sources/Fixture.swift
  if isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$SOURCE_APP" 0 1 >/dev/null 2>&1; then
    fail "a dirty-built artifact passed after the worktree returned to clean bytes"
  fi
  pass "dirty-build to clean-tree drift is rejected even with dirty override"

  refresh_source_provenance

  /usr/bin/git -C "$PROVENANCE_REPO" update-index \
    --assume-unchanged Pensieve/Sources/Fixture.swift
  printf '%s\n' '// mutation hidden from git status' \
    >>"$PROVENANCE_REPO/Pensieve/Sources/Fixture.swift"
  refresh_source_provenance
  if isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$SOURCE_APP" >/dev/null 2>&1; then
    fail "an assume-unchanged runtime mutation passed without the dirty override"
  fi
  [[ "$(isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$SOURCE_APP" 0 1 2>/dev/null)" == "$SOURCE_COMMIT" ]] \
    || fail "dirty override rejected exact runtime bytes hidden by assume-unchanged"
  HISTORICAL_DIRTY_APP="$FIXTURE_ROOT/historical-dirty.app"
  /usr/bin/ditto "$SOURCE_APP" "$HISTORICAL_DIRTY_APP"
  /usr/bin/git -C "$PROVENANCE_REPO" update-index \
    --no-assume-unchanged Pensieve/Sources/Fixture.swift
  /usr/bin/git -C "$PROVENANCE_REPO" checkout -q -- Pensieve/Sources/Fixture.swift
  refresh_source_provenance
  pass "byte-level provenance catches runtime mutations hidden by Git status"

  HISTORICAL_SOURCE_COMMIT="$SOURCE_COMMIT"
  printf '%s\n' '// committed runtime input after the source artifact' \
    >>"$PROVENANCE_REPO/Pensieve/Sources/Fixture.swift"
  /usr/bin/git -C "$PROVENANCE_REPO" add Pensieve/Sources/Fixture.swift
  /usr/bin/git -C "$PROVENANCE_REPO" \
    -c user.name='Pensieve Fixture' \
    -c user.email='fixture@invalid.example' \
    -c commit.gpgsign=false \
    commit -q -m 'newer fixture source'
  if isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$SOURCE_APP" >/dev/null 2>&1; then
    fail "a historical source artifact passed without the historical override"
  fi
  [[ "$(isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$SOURCE_APP" 1 0 2>/dev/null)" \
    == "$HISTORICAL_SOURCE_COMMIT" ]] \
    || fail "historical override rejected a self-consistent older source artifact"
  pass "historical override applies only to a real commit mismatch"
  if isolated_app_assert_source_provenance \
    "$PROVENANCE_REPO" "$HISTORICAL_DIRTY_APP" 1 1 >/dev/null 2>&1; then
    fail "historical override accepted an artifact not exact to its recorded commit"
  fi
  pass "historical dirty artifacts are rejected even with every override"

  SOURCE_COMMIT="$(/usr/bin/git -C "$PROVENANCE_REPO" rev-parse HEAD)"
  isolated_app_plist_set_string \
    "$SOURCE_APP/Contents/Info.plist" PensieveBuildCommit "$SOURCE_COMMIT"
  refresh_source_provenance
else
  pass "trusted-team success lane skipped because this session cannot sign with a Developer ID identity"
fi

BUNDLE_ID="$(isolated_app_generate_bundle_id manual)" \
  || fail "could not generate a manual identity"
SECOND_BUNDLE_ID="$(isolated_app_generate_bundle_id manual)" \
  || fail "could not generate a second manual identity"
[[ "$BUNDLE_ID" != "$SECOND_BUNDLE_ID" ]] \
  || fail "two isolated runs reused the same bundle identifier"
[[ "$BUNDLE_ID" == io.vetcoders.pensieve.manual.r* \
  && "$SECOND_BUNDLE_ID" == io.vetcoders.pensieve.manual.r* ]] \
  || fail "manual identities do not use the owned lane prefix"
pass "each invocation mints a distinct run-owned bundle identifier"

# Cleanup safety and daemon-race coverage must run on certificate-free CI too.
# Only source-team authentication and full manifest staging need Developer ID.
run_certless_cleanup_tests

KEYCHAIN_SERVICE="$BUNDLE_ID.completion-provider"
DISPLAY_NAME="Pensieve Manual Synthetic"
ISOLATED_APP_SIGNING_IDENTITY="-"

if [[ -z "$TRUSTED_SIGNING_IDENTITY" ]]; then
  printf '[isolated-app test SKIP] trusted source staging lane needs Developer ID\n'
  printf '[isolated-app test] all certificate-free synthetic checks passed\n'
  exit 0
fi

isolated_app_reserve_manifest \
  "$MANIFEST" "$OWNER_ROOT" "$SOURCE_APP" "$STAGED_APP" "$EXECUTABLE_NAME" \
  "$BUNDLE_ID" "$DISPLAY_NAME" "$SUPPORT_DIR" "$KEYCHAIN_SERVICE" "$SOURCE_COMMIT" \
  || fail "could not reserve cleanup authority before synthetic staging"
isolated_app_validate_reservation "$MANIFEST" "$OWNER_ROOT" \
  || fail "synthetic cleanup reservation did not validate"
if isolated_app_verify_bundle_from_manifest "$MANIFEST" "$OWNER_ROOT" \
  >/dev/null 2>&1; then
  fail "pre-staging reservation was accepted as launch authority"
fi
/bin/mkdir "$SUPPORT_DIR"
isolated_app_stage_bundle \
  "$SOURCE_APP" "$STAGED_APP" "$EXECUTABLE_NAME" "$BUNDLE_ID" "$EXECUTABLE_NAME" \
  "$DISPLAY_NAME" "$SUPPORT_DIR" "$KEYCHAIN_SERVICE" "$PROVENANCE_REPO" 0 0 \
  || fail "staging the synthetic fixture failed"

STAGED_PLIST="$STAGED_APP/Contents/Info.plist"
assert_plist_value "$STAGED_PLIST" CFBundleExecutable "$EXECUTABLE_NAME"
assert_plist_value "$STAGED_PLIST" CFBundleIdentifier "$BUNDLE_ID"
assert_plist_value "$STAGED_PLIST" CFBundleName "$EXECUTABLE_NAME"
assert_plist_value "$STAGED_PLIST" CFBundleDisplayName "$DISPLAY_NAME"
assert_plist_value "$STAGED_PLIST" LSEnvironment.PENSIEVE_SUPPORT_DIR "$SUPPORT_DIR"
assert_plist_value \
  "$STAGED_PLIST" LSEnvironment.PENSIEVE_KEYCHAIN_SERVICE "$KEYCHAIN_SERVICE"
[[ -x "$STAGED_APP/Contents/MacOS/$EXECUTABLE_NAME" ]] \
  || fail "renamed executable is missing"
[[ ! -e "$STAGED_APP/Contents/MacOS/Pensieve" ]] \
  || fail "the old executable name survived staging"
/usr/bin/codesign --verify --deep --strict "$STAGED_APP" >/dev/null 2>&1 \
  || fail "the staged fixture did not pass strict signature verification"
[[ "$(codesign_entitlements_json "$STAGED_APP")" \
  == "$(codesign_entitlements_json "$SOURCE_APP")" ]] \
  || fail "staging did not preserve the source entitlements"
assert_hardened_runtime "$SOURCE_APP" || fail "source fixture has no hardened runtime flag"
assert_hardened_runtime "$STAGED_APP" || fail "staging dropped the hardened runtime flag"
pass "identity and environment were rewritten while entitlements and hardened runtime were preserved"

/usr/bin/plutil -replace CFBundleDisplayName -string 'Mismatched Reservation Display' \
  -- "$STAGED_PLIST"
if isolated_app_finalize_manifest "$MANIFEST" "$OWNER_ROOT" >/dev/null 2>&1; then
  fail "finalization accepted a staged bundle whose coordinates differ from its reservation"
fi
isolated_app_validate_reservation "$MANIFEST" "$OWNER_ROOT" \
  || fail "failed finalization damaged the authoritative reservation"
[[ ! -e "$(isolated_app_manifest_partial_path "$MANIFEST" final)" ]] \
  || fail "failed finalization left a partial full manifest"
/usr/bin/plutil -replace CFBundleDisplayName -string "$DISPLAY_NAME" -- "$STAGED_PLIST"
isolated_app_sign_bundle "$STAGED_APP" \
  || fail "could not restore the staged signature after mismatch testing"
isolated_app_finalize_manifest "$MANIFEST" "$OWNER_ROOT" \
  || fail "could not atomically finalize the synthetic identity manifest"
[[ "$(isolated_app_manifest_value "$MANIFEST" manifestState)" == "finalized" ]] \
  || fail "finalized cleanup authority still advertises reservation state"
isolated_app_verify_bundle_from_manifest "$MANIFEST" "$OWNER_ROOT" \
  || fail "manifest verification rejected the correctly staged fixture"
pass "identity.plist finalizes only after the staged bundle matches and authenticates"

AGENT_ACCOUNT="$(isolated_app_manifest_value "$MANIFEST" agentKeychainAccount)"
[[ "$AGENT_ACCOUNT" == "$ISOLATED_APP_AGENT_KEYCHAIN_ACCOUNT" ]] \
  || fail "agent credential cleanup account was not reserved"
/usr/bin/plutil -replace agentKeychainAccount -string arbitrary-account -- "$MANIFEST"
if isolated_app_validate_cleanup_manifest "$MANIFEST" "$OWNER_ROOT" >/dev/null 2>&1; then
  fail "tampered agent credential account granted cleanup authority"
fi
/usr/bin/plutil -replace agentKeychainAccount -string "$AGENT_ACCOUNT" -- "$MANIFEST"
PREVIOUS_MANIFEST="$OWNER_ROOT/schema-5.plist"
/bin/cp -p -- "$MANIFEST" "$PREVIOUS_MANIFEST"
/usr/bin/plutil -replace schemaVersion -integer 5 -- "$PREVIOUS_MANIFEST"
/usr/bin/plutil -remove agentKeychainAccount -- "$PREVIOUS_MANIFEST"
isolated_app_validate_cleanup_manifest "$PREVIOUS_MANIFEST" "$OWNER_ROOT" \
  || fail "schema-5 manifest lost its original cleanup authority"
if isolated_app_verify_bundle_from_manifest "$PREVIOUS_MANIFEST" "$OWNER_ROOT" >/dev/null 2>&1; then
  fail "schema-5 manifest authorized a new launch"
fi
/bin/rm -f -- "$PREVIOUS_MANIFEST"
pass "agent credentials have exact cleanup authority; schema-5 cannot launch"

LEGACY_MANIFEST="$OWNER_ROOT/legacy-schema-4.plist"
/bin/cp -p -- "$MANIFEST" "$LEGACY_MANIFEST"
downgrade_manifest_to_schema4 "$LEGACY_MANIFEST"
isolated_app_validate_cleanup_manifest "$LEGACY_MANIFEST" "$OWNER_ROOT" \
  || fail "an authentic schema-4 finalized manifest lost cleanup authority"
if isolated_app_verify_bundle_from_manifest "$LEGACY_MANIFEST" "$OWNER_ROOT" \
  >/dev/null 2>&1; then
  fail "a schema-4 finalized manifest was accepted as current launch authority"
fi
/usr/bin/plutil -remove manifestState -- "$LEGACY_MANIFEST"
if isolated_app_validate_cleanup_manifest "$LEGACY_MANIFEST" "$OWNER_ROOT" \
  >/dev/null 2>&1; then
  fail "legacy single-phase schema was accepted as cleanup authority"
fi
/bin/rm -f -- "$LEGACY_MANIFEST"
pass "schema-4 is cleanup-only and legacy single-phase manifests remain rejected"

MANIFEST_SOURCE_MAIN="$(isolated_app_manifest_value \
  "$MANIFEST" sourceMainExecutableNormalizedSHA256)"
/usr/bin/plutil -replace sourceMainExecutableNormalizedSHA256 \
  -string '0000000000000000000000000000000000000000000000000000000000000000' \
  -- "$MANIFEST"
if isolated_app_verify_bundle_from_manifest "$MANIFEST" "$OWNER_ROOT" \
  >/dev/null 2>&1; then
  fail "finalized manifest accepted a tampered source payload digest"
fi
/usr/bin/plutil -replace sourceMainExecutableNormalizedSHA256 \
  -string "$MANIFEST_SOURCE_MAIN" -- "$MANIFEST"
isolated_app_verify_bundle_from_manifest "$MANIFEST" "$OWNER_ROOT" \
  || fail "restored finalized manifest did not verify"
pass "finalized manifest tampering is rejected before runtime"

if isolated_app_assert_nonproduction_id "$ISOLATED_APP_PRODUCTION_BUNDLE_ID" \
  >/dev/null 2>&1; then
  fail "production bundle identifier passed the hard guard"
fi
if isolated_app_assert_owned_id "io.vetcoders.pensieve.manual.not-a-run-token" \
  >/dev/null 2>&1; then
  fail "an arbitrary non-production prefix lookalike passed the ownership guard"
fi
if isolated_app_assert_keychain_service \
  "$BUNDLE_ID" "$ISOLATED_APP_PRODUCTION_KEYCHAIN_SERVICE" >/dev/null 2>&1; then
  fail "the production Keychain service passed an isolated identity guard"
fi
PRODUCTION_TARGET="$OWNER_ROOT/ProductionTarget.app"
if isolated_app_stage_bundle \
  "$SOURCE_APP" "$PRODUCTION_TARGET" ProductFixture "$ISOLATED_APP_PRODUCTION_BUNDLE_ID" \
  ProductFixture ProductFixture "$SUPPORT_DIR" "$ISOLATED_APP_PRODUCTION_KEYCHAIN_SERVICE" \
  >/dev/null 2>&1; then
  fail "stage_bundle accepted the production identity"
fi
[[ ! -e "$PRODUCTION_TARGET" ]] \
  || fail "production guard ran only after creating a target bundle"
pass "production and unowned identities are rejected before staging mutates the destination"

OUTSIDE_SUPPORT="$FIXTURE_ROOT/outside/state"
OUTSIDE_TARGET="$OWNER_ROOT/OutsideOwner.app"
OUTSIDE_ID="$(isolated_app_generate_bundle_id smoke)"
if isolated_app_stage_bundle \
  "$SOURCE_APP" "$OUTSIDE_TARGET" OutsideOwner \
  "$OUTSIDE_ID" OutsideOwner OutsideOwner \
  "$OUTSIDE_SUPPORT" "$OUTSIDE_ID.completion-provider" \
  >/dev/null 2>&1; then
  fail "stage_bundle accepted a support directory outside the bundle owner"
fi
[[ ! -e "$OUTSIDE_TARGET" ]] \
  || fail "owner-parent guard ran only after creating a target bundle"
pass "bundle and support roots must share one isolated owner directory"

WRONG_OWNER="$FIXTURE_ROOT/wrong-owner"
if isolated_app_cleanup_identity \
  "$BUNDLE_ID" "$STAGED_APP" "$SUPPORT_DIR" "$KEYCHAIN_SERVICE" "$WRONG_OWNER" \
  >/dev/null 2>&1; then
  fail "cleanup_identity accepted paths outside its required owner root"
fi
[[ -d "$STAGED_APP" ]] \
  || fail "owner-root guard ran only after cleanup mutated the staged bundle"
pass "cleanup requires the exact isolated owner root before any mutation"

/bin/mkdir -p "${STAGED_APP%.app}.partial.app"
printf 'interrupted reservation\n' \
  >"$(isolated_app_manifest_partial_path "$MANIFEST" reservation)"
printf 'interrupted finalization\n' \
  >"$(isolated_app_manifest_partial_path "$MANIFEST" final)"
downgrade_manifest_to_schema4 "$MANIFEST"
isolated_app_validate_cleanup_manifest "$MANIFEST" "$OWNER_ROOT" \
  || fail "an authentic schema-4 finalized manifest could not authorize cleanup"
if isolated_app_verify_bundle_from_manifest "$MANIFEST" "$OWNER_ROOT" \
  >/dev/null 2>&1; then
  fail "schema-4 cleanup authority unexpectedly authorized launch"
fi
isolated_app_cleanup_manifest "$MANIFEST" "$OWNER_ROOT" \
  || fail "successful schema-4 finalized cleanup failed"
[[ ! -e "$STAGED_APP" && ! -e "${STAGED_APP%.app}.partial.app" \
  && ! -e "$SUPPORT_DIR" && ! -e "$MANIFEST" \
  && ! -e "$(isolated_app_manifest_partial_path "$MANIFEST" reservation)" \
  && ! -e "$(isolated_app_manifest_partial_path "$MANIFEST" final)" ]] \
  || fail "manifested cleanup left owned bundle/profile artifacts"
pass "schema-4 finalized cleanup retires its exact owned capsule without launch authority"

HOST_HEAD_AFTER="$(/usr/bin/git -C "$HOST_REPO_ROOT" rev-parse HEAD)"
HOST_STATUS_AFTER="$(
  /usr/bin/git -C "$HOST_REPO_ROOT" status --porcelain=v1 --untracked-files=all
)"
[[ "$HOST_HEAD_AFTER" == "$HOST_HEAD_BEFORE" ]] \
  || fail "fixture Git commands moved the host repository HEAD"
[[ "$HOST_STATUS_AFTER" == "$HOST_STATUS_BEFORE" ]] \
  || fail "fixture Git commands changed the host repository worktree or index"
pass "fixture Git repositories cannot mutate the host repository"

printf '[isolated-app test] all synthetic checks passed\n'
