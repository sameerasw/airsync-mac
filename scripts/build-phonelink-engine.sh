#!/bin/bash
set -euo pipefail

repo_dir="$(cd "$(dirname "$0")/.." && pwd)"
engine_dir="$repo_dir/phone-link-engine"
pkg_dir="$repo_dir/PhoneLinkEngine"
swift_out="$pkg_dir/Sources/PhoneLinkEngine"
ffi_out="$pkg_dir/Sources/PhoneLinkEngineFFI/include"
lib_out="$pkg_dir/Lib"

profile="${ENGINE_PROFILE:-debug}"
BINDINGS=(
    phonelink_engine
    phonelink_core
    phonelink_features
    phonelink_phone_apps
    phonelink_device_status
    phonelink_bluetooth
    phonelink_hotspot
    phonelink_screen_mirroring
    phonelink_clipboard
    phonelink_connected_camera
    phonelink_messaging
    phonelink_remote_control
    phonelink_wallpaper
)

cargo_env=(env -i HOME="$HOME" USER="${USER:-}" PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")
if ! "${cargo_env[@]}" which cargo >/dev/null; then
    echo "error: cargo is not on PATH or in ~/.cargo/bin" >&2
    exit 1
fi

case "$profile" in
    debug | release) ;;
    *)
        echo "error: ENGINE_PROFILE must be debug or release, not '$profile'" >&2
        exit 1
        ;;
esac

slices=()
for arch in ${ARCHS:-$(uname -m)}; do
    case "$arch" in
        arm64) triple=aarch64-apple-darwin ;;
        x86_64) triple=x86_64-apple-darwin ;;
        *)
            echo "error: the engine has no Rust target for the architecture '$arch'" >&2
            exit 1
            ;;
    esac

    cd "$engine_dir"
    if [ "$profile" = release ]; then
        "${cargo_env[@]}" cargo rustc -p phonelink-engine --lib --crate-type staticlib --release --target "$triple" --target-dir target/app
    else
        "${cargo_env[@]}" cargo rustc -p phonelink-engine --lib --crate-type staticlib --target "$triple" --target-dir target/app
    fi
    slices+=("target/app/$triple/$profile/libphonelink_engine.a")
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$lib_out" "$swift_out" "$ffi_out"

lipo -create "${slices[@]}" -output "$tmp/libphonelink_engine.a"
if ! cmp -s "$tmp/libphonelink_engine.a" "$lib_out/libphonelink_engine.a"; then
    cp "$tmp/libphonelink_engine.a" "$lib_out/libphonelink_engine.a"
fi

"${cargo_env[@]}" cargo run --quiet -p phonelink-engine --target-dir target/bindgen --features bindgen-cli --bin uniffi-bindgen -- \
    generate --library "${slices[0]}" --language swift --out-dir "$tmp"

for written in "$tmp"/*.swift; do
    name="$(basename "$written" .swift)"
    if [[ ! " ${BINDINGS[*]} " == *" $name "* ]]; then
        echo "error: uniffi-bindgen wrote bindings for $name, which BINDINGS does not list" >&2
        exit 1
    fi
done

joined="$tmp/module.modulemap"
: >"$joined"
for name in "${BINDINGS[@]}"; do
    for f in "$name.swift" "${name}FFI.h" "${name}FFI.modulemap"; do
        if [ ! -f "$tmp/$f" ]; then
            echo "error: uniffi-bindgen did not write $f" >&2
            exit 1
        fi
    done
    cat "$tmp/${name}FFI.modulemap" >>"$joined"
    printf '\n' >>"$joined"
    if ! cmp -s "$tmp/$name.swift" "$swift_out/$name.swift"; then
        cp "$tmp/$name.swift" "$swift_out/$name.swift"
    fi
    if ! cmp -s "$tmp/${name}FFI.h" "$ffi_out/${name}FFI.h"; then
        cp "$tmp/${name}FFI.h" "$ffi_out/${name}FFI.h"
    fi
done

if ! cmp -s "$joined" "$ffi_out/module.modulemap"; then
    cp "$joined" "$ffi_out/module.modulemap"
fi
