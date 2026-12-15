#!/bin/bash
#
# Build a current GCC, with its C++ library, for Maemo 5 (Nokia N900).
#
# glibc 2.5 itself is not compiled: current compilers cannot do that without
# many patches. The sysroot holds Nokia's own binaries and headers instead, in
# the versions of the phone's last firmware. Whatever links here uses nothing
# that the phone lacks, and a missing function is an error of the linker, not
# a surprise on the phone.
#
#   ./build-gcc-maemo.sh            build everything; resumes where it stopped
#   EXTRA_PACKAGES="libhildon1-dev" ./build-gcc-maemo.sh
#                                   with more Maemo libraries
#
# The C++ library is linked statically by default, because the phone has the
# one of GCC 4.2. No flags are needed, apart from -pthread for threads.
#
# Needs a C++ compiler, make, curl or wget, python3, dpkg-deb, xz and bzip2.
#
# For a toolchain that runs on older systems, too, build in the container of
# ../build-ct, then make the files of a release:
#   docker run --rm -u "$(id -u):$(id -g)" -v "$PWD/..:/src" \
#       -w /src/maemo-ct crosstool-env:1.27.0 ./build-gcc-maemo.sh
#   ./package-maemo.sh

set -euo pipefail
cd "$(dirname "$0")"

GCC_VER=${GCC_VER:-16.2.0}
BINUTILS_VER=${BINUTILS_VER:-2.46.1}
TARGET=arm-maemo-linux-gnueabi
WORK=${WORK:-$PWD/build/gcc-$GCC_VER}
SRC=${SRC:-$PWD/src}
PREFIX=${PREFIX:-$PWD/build/gcc-$GCC_VER-maemo}
JOBS=${JOBS:-$(nproc)}
SYSROOT=$PREFIX/$TARGET/sysroot

PACKAGES="
    libc6-dev
    opengles-sgx-img-common-dev libgles1-sgx-img-dev libgles2-sgx-img-dev
    libx11-dev libxext-dev libxi-dev libxrandr-dev libxrender-dev
    libxfixes-dev libxcomposite-dev libxdamage-dev libxcursor-dev
    libsdl1.2-dev libasound2-dev libpulse-dev libdbus-1-dev
    libfreetype6-dev libpng12-dev zlib1g-dev
    ${EXTRA_PACKAGES:-}"

# Checksums of the default versions, whose GPG signatures were verified
declare -A SHA256=(
    [gcc-16.2.0.tar.xz]=e6738e29597f733270731aa90600f37ffdc045079dfc27ec7e8192cc81085c3e
    [binutils-2.46.1.tar.xz]=e127a709cba24c76de8936cb7083dd768f28cd37eb010492e2f19b71eb1294e4
)

export PATH=$PREFIX/bin:$PATH
mkdir -p "$WORK" "$SRC" "$PREFIX"

# Run a step once; logs go to $WORK/<step>.log
step() {
    local name=$1
    if [ -e "$WORK/$name.done" ]; then
        echo "== $name: already done"
        return
    fi
    echo "== $name (log: $WORK/$name.log)"
    # Not in an "if": that would switch off "set -e" inside the step
    local status
    set +e
    (set -e; "build_$name") > "$WORK/$name.log" 2>&1 < /dev/null
    status=$?
    set -e
    if [ $status -ne 0 ]; then
        tail -30 "$WORK/$name.log"
        echo "== $name failed" >&2
        exit 1
    fi
    touch "$WORK/$name.done"
}

fetch() {
    local file=${1##*/}
    if [ ! -e "$SRC/$file" ]; then
        if command -v curl > /dev/null; then
            curl -fL --retry 3 -o "$SRC/$file.part" "$1"
        else
            wget -nv -O "$SRC/$file.part" "$1"
        fi
        mv "$SRC/$file.part" "$SRC/$file"
    fi
    if [ -n "${SHA256[$file]:-}" ]; then
        echo "${SHA256[$file]}  $SRC/$file" | sha256sum -c
    else
        echo "warning: no checksum known for $file"
    fi
}

build_sources() {
    fetch "https://ftp.gnu.org/gnu/binutils/binutils-$BINUTILS_VER.tar.xz"
    fetch "https://ftp.gnu.org/gnu/gcc/gcc-$GCC_VER/gcc-$GCC_VER.tar.xz"
    cd "$SRC"
    rm -rf "binutils-$BINUTILS_VER" "gcc-$GCC_VER"
    tar xf "binutils-$BINUTILS_VER.tar.xz"
    tar xf "gcc-$GCC_VER.tar.xz"
    cd "gcc-$GCC_VER"
    contrib/download_prerequisites      # GMP, MPFR, MPC, ISL; checks them
}

build_sysroot() {
    MAEMO_CACHE=$SRC/debs ./maemo-sysroot.py "$SYSROOT" $PACKAGES
}

build_binutils() {
    rm -rf "$WORK/binutils"
    mkdir "$WORK/binutils"
    cd "$WORK/binutils"
    "$SRC/binutils-$BINUTILS_VER/configure" \
        --prefix="$PREFIX" --target=$TARGET --with-sysroot="$SYSROOT" \
        --disable-nls --disable-gdb --disable-gprofng --disable-werror \
        --enable-plugins --enable-deterministic-archives --without-zstd \
        MAKEINFO=true
    make -j"$JOBS" MAKEINFO=true
    make install MAKEINFO=true
}

# Nokia's start-up code claims to use floating point hardware, but none in
# particular. The linker starts from the attributes of the first object file
# and fails an assertion on that, so leave these files without attributes.
build_startup_code() {
    local file
    for file in "$SYSROOT"/usr/lib/*crt*.o; do
        $TARGET-objcopy -R .ARM.attributes "$file"
    done
}

build_gcc() {
    rm -rf "$WORK/gcc"
    mkdir "$WORK/gcc"
    cd "$WORK/gcc"
    # Arm instead of Thumb code: early Cortex-A8 cores have errata there.
    # The libraries left out need a newer glibc or make no sense on a phone.
    "$SRC/gcc-$GCC_VER/configure" \
        --prefix="$PREFIX" --target=$TARGET --with-sysroot="$SYSROOT" \
        --enable-languages=c,c++ --with-glibc-version=2.5 \
        --with-arch=armv7-a --with-tune=cortex-a8 --with-fpu=neon \
        --with-float=softfp --with-mode=arm \
        --enable-threads=posix --enable-__cxa_atexit --enable-lto \
        --with-linker-hash-style=both \
        --disable-multilib --disable-nls --disable-bootstrap \
        --disable-gnu-indirect-function --disable-libsanitizer \
        --disable-libssp --disable-libquadmath --disable-libitm \
        --disable-libvtv --disable-libcc1 --without-zstd \
        --with-pkgversion="Maemo 5, glibc 2.5" MAKEINFO=true
    make -j"$JOBS" MAKEINFO=true
    make install MAKEINFO=true
}

# Programs get their own copy of the C++ library and GCC's others, which the
# phone has in too old versions or not at all. The shared versions stay
# available for programs that bring them along: link with
# -L<prefix>/<target>/lib/shared and set an rpath.
build_static_by_default() {
    local lib=$PREFIX/$TARGET/lib
    mkdir -p "$lib/shared"
    mv "$lib"/lib*.so* "$lib/shared/"
    printf '*libgcc:\n-lgcc -lgcc_eh\n\n' \
        > "$(dirname "$($TARGET-gcc -print-libgcc-file-name)")/specs"
}

# Debug information of the compiler itself makes up most of its size
build_strip() {
    local file
    find "$PREFIX" -path "$SYSROOT" -prune -o -type f -print |
        while read -r file; do
            case $(LC_ALL=C readelf -h "$file" 2> /dev/null |
                   sed -n 's/^ *Machine: *//p' | head -1) in
            ARM) $TARGET-strip --strip-debug "$file" ;;
            ?*) case $file in
                *.a|*.o) strip --strip-debug "$file" ;;
                *) strip --strip-unneeded "$file" ;;
                esac ;;
            esac
        done
}

# Licences, and which packages of Maemo the sysroot consists of
build_licences() {
    local dir=$PREFIX/share/licences
    mkdir -p "$dir"
    cp "$SRC/gcc-$GCC_VER"/COPYING* "$dir/"
    cat > "$dir/README" << EOF
GCC $GCC_VER and binutils $BINUTILS_VER, unmodified, from
https://ftp.gnu.org/gnu/. Built by maemo-ct/build-gcc-maemo.sh.

The sysroot holds files of Nokia's Maemo 5 packages, under their own licences:
$(cd "$SRC/debs" && ls -- *.deb)
EOF
}

# Compile and link a C++ program; look for functions that the phone lacks
build_check() {
    cd "$WORK"
    cat > check.cpp << 'EOF'
#include <EGL/egl.h>
#include <GLES2/gl2.h>
#include <X11/Xlib.h>
#include <chrono>
#include <filesystem>
#include <format>
#include <iostream>
#include <stdexcept>
#include <thread>

int main(int argc, char **argv)
{
    std::thread([] { std::cout << "thread\n"; }).join();
    try {
        throw std::runtime_error("exception");
    } catch (const std::exception &e) {
        std::cout << std::format("{} {:.3f}\n", e.what(), 3.14159);
    }
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
    std::cout << std::filesystem::exists("/etc/passwd") << std::endl;
    if (argc > 1) {
        eglInitialize(eglGetDisplay(XOpenDisplay(argv[1])), nullptr, nullptr);
        glFinish();
    }
}
EOF
    $TARGET-g++ -std=c++23 -O2 -Wall -pthread check.cpp -o check \
        -lEGL -lGLESv2 -lX11
    $TARGET-readelf -d check | grep NEEDED
    local newest
    newest=$($TARGET-readelf -V check | grep -o 'GLIBC_[0-9.]*' | sort -uV |
             tail -1)
    echo "newest glibc symbol version: $newest"
    [ "$(printf '%s\n' "$newest" GLIBC_2.5 | sort -V | tail -1)" = GLIBC_2.5 ]
    ! $TARGET-readelf -d check | grep -E 'libstdc|libgcc_s'
}

# Other packages than last time: extend the sysroot
if [ "$(cat "$WORK/packages" 2> /dev/null)" != "$PACKAGES" ]; then
    rm -f "$WORK"/{sysroot,startup_code}.done
    echo "$PACKAGES" > "$WORK/packages"
fi

step sources
step sysroot
step binutils
step startup_code
step gcc
step static_by_default
step strip
step licences
step check
echo "Ready: $PREFIX/bin/$TARGET-g++"
