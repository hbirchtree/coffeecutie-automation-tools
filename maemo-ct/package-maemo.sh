#!/bin/bash
#
# Make the files of a GitHub release from the result of build-gcc-maemo.sh:
# the archive, its manifest and a registry.json with this toolchain only, so
# that the other toolchains' release stays as it is.
#
#   ./package-maemo.sh [PREFIX]         files go to build/release/

set -euo pipefail
cd "$(dirname "$0")"

TARGET=arm-maemo-linux-gnueabi
SYSROOT_NAME=ti-sgx
PREFIX=$(realpath "${1:-build/gcc-16.2.0-maemo}")
OUT=${OUT:-$PWD/build/release}

# Other toolchains get their manifest from crosstool-NG or Buildroot
gcc=$("$PREFIX/bin/$TARGET-gcc" -dumpfullversion)
binutils=$("$PREFIX/bin/$TARGET-ld" --version | sed -n '1s/.* //p')
headers=$PREFIX/$TARGET/sysroot/usr/include
code=$(awk '/LINUX_VERSION_CODE/ { print $3 }' "$headers/linux/version.h")
linux=$((code >> 16)).$((code >> 8 & 255)).$((code & 255))
glibc=$(awk '/define[ \t]+__GLIBC__/ { a = $3 }
             /define[ \t]+__GLIBC_MINOR__/ { b = $3 }
             END { print a "." b }' "$headers/features.h")

name=maemo_${TARGET}_gcc$gcc-glibc$glibc-linux$linux
archive=${name}_$SYSROOT_NAME.tar.xz
mkdir -p "$OUT"

cat > "$OUT/$name.manifest" << EOF
CT_LINUX_VERSION="$linux"
CT_BINUTILS_VERSION="$binutils"
CT_GLIBC_VERSION="$glibc"
CT_GCC_VERSION="$gcc"
EOF

tar -C "$PREFIX" --owner=0 --group=0 --sort=name -cf - . |
    xz -T0 -9 > "$OUT/$archive"

jq -n --arg target $TARGET --arg name "$name" --arg archive "$archive" \
    --arg sysroot $SYSROOT_NAME \
    --arg gcc "$gcc" --arg glibc "$glibc" --arg linux "$linux" '[{
        name: "maemo-\($target)",
        platform: "maemo",
        architecture: $target,
        toolchain: $name,
        manifest: "\($name).manifest",
        files: [$archive, "\($name).manifest"],
        versions: {gcc: $gcc, glibc: $glibc, linux: $linux},
        sysroot: $sysroot,
        compiler: $archive
    }]' > "$OUT/registry.json"

ls -lh "$OUT"
echo "To publish:"
echo "  gh release create TAG $OUT/*"
