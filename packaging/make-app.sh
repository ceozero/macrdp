#!/bin/bash
# Build unified macrdp.app — a single stably-signed bundle containing both the
# menu-bar GUI (Contents/MacOS/macrdptray, CFBundleExecutable) and the Rust RDP
# server (Contents/MacOS/macrdp, launched directly by LaunchAgent) plus all
# helper binaries and optional drivers/extensions. Keeping both under one
# bundle ID eliminates duplicate apps and TCC mis-granting while preserving
# two independent runtime processes (quitting the tray UI leaves the server
# running).
#
# Usage:
#   packaging/make-app.sh                 # build + bundle + ad-hoc sign + install
#
# Env overrides:
#   APP_DIR=/Applications                 # where to install (default /Applications)
#   CODESIGN_IDENTITY="-"                 # "-" = ad-hoc; or a Developer ID name
#   TARGET_ARCH=arm64|x86_64|universal    # target arch (default: host uname -m)
#   MACOSX_DEPLOYMENT_TARGET=13.0         # minimum macOS version (default: 13.0)
#   SKIP_BUILD=1                          # reuse an existing release binary
#   SKIP_INSTALL=1                        # stage target/macrdp.app only
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PKG_DIR="$REPO_ROOT/packaging"
APP_DIR="${APP_DIR:-/Applications}"
TARGET_ARCH="${TARGET_ARCH:-$(uname -m)}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
case "$TARGET_ARCH" in
    arm64|aarch64)
        TARGET_ARCH="arm64"
        RUST_TARGETS=("aarch64-apple-darwin")
        SWIFT_ARCH_FLAGS=(--arch arm64)
        AUDIO_ARCHS="arm64"
        ;;
    x86_64)
        RUST_TARGETS=("x86_64-apple-darwin")
        SWIFT_ARCH_FLAGS=(--arch x86_64)
        AUDIO_ARCHS="x86_64"
        ;;
    universal)
        RUST_TARGETS=("aarch64-apple-darwin" "x86_64-apple-darwin")
        SWIFT_ARCH_FLAGS=(--arch arm64 --arch x86_64)
        AUDIO_ARCHS="arm64 x86_64"
        ;;
    *)
        echo "unsupported TARGET_ARCH: $TARGET_ARCH (use arm64, x86_64, or universal)" >&2
        exit 1
        ;;
esac
# Signing identity. Ad-hoc ("-") keys TCC to the binary's cdhash, so the
# Screen Recording / Accessibility grants die on EVERY rebuild — the "grants
# survive rebuilds" promise needs a stable certificate identity. When no
# CODESIGN_IDENTITY is given, prefer a local self-signed code-signing cert
# named "macrdp-dev" if one exists (create once via Keychain Access →
# Certificate Assistant, or openssl + `security import`), falling back to
# ad-hoc only when there's nothing better.
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
    IDENTITY="$CODESIGN_IDENTITY"
elif security find-identity -v -p codesigning 2>/dev/null | grep -q '"macrdp-dev"'; then
    IDENTITY="macrdp-dev"
else
    IDENTITY="-"
fi
# Bundle-ID prefix (reverse-DNS of the publishing entity). MUST match what
# install-launchagent.sh and gui/make-tray-app.sh use, or the controller will
# target the wrong LaunchAgent label.
BUNDLE_PREFIX="${BUNDLE_PREFIX:-com.clintcan}"
BUNDLE_ID="$BUNDLE_PREFIX.macrdp"

VERSION="$(grep -m1 '^version' "$REPO_ROOT/Cargo.toml" | cut -d'"' -f2)"
[ -n "$VERSION" ] || { echo "could not read version from Cargo.toml" >&2; exit 1; }

INSTALL_DESC="$APP_DIR"
[ "${SKIP_INSTALL:-0}" = "1" ] && INSTALL_DESC="none (staged only)"
echo "==> macrdp.app v$VERSION  (arch: $TARGET_ARCH, minOS: $MACOSX_DEPLOYMENT_TARGET, id: $BUNDLE_ID, identity: $IDENTITY, install: $INSTALL_DESC)"

# Ensure C++ stdlib headers are found by cmake/clang (e.g. boring-sys on CLT 17).
if [ -z "${SDKROOT:-}" ]; then
    SDKROOT="$(xcrun --show-sdk-path 2>/dev/null || true)"
    [ -n "$SDKROOT" ] && export SDKROOT
fi
if [ -n "${SDKROOT:-}" ] && [ -d "$SDKROOT/usr/include/c++/v1" ]; then
    export CPLUS_INCLUDE_PATH="$SDKROOT/usr/include/c++/v1${CPLUS_INCLUDE_PATH:+:$CPLUS_INCLUDE_PATH}"
    export CXXFLAGS="-isystem $SDKROOT/usr/include/c++/v1 ${CXXFLAGS:-}"
fi

# 1. Build the release binary (single target or lipo universal).
if [ "${SKIP_BUILD:-0}" != "1" ]; then
    for t in "${RUST_TARGETS[@]}"; do
        echo "==> cargo build --release --target $t"
        ( cd "$REPO_ROOT" && cargo build --release --target "$t" )
    done
fi
if [ -n "${BIN_PATH:-}" ]; then
    BIN="$BIN_PATH"
elif [ "$TARGET_ARCH" = "universal" ]; then
    BIN="$REPO_ROOT/target/universal-release/macrdp"
    mkdir -p "$(dirname "$BIN")"
    lipo -create \
        "$REPO_ROOT/target/aarch64-apple-darwin/release/macrdp" \
        "$REPO_ROOT/target/x86_64-apple-darwin/release/macrdp" \
        -output "$BIN"
elif [ -x "$REPO_ROOT/target/${RUST_TARGETS[0]}/release/macrdp" ]; then
    BIN="$REPO_ROOT/target/${RUST_TARGETS[0]}/release/macrdp"
else
    BIN="$REPO_ROOT/target/release/macrdp"
fi
[ -x "$BIN" ] || { echo "missing release binary at $BIN (unset SKIP_BUILD?)" >&2; exit 1; }

# 2. Assemble the bundle in a staging dir under target/ (already gitignored;
#    dist/ holds the tracked install scripts, not build output).
STAGE="$REPO_ROOT/target/macrdp.app"
echo "==> staging bundle at $STAGE"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"

sed -e "s/__VERSION__/$VERSION/g" -e "s#__BUNDLE_ID__#$BUNDLE_ID#g" \
    "$PKG_DIR/Info.plist" > "$STAGE/Contents/Info.plist"
cp -R "$PKG_DIR/localizations/server/"*.lproj "$STAGE/Contents/Resources/"
cp "$BIN" "$STAGE/Contents/MacOS/macrdp"
chmod +x "$STAGE/Contents/MacOS/macrdp"
# No wrapper script: the LaunchAgent runs this signed binary directly with
# `--config` (the binary reads config.env itself). That gives macOS Background
# Task Management a stable Developer-ID identity to approve once, instead of an
# unsigned wrapper it re-flags on every rebuild.

# 2b. App icon (optional): drop packaging/macrdp.png or packaging/icon.png
#     (square, ideally 1024×1024) to brand the bundle. Done before signing so
#     the icon + Info.plist key are sealed.
ICON_SRC=""
for c in "$PKG_DIR/macrdp.png" "$PKG_DIR/icon.png"; do [ -f "$c" ] && { ICON_SRC="$c"; break; }; done
if [ -n "$ICON_SRC" ]; then
    "$PKG_DIR/make-bundle-icon.sh" "$STAGE" "$ICON_SRC"
fi

# Signing timestamp flag: ad-hoc ("-") can't use a secure timestamp, and the
# local self-signed "macrdp-dev" identity doesn't need one (it's a network
# round-trip per sign and notarization is off the table anyway); a real
# Developer ID must have it (notarization requires it). Shared by the IFD
# bundle + app.
if [ "$IDENTITY" = "-" ] || [ "$IDENTITY" = "macrdp-dev" ]; then TS="--timestamp=none"; else TS="--timestamp"; fi

# Optional: provisioning profile + entitlements (USB-redirection builds only).
# PROVISION_PROFILE=<path.provisionprofile> embeds the profile and signs the main
# binary + app with packaging/macrdp.entitlements (override via ENTITLEMENTS=).
# Unset (the normal build) → no profile, no entitlements, byte-identical signing.
# The entitlement set MUST be a subset of the profile's, or codesign fails.
PROVISION_PROFILE="${PROVISION_PROFILE:-}"
ENTITLEMENTS="${ENTITLEMENTS:-}"
ENT_ARG=""
if [ -n "$PROVISION_PROFILE" ]; then
    [ -f "$PROVISION_PROFILE" ] || { echo "PROVISION_PROFILE not found: $PROVISION_PROFILE" >&2; exit 1; }
    [ "$IDENTITY" != "-" ] || { echo "PROVISION_PROFILE needs a real CODESIGN_IDENTITY (not ad-hoc)" >&2; exit 1; }
    [ -n "$ENTITLEMENTS" ] || ENTITLEMENTS="$PKG_DIR/macrdp.entitlements"
fi
if [ -n "$ENTITLEMENTS" ]; then
    [ -f "$ENTITLEMENTS" ] || { echo "ENTITLEMENTS not found: $ENTITLEMENTS" >&2; exit 1; }
    ENT_ARG="--entitlements $ENTITLEMENTS"
fi

# 2c. Embed the PC/SC IFD handler bundle (smart-card redirection,
#     --enable-smartcard-redirection). It ships inside the app so it travels in
#     the DMG; packaging/install-ifd-handler.sh later copies it (privileged) to
#     /usr/local/libexec/SmartCardServices/drivers. Built from the standalone
#     ifd-handler crate (not part of the macrdp cargo package).
if [ "${SKIP_BUILD:-0}" != "1" ]; then
    for t in "${RUST_TARGETS[@]}"; do
        echo "==> cargo build --release --target $t (ifd-handler cdylib)"
        ( cd "$REPO_ROOT" && cargo build --release --manifest-path ifd-handler/Cargo.toml --target "$t" )
    done
fi
if [ -n "${IFD_DYLIB:-}" ]; then
    :
elif [ "$TARGET_ARCH" = "universal" ]; then
    IFD_DYLIB="$REPO_ROOT/ifd-handler/target/universal-release/libifd_macrdp.dylib"
    mkdir -p "$(dirname "$IFD_DYLIB")"
    lipo -create \
        "$REPO_ROOT/ifd-handler/target/aarch64-apple-darwin/release/libifd_macrdp.dylib" \
        "$REPO_ROOT/ifd-handler/target/x86_64-apple-darwin/release/libifd_macrdp.dylib" \
        -output "$IFD_DYLIB"
elif [ -f "$REPO_ROOT/ifd-handler/target/${RUST_TARGETS[0]}/release/libifd_macrdp.dylib" ]; then
    IFD_DYLIB="$REPO_ROOT/ifd-handler/target/${RUST_TARGETS[0]}/release/libifd_macrdp.dylib"
else
    IFD_DYLIB="$REPO_ROOT/ifd-handler/target/release/libifd_macrdp.dylib"
fi
if [ -f "$IFD_DYLIB" ]; then
    IFD_BUNDLE="$STAGE/Contents/Resources/ifd-macrdp.bundle"
    mkdir -p "$IFD_BUNDLE/Contents/MacOS"
    sed -e "s/__VERSION__/$VERSION/g" -e "s#__BUNDLE_ID__#$BUNDLE_ID.ifd#g" \
        "$PKG_DIR/ifd-Info.plist" > "$IFD_BUNDLE/Contents/Info.plist"
    cp "$IFD_DYLIB" "$IFD_BUNDLE/Contents/MacOS/libifd_macrdp.dylib"
    # Sign the loadable dylib then the nested bundle with the app's identity +
    # flags, so it passes notarization and slotd loads it (slotd loads
    # third-party IFD drivers regardless of hardened-runtime/library-validation).
    codesign --force --options runtime $TS -s "$IDENTITY" "$IFD_BUNDLE/Contents/MacOS/libifd_macrdp.dylib"
    codesign --force --options runtime $TS -s "$IDENTITY" "$IFD_BUNDLE"
    # Ship the privileged installer alongside it so DMG users can run
    #   /Applications/macrdp.app/Contents/Resources/install-ifd-handler.sh
    # plus the USB-trigger picker the installer invokes (must sit next to it).
    cp "$PKG_DIR/install-ifd-handler.sh" "$STAGE/Contents/Resources/install-ifd-handler.sh"
    cp "$PKG_DIR/select-usb-trigger.sh" "$STAGE/Contents/Resources/select-usb-trigger.sh"
    chmod +x "$STAGE/Contents/Resources/install-ifd-handler.sh" \
             "$STAGE/Contents/Resources/select-usb-trigger.sh"
    echo "==> embedded ifd-macrdp.bundle (smart-card IFD handler) + installer + USB picker"
else
    echo "==> WARNING: ifd-handler dylib not found; smart-card handler NOT embedded (unset SKIP_BUILD?)" >&2
fi

# 2c'. Embed the "macrdp Microphone" CoreAudio plug-in (microphone redirection,
#      --enable-microphone-redirection) with its privileged installer, the way the
#      IFD handler ships: the menu-bar controller runs the embedded installer,
#      which copies the driver into /Library/Audio/Plug-Ins/HAL (one admin
#      prompt) and restarts coreaudiod. The driver is signed with the app's
#      identity by make-audio-plugin.sh.
CODESIGN_IDENTITY="$IDENTITY" ARCHS="$AUDIO_ARCHS" OUT_DIR="$STAGE/Contents/Resources" \
    "$PKG_DIR/make-audio-plugin.sh" >/dev/null
cp "$PKG_DIR/install-audio-plugin.sh" "$STAGE/Contents/Resources/install-audio-plugin.sh"
chmod +x "$STAGE/Contents/Resources/install-audio-plugin.sh"
echo "==> embedded macrdp-mic.driver (macrdp Microphone, archs: $AUDIO_ARCHS) + installer"

# 2d. Embed the app-switcher HUD helper (--app-switcher-hud). A small Swift
#     executable built from gui/; macrdp spawns it from Contents/Resources/macrdphud
#     (see locate_hud_helper in src/main.rs). Signed before the outer bundle is
#     sealed so the deep signature stays valid + it passes notarization.
if [ "${SKIP_BUILD:-0}" != "1" ]; then
    echo "==> swift build -c release ${SWIFT_ARCH_FLAGS[*]} (macrdphud)"
    ( cd "$REPO_ROOT/gui" && swift build -c release "${SWIFT_ARCH_FLAGS[@]}" --product macrdphud )
fi
SWIFT_BIN_DIR="$(cd "$REPO_ROOT/gui" && swift build -c release "${SWIFT_ARCH_FLAGS[@]}" --show-bin-path)"
HUD_BIN="${HUD_BIN:-$SWIFT_BIN_DIR/macrdphud}"
if [ ! -f "$HUD_BIN" ] && [ -f "$REPO_ROOT/gui/.build/release/macrdphud" ]; then
    HUD_BIN="$REPO_ROOT/gui/.build/release/macrdphud"
fi
if [ -f "$HUD_BIN" ]; then
    cp "$HUD_BIN" "$STAGE/Contents/Resources/macrdphud"
    chmod +x "$STAGE/Contents/Resources/macrdphud"
    codesign --force --options runtime $TS -s "$IDENTITY" "$STAGE/Contents/Resources/macrdphud"
    echo "==> embedded macrdphud (app-switcher HUD helper)"
else
    echo "==> WARNING: macrdphud not found; app-switcher HUD NOT embedded (unset SKIP_BUILD?)" >&2
fi

# 2e. Embed the black shield-window helper (--shield-primary). Same shape as the
#     HUD helper: a small Swift executable macrdp spawns from
#     Contents/Resources/macrdpshield (see locate_shield_helper in src/main.rs),
#     signed before the outer bundle seal.
if [ "${SKIP_BUILD:-0}" != "1" ]; then
    echo "==> swift build -c release ${SWIFT_ARCH_FLAGS[*]} (macrdpshield)"
    ( cd "$REPO_ROOT/gui" && swift build -c release "${SWIFT_ARCH_FLAGS[@]}" --product macrdpshield )
fi
SHIELD_BIN="${SHIELD_BIN:-$SWIFT_BIN_DIR/macrdpshield}"
if [ ! -f "$SHIELD_BIN" ] && [ -f "$REPO_ROOT/gui/.build/release/macrdpshield" ]; then
    SHIELD_BIN="$REPO_ROOT/gui/.build/release/macrdpshield"
fi
if [ -f "$SHIELD_BIN" ]; then
    cp "$SHIELD_BIN" "$STAGE/Contents/Resources/macrdpshield"
    chmod +x "$STAGE/Contents/Resources/macrdpshield"
    codesign --force --options runtime $TS -s "$IDENTITY" "$STAGE/Contents/Resources/macrdpshield"
    echo "==> embedded macrdpshield (shield-window helper)"
else
    echo "==> WARNING: macrdpshield not found; --shield-primary will REFUSE to start (unset SKIP_BUILD?)" >&2
fi

# 2f. Embed the menu-bar GUI executable (CFBundleExecutable = macrdptray).
#     Opening macrdp.app launches macrdptray; LaunchAgent runs Contents/MacOS/macrdp
#     directly. Quitting the menu-bar UI leaves the background server running.
if [ "${SKIP_BUILD:-0}" != "1" ]; then
    echo "==> swift build -c release ${SWIFT_ARCH_FLAGS[*]} (macrdptray)"
    ( cd "$REPO_ROOT/gui" && swift build -c release "${SWIFT_ARCH_FLAGS[@]}" --product macrdptray )
fi
TRAY_BIN="${TRAY_BIN:-$SWIFT_BIN_DIR/macrdptray}"
if [ ! -f "$TRAY_BIN" ] && [ -f "$REPO_ROOT/gui/.build/release/macrdptray" ]; then
    TRAY_BIN="$REPO_ROOT/gui/.build/release/macrdptray"
fi
[ -x "$TRAY_BIN" ] || { echo "missing macrdptray binary at $TRAY_BIN (unset SKIP_BUILD?)" >&2; exit 1; }
cp "$TRAY_BIN" "$STAGE/Contents/MacOS/macrdptray"
chmod +x "$STAGE/Contents/MacOS/macrdptray"
# Merge macrdptray's .lproj Localizable.strings into the bundle's Resources
# alongside the server's Localizable.strings + InfoPlist.strings (unified app
# shares Contents/Resources/<lang>.lproj for both executables).
for lproj in "$REPO_ROOT/gui/Sources/macrdptray/Localizations/"*.lproj; do
    [ -d "$lproj" ] || continue
    lang="$(basename "$lproj")"
    dest="$STAGE/Contents/Resources/$lang"
    mkdir -p "$dest"
    if [ -f "$dest/Localizable.strings" ] && [ -f "$lproj/Localizable.strings" ]; then
        {
            cat "$dest/Localizable.strings"
            printf '\n'
            cat "$lproj/Localizable.strings"
        } > "$dest/Localizable.strings.merged"
        mv "$dest/Localizable.strings.merged" "$dest/Localizable.strings"
    elif [ -f "$lproj/Localizable.strings" ]; then
        cp "$lproj/Localizable.strings" "$dest/Localizable.strings"
    fi
    /usr/bin/plutil -lint "$dest/Localizable.strings" >/dev/null
done
echo "==> embedded macrdptray (menu-bar GUI) + merged localizations"

# 2g. Embed the one-click updater script if present so installed users can
#     update directly without keeping the DMG around.
if [ -f "$REPO_ROOT/scripts/update-latest.sh" ]; then
    cp "$REPO_ROOT/scripts/update-latest.sh" "$STAGE/Contents/Resources/update-latest.sh"
    chmod +x "$STAGE/Contents/Resources/update-latest.sh"
    echo "==> embedded update-latest.sh"
fi

# 2h. Optional: embed the macrdp Camera CoreMediaIO system extension
#     (CAMERA_EXTENSION=1). Needs a Developer ID + provisioning profile to activate.
TRAY_ENT_ARG=""
BUNDLE_ENT_ARG="$ENT_ARG"
MERGED_ENT=""
if [ "${CAMERA_EXTENSION:-0}" = "1" ]; then
    [ "$IDENTITY" != "-" ] || echo "==> WARNING: ad-hoc camera-extension build won't activate (Developer ID + profiles needed)" >&2
    TEAM_ID="${TEAM_ID:-$(printf '%s' "$IDENTITY" | sed -n 's/.*(\([A-Z0-9]\{10\}\)).*/\1/p')}"
    APP_GROUP="${APP_GROUP:-${TEAM_ID:-TEAMIDXXXX}.$BUNDLE_PREFIX.macrdp}"
    OUT_DIR="$REPO_ROOT/target" TEAM_ID="${TEAM_ID:-}" APP_GROUP="$APP_GROUP" \
        CODESIGN_IDENTITY="$IDENTITY" BUNDLE_PREFIX="$BUNDLE_PREFIX" TARGET_ARCH="$TARGET_ARCH" \
        "$PKG_DIR/make-camera-extension.sh"
    EXT_SRC="$REPO_ROOT/target/$BUNDLE_ID.camera.systemextension"
    [ -d "$EXT_SRC" ] || { echo "extension not built at $EXT_SRC" >&2; exit 1; }
    mkdir -p "$STAGE/Contents/Library/SystemExtensions"
    cp -R "$EXT_SRC" "$STAGE/Contents/Library/SystemExtensions/"
    echo "==> embedded $(basename "$EXT_SRC")"
    TRAY_ENT_ARG="--entitlements $PKG_DIR/macrdp-controller.entitlements"
    if [ -n "$ENTITLEMENTS" ]; then
        MERGED_ENT="$REPO_ROOT/target/macrdp-merged.entitlements"
        cp "$ENTITLEMENTS" "$MERGED_ENT"
        /usr/libexec/PlistBuddy -c 'Add :com.apple.developer.system-extension.install bool true' "$MERGED_ENT" \
            2>/dev/null || /usr/libexec/PlistBuddy -c 'Set :com.apple.developer.system-extension.install true' "$MERGED_ENT"
        BUNDLE_ENT_ARG="--entitlements $MERGED_ENT"
    else
        BUNDLE_ENT_ARG="$TRAY_ENT_ARG"
    fi
fi

# 3. Sign the Mach-O executables, then the outer bundle (which seals Info.plist +
#    Resources + references to any pre-signed nested bundles).
# Embed the provisioning profile (if any) BEFORE the bundle sign so it's sealed in.
if [ -n "$PROVISION_PROFILE" ]; then
    cp "$PROVISION_PROFILE" "$STAGE/Contents/embedded.provisionprofile"
    echo "==> embedded provisioning profile"
fi
echo "==> codesign (hardened runtime, ts: $TS${BUNDLE_ENT_ARG:+, entitlements})"
# Do NOT use --deep on the outer bundle sign: embedded drivers / system extensions
# already have their own signatures and entitlements.
codesign --force --options runtime $TS $ENT_ARG -s "$IDENTITY" "$STAGE/Contents/MacOS/macrdp"
codesign --force --options runtime $TS $TRAY_ENT_ARG -s "$IDENTITY" "$STAGE/Contents/MacOS/macrdptray"
codesign --force --options runtime $TS $BUNDLE_ENT_ARG -s "$IDENTITY" "$STAGE"
codesign --verify --deep --strict "$STAGE"

# 3b. Optional notarization (NOTARIZE=1, real Developer ID + NOTARY_PROFILE).
#     Done on the staged app so the stapled ticket travels with the install copy.
if [ "${NOTARIZE:-0}" = "1" ]; then
    [ "$IDENTITY" != "-" ] || { echo "NOTARIZE=1 needs a real CODESIGN_IDENTITY (not ad-hoc)" >&2; exit 1; }
    "$PKG_DIR/notarize.sh" "$STAGE"
fi

# 4. Install to the stable path. cp -R preserves the signature.
if [ "${SKIP_INSTALL:-0}" = "1" ]; then
    echo
    echo "Done (staged only): $STAGE"
    codesign -dv "$STAGE" 2>&1 | sed 's/^/    /'
    exit 0
fi
echo "==> installing to $APP_DIR/macrdp.app"
if ! mkdir -p "$APP_DIR" 2>/dev/null || [ ! -w "$APP_DIR" ]; then
    echo "    $APP_DIR is not writable — re-run with sudo, or set APP_DIR=\$HOME/Applications" >&2
    exit 1
fi
rm -rf "$APP_DIR/macrdp.app"
cp -R "$STAGE" "$APP_DIR/macrdp.app"
codesign --verify --strict "$APP_DIR/macrdp.app"

echo
echo "Done. Installed: $APP_DIR/macrdp.app"
codesign -dv "$APP_DIR/macrdp.app" 2>&1 | sed 's/^/    /'
echo
echo "Next:"
echo "  Launch the menu-bar app (self-installs LaunchAgent + Keychain password on first Start):"
echo "    open \"$APP_DIR/macrdp.app\""
echo "  Or set up headless via CLI:"
echo "    1. security add-generic-password -s macrdp -a \"\$(id -un)\" -w 'YOUR_PASSWORD'"
echo "    2. APP_DIR=\"$APP_DIR\" packaging/install-launchagent.sh"
echo "    3. Grant Screen Recording + Accessibility to macrdp.app when prompted"
echo "       (System Settings -> Privacy & Security)."
