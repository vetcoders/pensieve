#!/usr/bin/env bash
# Pensieve release pipeline:
#   swift build (release) → bundle/sign/notarize/staple .app →
#   build/sign/notarize/staple DMG.
#
# Reads credentials from ~/.keys/.notary.env:
#   NOTARY_APPLE_ID, NOTARY_TEAM_ID, NOTARY_PASSWORD (app-specific)
# Signing identity from ~/.keys/signing-identity.txt
#
# Outputs:
#   dist/Pensieve.app  (signed + hardened + stapled)
#   dist/Pensieve.dmg  (signed + notarized + stapled)
#   docs/index.html    (download-panel SHA-256 stamped from the DMG above —
#                       publishable lane only, commit it with the release)
#   GitHub Release     (publishable lane only: tag v<version>+<commit>, marked
#                       latest, so releases/latest/download/Pensieve.dmg is this DMG)
#
# Usage:
#   ./scripts/build-release.sh                 # local signed + notarized .app + DMG (publishes nothing)
#   ./scripts/build-release.sh --publish       # full pipeline + publish (docs/index.html + GitHub Release + shelf)
#   ./scripts/build-release.sh --publish-only  # publish existing verified notarized .app + DMG for HEAD
#   ./scripts/build-release.sh --no-notarize   # local-only signed build
#   ./scripts/build-release.sh --no-publish    # explicit local notarized .app + DMG (default)
#   ./scripts/build-release.sh --clean         # nuke dist/ first
#   ./scripts/build-release.sh --dmg-only      # only (re)build DMG from existing stapled .app
#   ./scripts/build-release.sh --no-dmg        # build + sign the .app only, skip the DMG step
#   ./scripts/build-release.sh --appstore      # Mac App Store lane: sandbox-signed .app + .pkg
#
# App Store lane (--appstore):
#   Signs with Pensieve.mas.entitlements (App Sandbox) and packages a .pkg via
#   productbuild. No notarization (App Review replaces it) and no DMG. Outputs
#   land in dist/mas/. Identities come from the environment:
#     PENSIEVE_MAS_APP_IDENTITY        (required) app signing identity, e.g.
#                                      "Apple Distribution: <Team> (<TEAMID>)"
#                                      or "3rd Party Mac Developer Application: …"
#     PENSIEVE_MAS_INSTALLER_IDENTITY  (optional) pkg signing identity, e.g.
#                                      "3rd Party Mac Developer Installer: …";
#                                      unset → unsigned pkg (local inspection only)
#     PENSIEVE_MAS_PROVISIONING_PROFILE (optional) path to the Mac App Store
#                                      .provisionprofile; embedded when present.
#                                      App Review REQUIRES it — without it the
#                                      .pkg is a dry-run artifact, not a submission.

set -euo pipefail

# ─── Resolve paths ────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
PKG_DIR="$REPO_ROOT/Pensieve"
DIST_DIR="$REPO_ROOT/dist"
APP_NAME="Pensieve"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
# DMG_PATH is derived later (x.y.z+slug needs VERSION + git HEAD resolved);
# DMG_STABLE_PATH keeps the fixed name docs/index.html downloads via
# releases/latest/download/Pensieve.dmg.
DMG_STABLE_PATH="$DIST_DIR/$APP_NAME.dmg"
DMG_VOLNAME="Pensieve"
VERSION_FILE="$REPO_ROOT/VERSION"
INFO_PLIST_SRC="$PKG_DIR/Resources/Info.plist"
ENTITLEMENTS_RELATIVE="Pensieve/Resources/Pensieve.entitlements"
ENTITLEMENTS="$REPO_ROOT/$ENTITLEMENTS_RELATIVE"
ICON_SRC="$PKG_DIR/Resources/$APP_NAME.icns"
ICON_RESOURCE="$APP_NAME.icns"
KEYS_DIR="${HOME}/.keys"
NOTARY_ENV="$KEYS_DIR/.notary.env"
SIGNING_IDENTITY_FILE="$KEYS_DIR/signing-identity.txt"
BUILD_CONFIGURATION="release"
BUILD_ARCHITECTURE="arm64"
TRUSTED_DEVELOPER_TEAM_ID="MW223P3NPX"
RELEASE_SNAPSHOT_ROOT=""
RELEASE_SNAPSHOT_PKG=""
PROVENANCE_VERIFICATION_INPUT_DIGEST=""

# ─── Args ─────────────────────────────────────────────────────────────────
DO_NOTARIZE=1
DO_CLEAN=0
DMG_ONLY=0
DO_DMG=1
DO_PUBLISH=0
PUBLISH_ONLY=0
APPSTORE=0
for arg in "$@"; do
    case "$arg" in
        --no-notarize)  DO_NOTARIZE=0 ;;
        --clean)        DO_CLEAN=1 ;;
        --dmg-only)     DMG_ONLY=1 ;;
        --no-dmg)       DO_DMG=0 ;;
        --publish)      DO_PUBLISH=1 ;;
        --publish-only) DO_PUBLISH=1; PUBLISH_ONLY=1 ;;
        --no-publish)   DO_PUBLISH=0; PUBLISH_ONLY=0 ;;
        --appstore)     APPSTORE=1 ;;
        -h|--help)
            head -50 "$0" | grep -E "^#" | sed 's/^# \?//'
            exit 0
            ;;
        *) echo "Unknown arg: $arg" >&2; exit 2 ;;
    esac
done
if (( DMG_ONLY )) && (( ! DO_DMG )); then
    echo "Args --dmg-only and --no-dmg are contradictory" >&2; exit 2
fi
if (( APPSTORE )) && (( DMG_ONLY )); then
    echo "Args --appstore and --dmg-only are contradictory (MAS lane has no DMG)" >&2; exit 2
fi
if (( PUBLISH_ONLY )) && (( ! DO_DMG || ! DO_NOTARIZE || ! DO_PUBLISH || APPSTORE || DO_CLEAN || DMG_ONLY )); then
    echo "Arg --publish-only cannot be combined with --no-dmg, --no-notarize, --no-publish, --appstore, --clean, or --dmg-only" >&2
    exit 2
fi
if (( APPSTORE )); then
    # MAS lane: App Review replaces notarization; the product is a .pkg, not a DMG.
    DO_NOTARIZE=0
    DO_DMG=0
    DIST_DIR="$REPO_ROOT/dist/mas"
    APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
    PKG_PATH="$DIST_DIR/$APP_NAME.pkg"
    ENTITLEMENTS_RELATIVE="Pensieve/Resources/Pensieve.mas.entitlements"
    ENTITLEMENTS="$REPO_ROOT/$ENTITLEMENTS_RELATIVE"
    EXPECTED_HARDENED_RUNTIME="false"
    EXPECTED_SIGNATURE_POLICY="team-only"
    # The dedicated build keychain is the Developer ID identity's home; the MAS
    # lane signs with PENSIEVE_MAS_* identities, which need not live there at
    # all. So the MAS lane must not be *gated* on that keychain: a stale
    # ~/.keys/.build-keychain-pw would otherwise refuse a build that never
    # touches it. It still gets the opportunistic, non-fatal unlock at every
    # signing site, because a Developer ID identity is a documented stand-in
    # for a MAS dry run (docs/appstore-lane.md) and that one does live there.
    # shellcheck disable=SC2034 # read by scripts/lib/build-keychain.sh
    LANE_SIGNS_FROM_BUILD_KEYCHAIN=0
else
    EXPECTED_HARDENED_RUNTIME="true"
    EXPECTED_SIGNATURE_POLICY="developer-id"
    # shellcheck disable=SC2034 # read by scripts/lib/build-keychain.sh
    LANE_SIGNS_FROM_BUILD_KEYCHAIN=1
fi

# A lane "publishes" when it produces the notarized DMG humans actually
# download and the caller did not ask to keep it local. Publishing is three
# outputs that always go together: the checksum stamped into docs/index.html,
# the GitHub release marked latest, and the copy on the internal release shelf.
# Everything else (--no-dmg, --no-notarize, --no-publish, --appstore) is a
# local or store-lane build, so it must NOT touch or gate on the public
# download page: `make release-local` runs --no-notarize --no-dmg on a repo
# that deliberately keeps an unfilled checksum placeholder in docs/index.html.
# Notarizing is not publishing: `make release-local NOTARIZE=true` runs
# --no-publish and gets a notarized, stapled .app and DMG that open cleanly on
# another Mac, with none of the three outputs above.
PUBLISHES_DMG=0
if (( DO_DMG && DO_NOTARIZE && DO_PUBLISH )); then
    PUBLISHES_DMG=1
fi
LANDING_PAGE="$REPO_ROOT/docs/index.html"
# The one artifact URL the download page may advertise. Derived from the stable
# DMG name this lane publishes, so renaming the artifact cannot leave the page
# pointing at an asset the release no longer produces. The funnel is
# deliberately unversioned: each release replaces what `releases/latest`
# resolves to, which is exactly why the checksum beside it has to be restamped.
LANDING_PAGE_ARTIFACT_URL="https://github.com/vetcoders/pensieve/releases/latest/download/$(basename "$DMG_STABLE_PATH")"
DMG_SHA256=""
GITHUB_RELEASE_URL=""

# ─── Helpers ──────────────────────────────────────────────────────────────
log()  { printf "\033[36m[build]\033[0m %s\n" "$*"; }
ok()   { printf "\033[32m[ ok ]\033[0m %s\n" "$*"; }
warn() { printf "\033[33m[warn]\033[0m %s\n" "$*" >&2; }
die()  { printf "\033[31m[fail]\033[0m %s\n" "$*" >&2; exit 1; }

# Check every architecture's build command. A valid signature/provenance does
# not prevent a SwiftPM linker regression from stamping sdk as minos (15.0).
verify_macho_sdk_header() {
    local executable="$1" build_header host_sdk_version host_sdk_major
    host_sdk_version="$(xcrun --sdk macosx --show-sdk-version)" \
        || die "Could not resolve the host macOS SDK version for $executable."
    [[ "$host_sdk_version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] \
        || die "Invalid host macOS SDK version: $host_sdk_version"
    host_sdk_major="${host_sdk_version%%.*}"
    build_header="$(xcrun vtool -show-build "$executable")" \
        || die "Could not read LC_BUILD_VERSION from $executable."
    if ! printf '%s\n' "$build_header" | /usr/bin/awk -v host_sdk_major="$host_sdk_major" '
        function valid_header(    linked_sdk) {
            if (platform_count != 1 || minos_count != 1 || sdk_count != 1) return 0
            if (platform != "MACOS" && platform != "1") return 0
            if (minos != "15.0" && minos != "15.0.0") return 0
            if (sdk !~ /^[0-9]+([.][0-9]+)?([.][0-9]+)?$/) return 0
            split(sdk, linked_sdk, ".")
            return linked_sdk[1] > 0 && (host_sdk_major < 26 || linked_sdk[1] >= 26)
        }
        $1 == "cmd" {
            if (in_build && !valid_header()) invalid = 1
            in_build = ($2 == "LC_BUILD_VERSION")
            platform = minos = sdk = ""
            platform_count = minos_count = sdk_count = 0
            if (in_build) headers++
            next
        }
        in_build && $1 == "platform" { platform = $2; platform_count++ }
        in_build && $1 == "minos" { minos = $2; minos_count++ }
        in_build && $1 == "sdk" { sdk = $2; sdk_count++ }
        END {
            if (in_build && !valid_header()) invalid = 1
            exit (headers == 0 || invalid)
        }
    '; then
        die "Invalid LC_BUILD_VERSION in $executable: require macOS minos 15.0 (or 15.0.0),
       and sdk >= 26 when the host SDK is >= 26 (host: $host_sdk_version).
       Missing/malformed headers and sdk 15.0 compatibility builds are refused.
       Rebuild with SDKROOT pointing to the active macOS SDK."
    fi
    ok "Mach-O deployment target and linked SDK verified: $executable"
}

# Fail in preflight if a publishing run targets a commit that has not been
# pushed to the GitHub remote yet. Otherwise `gh release create --target
# "$COMMIT_FULL"` dies with `HTTP 422: Release.target_commitish is invalid`
# AFTER building, notarizing, and stamping docs/index.html.
assert_github_release_target_reachable() {
    local repo
    (( PUBLISHES_DMG )) || return 0
    command -v gh >/dev/null 2>&1 \
        || die "gh is required to publish the notarized DMG. Install GitHub CLI and authenticate it."
    repo="$(printf '%s\n' "$LANDING_PAGE_ARTIFACT_URL" | sed -n \
        's#^https://github.com/\([^/]*\)/\([^/]*\)/releases/latest/download/.*#\1/\2#p')"
    [[ "$repo" == */* ]] \
        || die "Cannot derive the GitHub repo from $LANDING_PAGE_ARTIFACT_URL"
    if ! gh api "repos/${repo}/commits/${COMMIT_FULL}" --silent >/dev/null 2>&1; then
        die "Commit $COMMIT_FULL ($COMMIT_SLUG) is not on GitHub ($repo) yet.
       GitHub Releases rejects an unpushed target_commitish with HTTP 422.
       Push your branch or tag to origin first (e.g. make release-push or git push origin HEAD),
       or run 'make release' for a local notarized build without publishing."
    fi
}

# Upload the stapled DMG to the GitHub Release the download page already
# points at. The page's three artifact links are releases/latest/download/<dmg>,
# so a notarized lane that only stamps the checksum leaves that URL serving
# the previous release. Local and App Store lanes never call this.
publish_notarized_github_release() {
    local repo tag sums_dir stable_sha notes
    local stable_name versioned_name digest versioned_digest
    (( PUBLISHES_DMG )) \
        || die "GitHub publish is only for the notarized DMG lane."
    command -v gh >/dev/null 2>&1 \
        || die "gh is required to publish the notarized DMG. Install GitHub CLI and authenticate it."
    [[ "$DMG_SHA256" =~ ^[0-9a-f]{64}$ ]] \
        || die "Refusing to publish a GitHub release without a DMG SHA-256."
    xcrun stapler validate "$DMG_PATH" >/dev/null \
        || die "Refusing to publish $DMG_PATH — the notarization ticket is not stapled."
    stable_sha="$(shasum -a 256 "$DMG_STABLE_PATH" | awk '{print $1}')"
    [[ "$stable_sha" == "$DMG_SHA256" ]] \
        || die "Stable alias $DMG_STABLE_PATH does not match the notarized DMG ($DMG_SHA256)."
    repo="$(printf '%s\n' "$LANDING_PAGE_ARTIFACT_URL" | sed -n \
        's#^https://github.com/\([^/]*\)/\([^/]*\)/releases/latest/download/.*#\1/\2#p')"
    [[ "$repo" == */* ]] \
        || die "Cannot derive the GitHub repo from $LANDING_PAGE_ARTIFACT_URL"
    tag="v${BUILD_LABEL}"
    sums_dir="$(mktemp -d "${TMPDIR:-/tmp}/pensieve-gh-release.XXXXXX")"
    {
        printf '%s  %s\n' "$DMG_SHA256" "$(basename "$DMG_PATH")"
        printf '%s  %s\n' "$DMG_SHA256" "$(basename "$DMG_STABLE_PATH")"
    } > "$sums_dir/SHA256SUMS.txt"
    notes="$(printf 'Notarized Developer ID build %s.\n\nSHA-256: %s\n' \
        "$BUILD_LABEL" "$DMG_SHA256")"
    if gh release view "$tag" --repo "$repo" >/dev/null 2>&1; then
        gh release upload "$tag" --repo "$repo" --clobber \
            "$DMG_PATH" "$DMG_STABLE_PATH" "$sums_dir/SHA256SUMS.txt" \
            || { rm -rf "$sums_dir"; die "GitHub release upload failed for $tag"; }
        gh release edit "$tag" --repo "$repo" --latest \
            --title "$APP_NAME $BUILD_LABEL" --notes "$notes" >/dev/null \
            || { rm -rf "$sums_dir"; die "Could not mark $tag as the latest GitHub release."; }
    else
        gh release create "$tag" \
            --repo "$repo" \
            --target "$COMMIT_FULL" \
            --latest \
            --title "$APP_NAME $BUILD_LABEL" \
            --notes "$notes" \
            "$DMG_PATH" "$DMG_STABLE_PATH" "$sums_dir/SHA256SUMS.txt" \
            || { rm -rf "$sums_dir"; die "GitHub release create failed for $tag"; }
    fi
    rm -rf "$sums_dir"
    stable_name="$(basename "$DMG_STABLE_PATH")"
    versioned_name="$(basename "$DMG_PATH")"
    digest="$(gh release view "$tag" --repo "$repo" --json assets \
        --jq ".assets[] | select(.name==\"${stable_name}\") | .digest")"
    [[ "$digest" == "sha256:${DMG_SHA256}" ]] \
        || die "GitHub ${stable_name} digest is '${digest:-missing}', expected sha256:${DMG_SHA256}."
    versioned_digest="$(gh release view "$tag" --repo "$repo" --json assets \
        --jq ".assets[] | select(.name==\"${versioned_name}\") | .digest")"
    [[ "$versioned_digest" == "sha256:${DMG_SHA256}" ]] \
        || die "GitHub ${versioned_name} digest is '${versioned_digest:-missing}', expected sha256:${DMG_SHA256}."
    GITHUB_RELEASE_URL="https://github.com/${repo}/releases/tag/${tag}"
    ok "GitHub release: $GITHUB_RELEASE_URL"
}

plist_set_string() {
    local plist="$1"
    local key="$2"
    local value="$3"
    /usr/libexec/PlistBuddy -c "Set :$key $value" "$plist" >/dev/null 2>&1 \
        || /usr/libexec/PlistBuddy -c "Add :$key string $value" "$plist" >/dev/null
}

# ─── Build keychain ───────────────────────────────────────────────────────
# The Developer ID identity lives in a dedicated build keychain, not in the
# login keychain. A keychain's unlocked state belongs to the security session
# that unlocked it, so a keychain the operator opened in their GUI session is
# still LOCKED for a release driven over SSH — and codesign then dies with the
# famously unhelpful `errSecInternalComponent`, minutes into the build. That is
# why the unlock has to happen inside the process tree that runs codesign:
# unlocking beforehand from another session provably does not carry over, which
# is the trap this preflight exists to close.
#
# Sourceable, because `make gates` needs the same unlock long before any
# release lane runs: scripts/test-isolated-app.sh cannot sign its fixtures out
# of a keychain this script has not opened yet. Being a release helper, the
# lib is also a runtime input and is sealed into provenance below.
# shellcheck source=scripts/lib/build-keychain.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/build-keychain.sh"

# Hardened Runtime belongs to the Developer ID/notarization lane; the MAS lane
# relies on the App Sandbox instead (adding `--options runtime` there is at best
# a no-op and at worst an App Review flag). One funnel keeps the two lanes from
# drifting apart at each of the signing sites.
sign_code() {
    unlock_build_keychain || true
    if (( APPSTORE )); then
        codesign --force --timestamp --sign "$SIGNING_IDENTITY" "$@"
    else
        codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$@"
    fi
}

# bundle_identity_matches() — guards the lanes that REUSE an existing .app.
# Kept in a sourceable lib so scripts/test-bundle-identity.sh can exercise it
# without a build (see `make test-scripts`).
# The source= directive lets `shellcheck -x` follow the lib; the plain hook run
# has no -x, hence the SC1091 pair (same idiom as the .notary.env source below).
# shellcheck source=scripts/lib/bundle-identity.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/bundle-identity.sh"

# landing_page_*() — the docs/index.html download-panel checksum pair (stamp +
# fail-closed verify). Same sourceable-lib arrangement as above, exercised by
# scripts/test-landing-page.sh.
# shellcheck source=scripts/lib/landing-page.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/landing-page.sh"

# Runtime-input and normalized-payload provenance. The manifest written by
# these helpers is sealed by the final bundle signature and later consumed by
# isolated smoke staging as proof that an artifact actually came from the
# current runtime-producing source inputs.
# shellcheck source=scripts/lib/build-provenance.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/build-provenance.sh"

cleanup_release_snapshot() {
    local original_status="$?"
    trap - EXIT INT TERM
    if [[ -n "$RELEASE_SNAPSHOT_ROOT" && -d "$RELEASE_SNAPSHOT_ROOT" ]]; then
        /bin/chmod -R u+w "$RELEASE_SNAPSHOT_ROOT" >/dev/null 2>&1 || true
        /bin/rm -R -- "$RELEASE_SNAPSHOT_ROOT" >/dev/null 2>&1 || true
    fi
    exit "$original_status"
}
trap cleanup_release_snapshot EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

assert_release_head_unchanged() {
    local phase="$1"

    build_provenance_assert_head "$REPO_ROOT" "$COMMIT_FULL" \
        || die "Repository HEAD changed $phase; refusing to relabel a commit-$COMMIT_FULL artifact."
}

# verify_release_bundle_provenance PHASE [APP_BUNDLE_PATH]
# The optional path verifies a bundle other than dist/ — the app inside a
# reused DMG — against the same commit, payload and signing identity.
verify_release_bundle_provenance() {
    local phase="$1"
    local app_bundle="${2:-$APP_BUNDLE}"

    assert_release_head_unchanged "before $phase"
    if [[ -n "$PROVENANCE_VERIFICATION_INPUT_DIGEST" ]]; then
        build_provenance_verify_bundle_against_commit_digest \
            "$app_bundle" \
            "$REPO_ROOT" \
            "$COMMIT_FULL" \
            "$PROVENANCE_VERIFICATION_INPUT_DIGEST" \
            "$BUILD_CONFIGURATION" \
            "$BUILD_ARCHITECTURE" \
            "$TRUSTED_DEVELOPER_TEAM_ID" \
            "git:$ENTITLEMENTS_RELATIVE" \
            "$EXPECTED_HARDENED_RUNTIME" \
            "io.vetcoders.pensieve" \
            "$APP_NAME" \
            "$APP_NAME" \
            "$EXPECTED_SIGNATURE_POLICY" \
            || return 1
    else
        build_provenance_assert_runtime_inputs_clean "$REPO_ROOT" \
            || die "Release runtime inputs are dirty before $phase."
        build_provenance_verify_bundle_against_source \
            "$app_bundle" \
            "$REPO_ROOT" \
            "$COMMIT_FULL" \
            "$BUILD_CONFIGURATION" \
            "$BUILD_ARCHITECTURE" \
            "$TRUSTED_DEVELOPER_TEAM_ID" \
            "git:$ENTITLEMENTS_RELATIVE" \
            "$EXPECTED_HARDENED_RUNTIME" \
            "io.vetcoders.pensieve" \
            "$APP_NAME" \
            "$APP_NAME" \
            "$EXPECTED_SIGNATURE_POLICY" \
            || return 1
    fi
    assert_release_head_unchanged "after $phase"
}

# BEGIN reused DMG content verification
# verify_reused_dmg_contents DMG PHASE
# A reused DMG (--publish-only, or --publish selecting reuse on its own) is
# otherwise proven only by its own signature and staple, while every provenance
# check validates dist/Pensieve.app — not the app this image actually ships. A
# notarized DMG from another build, copied or renamed to the versioned path,
# would pass and be stamped and uploaded as this release. Mount it read-only
# and run the same provenance verifier against the app inside it.
# Runs in a subshell so its EXIT trap detaches on every path (die included);
# the mount point being removable afterwards is the proof nothing stays mounted.
verify_reused_dmg_contents() (
    local dmg="$1" phase="$2" mount_root="" attach_attempted=0 encrypted
    # Invoked indirectly by the EXIT trap below.
    # shellcheck disable=SC2329
    cleanup_reused_dmg_mount() {
        local original_status="$?"
        trap - EXIT INT TERM
        if (( attach_attempted )); then
            hdiutil detach "$mount_root" -quiet >/dev/null 2>&1 \
                || hdiutil detach "$mount_root" -force -quiet >/dev/null 2>&1 \
                || true
        fi
        if [[ -n "$mount_root" && -e "$mount_root" ]] \
            && ! /bin/rmdir "$mount_root" 2>/dev/null; then
            warn "Could not detach the reused DMG mounted at $mount_root — detach it by hand."
            (( original_status != 0 )) || original_status=1
        fi
        exit "$original_status"
    }
    trap cleanup_reused_dmg_mount EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    # An encrypted image would make attach ask for a passphrase; refuse it
    # instead. A release DMG is never encrypted.
    encrypted="$(hdiutil isencrypted -plist "$dmg" 2>/dev/null \
        | /usr/bin/plutil -extract encrypted raw -o - - 2>/dev/null)" || encrypted=""
    [[ "$encrypted" == "false" ]] || {
        warn "$dmg is encrypted or unreadable as a disk image."
        exit 1
    }
    mount_root="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/pensieve-reused-dmg.XXXXXX")" \
        || exit 1
    attach_attempted=1
    hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount_root" \
        "$dmg" </dev/null >/dev/null || {
        warn "Could not attach $dmg read-only."
        exit 1
    }
    # A symlink would resolve outside the image (e.g. to dist/) and prove nothing.
    [[ -d "$mount_root/$APP_NAME.app" && ! -L "$mount_root/$APP_NAME.app" ]] || {
        warn "$dmg does not contain $APP_NAME.app as a real bundle."
        exit 1
    }
    verify_release_bundle_provenance "$phase" "$mount_root/$APP_NAME.app" || exit 1
)
# END reused DMG content verification

create_release_snapshot() {
    local source_digest_before source_digest_after snapshot_digest resolve_log

    assert_release_head_unchanged "before source snapshot"
    source_digest_before="$(build_provenance_runtime_input_digest \
        "$REPO_ROOT")" \
        || die "Could not fingerprint the resolved source inputs before snapshotting."

    RELEASE_SNAPSHOT_ROOT="$(/usr/bin/mktemp -d \
        "${TMPDIR:-/tmp}/pensieve-release-snapshot.XXXXXX")" \
        || die "Could not create the release source snapshot."
    RELEASE_SNAPSHOT_PKG="$RELEASE_SNAPSHOT_ROOT/Pensieve"
    # Never snapshot mutable worktree bytes. Git archive materializes the exact
    # COMMIT_FULL tree and therefore defeats status/index bypasses such as
    # assume-unchanged or skip-worktree. The later source/snapshot digest
    # equality check still proves that compiler-visible source bytes agree with
    # that commit. Dependency checkouts are freshly resolved below.
    # SwiftPM also enumerates every declared target while planning a product
    # build, so the exact test-target layout must be present even though release
    # compilation does not build the tests.
    if ! /usr/bin/git -C "$REPO_ROOT" archive --format=tar "$COMMIT_FULL" -- \
        VERSION \
        Pensieve/Package.swift \
        Pensieve/Package.resolved \
        Pensieve/MLXService \
        scripts/build-mlx-service.sh \
        Pensieve/Sources \
        Pensieve/Tests \
        Pensieve/Resources \
        Pensieve/scripts \
        scripts/build-release.sh \
        scripts/lib/bundle-identity.sh \
        scripts/lib/build-keychain.sh \
        scripts/lib/build-provenance.sh \
        scripts/lib/landing-page.sh \
        | /usr/bin/tar -xf - -C "$RELEASE_SNAPSHOT_ROOT"; then
        die "Could not materialize the exact release commit into the source snapshot."
    fi
    assert_release_head_unchanged "after source snapshot extraction"

    resolve_log="$DIST_DIR/swift-resolve-snapshot.log"
    if ! swift package resolve --package-path "$RELEASE_SNAPSHOT_PKG" \
        >"$resolve_log" 2>&1; then
        /usr/bin/tail -25 "$resolve_log" >&2 || true
        die "Could not resolve the snapshot's pinned SwiftPM graph — log: $resolve_log"
    fi
    if ! swift package --package-path "$RELEASE_SNAPSHOT_PKG/MLXService" \
        --force-resolved-versions resolve >>"$resolve_log" 2>&1; then
        /usr/bin/tail -25 "$resolve_log" >&2 || true
        die "Could not resolve the snapshot's pinned MLX graph — log: $resolve_log"
    fi
    # Build outputs remain writable under .build, but every package input and
    # resolved checkout becomes read-only BEFORE the snapshot is fingerprinted.
    # A later source mutation cannot affect this build, and the fingerprint can
    # never describe bytes changed between hashing and swift build.
    /bin/chmod -R a-w \
        "$RELEASE_SNAPSHOT_ROOT/VERSION" \
        "$RELEASE_SNAPSHOT_ROOT/scripts" \
        "$RELEASE_SNAPSHOT_PKG/Package.swift" \
        "$RELEASE_SNAPSHOT_PKG/Package.resolved" \
        "$RELEASE_SNAPSHOT_PKG/Sources" \
        "$RELEASE_SNAPSHOT_PKG/Tests" \
        "$RELEASE_SNAPSHOT_PKG/Resources" \
        "$RELEASE_SNAPSHOT_PKG/scripts" \
        "$RELEASE_SNAPSHOT_PKG/.build/checkouts" \
        "$RELEASE_SNAPSHOT_PKG/MLXService/Package.swift" \
        "$RELEASE_SNAPSHOT_PKG/MLXService/Package.resolved" \
        "$RELEASE_SNAPSHOT_PKG/MLXService/Info.plist" \
        "$RELEASE_SNAPSHOT_PKG/MLXService/Sources" \
        "$RELEASE_SNAPSHOT_PKG/MLXService/.build/checkouts" \
        || die "Could not make the release snapshot inputs read-only."

    snapshot_digest="$(build_provenance_runtime_input_digest \
        "$RELEASE_SNAPSHOT_ROOT")" \
        || die "Could not fingerprint the resolved release snapshot."
    source_digest_after="$(build_provenance_runtime_input_digest \
        "$REPO_ROOT")" \
        || die "Could not re-fingerprint the source inputs after snapshotting."
    assert_release_head_unchanged "after source snapshot verification"
    if [[ "$source_digest_before" != "$snapshot_digest" \
        || "$source_digest_after" != "$snapshot_digest" ]]; then
        die "The release snapshot is not byte-identical to the clean source inputs.
       Source before: $source_digest_before
       Snapshot:      $snapshot_digest
       Source after:  $source_digest_after"
    fi

    PROVENANCE_INPUT_DIGEST_BEFORE="$snapshot_digest"
    ok "Immutable release snapshot: $snapshot_digest"
}

# ─── Pre-flight ───────────────────────────────────────────────────────────
log "Pre-flight checks"
if [[ -z "${SDKROOT:-}" ]]; then
    SDKROOT="$(xcrun --sdk macosx --show-sdk-path)" \
        || die "Could not resolve the active macOS SDK; set SDKROOT to an installed macOS SDK."
fi
[[ -d "$SDKROOT" ]] || die "SDKROOT is not an existing SDK directory: $SDKROOT"
export SDKROOT
HOST_MACOS_SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)" \
    || die "Could not resolve the host macOS SDK version."
[[ "$HOST_MACOS_SDK_VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] \
    || die "Invalid host macOS SDK version: $HOST_MACOS_SDK_VERSION"
SWIFT_PLATFORM_LINKER_FLAGS=(
    -Xlinker -platform_version
    -Xlinker macos
    -Xlinker 15.0
    -Xlinker "$HOST_MACOS_SDK_VERSION"
)
[[ -d "$PKG_DIR" ]] || die "Pensieve/ not found at $PKG_DIR"
[[ -f "$PKG_DIR/Package.swift" ]] || die "Package.swift missing"
[[ -f "$VERSION_FILE" ]] || die "VERSION file missing at $VERSION_FILE"
[[ -f "$INFO_PLIST_SRC" ]] || die "Info.plist template missing at $INFO_PLIST_SRC"
[[ -f "$ENTITLEMENTS" ]] || die "Entitlements missing at $ENTITLEMENTS"
[[ -f "$ICON_SRC" ]] || die "App icon missing at $ICON_SRC"

if (( APPSTORE )); then
    SIGNING_IDENTITY="${PENSIEVE_MAS_APP_IDENTITY:-}"
    [[ -n "$SIGNING_IDENTITY" ]] || die "App Store lane needs PENSIEVE_MAS_APP_IDENTITY.
       Export the Mac App Store app signing identity, e.g.:
         export PENSIEVE_MAS_APP_IDENTITY='Apple Distribution: <Team Name> (<TEAMID>)'
       (or '3rd Party Mac Developer Application: …' for the legacy cert type).
       Certificates come from App Store Connect ▸ Certificates, IDs & Profiles.
       For a local dry-run a Developer ID Application identity also works as a
       stand-in — the resulting .pkg is NOT submittable, only inspectable."
    MAS_INSTALLER_IDENTITY="${PENSIEVE_MAS_INSTALLER_IDENTITY:-}"
    MAS_PROFILE="${PENSIEVE_MAS_PROVISIONING_PROFILE:-}"
    if [[ -n "$MAS_PROFILE" && ! -f "$MAS_PROFILE" ]]; then
        die "PENSIEVE_MAS_PROVISIONING_PROFILE points to a missing file: $MAS_PROFILE"
    fi
    log "App Store lane: sandbox entitlements $ENTITLEMENTS"
else
    [[ -f "$SIGNING_IDENTITY_FILE" ]] || die "Signing identity file missing at $SIGNING_IDENTITY_FILE"
    SIGNING_IDENTITY="$(head -n1 "$SIGNING_IDENTITY_FILE" | sed -e 's/[[:space:]]*$//')"
    [[ -n "$SIGNING_IDENTITY" ]] || die "Signing identity is empty"
fi
log "Signing identity: $SIGNING_IDENTITY"

if (( DO_NOTARIZE )); then
    [[ -f "$NOTARY_ENV" ]] || die ".notary.env not found at $NOTARY_ENV"
    # shellcheck disable=SC1090
    source "$NOTARY_ENV"
    : "${NOTARY_APPLE_ID:?NOTARY_APPLE_ID missing}"
    : "${NOTARY_TEAM_ID:?NOTARY_TEAM_ID missing}"
    : "${NOTARY_PASSWORD:?NOTARY_PASSWORD missing}"
    log "Notary creds loaded (Apple ID: $NOTARY_APPLE_ID, team: $NOTARY_TEAM_ID)"
fi

# Unlock before looking: `find-identity` happily lists an identity out of a
# LOCKED keychain (the certificate is public, only the private key is sealed),
# so the check below is not evidence that codesign can actually sign.
preflight_build_keychain

# Verify cert in keychain
if ! security find-identity -v -p codesigning | grep -q "$SIGNING_IDENTITY"; then
    die "Signing identity '$SIGNING_IDENTITY' not in Keychain"
fi
ok "Signing identity present in Keychain"

COMMIT_FULL="$(git -C "$REPO_ROOT" rev-parse HEAD)"
assert_release_head_unchanged "while capturing release identity"
APP_VERSION="$(git -C "$REPO_ROOT" show "$COMMIT_FULL:VERSION" \
    | tr -d '[:space:]')"
[[ "$APP_VERSION" =~ ^[0-9]+(\.[0-9]+){1,2}([-+][0-9A-Za-z.-]+)?$ ]] \
    || die "VERSION must be semver-like, got '$APP_VERSION'"
BUILD_NUMBER="$(git -C "$REPO_ROOT" rev-list --count "$COMMIT_FULL")"
COMMIT_SLUG="$(git -C "$REPO_ROOT" rev-parse --short=8 "$COMMIT_FULL")"
BUILD_DATE="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
BUILD_LABEL="$APP_VERSION+$COMMIT_SLUG"
DMG_PATH="$DIST_DIR/$APP_NAME-$BUILD_LABEL.dmg"
PROVENANCE_MANIFEST="$APP_BUNDLE/Contents/Resources/$PENSIEVE_BUILD_PROVENANCE_RESOURCE"
PROVENANCE_INPUT_DIGEST_BEFORE=""
log "Version: $APP_VERSION ($COMMIT_SLUG), build $BUILD_NUMBER"

# The public download page is stamped with this run's DMG checksum further
# down. Prove NOW that it can carry it — a page that is missing, unreadable,
# unwritable, reshaped, advertising another version or linking another
# artifact must cost a preflight failure, not a notarization round trip plus an
# artifact already copied onto the team shelf.
if (( PUBLISHES_DMG )); then
    assert_github_release_target_reachable
    ok "GitHub target commit reachable on origin: $COMMIT_SLUG"
    landing_page_assert_publishable "$LANDING_PAGE" "$APP_VERSION" "$LANDING_PAGE_ARTIFACT_URL" \
        || die "docs/index.html cannot carry this release's checksum (see above) — fix the download page before publishing."
    ok "Landing page ready for stamping: $LANDING_PAGE"
fi

# When `--publish` is run after `make release`, reuse the already-built,
# provenance-verified, notarized, and stapled .app + DMG for this exact commit
# instead of paying for a second compilation and Apple notarization round-trip.
if (( PUBLISHES_DMG && ! PUBLISH_ONLY && ! DO_CLEAN && ! DMG_ONLY )) \
    && [[ -d "$APP_BUNDLE" && -f "$DMG_PATH" ]] \
    && bundle_identity_matches "$APP_BUNDLE" "$APP_VERSION" "$COMMIT_FULL" \
    && codesign --verify --deep --strict "$APP_BUNDLE" >/dev/null 2>&1 \
    && codesign --verify --verbose=2 "$DMG_PATH" >/dev/null 2>&1 \
    && xcrun stapler validate "$APP_BUNDLE" >/dev/null 2>&1 \
    && xcrun stapler validate "$DMG_PATH" >/dev/null 2>&1; then
    PUBLISH_ONLY=1
fi

if (( ! DMG_ONLY && ! PUBLISH_ONLY )); then
    if (( DO_CLEAN )); then
        log "Cleaning $DIST_DIR + Pensieve/.build"
        build_provenance_cleanup_dist_directory "$DIST_DIR" \
            || die "Could not retire the previous release output safely."
        build_provenance_cleanup_swiftpm_build_cache "$PKG_DIR/.build" \
            || die "Could not retire the previous SwiftPM build cache safely."
        if [[ -d "$PKG_DIR/MLXService" ]]; then
            build_provenance_cleanup_swiftpm_build_cache "$PKG_DIR/MLXService/.build" \
                || die "Could not retire the previous MLXService SwiftPM build cache safely."
        fi
    fi
    /bin/mkdir -p "$DIST_DIR"

    # BEGIN source build lease
    # The source package's .build stays a provenance input until the last check:
    # the final comparison re-fingerprints its resolved checkouts, while swift
    # build works in the snapshot and holds nothing here. The machine's
    # free-space sweeper (`cleanup --ensure-free`) keeps a build output only while
    # some process holds a file inside it, and retired this one mid-release
    # (2026-11-20: "SwiftPM checkouts are missing" at the final fingerprint). One
    # open file for the rest of this run declares the build in progress; fd 8 is
    # inherited by every child and closes with the process, so nothing outlives it.
    [[ ! -L "$PKG_DIR/.build" ]] \
        || die "Refusing a symlinked SwiftPM build root: $PKG_DIR/.build"
    /bin/mkdir -p "$PKG_DIR/.build" \
        || die "Could not create the source SwiftPM build root: $PKG_DIR/.build"
    exec 8>>"$PKG_DIR/.build/.vc-build-lease" \
        || die "Could not hold the source SwiftPM build cache for this release."
    if [[ -d "$PKG_DIR/MLXService" ]]; then
        [[ ! -L "$PKG_DIR/MLXService/.build" ]] \
            || die "Refusing a symlinked SwiftPM build root: $PKG_DIR/MLXService/.build"
        /bin/mkdir -p "$PKG_DIR/MLXService/.build" \
            || die "Could not create the source MLXService SwiftPM build root: $PKG_DIR/MLXService/.build"
        exec 9>>"$PKG_DIR/MLXService/.build/.vc-build-lease" \
            || die "Could not hold the source MLXService SwiftPM build cache for this release."
    fi
    # END source build lease

    log "Resolving the source Package.resolved graph"
    SOURCE_RESOLVE_LOG="$DIST_DIR/swift-resolve-source.log"
    if ! swift package resolve --package-path "$PKG_DIR" >"$SOURCE_RESOLVE_LOG" 2>&1; then
        /usr/bin/tail -25 "$SOURCE_RESOLVE_LOG" >&2 || true
        die "Could not resolve the source SwiftPM graph — log: $SOURCE_RESOLVE_LOG"
    fi
    if ! swift package --package-path "$PKG_DIR/MLXService" \
        --force-resolved-versions resolve >>"$SOURCE_RESOLVE_LOG" 2>&1; then
        /usr/bin/tail -25 "$SOURCE_RESOLVE_LOG" >&2 || true
        die "Could not resolve the source MLX graph — log: $SOURCE_RESOLVE_LOG"
    fi
    build_provenance_assert_runtime_inputs_clean "$REPO_ROOT" \
        || die "Release provenance requires clean runtime inputs at HEAD."
    create_release_snapshot

    BUILD_PKG_DIR="$RELEASE_SNAPSHOT_PKG"
    BUILD_INFO_PLIST_SRC="$BUILD_PKG_DIR/Resources/Info.plist"
    BUILD_ICON_SRC="$BUILD_PKG_DIR/Resources/$APP_NAME.icns"
    BUILD_ENTITLEMENTS="$RELEASE_SNAPSHOT_ROOT/$ENTITLEMENTS_RELATIVE"
fi

if (( DMG_ONLY || PUBLISH_ONLY )); then
    REUSE_FLAG="--dmg-only"
    (( PUBLISH_ONLY )) && REUSE_FLAG="--publish-only"
    # Reuse an already-built, signed, notarized + stapled .app and only
    # (re)build/sign/notarize/staple the DMG around it (or publish existing DMG).
    assert_release_head_unchanged "before $REUSE_FLAG source verification"
    [[ -d "$APP_BUNDLE" ]] || die "$REUSE_FLAG: $APP_BUNDLE not found — run 'make release' first."
    verify_macho_sdk_header "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
    log "Materializing exact commit runtime inputs for $REUSE_FLAG"
    PROVENANCE_VERIFICATION_INPUT_DIGEST="$(
        build_provenance_commit_runtime_input_digest \
            "$REPO_ROOT" "$COMMIT_FULL"
    )" || die "Could not derive $REUSE_FLAG provenance from the exact commit tree."
    ok "$REUSE_FLAG commit runtime input: $PROVENANCE_VERIFICATION_INPUT_DIGEST"
    if ! codesign --verify --deep --strict "$APP_BUNDLE" >/dev/null 2>&1; then
        die "$REUSE_FLAG: $APP_BUNDLE signature is invalid — rebuild it before packaging or publishing."
    fi
    # A valid signature proves the bundle was not modified after signing. It is
    # NOT proof of identity: a perfectly signed .app from an older VERSION/HEAD
    # verifies clean, and everything downstream here (DMG filename, the stable
    # Pensieve.dmg download alias, the checksum, the release notes) would then
    # advertise $BUILD_LABEL while shipping that older app. Compare the identity
    # stamped into the bundle at build time before reusing it.
    if ! bundle_identity_matches "$APP_BUNDLE" "$APP_VERSION" "$COMMIT_FULL"; then
        die "$REUSE_FLAG: $APP_BUNDLE was built from a different source than this tree.
       Packaging or publishing it would ship that older app under the label $BUILD_LABEL.
       Run a full build first: make release (or make release-clean)."
    fi
    if ! verify_release_bundle_provenance "$REUSE_FLAG provenance verification"; then
        die "$REUSE_FLAG: $APP_BUNDLE has missing, stale, or invalid build provenance.
       A valid signature and Info.plist commit are not enough to prove which
       runtime inputs and Mach-O payloads are inside it. Run a full build first:
       make release-clean (or ./scripts/build-release.sh --clean)."
    fi
    if (( DO_NOTARIZE )) \
        && ! xcrun stapler validate "$APP_BUNDLE" >/dev/null 2>&1; then
        die "$REUSE_FLAG: $APP_BUNDLE has no valid stapled notarization ticket.
       The notarized DMG lane only reuses a signed, notarized, and stapled app.
       Run a full build first: make release (or make release-clean)."
    fi
    ok "$REUSE_FLAG: reusing existing signed .app at $APP_BUNDLE (identity $BUILD_LABEL verified, skipping build/sign/notarize-app)"
fi

if (( ! DMG_ONLY && ! PUBLISH_ONLY )); then

# ─── Build ────────────────────────────────────────────────────────────────
log "swift build -c release (arm64)"
cd "$BUILD_PKG_DIR"
# Same failure class as the `make test | tail` fix: a `| tail -8` on a red
# parallel build routinely shows 8 progress lines from OTHER modules while the
# actual `error:` lines scrolled away — the release/MAS lane died with no names.
BUILD_LOG="$DIST_DIR/swift-build.log"
if ! swift build -c release --arch arm64 "${SWIFT_PLATFORM_LINKER_FLAGS[@]}" >"$BUILD_LOG" 2>&1; then
    grep -E "error:" "$BUILD_LOG" | head -40 || tail -25 "$BUILD_LOG"
    die "swift build failed — full log: $BUILD_LOG"
fi
tail -8 "$BUILD_LOG"
# Ask the same compiler/configuration that just built the snapshot. SwiftPM's
# native and swiftbuild backends use different product layouts; guessing a
# .build/arm64-apple-macosx path can package stale output from the other backend.
# BEGIN selected SwiftPM products
BUILD_BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path 2>>"$BUILD_LOG")" \
    || die "Could not resolve SwiftPM release products — full log: $BUILD_LOG"
[[ "$BUILD_BIN_DIR" == /* && -d "$BUILD_BIN_DIR" ]] \
    || die "SwiftPM returned an invalid release products directory: $BUILD_BIN_DIR"
EXECUTABLE="$BUILD_BIN_DIR/$APP_NAME"
[[ -x "$EXECUTABLE" ]] || die "Executable not built at $EXECUTABLE"
ok "Executable: $EXECUTABLE ($(du -h "$EXECUTABLE" | cut -f1))"

# Bundle.module resources must come from that SAME build-products directory.
SPM_BUNDLE_DIR="$BUILD_BIN_DIR/${APP_NAME}_${APP_NAME}.bundle"
[[ -d "$SPM_BUNDLE_DIR" ]] || die "SwiftPM resource bundle not found at $SPM_BUNDLE_DIR"
ok "SwiftPM resources: $SPM_BUNDLE_DIR"
# END selected SwiftPM products

verify_macho_sdk_header "$EXECUTABLE"

# Build from the same immutable snapshot and resolved dependency graph.
XPC_SNAPSHOT="$RELEASE_SNAPSHOT_ROOT/PensieveMLXService.xpc"
MLX_BUILD_LOG="$DIST_DIR/swift-build-mlx.log"
if ! /bin/bash "$RELEASE_SNAPSHOT_ROOT/scripts/build-mlx-service.sh" release "$XPC_SNAPSHOT" \
    >"$MLX_BUILD_LOG" 2>&1; then
    /usr/bin/tail -35 "$MLX_BUILD_LOG" >&2 || true
    die "Bundled MLX service failed to build — log: $MLX_BUILD_LOG"
fi

# ─── Bundle into .app ─────────────────────────────────────────────────────
log "Building $APP_NAME.app structure"
rm -f "$DMG_PATH"
build_provenance_cleanup_app_bundle "$APP_BUNDLE" \
    || die "Could not retire the previous $APP_NAME.app bundle safely."
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp "$EXECUTABLE" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

/usr/bin/install -m 0644 "$BUILD_INFO_PLIST_SRC" "$APP_BUNDLE/Contents/Info.plist"
cp "$BUILD_ICON_SRC" "$APP_BUNDLE/Contents/Resources/$ICON_RESOURCE"
plist_set_string "$APP_BUNDLE/Contents/Info.plist" "CFBundleIconFile" "$APP_NAME"
plist_set_string "$APP_BUNDLE/Contents/Info.plist" "CFBundleShortVersionString" "$APP_VERSION"
plist_set_string "$APP_BUNDLE/Contents/Info.plist" "CFBundleVersion" "$BUILD_NUMBER"
plist_set_string "$APP_BUNDLE/Contents/Info.plist" "CFBundleGetInfoString" "$APP_NAME $APP_VERSION ($COMMIT_SLUG)"
plist_set_string "$APP_BUNDLE/Contents/Info.plist" "PensieveBuildCommit" "$COMMIT_FULL"
plist_set_string "$APP_BUNDLE/Contents/Info.plist" "PensieveBuildCommitSlug" "$COMMIT_SLUG"
plist_set_string "$APP_BUNDLE/Contents/Info.plist" "PensieveBuildDate" "$BUILD_DATE"
/usr/libexec/PlistBuddy -c "Delete :PensieveComponentVersions" "$APP_BUNDLE/Contents/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :PensieveComponentVersions dict" "$APP_BUNDLE/Contents/Info.plist" >/dev/null
for component in Editor MarkdownRenderer Preview Search Storage Workspace; do
    /usr/libexec/PlistBuddy -c "Add :PensieveComponentVersions:$component string $BUILD_LABEL" "$APP_BUNDLE/Contents/Info.plist" >/dev/null
done
# The vendored runtime's banner (line 1) is the ONLY producer of the Mermaid
# version claim — a hand-copied literal here silently outlives upgrades.
MERMAID_JS="$BUILD_PKG_DIR/Sources/Pensieve/Resources/mermaid.min.js"
MERMAID_VERSION="$(sed -n '1s/.*Mermaid v\([0-9][0-9.]*[0-9]\).*/\1/p' "$MERMAID_JS")"
[[ -n "$MERMAID_VERSION" ]] || die "Cannot extract Mermaid version from banner of $MERMAID_JS"
/usr/libexec/PlistBuddy -c "Add :PensieveComponentVersions:Mermaid string $MERMAID_VERSION" "$APP_BUNDLE/Contents/Info.plist" >/dev/null
cp -R "$SPM_BUNDLE_DIR" "$APP_BUNDLE/Contents/Resources/"
XPC_BUNDLE="$APP_BUNDLE/Contents/XPCServices/PensieveMLXService.xpc"
mkdir -p "$(dirname "$XPC_BUNDLE")"
ditto "$XPC_SNAPSHOT" "$XPC_BUNDLE"
XPC_EXECUTABLE="$XPC_BUNDLE/Contents/MacOS/PensieveMLXService"
build_provenance_assert_native_payload "$APP_BUNDLE" "$XPC_EXECUTABLE"
build_provenance_assert_macho_architecture "$XPC_EXECUTABLE" arm64
if (( APPSTORE )); then
    sign_code --entitlements "$BUILD_PKG_DIR/Resources/PensieveMLXService.mas.entitlements" "$XPC_BUNDLE"
else
    sign_code "$XPC_BUNDLE"
fi
ok ".app bundle laid out at $APP_BUNDLE"

# Sanity: bundle structure
log "Bundle contents:"
find "$APP_BUNDLE" -maxdepth 3 -print | head -20 | sed 's|'"$APP_BUNDLE"'|  ./|'

# ─── Sign ─────────────────────────────────────────────────────────────────
if (( APPSTORE )); then
    log "Signing for Mac App Store (App Sandbox entitlements)"
    # The provisioning profile must sit inside the bundle BEFORE the seal is
    # computed, or the signature won't cover it and App Review rejects the pkg.
    if [[ -n "$MAS_PROFILE" ]]; then
        cp "$MAS_PROFILE" "$APP_BUNDLE/Contents/embedded.provisionprofile"
        ok "Embedded provisioning profile: $MAS_PROFILE"
    else
        warn "No PENSIEVE_MAS_PROVISIONING_PROFILE — App Review requires an embedded"
        warn "provisioning profile; this build is a local dry-run, not a submission."
    fi
else
    log "Signing with Hardened Runtime"
fi
# Seal the executable before recording its signed provenance.
sign_code --entitlements "$BUILD_ENTITLEMENTS" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# Re-fingerprint the read-only snapshot that actually produced the binary, then
# compare it with the current clean checkout. swift build never reads the live
# checkout: mutation/revert activity there cannot alter this artifact. The
# before/snapshot/after equality checks around snapshot creation additionally
# reject a mixed copy, and this final comparison rejects source drift before we
# stamp the bundle. Nested Mach-Os are already in their final signed form here;
# normalization removes those signatures from copies without touching payloads.
PROVENANCE_INPUT_DIGEST_AFTER="$(
    build_provenance_runtime_input_digest "$RELEASE_SNAPSHOT_ROOT"
)" || die "Could not re-fingerprint the immutable release snapshot after the build."
if [[ "$PROVENANCE_INPUT_DIGEST_AFTER" != "$PROVENANCE_INPUT_DIGEST_BEFORE" ]]; then
    die "The supposedly immutable release snapshot changed during swift build.
       Before: $PROVENANCE_INPUT_DIGEST_BEFORE
       After:  $PROVENANCE_INPUT_DIGEST_AFTER
       Refusing to stamp or sign an artifact assembled from moving inputs."
fi
build_provenance_assert_runtime_inputs_clean "$REPO_ROOT" \
    || die "The source runtime inputs no longer match clean HEAD after swift build."
SOURCE_INPUT_DIGEST_AFTER="$(
    build_provenance_runtime_input_digest "$REPO_ROOT"
)" || die "Could not re-fingerprint the source checkout after the snapshot build."
if [[ "$SOURCE_INPUT_DIGEST_AFTER" != "$PROVENANCE_INPUT_DIGEST_AFTER" ]]; then
    die "The source checkout drifted away from the immutable build snapshot.
       Snapshot: $PROVENANCE_INPUT_DIGEST_AFTER
       Source:   $SOURCE_INPUT_DIGEST_AFTER"
fi
assert_release_head_unchanged "before provenance manifest creation"

MAIN_PAYLOAD_DIGEST="$(
    build_provenance_normalized_macho_digest "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
)" || die "Could not fingerprint the normalized $APP_NAME executable payload."
build_provenance_write_manifest \
    "$PROVENANCE_MANIFEST" \
    "$COMMIT_FULL" \
    "$PROVENANCE_INPUT_DIGEST_AFTER" \
    "$BUILD_CONFIGURATION" \
    "$BUILD_ARCHITECTURE" \
    "$MAIN_PAYLOAD_DIGEST" \
    "$BUILD_DATE" \
    || die "Could not write $PENSIEVE_BUILD_PROVENANCE_RESOURCE."

build_provenance_verify_manifest \
    "$PROVENANCE_MANIFEST" \
    "$COMMIT_FULL" \
    "$PROVENANCE_INPUT_DIGEST_AFTER" \
    "$BUILD_CONFIGURATION" \
    "$BUILD_ARCHITECTURE" \
    "$APP_BUNDLE/Contents/MacOS/$APP_NAME" \
    || die "The just-written build provenance manifest does not verify."
ok "Build provenance sealed input + normalized payload identities"

sign_code --entitlements "$BUILD_ENTITLEMENTS" "$APP_BUNDLE"

log "Verifying signature"
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE" 2>&1 | tail -5
verify_release_bundle_provenance "final signed-bundle verification" \
    || die "Signed bundle identity, payloads, resources, TeamIdentifier, or entitlements do not match provenance."
ok "Signed"

# ─── Notarize .app ────────────────────────────────────────────────────────
if (( DO_NOTARIZE )); then
    log "Zipping .app for notarization submission"
    APP_ZIP="$DIST_DIR/$APP_NAME.app.zip"
    rm -f "$APP_ZIP"
    /usr/bin/ditto -c -k --keepParent "$APP_BUNDLE" "$APP_ZIP"

    log "Submitting to notary service (may take 1-5 min)"
    xcrun notarytool submit "$APP_ZIP" \
        --apple-id "$NOTARY_APPLE_ID" \
        --team-id "$NOTARY_TEAM_ID" \
        --password "$NOTARY_PASSWORD" \
        --wait \
        --timeout 30m 2>&1 | tee "$DIST_DIR/notary-app.log"

    if grep -q "status: Accepted" "$DIST_DIR/notary-app.log"; then
        ok "App notarized"
        rm -f "$APP_ZIP"

        log "Stapling notarization ticket to .app"
        xcrun stapler staple "$APP_BUNDLE"
        xcrun stapler validate "$APP_BUNDLE" 2>&1 | tail -3
        ok "App stapled"
    else
        SUB_ID="$(awk '/id: [0-9a-f-]+/{print $2; exit}' "$DIST_DIR/notary-app.log")"
        warn "Notarization NOT Accepted. Fetching log…"
        if [[ -n "${SUB_ID:-}" ]]; then
            xcrun notarytool log "$SUB_ID" \
                --apple-id "$NOTARY_APPLE_ID" \
                --team-id "$NOTARY_TEAM_ID" \
                --password "$NOTARY_PASSWORD" 2>&1 | tail -40
        fi
        die "App notarization failed"
    fi
else
    if (( APPSTORE )); then
        log "No notarization in the App Store lane — App Review replaces it"
    else
        warn "Skipping notarization (--no-notarize); .app signed but not notarized"
    fi
fi

fi  # end: skip build/sign/notarize-app in --dmg-only mode

# ─── Mac App Store pkg ────────────────────────────────────────────────────
if (( APPSTORE )); then
    verify_release_bundle_provenance "Mac App Store package creation" \
        || die "Source or signed app drifted before Mac App Store packaging."
    log "Building installer pkg (productbuild)"
    rm -f "$PKG_PATH"
    if [[ -n "$MAS_INSTALLER_IDENTITY" ]]; then
        unlock_build_keychain || true
        productbuild \
            --component "$APP_BUNDLE" /Applications \
            --sign "$MAS_INSTALLER_IDENTITY" \
            "$PKG_PATH"
        ok "Signed pkg: $PKG_PATH ($(du -h "$PKG_PATH" | cut -f1))"
    else
        productbuild \
            --component "$APP_BUNDLE" /Applications \
            "$PKG_PATH"
        warn "pkg is UNSIGNED (no PENSIEVE_MAS_INSTALLER_IDENTITY) — fine for local"
        warn "inspection; App Store submission needs a '3rd Party Mac Developer"
        warn "Installer' / 'Mac Installer Distribution' signed pkg."
        ok "Unsigned pkg: $PKG_PATH ($(du -h "$PKG_PATH" | cut -f1))"
    fi

    log "Entitlements on signed app (verify sandbox):"
    codesign -d --entitlements - "$APP_BUNDLE" 2>/dev/null | head -30

    verify_release_bundle_provenance "Mac App Store package publication" \
        || die "Source or signed app drifted during Mac App Store packaging."

    ok "App Store lane complete"
    echo ""
    echo "  App: $APP_BUNDLE"
    echo "  Pkg: $PKG_PATH"
    echo ""
    echo "  Verify entitlements: codesign -d --entitlements - '$APP_BUNDLE'"
    echo "  Submit (operator):   upload the signed pkg with Transporter.app;"
    echo "                       see docs/appstore-lane.md for the ASC checklist."
    exit 0
fi

# ─── DMG ──────────────────────────────────────────────────────────────────
if (( ! DO_DMG )); then
    verify_release_bundle_provenance "local app completion" \
        || die "Source or signed app drifted before local app completion."
    ok "Skipping DMG (--no-dmg): signed .app is ready at $APP_BUNDLE"
else
if (( PUBLISH_ONLY )); then
    [[ -f "$DMG_PATH" ]] || die "--publish-only: $DMG_PATH not found — run 'make release' first."
    codesign --verify --verbose=2 "$DMG_PATH" >/dev/null 2>&1 \
        || die "--publish-only: $DMG_PATH signature is invalid — run 'make release' first."
    xcrun stapler validate "$DMG_PATH" >/dev/null 2>&1 \
        || die "--publish-only: $DMG_PATH has no valid stapled notarization ticket — run 'make release' first."
    verify_reused_dmg_contents "$DMG_PATH" "--publish-only DMG content verification" \
        || die "--publish-only: the app inside $DMG_PATH is not this commit's verified build.
       Publishing it would ship another artifact under the label $BUILD_LABEL.
       Rebuild it from the verified app with make notarize (or make release-clean), then publish again."
    ok "Publish-only: reusing existing signed, notarized + stapled DMG at $DMG_PATH (contents verified)"
else
verify_release_bundle_provenance "DMG creation" \
    || die "Source or signed app drifted before DMG creation."
log "Building DMG"
rm -f "$DMG_PATH"
# Stage a drag-install layout: the app plus an /Applications symlink, so the
# mounted image offers the drop target instead of a lone .app.
DMG_STAGING="$DIST_DIR/dmg-staging"
build_provenance_cleanup_dmg_staging "$DMG_STAGING" \
    || die "Could not retire the previous DMG staging tree safely."
(
    # Invoked indirectly by the EXIT trap below.
    # shellcheck disable=SC2329
    cleanup_dmg_staging_on_exit() {
        local original_status="$?"
        trap - EXIT INT TERM
        if ! build_provenance_cleanup_dmg_staging "$DMG_STAGING"; then
            warn "Could not retire the read-only DMG staging tree: $DMG_STAGING"
            (( original_status != 0 )) || original_status=1
        fi
        exit "$original_status"
    }
    trap cleanup_dmg_staging_on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    mkdir -p "$DMG_STAGING"
    cp -R "$APP_BUNDLE" "$DMG_STAGING/"
    ln -s /Applications "$DMG_STAGING/Applications"
    hdiutil create \
        -volname "$DMG_VOLNAME" \
        -srcfolder "$DMG_STAGING" \
        -ov \
        -format UDZO \
        "$DMG_PATH" 2>&1 | tail -3
)
ok "DMG: $DMG_PATH ($(du -h "$DMG_PATH" | cut -f1))"

log "Signing DMG"
# Notarizing the .app sat between this and the last signature; long enough for
# an inactivity auto-lock to close the keychain again.
unlock_build_keychain || true
codesign --force --sign "$SIGNING_IDENTITY" --timestamp "$DMG_PATH"
codesign --verify --verbose=2 "$DMG_PATH" 2>&1 | tail -3

# ─── Notarize DMG ─────────────────────────────────────────────────────────
if (( DO_NOTARIZE )); then
    log "Submitting DMG for notarization"
    xcrun notarytool submit "$DMG_PATH" \
        --apple-id "$NOTARY_APPLE_ID" \
        --team-id "$NOTARY_TEAM_ID" \
        --password "$NOTARY_PASSWORD" \
        --wait \
        --timeout 30m 2>&1 | tee "$DIST_DIR/notary-dmg.log"

    if grep -q "status: Accepted" "$DIST_DIR/notary-dmg.log"; then
        ok "DMG notarized"
        log "Stapling DMG"
        xcrun stapler staple "$DMG_PATH"
        xcrun stapler validate "$DMG_PATH" 2>&1 | tail -3
        ok "DMG stapled"
    else
        SUB_ID="$(awk '/id: [0-9a-f-]+/{print $2; exit}' "$DIST_DIR/notary-dmg.log")"
        warn "DMG notarization NOT Accepted. Fetching log…"
        if [[ -n "${SUB_ID:-}" ]]; then
            xcrun notarytool log "$SUB_ID" \
                --apple-id "$NOTARY_APPLE_ID" \
                --team-id "$NOTARY_TEAM_ID" \
                --password "$NOTARY_PASSWORD" 2>&1 | tail -40
        fi
        die "DMG notarization failed"
    fi
fi
fi  # end: skip DMG build/sign/notarize in --publish-only mode

# Refresh the stable-named copy AFTER sign/notarize/staple: the staple ticket
# lives inside the DMG, so the copy stays validated, and the fixed name keeps
# the releases/latest/download/Pensieve.dmg funnel alive.
verify_release_bundle_provenance "DMG publication" \
    || die "Source or signed app drifted during DMG creation/notarization."
cp -f "$DMG_PATH" "$DMG_STABLE_PATH"
ok "Stable alias: $DMG_STABLE_PATH"

# ─── Landing page checksum ────────────────────────────────────────────────
# The download page advertises a SHA-256 for exactly this DMG, so the pipeline
# stamps it instead of asking a human to paste it after the fact. Hand-filling
# cannot be made correct: a failed run tempts the operator to paste the failed
# artifact's checksum, and the next successful run necessarily produces a
# different DMG (PensieveBuildDate is baked into the app; DMG creation is not
# byte-reproducible either). Stamping happens BEFORE anything is published,
# so neither GitHub nor the internal shelf can go out while the page still
# describes another artifact.
if (( PUBLISHES_DMG )); then
    DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
    [[ "$DMG_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "Could not compute the DMG SHA-256 for $DMG_PATH"
    landing_page_stamp_checksum "$LANDING_PAGE" "$DMG_SHA256" \
        || die "Could not stamp the release checksum into docs/index.html."
    landing_page_assert_published "$LANDING_PAGE" "$DMG_SHA256" "$APP_VERSION" "$LANDING_PAGE_ARTIFACT_URL" \
        || die "docs/index.html does not describe this build (checksum, version or artifact link) after stamping."
    ok "Landing page checksum: $DMG_SHA256"
    publish_notarized_github_release \
        || die "Could not publish the notarized DMG to GitHub Releases."
fi

# Internal release shelf (Codescribe convention: <root>/<App>/<version>/ with
# the artifact + SHA256SUMS.txt). Publishing lane only — local --no-notarize
# and --no-publish builds are not releases and must not land on the team
# shelf. A root that exists but cannot be written (the volume is there, the
# mkdir is refused) must not abort the GitHub publish that already happened
# above.
DEFAULT_INTERNAL_RELEASES_ROOT="/Volumes/vc-workspace/_RELEASES"
if [[ -f "$DEFAULT_INTERNAL_RELEASES_ROOT/POINTER.txt" && -d "$HOME/Library/Mobile Documents/com~apple~CloudDocs/_RELEASES" ]]; then
    DEFAULT_INTERNAL_RELEASES_ROOT="$HOME/Library/Mobile Documents/com~apple~CloudDocs/_RELEASES"
fi
INTERNAL_RELEASES_ROOT="${PENSIEVE_INTERNAL_RELEASES:-$DEFAULT_INTERNAL_RELEASES_ROOT}"
if (( PUBLISHES_DMG )); then
    if [[ -d "$INTERNAL_RELEASES_ROOT" ]]; then
        INTERNAL_DIR="$INTERNAL_RELEASES_ROOT/$APP_NAME/$APP_VERSION"
        if mkdir -p "$INTERNAL_DIR"; then
            cp -f "$DMG_PATH" "$INTERNAL_DIR/"
            (cd "$INTERNAL_DIR" && shasum -a 256 ./*.dmg > SHA256SUMS.txt)
            ok "Internal release: $INTERNAL_DIR/$(basename "$DMG_PATH")"
        else
            warn "Internal releases root not writable at $INTERNAL_RELEASES_ROOT — skipped internal publish"
        fi
    else
        warn "Internal releases root missing at $INTERNAL_RELEASES_ROOT — skipped internal publish"
    fi
fi
fi  # end: skip DMG build/sign/notarize in --no-dmg mode

# ─── Final Gatekeeper check ───────────────────────────────────────────────
assert_release_head_unchanged "before release completion"
log "Gatekeeper assessment"
spctl --assess --type execute --verbose "$APP_BUNDLE" 2>&1 | tail -3 || warn "spctl assessment failed (may be OK before stapler)"
if (( DO_DMG )); then
    spctl --assess --type open --context context:primary-signature "$DMG_PATH" 2>&1 | tail -3 || warn "DMG spctl check failed (may be OK)"
fi

# ─── Landing page publication gate ─────────────────────────────────────────
# Re-read the page at the end: this repo is worked in shared worktrees, so the
# stamp above can be clobbered by a concurrent edit or a checkout between then
# and now. The check is fail-closed and covers the WHOLE published contract —
# checksum, declared version and artifact link. Re-checking only the checksum
# would let a run that produced 0.4.3 report success for a page whose version
# line was moved to 0.4.4 mid-build, publishing a version/checksum mismatch.
if (( PUBLISHES_DMG )); then
    landing_page_assert_published "$LANDING_PAGE" "$DMG_SHA256" "$APP_VERSION" "$LANDING_PAGE_ARTIFACT_URL" \
        || die "docs/index.html no longer describes this build (checksum $DMG_SHA256, version $APP_VERSION, artifact $LANDING_PAGE_ARTIFACT_URL)."
fi

ok "Release pipeline complete"
echo ""
echo "  App: $APP_BUNDLE"
(( DO_DMG )) && echo "  DMG: $DMG_PATH"
echo ""
echo "  Open production identity/state: open '$APP_BUNDLE'  # fresh test: make manual-smoke"
if (( DO_DMG )); then
    echo "  Verify staple: xcrun stapler validate '$APP_BUNDLE'"
    echo "  Open DMG: open '$DMG_PATH'"
fi
if (( PUBLISHES_DMG )); then
    echo ""
    echo "  docs/index.html now advertises $DMG_SHA256 — commit it with this release."
    if [[ -n "$GITHUB_RELEASE_URL" ]]; then
        echo "  GitHub: $GITHUB_RELEASE_URL"
    fi
fi
