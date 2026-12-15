#!/usr/bin/env bash
# Build Freefall + FreefallMCPBridge via SwiftPM, assemble Freefall.app, and codesign it with a stable identity
# so macOS TCC (Accessibility, Screen Recording) keeps its grants across rebuilds.
# Usage: scripts/build-app.sh
#   CONFIG=debug          build unoptimised (default: release, -O)
#   SIGN_IDENTITY="..."   codesign identity (default: first "Apple Development: ..." identity, else ad-hoc "-")
#   NO_SIGN=1             skip codesigning entirely (sandboxed / CI runs)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

CONFIG="${CONFIG:-release}"
APP_BUNDLE="$REPO_ROOT/build/Freefall.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"

echo "==> Building Freefall + FreefallMCPBridge (configuration: $CONFIG)"
env CLANG_MODULE_CACHE_PATH="${PWD}/.build/modcache" \
    swift build --disable-sandbox --cache-path "${PWD}/.build/spmcache" -c "$CONFIG"

BIN_DIR="$REPO_ROOT/.build/$CONFIG"
APP_BIN="$BIN_DIR/Freefall"
BRIDGE_BIN="$BIN_DIR/FreefallMCPBridge"
for bin in "$APP_BIN" "$BRIDGE_BIN"; do
    if [[ ! -x "$bin" ]]; then
        echo "error: expected binary not found or not executable: $bin" >&2
        exit 1
    fi
done

echo "==> Assembling $APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR"
cp "$APP_BIN" "$MACOS_DIR/Freefall"
cp "$BRIDGE_BIN" "$MACOS_DIR/FreefallMCPBridge"
cp "$REPO_ROOT/Resources/Info.plist" "$CONTENTS/Info.plist"
printf 'APPL????' > "$CONTENTS/PkgInfo"
chmod +x "$MACOS_DIR/Freefall" "$MACOS_DIR/FreefallMCPBridge"

plutil -lint "$CONTENTS/Info.plist"

if [[ "${NO_SIGN:-0}" == "1" ]]; then
    echo "==> NO_SIGN=1: skipping codesign (TCC grants will not persist across rebuilds)"
else
    IDENTITY="${SIGN_IDENTITY:-}"
    if [[ -z "$IDENTITY" ]]; then
        IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
            | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1 || true)"
    fi
    if [[ -z "$IDENTITY" ]]; then
        IDENTITY="-"
        echo "==> No Apple Development identity found; signing ad-hoc (TCC grants may reset on rebuild)"
    fi
    echo "==> Codesigning with identity: $IDENTITY"
    if codesign --force --sign "$IDENTITY" --identifier "dev.freefall.mcp-bridge" "$MACOS_DIR/FreefallMCPBridge" \
        && codesign --force --sign "$IDENTITY" --identifier "dev.freefall.app" "$APP_BUNDLE"; then
        echo "==> Signed $APP_BUNDLE"
    else
        echo "warning: codesign failed (sandbox or keychain locked?); bundle left unsigned" >&2
    fi
fi

echo "==> Bundle ready: $APP_BUNDLE"
