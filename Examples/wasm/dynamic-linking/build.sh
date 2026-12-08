#!/bin/sh

FLAGS="-target wasm32-unknown-none-wasm -enable-experimental-feature Extern -enable-experimental-feature Embedded -wmo -Xclang-linker -nostdlib -Xfrontend -disable-stack-protector -Osize -Xlinker -Bdynamic -Xlinker -Llib -Xlinker -rpath -Xlinker lib"

# libwasi.so
swiftc $FLAGS -emit-library lib/wasi.swift -o lib/libwasi.so -Xlinker --no-entry -Xlinker --allow-undefined

# libbar.so
swiftc $FLAGS -emit-library lib/bar.swift -o lib/libbar.so -Xlinker --no-entry -Xlinker --allow-undefined

# libfoo.so
swiftc $FLAGS -emit-library lib/foo.swift -o lib/libfoo.so -Xlinker --no-entry -Xlinker --allow-undefined

# dylink.wasm
swiftc $FLAGS "$(dirname $0)/"*.swift -o dylink.wasm -Xlinker --export-table -Xlinker --growable-table -Xlinker -lwasi -Xlinker -lbar
