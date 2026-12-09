#!/usr/bin/env bash
#
# build-local.sh — build and install "Lumivox", a personal build of VoiceInk.
#
# What it does
#   Builds the same Release app as the official VoiceInk, but under its own name and bundle id
#   (com.mahimn.VoiceInkLocal) with the LOCAL_BUILD flag: always licensed, no iCloud sync, no Sparkle
#   auto-update, and its own data folder and Keychain items. It can sit next to /Applications/VoiceInk.app
#   without ever touching the official app, its data, its preferences or its Keychain items.
#
# How to run
#   /Users/mahimn/Documents/Dev/VoiceInk/scripts/build-local.sh
#   Optional environment variables:
#     VOICEINK_LOCAL_SIGN_IDENTITY  Signing identity (SHA-1 or name). "-" forces ad-hoc signing.
#                                   Default: the single "Apple Development" identity if exactly one exists,
#                                   otherwise ad-hoc.
#     VOICEINK_WHISPER_REF          whisper.cpp tag to clone when it is missing (default v1.9.6).
#
# What it changes
#   - ~/VoiceInk-Dependencies/whisper.cpp: cloned and built ONLY if that folder does not exist yet.
#     whisper.cpp's own build script starts by clearing its build-* folders; on a fresh clone those don't
#     exist yet, so nothing that existed before is deleted. If the folder already exists without a built
#     framework, this script stops and tells you what to run instead.
#   - ./.local-build (inside this repo): Xcode derived data, build log and resolved build settings.
#   - ./build-local/Lumivox.app (inside this repo): the finished app. An older copy there is moved
#     aside with a timestamp, never deleted.
#   - /Applications/Lumivox.app: installed ONLY if nothing exists at that path. It never overwrites.
#   It never deletes anything, never touches /Applications/VoiceInk.app, and needs no sudo.

set -euo pipefail

# --- Fixed names and paths ------------------------------------------------------------------------------
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Lumivox"
BUNDLE_ID="com.mahimn.VoiceInkLocal"
OFFICIAL_BUNDLE_ID="com.prakashjoshipax.VoiceInk"
XPC_BUNDLE_ID="com.prakashjoshipax.VoiceInk.RefineXPC"
OFFICIAL_APP="/Applications/VoiceInk.app"
INSTALL_PATH="/Applications/${APP_NAME}.app"

DERIVED_DIR="${REPO_DIR}/.local-build"
OUT_DIR="${REPO_DIR}/build-local"
OUT_APP="${OUT_DIR}/${APP_NAME}.app"
BUILT_APP="${DERIVED_DIR}/Build/Products/Release/${APP_NAME}.app"
BUILD_LOG="${DERIVED_DIR}/xcodebuild.log"
SETTINGS_FILE="${DERIVED_DIR}/build-settings.txt"

DEPS_DIR="${HOME}/VoiceInk-Dependencies"
WHISPER_DIR="${DEPS_DIR}/whisper.cpp"
WHISPER_FRAMEWORK="${WHISPER_DIR}/build-apple/whisper.xcframework"
WHISPER_REF="${VOICEINK_WHISPER_REF:-v1.9.6}"
WHISPER_URL="https://github.com/ggml-org/whisper.cpp.git"

PLISTBUDDY="/usr/libexec/PlistBuddy"

say() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

# Reads one key from an Info.plist; prints nothing if the key is missing.
plist_value() { "$PLISTBUDDY" -c "Print :$2" "$1" 2>/dev/null || true; }

# The install path must never be the official app.
[[ "$INSTALL_PATH" != "$OFFICIAL_APP" ]] || fail "Install path points at the official app. Refusing."

# --- 1. Check that full Xcode works ----------------------------------------------------------------------
say "Checking Xcode"
DEVELOPER_DIR_PATH="$(xcode-select -p 2>/dev/null || true)"
case "$DEVELOPER_DIR_PATH" in
    "" | */CommandLineTools*)
        fail "xcode-select points at '${DEVELOPER_DIR_PATH:-nothing}', not full Xcode. Run: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
        ;;
esac
xcodebuild -version >/dev/null 2>&1 || fail "xcodebuild does not run. Open Xcode once and finish its setup."
xcodebuild -license check >/dev/null 2>&1 || fail "The Xcode licence is not accepted yet. Run: sudo xcodebuild -license accept"
xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1 || fail "Xcode's first-launch setup has not run. Run: sudo xcodebuild -runFirstLaunch (or open Xcode once)."
# MLX (Refine Mini) compiles Metal shaders at build time; newer Xcode ships the Metal compiler separately.
xcrun metal --version >/dev/null 2>&1 || fail "The Metal Toolchain is missing (needed for Refine Mini). Run: xcodebuild -downloadComponent MetalToolchain"
command -v git >/dev/null 2>&1 || fail "git is not installed."
XCODE_VERSION_LINE="$(xcodebuild -version 2>/dev/null | awk 'NR == 1')"
echo "${XCODE_VERSION_LINE} at ${DEVELOPER_DIR_PATH}"

# --- 2. whisper.xcframework, only if missing --------------------------------------------------------------
say "Checking whisper.xcframework"
if [[ -d "$WHISPER_FRAMEWORK" ]]; then
    echo "Found ${WHISPER_FRAMEWORK}; not rebuilding it."
elif [[ -e "$WHISPER_DIR" ]]; then
    fail "${WHISPER_DIR} exists but has no built framework. Its build script clears its own build-* folders first, so this script will not run it on an existing folder. If that is fine, run it yourself:
    cd \"${WHISPER_DIR}\" && ./build-xcframework.sh
then rerun this script."
else
    command -v cmake >/dev/null 2>&1 || fail "cmake is needed once to build whisper.cpp (3.28 or later). Install it, for example from https://cmake.org/download/ or with Homebrew (brew install cmake), then rerun."
    # whisper.cpp's build script builds every Apple platform slice, so all these SDKs must exist first.
    for sdk in macosx iphoneos iphonesimulator xros xrsimulator appletvos appletvsimulator; do
        xcrun --sdk "$sdk" --show-sdk-path >/dev/null 2>&1 \
            || fail "The ${sdk} SDK is missing; whisper.cpp's build needs it. Install that platform in Xcode > Settings > Components, then rerun."
    done
    echo "Cloning whisper.cpp ${WHISPER_REF} into ${WHISPER_DIR}"
    mkdir -p "$DEPS_DIR"
    git clone --depth 1 --branch "$WHISPER_REF" "$WHISPER_URL" "$WHISPER_DIR"
    echo "Building whisper.xcframework (takes a while; builds every Apple platform slice like upstream)"
    (cd "$WHISPER_DIR" && ./build-xcframework.sh)
    [[ -d "$WHISPER_FRAMEWORK" ]] || fail "whisper.cpp's build finished without ${WHISPER_FRAMEWORK}. Check its output above."
fi

# --- 3. Choose the signing identity -------------------------------------------------------------------------
say "Choosing a signing identity"
SIGN_IDENTITY="${VOICEINK_LOCAL_SIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
    DEV_IDENTITIES="$( (security find-identity -v -p codesigning 2>/dev/null || true) | awk '/"Apple Development: / { print $2 }')"
    DEV_COUNT="$(printf '%s\n' "$DEV_IDENTITIES" | awk 'NF { n++ } END { print n + 0 }')"
    if [[ "$DEV_COUNT" -eq 1 ]]; then
        SIGN_IDENTITY="$DEV_IDENTITIES"
    else
        if [[ "$DEV_COUNT" -gt 1 ]]; then
            echo "Several Apple Development identities found; set VOICEINK_LOCAL_SIGN_IDENTITY to pick one."
        fi
        SIGN_IDENTITY="-"
    fi
fi
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    SIGNING_REQUIRED="NO"
    echo "Using ad-hoc signing. macOS will treat every rebuild as a new app: Microphone, Accessibility and"
    echo "Screen Recording permissions must be granted again after each rebuild."
else
    SIGNING_REQUIRED="YES"
    echo "Using stable signing identity ${SIGN_IDENTITY}; permissions survive rebuilds."
fi

# xcodebuild does not notice edits to an -xcconfig file given on the command line: it reused its cached build plan
# and built the old app name after a rename. A fingerprint of both xcconfig files, passed as a build setting, makes
# any edit to them produce a fresh build plan.
XCCONFIG_FINGERPRINT="$(cat "${REPO_DIR}/VoiceInkLocal.xcconfig" "${REPO_DIR}/LocalBuild.xcconfig" | shasum -a 256 | awk '{ print substr($1, 1, 16) }')"

# Same xcodebuild arguments as upstream's `make local`, plus the Lumivox xcconfig.
XCODEBUILD_ARGS=(
    -project "${REPO_DIR}/VoiceInk.xcodeproj"
    -scheme VoiceInk
    -configuration Release
    -derivedDataPath "$DERIVED_DIR"
    -xcconfig "${REPO_DIR}/VoiceInkLocal.xcconfig"
    -onlyUsePackageVersionsFromResolvedFile
    -skipPackagePluginValidation
    -skipMacroValidation
    CODE_SIGN_IDENTITY="$SIGN_IDENTITY"
    CODE_SIGNING_REQUIRED="$SIGNING_REQUIRED"
    CODE_SIGNING_ALLOWED=YES
    DEVELOPMENT_TEAM=
    CODE_SIGN_ENTITLEMENTS="${REPO_DIR}/VoiceInk/VoiceInk.local.entitlements"
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) LOCAL_BUILD'
    VOICEINK_LOCAL_XCCONFIG_FINGERPRINT="$XCCONFIG_FINGERPRINT"
)

# --- 4. Confirm the resolved build settings before spending time on the build ------------------------------
say "Checking resolved build settings"
mkdir -p "$DERIVED_DIR"
xcodebuild "${XCODEBUILD_ARGS[@]}" -showBuildSettings >"$SETTINGS_FILE" 2>"${SETTINGS_FILE}.stderr" \
    || fail "xcodebuild -showBuildSettings failed; see ${SETTINGS_FILE}.stderr"

# Prints one build setting for one target from the saved -showBuildSettings output.
setting() {
    awk -v target="$1" -v key="$2" '
        /^Build settings for action [a-z]+ and target / {
            current = $0
            sub(/^Build settings for action [a-z]+ and target /, "", current)
            sub(/:$/, "", current)
            next
        }
        current == target {
            line = $0
            sub(/^ +/, "", line)
            if (index(line, key " = ") == 1) { print substr(line, length(key) + 4); exit }
        }' "$SETTINGS_FILE"
}

expect_setting() {
    local actual
    actual="$(setting "$1" "$2")"
    [[ "$actual" == "$3" ]] || fail "Target $1: $2 is '${actual}', expected '$3'. The xcconfig did not apply as intended."
    echo "ok  $1  $2 = $3"
}

expect_setting VoiceInk PRODUCT_BUNDLE_IDENTIFIER "$BUNDLE_ID"
expect_setting VoiceInk PRODUCT_NAME "$APP_NAME"
expect_setting VoiceInk PRODUCT_MODULE_NAME VoiceInk
expect_setting VoiceInk INFOPLIST_KEY_CFBundleDisplayName "$APP_NAME"
expect_setting VoiceInk CODE_SIGN_ENTITLEMENTS "${REPO_DIR}/VoiceInk/VoiceInk.local.entitlements"
CONDITIONS="$(setting VoiceInk SWIFT_ACTIVE_COMPILATION_CONDITIONS)"
for flag in LOCAL_BUILD ENABLE_NATIVE_SPEECH_ANALYZER; do
    [[ " $CONDITIONS " == *" $flag "* ]] || fail "VoiceInk is missing the $flag Swift flag (got: ${CONDITIONS})."
done
echo "ok  VoiceInk  SWIFT_ACTIVE_COMPILATION_CONDITIONS = ${CONDITIONS}"
if grep -q '^Build settings for action [a-z]* and target VoiceInkRefineXPC:$' "$SETTINGS_FILE"; then
    expect_setting VoiceInkRefineXPC PRODUCT_BUNDLE_IDENTIFIER "$XPC_BUNDLE_ID"
    expect_setting VoiceInkRefineXPC PRODUCT_NAME VoiceInkRefineXPC
else
    echo "VoiceInkRefineXPC is not listed by -showBuildSettings; it is checked in the built app instead."
fi

# --- 5. Build ---------------------------------------------------------------------------------------------------
say "Building ${APP_NAME} (Release + LOCAL_BUILD); full log: ${BUILD_LOG}"
xcodebuild "${XCODEBUILD_ARGS[@]}" build 2>&1 | tee "$BUILD_LOG"
[[ -d "$BUILT_APP" ]] || fail "Build finished but ${BUILT_APP} is missing."

# --- 6. Verify the built app before copying it anywhere -----------------------------------------------------------
say "Verifying the built app"
INFO="${BUILT_APP}/Contents/Info.plist"
[[ "$(plist_value "$INFO" CFBundleIdentifier)" == "$BUNDLE_ID" ]] || fail "Built app's bundle id is '$(plist_value "$INFO" CFBundleIdentifier)', expected ${BUNDLE_ID}."
[[ "$(plist_value "$INFO" CFBundleDisplayName)" == "$APP_NAME" ]] || fail "Built app's display name is not '${APP_NAME}'."
[[ "$(plist_value "$INFO" CFBundleName)" == "$APP_NAME" ]] || fail "Built app's CFBundleName is '$(plist_value "$INFO" CFBundleName)', expected '${APP_NAME}'."

# The app icon: Info.plist must name it, and the compiled asset catalog (and .icns, if named) must be in the bundle.
ICON_NAME="$(plist_value "$INFO" CFBundleIconName)"
ICON_FILE="$(plist_value "$INFO" CFBundleIconFile)"
[[ -n "$ICON_NAME" ]] || fail "Built app has no CFBundleIconName, so it would show a blank icon."
[[ -f "${BUILT_APP}/Contents/Resources/Assets.car" ]] || fail "Built app has no compiled asset catalog (Assets.car)."
if [[ -n "$ICON_FILE" ]]; then
    [[ -f "${BUILT_APP}/Contents/Resources/${ICON_FILE%.icns}.icns" ]] || fail "Info.plist names icon file ${ICON_FILE}, but it is not in the bundle."
fi
echo "ok  app icon ${ICON_NAME} is in the bundle (Assets.car${ICON_FILE:+ and ${ICON_FILE%.icns}.icns})"
echo "ok  bundle id ${BUNDLE_ID}, display name ${APP_NAME}, version $(plist_value "$INFO" CFBundleShortVersionString) ($(plist_value "$INFO" CFBundleVersion))"

XPC_INFO="${BUILT_APP}/Contents/XPCServices/VoiceInkRefineXPC.xpc/Contents/Info.plist"
[[ -f "$XPC_INFO" ]] || fail "The Refine XPC helper is missing from the app."
[[ "$(plist_value "$XPC_INFO" CFBundleIdentifier)" == "$XPC_BUNDLE_ID" ]] || fail "Refine XPC id is '$(plist_value "$XPC_INFO" CFBundleIdentifier)'; the app connects to ${XPC_BUNDLE_ID}."
[[ -d "${BUILT_APP}/Contents/Frameworks/whisper.framework" ]] || fail "whisper.framework is not embedded in the app."
echo "ok  Refine XPC helper and whisper.framework are embedded"

# No embedded bundle (frameworks, XPC services, helper apps, Swift package resource bundles) may carry the app's
# id or the official app's id: that would mean the xcconfig leaked into a package target. A missing plist or id is
# only reported.
while IFS= read -r -d '' nested; do
    nested_info=""
    for candidate in "$nested/Contents/Info.plist" "$nested/Versions/Current/Resources/Info.plist" "$nested/Resources/Info.plist" "$nested/Info.plist"; do
        if [[ -f "$candidate" ]]; then nested_info="$candidate"; break; fi
    done
    if [[ -z "$nested_info" ]]; then
        echo "note: no Info.plist in embedded bundle ${nested#"$BUILT_APP"/}"
        continue
    fi
    nested_id="$(plist_value "$nested_info" CFBundleIdentifier)"
    if [[ -z "$nested_id" ]]; then
        echo "note: embedded bundle ${nested#"$BUILT_APP"/} has no bundle id"
        continue
    fi
    [[ "$nested_id" != "$BUNDLE_ID" && "$nested_id" != "$OFFICIAL_BUNDLE_ID" ]] || fail "Embedded bundle ${nested#"$BUILT_APP"/} has the app's own id ${nested_id}: the xcconfig leaked into a package target."
done < <(find "${BUILT_APP}/Contents" -type d \( -name '*.framework' -o -name '*.xpc' -o -name '*.bundle' -o -name '*.app' \) -print0)
echo "ok  no embedded bundle reuses the app's id"

# Refine Mini (MLX) cannot run without its compiled Metal shader library.
METALLIB_COUNT="$(find "$BUILT_APP" -name '*.metallib' | awk 'END { print NR }')"
[[ "$METALLIB_COUNT" -gt 0 ]] || fail "No .metallib in the app: Refine Mini would fail to load. Check the Metal Toolchain (xcodebuild -downloadComponent MetalToolchain) and rebuild."
echo "ok  ${METALLIB_COUNT} Metal shader librar(ies) embedded"

codesign --verify --deep --strict --verbose=2 "$BUILT_APP" || fail "codesign verification failed."
ENTITLEMENTS="$(codesign -d --entitlements - --xml "$BUILT_APP" 2>/dev/null || true)"
[[ "$ENTITLEMENTS" == *"com.apple.security.device.audio-input"* ]] || fail "Microphone entitlement missing from the signed app."
[[ "$ENTITLEMENTS" == *"com.apple.security.automation.apple-events"* ]] || fail "Apple Events entitlement missing from the signed app."
for forbidden in icloud aps-environment keychain-access-groups; do
    [[ "$ENTITLEMENTS" != *"$forbidden"* ]] || fail "Signed app carries the '${forbidden}' entitlement; it must use VoiceInk.local.entitlements."
done
SIGNATURE_INFO="$(codesign -dv "$BUILT_APP" 2>&1 || true)"
[[ "$SIGNATURE_INFO" =~ flags=[^[:space:]]*runtime ]] || fail "Hardened runtime is off; the official build uses it."
echo "ok  signature valid, hardened runtime on, local entitlements only"

# --- 7. Copy to ./build-local --------------------------------------------------------------------------------------
say "Copying to ${OUT_APP}"
mkdir -p "$OUT_DIR"
if [[ -e "$OUT_APP" ]]; then
    # ditto merges into an existing folder, which can leave stale files behind, so move the old copy aside.
    PREVIOUS="${OUT_DIR}/${APP_NAME} previous $(date +%Y%m%d-%H%M%S).app"
    echo "Moving the previous build aside to ${PREVIOUS}"
    mv "$OUT_APP" "$PREVIOUS"
fi
ditto "$BUILT_APP" "$OUT_APP"
codesign --verify --deep --strict "$OUT_APP" || fail "The copy in ${OUT_DIR} failed codesign verification."

# --- 8. Install to /Applications, only if nothing is there -----------------------------------------------------------
say "Installing"
# Another copy of this app in /Applications (for example "VoiceInk Local.app" from before the rename) has the same
# bundle id, so it shares this app's data folder, settings and Keychain items. Warn about it; never touch it.
for other in /Applications/*.app; do
    if [[ "$other" == "$INSTALL_PATH" || ! -f "$other/Contents/Info.plist" ]]; then
        continue
    fi
    if [[ "$(plist_value "$other/Contents/Info.plist" CFBundleIdentifier)" == "$BUNDLE_ID" ]]; then
        echo "WARNING: ${other} has the same bundle id (${BUNDLE_ID}) and shares ${APP_NAME}'s data and settings."
        echo "         Quit it, turn off its Launch at Login, and move it out of /Applications yourself; don't run both."
    fi
done
if [[ -e "$INSTALL_PATH" ]]; then
    echo "${INSTALL_PATH} already exists, so it was NOT replaced."
    echo "The new build is at: ${OUT_APP}"
    echo "To update: quit ${APP_NAME}, move the old copy out of /Applications yourself, then rerun this script."
    echo "Reminder: Parakeet, Nemotron and VAD models live in FluidAudio's shared folder, the same one the official app uses."
    exit 0
fi
ditto "$OUT_APP" "$INSTALL_PATH"
codesign --verify --deep --strict "$INSTALL_PATH" || fail "The installed copy failed codesign verification."

cat <<EOF

Installed: ${INSTALL_PATH}
Open it with: open "${INSTALL_PATH}"

First launch checklist
  - Grant Microphone and Accessibility (and Screen Recording if you use screen context) to "${APP_NAME}".
  - Quit the official VoiceInk, or give the two apps different shortcuts: both listen for global hotkeys.
  - Whisper, Transcribe-cpp and Refine Mini models download into ~/Library/Application Support/${BUNDLE_ID}.
    Parakeet, Nemotron and VAD models live in FluidAudio's shared ~/Library/Application Support/FluidAudio
    folder, the same one the official app uses; Lumivox won't delete them while the official app is installed.
EOF
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    cat <<EOF
  - Ad-hoc signed: after every rebuild macOS sees a new app. If a permission looks on but does not work,
    remove "${APP_NAME}" from that list in System Settings > Privacy & Security and add it again, or reset
    only this app's permissions with:  tccutil reset All ${BUNDLE_ID}
    (always include the bundle id; without it tccutil resets every app on the Mac).
EOF
fi
