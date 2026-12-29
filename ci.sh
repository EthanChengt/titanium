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
gn gen out/Default
df -h /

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

# Sign with your own key if the secrets are set, otherwise with a throwaway key
if [ -n "$STORE_TEST_JKS" ]; then
    set_keys
else
    mkdir -p "$SCRIPT_DIR/keys"
    third_party/jdk/current/bin/keytool -genkey -keystore "$SCRIPT_DIR/keys/test.jks" -alias ci \
        -keyalg RSA -keysize 2048 -validity 10000 -storepass public_password \
        -keypass public_password -dname "cn=Unofficial build"
    printf 'storePassword=public_password\nkeyPassword=public_password\nkeyAlias=ci\n' > "$SCRIPT_DIR/keys/local.properties"
fi
export PATH="$PWD/third_party/jdk/current/bin:$PATH"
export ANDROID_HOME="$PWD/third_party/android_sdk/public"
mkdir -p "$SCRIPT_DIR/out-apk"
apk=$(find out/Default/apks -name 'Chrome*.apk' | head -n 1)
sign_apk "$apk" "$SCRIPT_DIR/out-apk/titanium-$VERSION-arm64-v8a.apk"
rm -rf "$SCRIPT_DIR/keys"
echo "done=true" >> "$GITHUB_OUTPUT"
