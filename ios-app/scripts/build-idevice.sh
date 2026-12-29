#!/bin/bash
# Builds MIT-licensed jkcoxson/idevice FFI static library (libidevice_ffi.a + idevice.h)
# for aarch64-apple-ios so Leo.ipa can control iOS 16-26+ over LocalDevVPN (10.7.0.1)
# using the user's SideStore pairing file — zero jailbreak, zero paid Apple account!
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/Vendor/idevice"
SRC="${IDEVICE_SRC:-/tmp/leo-idevice-src}"
COMMIT="b907d7887b8c71290970c94972ece1dc1d1bbe6a"

if [ -f "$OUT/libidevice_ffi.a" ] && [ -f "$OUT/idevice.h" ] && [ -f "$OUT/module.modulemap" ]; then
  echo "[idevice] Cache hit at $OUT — skipping Rust compile!"
  ls -lh "$OUT/libidevice_ffi.a"
  exit 0
fi

echo "[idevice] Ensuring rustup target aarch64-apple-ios..."
rustup target add aarch64-apple-ios

if [ ! -d "$SRC/.git" ]; then
  rm -rf "$SRC"
  git clone --filter=blob:none https://github.com/jkcoxson/idevice.git "$SRC"
fi
git -C "$SRC" checkout -q "$COMMIT"

cd "$SRC"
# Inject Leo v13.0 Zero-Laptop On-Device IndigoHID + UniversalHID FFI bridge!
cp "$ROOT/scripts/leo_hid.rs" "$SRC/ffi/src/leo_hid.rs"
if ! grep -q "display_stream" "$SRC/ffi/Cargo.toml"; then
  python3 -c '
p = "ffi/Cargo.toml"
s = open(p).read()
s = s.replace("core_device = ", "display_stream = [\"idevice/display_stream\", \"core_device\"]\ncore_device = ", 1)
open(p, "w").write(s)
'
fi
if ! grep -q "pub mod leo_hid;" "$SRC/ffi/src/lib.rs"; then
  printf '\n#[cfg(feature = "display_stream")]\npub mod leo_hid;\n' >> "$SRC/ffi/src/lib.rs"
fi

export PATH="$(dirname "$(rustup which cargo)"):$PATH"
export BINDGEN_EXTRA_CLANG_ARGS="--sysroot=$(xcrun --sdk iphoneos --show-sdk-path)"
export IPHONEOS_DEPLOYMENT_TARGET=16.0
export CARGO_PROFILE_RELEASE_LTO=false
export RUSTFLAGS="-C embed-bitcode=no"

FEATURES="ring,obfuscate,core_device,display_stream,tunnel_tcp_stack,tcp,dvt,installation_proxy,mobile_image_mounter,cryptexd,tss,heartbeat"
echo "[idevice] Building libidevice_ffi.a with Zero-Laptop IndigoHID + UniversalHID (features: $FEATURES)..."
cargo build --release -p idevice-ffi --target aarch64-apple-ios --no-default-features --features "$FEATURES"

mkdir -p "$OUT"
cp "target/aarch64-apple-ios/release/libidevice_ffi.a" "$OUT/libidevice_ffi.a"
cp "ffi/idevice.h" "$OUT/idevice.h"

cat > "$OUT/module.modulemap" <<'EOF'
module CIdevice {
    header "idevice.h"
    export *
}
EOF

echo "[idevice] Built successfully:"
ls -lh "$OUT/libidevice_ffi.a" "$OUT/idevice.h"
