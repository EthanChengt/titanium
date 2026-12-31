#!/bin/bash
# One build stage on a free GitHub runner. Reuses the project's common.sh and patch.sh.
set -e
source "$(dirname "$0")/common.sh"
export VERSION=159.0.8154.112
VANADIUM_COMMIT=112d89e35f651ac4d3b46d59cca592cb63f26e75

# Vanadium patches: use the copy in the repository, otherwise fetch that exact commit
rm -rf "$SCRIPT_DIR/vanadium"
if [ -d "$SCRIPT_DIR/Vanadium-$VANADIUM_COMMIT/patches" ]; then
    cp -r "$SCRIPT_DIR/Vanadium-$VANADIUM_COMMIT" "$SCRIPT_DIR/vanadium"
else
    git init -q "$SCRIPT_DIR/vanadium"
    git -C "$SCRIPT_DIR/vanadium" fetch -q --depth 1 https://github.com/GrapheneOS/Vanadium.git $VANADIUM_COMMIT
    git -C "$SCRIPT_DIR/vanadium" checkout -q FETCH_HEAD
fi
# Read the signing secrets first, so a wrong password fails in minutes and not after hours
KEYS="$SCRIPT_DIR/keys"
rm -rf "$KEYS"; mkdir -p "$KEYS"
if [ -n "$SIGNING_KEY_BASE64" ]; then
    echo "$SIGNING_KEY_BASE64" | tr -d '[:space:]' | base64 -d > "$KEYS/key.jks"
    python3 - > "$KEYS/values" <<'PY'
import base64, os, re, sys
raw = os.environ.get('KEYSTORE_PROPERTIES', '')
if not re.search(r'(?im)^\s*\w*(password|alias)\w*\s*[=:]', raw):
    raw = base64.b64decode(''.join(raw.split())).decode()   # secret was stored as base64
props = {}
for line in raw.splitlines():
    m = re.match(r'\s*([\w.]+)\s*[=:]\s*(.*?)\s*$', line)
    if m:
        props[re.sub(r'[._]', '', m[1]).lower()] = m[2].strip('"\'')
store = props.get('storepassword')
alias = props.get('keyalias') or props.get('alias')
if not store or not alias:
    sys.exit('error: KEYSTORE_PROPERTIES needs storePassword and keyAlias')
for value in (store, props.get('keypassword') or store, alias):
    print(value)
PY
    { IFS= read -r SP; IFS= read -r KP; IFS= read -r KA; } < "$KEYS/values"
    rm "$KEYS/values"
    keytool -list -keystore "$KEYS/key.jks" -storepass "$SP" -alias "$KA" > /dev/null \
        || { echo "error: cannot open the keystore, check the password and alias"; exit 1; }
    echo "signing: using your key"
else
    SP=public_password; KP=public_password; KA=ci
    keytool -genkey -keystore "$KEYS/key.jks" -alias "$KA" -keyalg RSA -keysize 2048 -validity 10000 \
        -storepass "$SP" -keypass "$KP" -dname "cn=Unofficial build"
    echo "signing: SIGNING_KEY_BASE64 is not set, using a throwaway key"
fi
export SP KP
unset SIGNING_KEY_BASE64 KEYSTORE_PROPERTIES

git config --global user.name ci
git config --global user.email ci@localhost

cd "$SCRIPT_DIR"
install_deps ccache
sudo dpkg --add-architecture i386
sudo apt-get update
sudo apt-get install -y libgcc-s1:i386
fetch_chromium
sync_chromium
./build/install-build-deps.sh --no-prompt
set +e
source "$SCRIPT_DIR/patch.sh"
set -e
python3 "$SCRIPT_DIR/i18n.py"

# your own source changes: every custom-patches/*.patch, applied in name order
for p in "$SCRIPT_DIR"/custom-patches/*.patch; do
    [ -e "$p" ] || continue
    echo "custom patch: $p"
    git apply --verbose "$p" || { echo "error: cannot apply $p"; exit 1; }
done

# Lighter than a release build, so that it fits a 4 core / 16 GB machine
grep -vE '^(target_cpu|symbol_level|generate_linker_map) ' "$SCRIPT_DIR/args.gn" > out/Default/args.gn
cat >> out/Default/args.gn <<'ARGS'

target_cpu = "arm64"
symbol_level = 0
blink_symbol_level = 0
use_thin_lto = false
is_cfi = false
use_cfi_cast = false
chrome_pgo_phase = 0
treat_warnings_as_errors = false
cc_wrapper = "ccache"
clang_use_chrome_plugins = false
use_clang_modules = false
use_remoteexec = false
ARGS
if [ -n "$EXPORT_ONLY" ]; then
    rm -rf "$KEYS"
    echo "export only: source is ready, not compiling"
    exit 0
fi
gn gen out/Default
df -h /

# chrome/browser/bookmarks/android includes a generated header without depending on it,
# so a fast cached build can compile it too early. Generate the header first.
H=gen/components/user_data_importer/mojom/bookmark_html_parser.mojom
autoninja -C out/Default components/user_data_importer/mojom:mojom "$H-forward.h" "$H.h" "$H-shared.h"
ls -l "out/Default/$H-forward.h"

left=$(( DEADLINE - $(date +%s) ))
[ "$left" -gt 600 ] || { echo "error: setup left no time to compile"; exit 1; }
code=0
timeout -s INT "$left" autoninja -C out/Default chrome_public_apk || code=$?
ccache -s
if [ "$code" -ne 0 ]; then
    if [ "$(date +%s)" -ge "$DEADLINE" ]; then
        echo "done=false" >> "$GITHUB_OUTPUT"
        exit 0
    fi
    exit "$code"
fi

export PATH="$PWD/third_party/jdk/current/bin:$PATH"
apksigner=$(find "$PWD/third_party/android_sdk/public/build-tools" -name apksigner | sort | tail -n 1)
mkdir -p "$SCRIPT_DIR/out-apk"
apk=$(find out/Default/apks -name 'Chrome*.apk' | head -n 1)
"$apksigner" sign -verbose --alignment-preserved true --ks "$KEYS/key.jks" --ks-pass env:SP --key-pass env:KP \
    --ks-key-alias "$KA" --out "$SCRIPT_DIR/out-apk/titanium-$VERSION-arm64-v8a.apk" "$apk"
rm -rf "$KEYS"
echo "done=true" >> "$GITHUB_OUTPUT"
