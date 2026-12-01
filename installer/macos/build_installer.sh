#!/usr/bin/env bash
# Build the macOS .pkg for the Avatar demo.
#
# Usage:
#   DISPLAYXR_VERSION=1.4.0 ./build_installer.sh <artifact-dir> [output.pkg]
#
# <artifact-dir> must contain:
#   bin/avatar_handle_vk_macos        the cmake-built binary
#   lib/libopenxr_loader*.dylib                   bundled OpenXR loader
#   lib/libvulkan*.dylib                          bundled Vulkan loader
#   lib/libMoltenVK*.dylib                        bundled MoltenVK ICD
#   assets/sample.glb                          bundled default scene
#   displayxr/...                                 app manifest + icons
#
# Two-stage build (mirroring displayxr-runtime/installer/macos/build_installer.sh):
#   1. pkgbuild --root <staging>  → avatar.pkg   (component .pkg)
#   2. productbuild --distribution Distribution.xml ... → DisplayXRAvatar-<v>.pkg
#
# Signing: the payload is signed by scripts/macos_sign_notarize.sh sign-tree as the
# last step before pkgbuild — Developer ID + hardened runtime + secure timestamp
# when DXR_MACOS_APP_IDENTITY is set (CI on release tags), ad-hoc otherwise. The
# product archive is signed + notarized afterwards by CI (build-macos.yml), not
# here (runtime #280; mirrors displayxr-demo-mediaplayer).
#
# Runtime dependency: this .pkg expects the DisplayXR runtime .pkg to be
# installed first. The runtime's postinstall registers
# /etc/xdg/openxr/1/active_runtime.json, which the bundled OpenXR loader
# uses to find the system runtime. Bundling the runtime dylib here would
# create version-skew risk.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ARTIFACT_DIR="${1:?Usage: $0 <artifact-dir> [output.pkg]}"
VERSION="${DISPLAYXR_VERSION:-1.0.0}"
OUTPUT_PKG="${2:-$(pwd)/DisplayXRAvatar-${VERSION}.pkg}"

# Resolve to absolute paths up-front so cd around doesn't break them.
ARTIFACT_DIR="$(cd "$ARTIFACT_DIR" && pwd)"
OUTPUT_PKG_DIR="$(cd "$(dirname "$OUTPUT_PKG")" && pwd)"
OUTPUT_PKG="$OUTPUT_PKG_DIR/$(basename "$OUTPUT_PKG")"
mkdir -p "$OUTPUT_PKG_DIR"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "==> Building DisplayXRAvatar installer"
echo "    version:     $VERSION"
echo "    artifact:    $ARTIFACT_DIR"
echo "    output:      $OUTPUT_PKG"
echo "    workdir:     $WORK_DIR"

# --- Stage payload --------------------------------------------------------
# pkgbuild --root <root> --install-location / lays $root's children at /.
# We want the .app at /Applications/DXR Avatar.app, so the
# staging tree is $WORK_DIR/payload/Applications/<name>.app.
PAYLOAD_ROOT="$WORK_DIR/payload"
APPS_DIR="$PAYLOAD_ROOT/Applications"
mkdir -p "$APPS_DIR"

# create_app_bundle.sh builds the .app in $PWD; cd to APPS_DIR so the
# bundle ends up there directly. The script needs DISPLAYXR_VERSION in the
# environment; we already exported it (or it inherits).
( cd "$APPS_DIR" && DISPLAYXR_VERSION="$VERSION" \
    bash "$SCRIPT_DIR/create_app_bundle.sh" "$ARTIFACT_DIR" "DXR Avatar.app" )

# Strip stray AppleDouble metadata / `.DS_Store` files from the staging
# tree if any crept in via cp. Note: pkgbuild's cpio path still encodes
# resource forks for code-signed Mach-O as `._<name>` entries inside the
# Payload; those re-appear on extraction but are functionally harmless.
find "$PAYLOAD_ROOT" \( -name '._*' -o -name '.DS_Store' \) -delete

# --- Final code signature on the payload ----------------------------------
# MUST stay the last thing that touches the payload: any edit to a Mach-O or to
# the bundle after this breaks the seal. Signs innermost first (dylibs, then the
# app binary, then the .app). Entitlements come from
# installer/macos/entitlements/map. With DXR_MACOS_SIGN_FALLBACK=adhoc (CI on
# signed builds) a failed Developer ID signature (typically Apple's timestamp
# server) degrades to ad-hoc instead of failing the build, and is recorded in
# $DXR_MACOS_SIGN_STATUS_FILE so CI does not try to notarize it.
SIGN="$SCRIPT_DIR/../../scripts/macos_sign_notarize.sh"
ENT_MAP="$SCRIPT_DIR/entitlements/map"
if ! bash "$SIGN" sign-tree "$PAYLOAD_ROOT" --entitlements-map "$ENT_MAP"; then
    if [ -n "${DXR_MACOS_APP_IDENTITY:-}" ] && [ "${DXR_MACOS_SIGN_FALLBACK:-}" = "adhoc" ]; then
        echo "::warning::Developer ID signing of the .app failed - falling back to ad-hoc; this .pkg will NOT be notarized"
        [ -n "${DXR_MACOS_SIGN_STATUS_FILE:-}" ] && echo "adhoc-fallback" >> "$DXR_MACOS_SIGN_STATUS_FILE"
        DXR_MACOS_APP_IDENTITY="" bash "$SIGN" sign-tree "$PAYLOAD_ROOT" --entitlements-map "$ENT_MAP"
    else
        exit 1
    fi
fi

# --- pkgbuild: component package ------------------------------------------
COMPONENT_PKG="$WORK_DIR/avatar.pkg"
# --- Rename migration: component plist + preinstall --------------------------
# The .app was renamed "3D Avatar.app" -> "DXR Avatar.app" (DXR naming).
# 1. Not relocatable: by default pkgbuild marks a bundle relocatable, so an
#    upgrade over the old-named .app (same bundle id) would be installed INTO
#    that old path. Pin every bundle to its payload path instead.
# 2. preinstall removes the old-named .app (that exact path only) so the user
#    is not left with two copies.
COMPONENT_PLIST="$WORK_DIR/component.plist"
pkgbuild --analyze --root "$PAYLOAD_ROOT" "$COMPONENT_PLIST"
i=0
while plutil -extract "$i" xml1 -o /dev/null "$COMPONENT_PLIST" >/dev/null 2>&1; do
    plutil -replace "$i.BundleIsRelocatable" -bool NO "$COMPONENT_PLIST"
    i=$((i + 1))
done
[ "$i" -ge 1 ] || { echo "Error: no bundle found in $COMPONENT_PLIST" >&2; exit 1; }
PKG_SCRIPTS="$SCRIPT_DIR/scripts"

pkgbuild \
    --root "$PAYLOAD_ROOT" \
    --component-plist "$COMPONENT_PLIST" \
    --scripts "$PKG_SCRIPTS" \
    --identifier com.displayxr.avatar \
    --version "$VERSION" \
    --install-location / \
    "$COMPONENT_PKG"

# --- productbuild: distribution wrapper -----------------------------------
DIST_XML="$SCRIPT_DIR/Distribution.xml"
RESOURCES_DIR="$SCRIPT_DIR/resources"

if [ ! -f "$DIST_XML" ]; then
    echo "Error: $DIST_XML not found" >&2
    exit 1
fi
if [ ! -d "$RESOURCES_DIR" ]; then
    echo "Error: $RESOURCES_DIR not found" >&2
    exit 1
fi

productbuild \
    --distribution "$DIST_XML" \
    --resources "$RESOURCES_DIR" \
    --package-path "$WORK_DIR" \
    "$OUTPUT_PKG"

echo "==> Built: $OUTPUT_PKG"
ls -lh "$OUTPUT_PKG"
