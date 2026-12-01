#!/bin/bash
set -euo pipefail
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/node@22/bin:/opt/homebrew/bin:/usr/local/opt/node@22/bin:/usr/local/bin:$PATH"
root=$(cd "$SRCROOT/../.." && pwd)
frontend="$root/platforms/tauri"
work="$DERIVED_FILE_DIR/tokenplan-tauri"
mkdir -p "$work"
cd "$frontend"
# Use the checked-in lockfiles. Keep Cargo's artifacts under DerivedData.
npm ci --include=dev --no-audit --no-fund
VITE_TOKENPLAN_STORE=1 npm run build

export TAURI_CONFIG
TAURI_CONFIG=$(python3 - "$MARKETING_VERSION" "$PRODUCT_BUNDLE_IDENTIFIER" <<'PY'
import json, sys
print(json.dumps({
    "productName": "TokenPlan",
    "version": sys.argv[1],
    "identifier": sys.argv[2],
    "app": {"windows": [{**json.load(open("src-tauri/tauri.conf.json"))["app"]["windows"][0], "title": "TokenPlan"}]},
    "bundle": {"externalBin": [], "macOS": {"frameworks": []}, "resources": None},
    "plugins": {"updater": None},
}))
PY
)
export CARGO_TARGET_DIR="$work/cargo"
export MACOSX_DEPLOYMENT_TARGET
export TOKENPLAN_STORE_BUNDLE_ID="$PRODUCT_BUNDLE_IDENTIFIER"
cd src-tauri
binaries=()
for arch in $ARCHS; do
    case "$arch" in
        arm64) target=aarch64-apple-darwin ;;
        x86_64) target=x86_64-apple-darwin ;;
        *) echo "Unsupported macOS architecture $arch" >&2; exit 1 ;;
    esac
    cargo +1.90.0 build --locked --release --target "$target" --features tauri/custom-protocol,store
    binaries+=("$CARGO_TARGET_DIR/$target/release/tokenplan-shell")
done
app="$TARGET_BUILD_DIR/$WRAPPER_NAME"
xcrun lipo -create "${binaries[@]}" -output "$work/TokenPlanDesktop"
install -m 755 "$work/TokenPlanDesktop" "$TARGET_BUILD_DIR/$EXECUTABLE_PATH"

python3 - "$app/Contents/Resources" <<'PY'
import json, pathlib, shutil, sys
resources = pathlib.Path(sys.argv[1])
for source, destination in json.load(open("tauri.conf.json"))["bundle"]["resources"].items():
    installed = resources / destination
    installed.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, installed)
PY

# A subprocess started by a sandboxed app inherits the parent's permissions.
helper="$app/Contents/MacOS/tokenplan-bridge"
install -m 755 "$BUILT_PRODUCTS_DIR/tokenplan-store-bridge" "$helper"
if [[ "${CODE_SIGNING_ALLOWED:-NO}" == YES ]]; then
    /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" \
        --options runtime --entitlements "$SRCROOT/tauri/Bridge.entitlements" "$helper"
fi
