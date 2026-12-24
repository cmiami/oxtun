#!/bin/bash
# Builds a release of the app: a disk image for people and an installer
# package for MDM, both universal, signed with Developer ID, notarized and
# stapled, in dist/.
#
#   Scripts/release.sh --notary-profile <profile> [--sparkle-account <name>]
#       The release. Needs a clean git tree. Leaves in dist/:
#       <Product>-<version>.dmg, <Product>-<version>.pkg, export/<Product>.app
#       (the signed, stapled app both were made from), <Product>.xcarchive
#       (dSYMs) and <Product>-<version>.txt (size, SHA-256 and, with
#       --sparkle-account, the disk image's update signature).
#   Scripts/release.sh --no-notarize
#       Signs everything but sends nothing to Apple. Output in
#       build/not-notarized/, file names marked "-not-notarized".
#   Scripts/release.sh --unsigned            (same as --dry-run)
#       Everything that needs no credentials: the build, every check, ad-hoc
#       signatures in the release order, the disk image and an unsigned
#       package. Output in build/unsigned/, file names marked "-unsigned".
#       Built with a placeholder team and update key; never notarized.
#   Scripts/release.sh --bump-build
#       Raises CURRENT_PROJECT_VERSION in Config/Base.xcconfig, the build
#       number (CFBundleVersion) of the app and the extension, by one. Builds
#       nothing. Commit the change before the release.
#
# Options (each also as an environment variable):
#   --notary-profile <profile>  OXTUN_NOTARY_PROFILE      Keychain profile of `notarytool store-credentials`.
#   --app-identity NAME       OXTUN_APP_IDENTITY        Default "Developer ID Application".
#   --installer-identity NAME OXTUN_INSTALLER_IDENTITY  Default "Developer ID Installer".
#   --app-profile FILE        OXTUN_APP_PROFILE_FILE    Developer ID provisioning profile of the app.
#                                                       Default Config/App.provisionprofile.
#   --tunnel-profile FILE     OXTUN_TUNNEL_PROFILE_FILE The extension's. Default Config/Tunnel.provisionprofile.
#   --sparkle-account NAME    OXTUN_SPARKLE_ACCOUNT     Keychain account of the update-signing key. With
#                                                       it, the disk image is signed with Sparkle's
#                                                       sign_update before anything reaches dist/;
#                                                       without it, that step is skipped.
# The team identifier and the update public key come from Config/Local.xcconfig.
# No credential is ever given to this script: only names of things in the keychain.
#
# One route for every mode: Xcode archives without signing, and this script
# signs a copy inside-out. See docs/BUILDING.md.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Sparkle 2.11.1 (project.yml) as its release archive has it: the code directory hash of each
# architecture's signature, for the framework the app ships and for sign_update. Change these
# together with the version in project.yml.
SPARKLE_CDHASHES='cdhash H"740235628c14bbb5126dcfabcfe78592d6e9a658" or cdhash H"43787932077c209d12714900dd5c7ced1f6f88a5"'
SIGN_UPDATE_CDHASHES='cdhash H"2af8957e4ad39f049c3cdaa35154564606201a82" or cdhash H"f812be8cef5273e27146c3943c08c0e6b63b193f"'
# Not base64 of 32 bytes, so no updater can ever accept it as a key.
PLACEHOLDER_KEY="UNSIGNED-EXERCISE-NOT-A-KEY"
PLACEHOLDER_TEAM="UNSIGNED00"

MODE=release
BASE_XCCONFIG="$ROOT/Config/Base.xcconfig"
NOTARY_PROFILE="${OXTUN_NOTARY_PROFILE:-}"
APP_IDENTITY="${OXTUN_APP_IDENTITY:-Developer ID Application}"
INSTALLER_IDENTITY="${OXTUN_INSTALLER_IDENTITY:-Developer ID Installer}"
APP_PROFILE_FILE="${OXTUN_APP_PROFILE_FILE:-$ROOT/Config/App.provisionprofile}"
TUNNEL_PROFILE_FILE="${OXTUN_TUNNEL_PROFILE_FILE:-$ROOT/Config/Tunnel.provisionprofile}"
SPARKLE_ACCOUNT="${OXTUN_SPARKLE_ACCOUNT:-}"

die() { printf 'error: %s\n' "$*" >&2; exit 1; }
step() { printf '\n== %s\n' "$*"; }
usage() { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --unsigned|--dry-run) MODE=unsigned; shift ;;
        --no-notarize) MODE=not-notarized; shift ;;
        --bump-build) [[ $# -eq 1 && "$MODE" == release ]] || die "--bump-build takes no other option"; MODE=bump-build; shift ;;
        --notary-profile|--app-identity|--installer-identity|--app-profile|--tunnel-profile|--sparkle-account)
            [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value"
            case "$1" in
                --notary-profile) NOTARY_PROFILE="$2" ;;
                --app-identity) APP_IDENTITY="$2" ;;
                --installer-identity) INSTALLER_IDENTITY="$2" ;;
                --app-profile) APP_PROFILE_FILE="$2" ;;
                --tunnel-profile) TUNNEL_PROFILE_FILE="$2" ;;
                --sparkle-account) SPARKLE_ACCOUNT="$2" ;;
            esac
            shift 2 ;;
        *) usage ;;
    esac
done

if [[ "$MODE" == bump-build ]]; then
    [[ "$(grep -c '^CURRENT_PROJECT_VERSION = ' "$BASE_XCCONFIG" || true)" == 1 ]] \
        || die "Config/Base.xcconfig must set CURRENT_PROJECT_VERSION on exactly one line"
    current="$(sed -n 's/^CURRENT_PROJECT_VERSION = //p' "$BASE_XCCONFIG")"
    [[ "$current" =~ ^[1-9][0-9]*$ ]] || die "CURRENT_PROJECT_VERSION is '$current', not a positive integer (Config/Base.xcconfig)"
    next=$((current + 1))
    sed -i '' "s/^CURRENT_PROJECT_VERSION = $current\$/CURRENT_PROJECT_VERSION = $next/" "$BASE_XCCONFIG"
    echo "CURRENT_PROJECT_VERSION $current -> $next in Config/Base.xcconfig. Commit it before the release."
    exit 0
fi

case "$MODE" in
    release) MARK="" OUT="$ROOT/dist" ;;
    *) MARK="-$MODE" OUT="$ROOT/build/$MODE" ;;
esac
if [[ "$MODE" != release ]]; then
    [[ -z "$NOTARY_PROFILE" ]] || die "--$MODE never notarizes: drop the notary profile (OXTUN_NOTARY_PROFILE)"
    [[ -z "$SPARKLE_ACCOUNT" ]] || die "--$MODE output is not a release: drop the Sparkle account (OXTUN_SPARKLE_ACCOUNT)"
else
    [[ -n "$NOTARY_PROFILE" ]] || die "a release is notarized: pass --notary-profile <profile> (created once with 'xcrun notarytool store-credentials <profile>'), or use --no-notarize or --unsigned"
    [[ -z "$(git -C "$ROOT" status --porcelain)" ]] || die "the working tree is not clean; a release builds exactly one commit"
fi
if [[ "$MODE" != unsigned ]]; then
    [[ -f "$APP_PROFILE_FILE" ]] || die "the app's Developer ID provisioning profile is not at $APP_PROFILE_FILE (--app-profile FILE)"
    [[ -f "$TUNNEL_PROFILE_FILE" ]] || die "the extension's Developer ID provisioning profile is not at $TUNNEL_PROFILE_FILE (--tunnel-profile FILE)"
fi

"$ROOT/Scripts/bootstrap.sh"

# The unsigned exercise must not be mistakable for a release, and must not
# need Config/Local.xcconfig: it gets a placeholder team and update key.
overrides=()
[[ "$MODE" != unsigned ]] || overrides=("DEVELOPMENT_TEAM=$PLACEHOLDER_TEAM" "OXTUN_UPDATE_PUBLIC_KEY=$PLACEHOLDER_KEY")

# Names and numbers come from the build settings, so a product rename needs no
# change here.
settings="$(xcodebuild -project "$ROOT/Oxtun.xcodeproj" -target Oxtun -configuration Release -showBuildSettings ${overrides[@]+"${overrides[@]}"} 2>/dev/null)"
setting() { sed -n "s/^[[:space:]]*$1 = //p" <<<"$settings" | head -1; }
PRODUCT="$(setting OXTUN_PRODUCT_NAME)"
APP_ID="$(setting OXTUN_APP_BUNDLE_ID)"
TUNNEL_ID="$(setting OXTUN_TUNNEL_BUNDLE_ID)"
CLI_NAME="$(setting OXTUN_CLI_NAME)"
APP_GROUP="$(setting OXTUN_APP_GROUP)"
VERSION="$(setting MARKETING_VERSION)"
BUILD="$(setting CURRENT_PROJECT_VERSION)"
TEAM="$(setting DEVELOPMENT_TEAM)"
UPDATE_KEY="$(setting OXTUN_UPDATE_PUBLIC_KEY)"
for value in "$PRODUCT" "$APP_ID" "$TUNNEL_ID" "$CLI_NAME" "$APP_GROUP" "$VERSION"; do
    [[ -n "$value" ]] || die "could not read the build settings (Config/Base.xcconfig)"
done
[[ -n "$TEAM" ]] || die "DEVELOPMENT_TEAM is empty: set it in Config/Local.xcconfig (template: Config/Local.example.xcconfig)"
[[ -n "$UPDATE_KEY" ]] || die "OXTUN_UPDATE_PUBLIC_KEY is empty: set it in Config/Local.xcconfig"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "MARKETING_VERSION is '$VERSION', not like 1.2.3 (Config/Base.xcconfig)"
[[ "$BUILD" =~ ^[1-9][0-9]*$ ]] || die "CURRENT_PROJECT_VERSION is '$BUILD', not a positive integer (Config/Base.xcconfig)"
if [[ "$MODE" != unsigned ]]; then
    [[ "$(base64 -d <<<"$UPDATE_KEY" 2>/dev/null | wc -c | tr -d ' ')" == 32 ]] \
        || die "OXTUN_UPDATE_PUBLIC_KEY is not an EdDSA public key (32 bytes, base64)"
fi

DERIVED="$ROOT/build/DerivedData"
WORK="$ROOT/build/release-work"
ARCHIVE="$WORK/$PRODUCT.xcarchive"
APP="$WORK/stage/$PRODUCT.app"
TUNNEL="$APP/Contents/Library/SystemExtensions/$TUNNEL_ID.systemextension"
CLI="$APP/Contents/Helpers/$CLI_NAME"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"
SPARKLE_ARTIFACT="$DERIVED/SourcePackages/artifacts/sparkle/Sparkle"
SIGN_UPDATE="$SPARKLE_ARTIFACT/bin/sign_update"
DMG_NAME="$PRODUCT-$VERSION$MARK.dmg"
PKG_NAME="$PRODUCT-$VERSION$MARK.pkg"
DMG="$WORK/$DMG_NAME"
PKG="$WORK/$PKG_NAME"
# The team's Developer ID Application certificate, as a code requirement.
DEVELOPER_ID="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"$TEAM\""

MOUNT=""
cleanup() { [[ -z "$MOUNT" ]] || { hdiutil detach -quiet -force "$MOUNT"; rmdir "$MOUNT"; } 2>/dev/null || true; }
trap cleanup EXIT
rm -rf "$WORK"
mkdir -p "$WORK/stage"

step "Archive $PRODUCT $VERSION (build $BUILD), universal, not signed by Xcode"
# Config/Release.xcconfig makes the Release configuration universal and
# unsigned. On failure the log stays in build/release-work/.
if ! xcodebuild archive \
    -project "$ROOT/Oxtun.xcodeproj" -scheme Oxtun -configuration Release \
    -destination "generic/platform=macOS" \
    -derivedDataPath "$DERIVED" -archivePath "$ARCHIVE" \
    ${overrides[@]+"${overrides[@]}"} >"$WORK/xcodebuild.log" 2>&1; then
    grep -E '(error|warning): ' "$WORK/xcodebuild.log" | sort -u | head -40 >&2 || true
    die "xcodebuild archive failed; full log: $WORK/xcodebuild.log"
fi
ditto "$ARCHIVE/Products/Applications/$PRODUCT.app" "$APP"
xattr -cr "$APP"

step "Check and trim Sparkle"
# What is signed as ours below must be Sparkle's release byte for byte: the
# fetched copy has the pinned signatures, and the archived one equals it but
# for the headers and modules Xcode leaves out.
codesign --verify --strict --deep -R="$SPARKLE_CDHASHES" "$SPARKLE_ARTIFACT/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" 2>/dev/null \
    || die "the fetched Sparkle.framework is not the pinned release (SPARKLE_CDHASHES)"
diff -r --no-dereference -x Headers -x PrivateHeaders -x Modules \
    "$SPARKLE_ARTIFACT/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$SPARKLE" >/dev/null \
    || die "the archived Sparkle.framework differs from the pinned release"
codesign --verify --strict -R="$SIGN_UPDATE_CDHASHES" "$SIGN_UPDATE" 2>/dev/null \
    || die "Sparkle's sign_update is not the pinned release (SIGN_UPDATE_CDHASHES)"
# Sparkle's XPC services exist for sandboxed apps (Sparkle's documentation,
# "Removing the XPC Services"). This app is not sandboxed and does not ask for
# them, so they are dead code that would still have to be signed and
# notarized. Headers and modules serve compilers only.
plist() { plutil -extract "$2" raw -o - "$1" 2>/dev/null || true; }
INFO="$APP/Contents/Info.plist"
for key in SUEnableInstallerLauncherService SUEnableDownloaderService SUEnableInstallerConnectionService SUEnableInstallerStatusService; do
    [[ -z "$(plist "$INFO" "$key")" ]] || die "Info.plist sets $key, which needs Sparkle's XPC services; this script removes them"
done
! grep -q "com.apple.security.app-sandbox" "$ROOT/Config/Entitlements/App.DeveloperID.entitlements" \
    || die "the app is sandboxed, so Sparkle needs its XPC services; this script removes them"
[[ -L "$SPARKLE/Versions/Current" ]] || die "Sparkle.framework is missing or not a versioned framework"
SPARKLE_V="$SPARKLE/Versions/$(readlink "$SPARKLE/Versions/Current")"
for piece in XPCServices Headers PrivateHeaders Modules; do
    rm -rf "$SPARKLE/$piece" "$SPARKLE_V/$piece"
done
for piece in Sparkle Autoupdate Updater.app; do
    [[ -e "$SPARKLE_V/$piece" ]] || die "Sparkle.framework lacks $piece"
done
echo "Sparkle $(plist "$SPARKLE_V/Resources/Info.plist" CFBundleShortVersionString), without XPC services"

# Every Mach-O file in the bundle, one per line.
macho_files() {
    find "$1" -type f -print0 | while IFS= read -r -d '' f; do
        case "$(file -b "$f")" in Mach-O*) printf '%s\n' "$f" ;; esac
    done
}
macho_files "$APP" >"$WORK/macho.txt"

step "Check the bundle"
[[ "$(plist "$INFO" CFBundleIdentifier)" == "$APP_ID" ]] || die "the app's bundle identifier is not $APP_ID"
[[ "$(plist "$INFO" SUFeedURL)" == https://* ]] || die "SUFeedURL is not an https URL"
[[ -n "$(plist "$INFO" SUPublicEDKey)" ]] || die "SUPublicEDKey is empty"
[[ "$(plist "$INFO" SUPublicEDKey)" == "$UPDATE_KEY" ]] || die "SUPublicEDKey is not the configured update key"
# Signed feed, no fallback to an unsigned one after it fails, downloads checked before extraction, no packages.
for pair in SURequireSignedFeed=true SUSignedFeedFailureExpirationInterval=0 SUVerifyUpdateBeforeExtraction=true SUAllowsPackageUpdates=false; do
    [[ "$(plist "$INFO" "${pair%=*}")" == "${pair#*=}" ]] || die "Info.plist: ${pair%=*} is not ${pair#*=}"
done
[[ -d "$TUNNEL" ]] || die "no system extension at Contents/Library/SystemExtensions/$TUNNEL_ID.systemextension"
[[ "$(find "$APP/Contents/Library/SystemExtensions" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')" == 1 ]] \
    || die "Contents/Library/SystemExtensions holds more than the one extension"
TUNNEL_INFO="$TUNNEL/Contents/Info.plist"
[[ "$(plist "$TUNNEL_INFO" CFBundleIdentifier)" == "$TUNNEL_ID" ]] || die "the extension's bundle identifier is not $TUNNEL_ID"
[[ "$(plist "$TUNNEL_INFO" CFBundlePackageType)" == SYSX ]] || die "the extension's package type is not SYSX"
[[ -x "$TUNNEL/Contents/MacOS/$(plist "$TUNNEL_INFO" CFBundleExecutable)" ]] || die "the extension has no executable"
[[ "$(plist "$TUNNEL_INFO" NetworkExtension.NEMachServiceName)" == "$APP_GROUP.tunnel" ]] \
    || die "the extension's Mach service is not under its app group"
[[ -f "$CLI" && -x "$CLI" ]] || die "no command-line helper at Contents/Helpers/$CLI_NAME"
# One version, one build number, in the app and the extension alike.
for info in "$INFO" "$TUNNEL_INFO"; do
    [[ "$(plist "$info" CFBundleShortVersionString)" == "$VERSION" ]] || die "$info: CFBundleShortVersionString is not $VERSION"
    [[ "$(plist "$info" CFBundleVersion)" == "$BUILD" ]] || die "$info: CFBundleVersion is not $BUILD"
done
[[ "$(plist "$INFO" LSMinimumSystemVersion)" == "$(setting MACOSX_DEPLOYMENT_TARGET)" ]] || die "LSMinimumSystemVersion is not the deployment target"
echo "identifiers, extension location, helper, update feed, key and policy, version $VERSION ($BUILD) in app and extension: ok"

universal() {
    local archs; archs=" $(lipo -archs "$1") "
    [[ "$archs" == *" arm64 "* && "$archs" == *" x86_64 "* ]] || die "not universal (arm64 and x86_64):$archs$1"
}
# The extension's executable links the engine, so this covers the engine too.
while IFS= read -r f; do universal "$f"; done <"$WORK/macho.txt"
echo "universal: all $(wc -l <"$WORK/macho.txt" | tr -d ' ') Mach-O files in the bundle"

# Nothing shipped may name the machine or the person that built it, and the
# demo backend (Debug only) must not be in the product.
# strings goes to a file first: under pipefail, grep -q leaving early would
# kill strings and turn a match into "no match".
has_string() {  # has_string FILE GREP_ARGUMENTS...
    strings -a - "$1" >"$WORK/strings.txt"; shift
    grep -q "$@" "$WORK/strings.txt"
}
while IFS= read -r f; do
    if has_string "$f" -F -e "$HOME" -e '/Users/' -e '/Volumes/'; then
        grep -F -e "$HOME" -e '/Users/' -e '/Volumes/' "$WORK/strings.txt" | head -5 >&2 || true
        die "build-machine paths in ${f#"$WORK/stage/"}"
    fi
done <"$WORK/macho.txt"
if grep -rIlF -e "$HOME" -e '/Users/' -e '/Volumes/' "$APP" >"$WORK/path-leaks.txt" 2>/dev/null; then
    cat "$WORK/path-leaks.txt" >&2
    die "build-machine paths in the bundle's resources"
fi
if has_string "$APP/Contents/MacOS/$(plist "$INFO" CFBundleExecutable)" -e '--demo'; then
    die "the app binary contains the Debug-only demo mode (--demo)"
fi
echo "no build-machine paths, no demo mode: ok"

step "Sign"
# Inside-out, each item after everything inside it, never --deep: Sparkle's
# helper, its updater app, the framework, the extension, the helper, the app.
if [[ "$MODE" == unsigned ]]; then
    IDENTITY="-"; TIMESTAMP="--timestamp=none"
else
    IDENTITY="$APP_IDENTITY"; TIMESTAMP="--timestamp"
fi
# What Xcode would have derived from the entitlements files: the build
# setting expanded, and the two identifiers a provisioning profile is matched by.
entitlements() {  # entitlements SOURCE BUNDLE_ID OUTPUT
    sed "s/\$(OXTUN_APP_GROUP)/$APP_GROUP/g" "$1" >"$3"
    ! grep -q '\$(' "$3" || die "$1 has a build setting this script does not expand"
    /usr/libexec/PlistBuddy -c "Add :com.apple.application-identifier string $TEAM.$2" \
        -c "Add :com.apple.developer.team-identifier string $TEAM" "$3" >/dev/null
    ! grep -q "get-task-allow" "$3" || die "$1 carries get-task-allow, which notarization rejects"
}
entitlements "$ROOT/Config/Entitlements/App.DeveloperID.entitlements" "$APP_ID" "$WORK/app.entitlements"
entitlements "$ROOT/Config/Entitlements/Tunnel.DeveloperID.entitlements" "$TUNNEL_ID" "$WORK/tunnel.entitlements"

# profile FILE BUNDLE_ID DESTINATION: checks a Developer ID profile and embeds it.
profile() {
    local decoded="$WORK/profile.plist"
    security cms -D -i "$1" -o "$decoded" 2>/dev/null || die "$1 is not a provisioning profile"
    local pb=/usr/libexec/PlistBuddy
    [[ "$($pb -c 'Print :Entitlements:com.apple.application-identifier' "$decoded" 2>/dev/null)" == "$TEAM.$2" ]] \
        || die "$1 is not a profile for $2 of the team in Config/Local.xcconfig"
    [[ "$($pb -c 'Print :ProvisionsAllDevices' "$decoded" 2>/dev/null)" == true ]] \
        || die "$1 is not a Developer ID profile (it is tied to registered devices)"
    grep -q 'packet-tunnel-provider-systemextension' \
        <<<"$($pb -c 'Print :Entitlements:com.apple.developer.networking.networkextension' "$decoded" 2>/dev/null)" \
        || die "$1 does not allow packet-tunnel-provider-systemextension (Network Extensions capability, Developer ID)"
    [[ "$(plutil -extract ExpirationDate raw -o - "$decoded")" > "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ]] || die "$1 has expired"
    if [[ "$2" == "$APP_ID" ]]; then
        [[ "$($pb -c 'Print :Entitlements:com.apple.developer.system-extension.install' "$decoded" 2>/dev/null)" == true ]] \
            || die "$1 does not allow com.apple.developer.system-extension.install (System Extension capability)"
    fi
    rm -f "$decoded"
    cp "$1" "$3/Contents/embedded.provisionprofile"
}
if [[ "$MODE" != unsigned ]]; then
    profile "$APP_PROFILE_FILE" "$APP_ID" "$APP"
    profile "$TUNNEL_PROFILE_FILE" "$TUNNEL_ID" "$TUNNEL"
fi

sign() {  # sign PATH [codesign options]
    local path="$1"; shift
    codesign --force --sign "$IDENTITY" --options runtime "$TIMESTAMP" "$@" "$path" 2>"$WORK/codesign.err" \
        || { cat "$WORK/codesign.err" >&2; die "could not sign ${path#"$WORK/stage/"} with '$IDENTITY'"; }
}
# Sparkle's own pieces as its signing guide has them: no entitlements.
sign "$SPARKLE_V/Autoupdate"
sign "$SPARKLE_V/Updater.app"
sign "$SPARKLE"
sign "$TUNNEL" --entitlements "$WORK/tunnel.entitlements"
sign "$CLI" --identifier "$APP_ID.cli"
sign "$APP" --entitlements "$WORK/app.entitlements"

# check_code PATH [ENTITLEMENTS]: who signed it, hardened runtime, timestamp,
# and exactly the entitlements given (none when omitted).
normal() { plutil -convert xml1 -o - - ; }
check_code() {
    local d e want
    d="$(codesign --display --verbose=4 "$1" 2>&1)" || die "not signed: $1"
    grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\(.*runtime' <<<"$d" || die "no hardened runtime: $1"
    if [[ "$MODE" == unsigned ]]; then
        grep -q '^Signature=adhoc' <<<"$d" || die "expected an ad-hoc signature: $1"
    else
        grep -q '^Authority=Developer ID Application: ' <<<"$d" || die "not signed with a Developer ID Application certificate: $1"
        grep -q "^TeamIdentifier=$TEAM\$" <<<"$d" || die "not signed by the team in Config/Local.xcconfig: $1"
        grep -q '^Timestamp=' <<<"$d" || die "no secure timestamp: $1"
    fi
    e="$(codesign --display --entitlements - --xml "$1" 2>/dev/null || true)"
    if [[ -n "${2:-}" ]]; then
        want="$(normal <"$2")"
        [[ -n "$e" && "$(normal <<<"$e")" == "$want" ]] || die "entitlements differ from $(basename "$2"): $1"
    else
        [[ -z "$e" ]] || die "unexpected entitlements: $1"
    fi
}
codesign --verify --deep --strict "$APP" 2>"$WORK/codesign.err" || { cat "$WORK/codesign.err" >&2; die "the app's signature does not verify"; }
check_code "$SPARKLE_V/Autoupdate"
check_code "$SPARKLE_V/Updater.app"
check_code "$SPARKLE"
check_code "$TUNNEL" "$WORK/tunnel.entitlements"
check_code "$CLI"
check_code "$APP" "$WORK/app.entitlements"
[[ "$(codesign --display --verbose=2 "$CLI" 2>&1 | sed -n 's/^Identifier=//p')" == "$APP_ID.cli" ]] || die "the helper's signing identifier is not $APP_ID.cli"
[[ "$("$CLI" --version)" == "$CLI_NAME $VERSION" ]] || die "the helper reports '$("$CLI" --version)', not $CLI_NAME $VERSION (CLI/Sources/OxtunCLI/Version.swift)"
# Nothing with code in it was left out of the list above.
while IFS= read -r f; do
    codesign --verify --strict "$f" 2>/dev/null || die "a Mach-O file is not validly signed: ${f#"$WORK/stage/"}"
    [[ "$MODE" == unsigned ]] || grep -q "^TeamIdentifier=$TEAM\$" <<<"$(codesign --display --verbose=2 "$f" 2>&1)" \
        || die "a Mach-O file kept someone else's signature: ${f#"$WORK/stage/"}"
done <"$WORK/macho.txt"
echo "signed inside-out, hardened runtime, entitlements as configured; codesign --verify --deep --strict: ok"

# notarize FILE: submits and waits; fails unless Apple accepts it.
notarize() {
    [[ "$MODE" == release ]] || die "internal: only a release is notarized"
    local result="$WORK/notary-$(basename "$1").json" id status
    xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json >"$result" \
        || { cat "$result" >&2; die "notarytool could not submit $(basename "$1") (is '$NOTARY_PROFILE' a keychain profile?)"; }
    id="$(plutil -extract id raw -o - "$result")"
    status="$(plutil -extract status raw -o - "$result")"
    echo "$(basename "$1"): $status ($id)"
    if [[ "$status" != Accepted ]]; then
        xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        die "notarization of $(basename "$1") is $status"
    fi
}
# assess LABEL COMMAND...: Gatekeeper's verdict, which must be "Notarized Developer ID".
assess() {
    local label="$1" out; shift
    out="$("$@" 2>&1)" || { grep -v '^origin=' <<<"$out" >&2; die "$label: Gatekeeper rejects it"; }
    grep -q 'source=Notarized Developer ID' <<<"$out" || die "$label: not 'Notarized Developer ID'"
    echo "$label: Notarized Developer ID"
}

if [[ "$MODE" == release ]]; then
    step "Notarize the app"
    # First the app alone, so the copy in the disk image and the one the
    # package installs each carry their own ticket and pass offline.
    ditto -c -k --keepParent "$APP" "$WORK/$PRODUCT.zip"
    notarize "$WORK/$PRODUCT.zip"
    rm -f "$WORK/$PRODUCT.zip"
    xcrun stapler staple -q "$APP"
    xcrun stapler validate -q "$APP"
    codesign --verify --deep --strict "$APP"
    assess "app" spctl --assess --type execute -vv "$APP"
fi

step "Disk image"
# The app and an Applications alias to drag it onto: a system extension only
# activates from /Applications.
mkdir "$WORK/dmg"
ditto "$APP" "$WORK/dmg/$PRODUCT.app"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname "$PRODUCT" -srcfolder "$WORK/dmg" -fs HFS+ -format ULFO -ov "$DMG"
rm -rf "$WORK/dmg"
if [[ "$MODE" != unsigned ]]; then
    codesign --force --sign "$APP_IDENTITY" --timestamp --identifier "$APP_ID.dmg" "$DMG"
    codesign --verify --strict -R="$DEVELOPER_ID" "$DMG" || die "the disk image is not signed with the team's Developer ID Application certificate"
fi

step "Installer package"
# A product archive (distribution package) around one component: that is the
# form MDM servers require, and it can say which Macs it installs on. No
# scripts, so installing runs and launches nothing; the app is not
# relocatable, so it always lands in /Applications, where the extension must
# live; and it is installed whatever version is already there, so an
# administrator can also roll back.
mkdir -p "$WORK/pkgroot/Applications" "$WORK/pkg"
ditto "$APP" "$WORK/pkgroot/Applications/$PRODUCT.app"
pkgbuild --quiet --analyze --root "$WORK/pkgroot" "$WORK/component.plist"
plutil -replace 0.BundleIsRelocatable -bool NO "$WORK/component.plist"
plutil -replace 0.BundleIsVersionChecked -bool NO "$WORK/component.plist"
plutil -replace 0.BundleOverwriteAction -string upgrade "$WORK/component.plist"
pkgbuild --quiet --root "$WORK/pkgroot" --component-plist "$WORK/component.plist" \
    --identifier "$APP_ID.pkg" --version "$VERSION" --install-location / "$WORK/pkg/$PRODUCT.pkg"
# Without the architectures, Installer on Apple silicon asks for Rosetta.
cat >"$WORK/requirements.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>os</key><array><string>$(plist "$INFO" LSMinimumSystemVersion)</string></array>
<key>arch</key><array><string>arm64</string><string>x86_64</string></array>
</dict></plist>
EOF
productbuild --quiet --synthesize --product "$WORK/requirements.plist" --package "$WORK/pkg/$PRODUCT.pkg" "$WORK/distribution.xml"
# installer_signature PKG: Apple's chain, the team's Developer ID Installer
# certificate as the leaf, and a trusted timestamp.
installer_signature() {
    local out
    out="$(pkgutil --check-signature "$1" 2>&1)" || die "the package's signature does not verify"
    grep -q '^ *Status: signed by a developer certificate issued by Apple' <<<"$out" \
        || die "the package's certificate is not one Apple issued to a developer"
    grep -Eq "^ *1\. Developer ID Installer: .* \($TEAM\)\$" <<<"$out" \
        || die "the package is not signed with the Developer ID Installer certificate of the team in Config/Local.xcconfig"
    grep -q 'trusted timestamp' <<<"$out" || die "the package has no trusted timestamp"
}
pkg_sign=()
[[ "$MODE" == unsigned ]] || pkg_sign=(--sign "$INSTALLER_IDENTITY" --timestamp)
productbuild --quiet --distribution "$WORK/distribution.xml" --package-path "$WORK/pkg" \
    --identifier "$APP_ID.pkg" --version "$VERSION" ${pkg_sign[@]+"${pkg_sign[@]}"} "$PKG" 2>"$WORK/productbuild.err" \
    || { cat "$WORK/productbuild.err" >&2; die "could not build the package (is '$INSTALLER_IDENTITY' in the keychain?)"; }
rm -rf "$WORK/pkgroot" "$WORK/pkg"
if [[ "$MODE" != unsigned ]]; then
    installer_signature "$PKG"
fi

if [[ "$MODE" == release ]]; then
    step "Notarize the disk image and the package"
    for artifact in "$DMG" "$PKG"; do
        notarize "$artifact"
        xcrun stapler staple -q "$artifact"
        xcrun stapler validate -q "$artifact"
    done
    assess "disk image" spctl --assess --type open --context context:primary-signature -vv "$DMG"
    assess "package" spctl --assess --type install -vv "$PKG"
fi

step "Verify what the artefacts contain"
hdiutil verify -quiet "$DMG" || die "the disk image is damaged"
# Not under build/: a volume without ownership refuses mount points.
MOUNT="$(mktemp -d "${TMPDIR:-/tmp}/oxtun-mount.XXXXXX")"
hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$MOUNT" "$DMG" || die "could not attach the disk image"
[[ "$(readlink "$MOUNT/Applications")" == /Applications ]] || die "the disk image has no Applications alias"
diff -r --no-dereference "$APP" "$MOUNT/$PRODUCT.app" >/dev/null || die "the app in the disk image differs from the signed app"
codesign --verify --deep --strict "$MOUNT/$PRODUCT.app" || die "the app in the disk image does not verify"
hdiutil detach -quiet "$MOUNT"
rmdir "$MOUNT"
MOUNT=""
echo "disk image: holds the signed app, byte for byte, and an Applications alias"

pkgutil --expand-full "$PKG" "$WORK/expanded"
[[ -z "$(find "$WORK/expanded" -name Scripts -o -name preinstall -o -name postinstall -o -name preflight -o -name postflight)" ]] \
    || die "the package carries install scripts"
! grep -q -e '<relocate>' -e '<scripts' "$WORK/expanded/$PRODUCT.pkg/PackageInfo" || die "the package is relocatable or has scripts"
grep -q 'postinstall-action="none"' "$WORK/expanded/$PRODUCT.pkg/PackageInfo" || die "the package asks for a restart or logout"
grep -q 'install-location="/"' "$WORK/expanded/$PRODUCT.pkg/PackageInfo" || die "the package does not install at /"
grep -q 'hostArchitectures="arm64,x86_64"' "$WORK/expanded/Distribution" || die "the package does not declare both architectures"
[[ "$(cd "$WORK/expanded/$PRODUCT.pkg/Payload" && find . -mindepth 1 -maxdepth 2 | sort | tr '\n' ' ')" == "./Applications ./Applications/$PRODUCT.app " ]] \
    || die "the package installs something other than /Applications/$PRODUCT.app"
diff -r --no-dereference "$APP" "$WORK/expanded/$PRODUCT.pkg/Payload/Applications/$PRODUCT.app" >/dev/null || die "the app in the package differs from the signed app"
codesign --verify --deep --strict "$WORK/expanded/$PRODUCT.pkg/Payload/Applications/$PRODUCT.app" || die "the app in the package does not verify"
rm -rf "$WORK/expanded"
echo "package: a product archive that installs only /Applications/$PRODUCT.app, no scripts, both architectures"

# The update signature, with --sparkle-account: the one use of the
# update-signing key, which sign_update reads from the keychain. It signs the
# stapled disk image, the bytes people get, and must verify against the key the
# app was built to trust, or no installed copy would accept the update.
signature=""
if [[ -n "$SPARKLE_ACCOUNT" ]]; then
    step "Update signature"
    signature="$("$SIGN_UPDATE" --account "$SPARKLE_ACCOUNT" -p "$DMG")" || die "sign_update failed (is there a key under the keychain account '$SPARKLE_ACCOUNT'?)"
    cat >"$WORK/verify.swift" <<'EOF'
import CryptoKit
import Foundation
let a = CommandLine.arguments
guard a.count == 4, let key = Data(base64Encoded: a[1]), let signature = Data(base64Encoded: a[2]),
      let file = FileManager.default.contents(atPath: a[3]),
      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
      publicKey.isValidSignature(signature, for: file) else { exit(1) }
EOF
    xcrun swift "$WORK/verify.swift" "$(plist "$INFO" SUPublicEDKey)" "$signature" "$DMG" \
        || die "the signature does not verify against the app's SUPublicEDKey: the key under '$SPARKLE_ACCOUNT' is not the one in Config/Local.xcconfig"
    echo "$DMG_NAME: signed, and the signature verifies against the app's SUPublicEDKey"
fi

step "Result"
# Size, digest and update signature of what is published, kept with it.
SUMMARY="$WORK/$PRODUCT-$VERSION$MARK.txt"
for artifact in "$DMG" "$PKG"; do
    bytes="$(stat -f %z "$artifact")"
    printf '%s  %s bytes  sha256 %s' "$(basename "$artifact")" "$bytes" "$(shasum -a 256 "$artifact" | cut -d' ' -f1)"
    [[ "$artifact" != "$DMG" || -z "$signature" ]] || printf '  sparkle:edSignature="%s" length="%s"' "$signature" "$bytes"
    printf '\n'
done >"$SUMMARY"
# Only now does anything reach the output directory, so it never holds a
# half-made release, and never two versions side by side.
mkdir -p "$OUT"
rm -rf "$OUT/export" "$OUT/$PRODUCT.xcarchive" "$OUT/$PRODUCT"-*.dmg "$OUT/$PRODUCT"-*.pkg "$OUT/$PRODUCT"-*.txt
mv "$DMG" "$PKG" "$ARCHIVE" "$SUMMARY" "$OUT/"
mkdir "$OUT/export"
mv "$APP" "$OUT/export/$PRODUCT.app"
rm -rf "$WORK"
INFO="$OUT/export/$PRODUCT.app/Contents/Info.plist"
cat "$OUT/$(basename "$SUMMARY")"
echo "version $(plist "$INFO" CFBundleShortVersionString), build $(plist "$INFO" CFBundleVersion), in ${OUT#"$ROOT/"}/"
case "$MODE" in
    unsigned) echo "UNSIGNED EXERCISE: placeholder team and update key, ad-hoc signatures. Not a release; never publish these files." ;;
    not-notarized) echo "Signed, NOT notarized. Not a release: run again with --notary-profile <profile>." ;;
    release) [[ -n "$signature" ]] || echo "No update signature (no --sparkle-account): the disk image cannot be offered as an update." ;;
esac
