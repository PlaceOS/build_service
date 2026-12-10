#!/bin/sh
# Builds a sysroot so drivers can be cross-compiled for the *other* platform,
# i.e. an amd64 image gets an aarch64 sysroot and an arm64 image an x86_64 one.
#
#   /opt/sysroot/<arch>   static libraries, C runtime objects and pkg-config
#                         files for <arch>, taken from Alpine's <arch> repos
#   /opt/sysroot/bin      the lld linker, deliberately off the PATH
#
# Crystal emits an object file for the target and the matching link command,
# which is linked with clang + lld against this sysroot (see compiler.cr).
#
# Must run after the native static libraries are installed: the sysroot
# mirrors whichever packages provide /usr/lib/*.a and pkg-config files, so
# drivers can link the same libraries on both platforms.
set -eu

SYSROOT_BASE="${SYSROOT_BASE:-/opt/sysroot}"

GMP_VERSION=6.3.0
GMP_SHA256=a3c2b80201b89e68616f4ad30bc66aee4927c3ce50e33929ca819d5c43538898
LZ4_VERSION=1.10.0
LZ4_SHA256=537512904744b35e232912055ccf8ec66d768639ff3abe5788d90d792ec5f48b

case "$(apk --print-arch)" in
  x86_64) TARGET_ARCH=aarch64 ;;
  aarch64) TARGET_ARCH=x86_64 ;;
  *) echo "unsupported build architecture $(apk --print-arch)" >&2; exit 1 ;;
esac
TRIPLE="${TARGET_ARCH}-alpine-linux-musl"
FULL_ROOT="/tmp/sysroot-${TARGET_ARCH}"
SYSROOT="${SYSROOT_BASE}/${TARGET_ARCH}"

# Packages providing the native static libraries and pkg-config files, plus
# the C runtime / libgcc (gcc) and the GC crystal links against (crystal
# bundles its own libgc.a for the native platform). Collected before the
# toolchain below is installed, as it brings libraries drivers don't need.
packages="$(apk info -qW /usr/lib/*.a /usr/lib/pkgconfig/*.pc | sort -u | tr '\n' ' ')"

# clang + lld link the cross-compiled drivers (and are needed at runtime).
# alpine-keys provides the signing keys for the other architecture's repos.
# llvm, m4, make and curl are only used to build gmp and lz4 below.
apk add --no-cache clang lld llvm alpine-keys m4 make curl

# shellcheck disable=SC2086
apk add \
  --root "$FULL_ROOT" \
  --arch "$TARGET_ARCH" \
  --initdb \
  --no-scripts \
  --no-cache \
  --keys-dir "/usr/share/apk/keys/${TARGET_ARCH}" \
  --repositories-file /etc/apk/repositories \
  gcc gc-dev gc-static $packages

GCC_DIR="$(echo "${FULL_ROOT}/usr/lib/gcc/${TRIPLE}"/*)"
CC="clang --target=${TRIPLE} --sysroot=${FULL_ROOT} -fuse-ld=lld --rtlib=libgcc -B${GCC_DIR} -L${GCC_DIR}"
export CC AR=llvm-ar RANLIB=llvm-ranlib NM=llvm-nm

fetch() {
  url="$1"
  sha256="$2"
  out="$3"
  curl -sSfL --retry 5 -o "$out" "$url"
  echo "${sha256}  ${out}" | sha256sum -c -
}

# Alpine's libgmp.a and liblz4.a contain only GCC LTO bytecode, which lld
# can't link (and the native GCC can't compile for another architecture).
# Replace them with regular builds of the same versions.
cd /tmp
fetch "https://ftp.gnu.org/gnu/gmp/gmp-${GMP_VERSION}.tar.xz" "$GMP_SHA256" gmp.tar.xz
tar xJf gmp.tar.xz
(
  cd "gmp-${GMP_VERSION}"
  ./configure --quiet --host="$TRIPLE" --disable-shared --enable-static
  make -s -j"$(nproc)"
)
# only the library, Alpine's gmp.pc and headers are kept
cp "gmp-${GMP_VERSION}/.libs/libgmp.a" "${FULL_ROOT}/usr/lib/libgmp.a"

fetch "https://github.com/lz4/lz4/releases/download/v${LZ4_VERSION}/lz4-${LZ4_VERSION}.tar.gz" "$LZ4_SHA256" lz4.tar.gz
tar xzf lz4.tar.gz
make -s -C "lz4-${LZ4_VERSION}/lib" -j"$(nproc)" liblz4.a
cp "lz4-${LZ4_VERSION}/lib/liblz4.a" "${FULL_ROOT}/usr/lib/liblz4.a"

# Fail the image build if another library turns out to be LTO-only, rather
# than failing the first driver build that links it
lto_only="$(grep -l __gnu_lto_slim "${FULL_ROOT}"/usr/lib/*.a || true)"
if [ -n "$lto_only" ]; then
  echo "LTO-only static libraries can't be cross-linked, build them from source:" >&2
  echo "$lto_only" >&2
  exit 1
fi

# Keep only what linking needs
GCC_VERSION="$(basename "$GCC_DIR")"
mkdir -p "${SYSROOT}/usr/lib/gcc/${TRIPLE}/${GCC_VERSION}"
cp -a "${FULL_ROOT}"/usr/lib/*.a "${FULL_ROOT}"/usr/lib/*.o "${SYSROOT}/usr/lib/"
cp -a "${FULL_ROOT}/usr/lib/pkgconfig" "${SYSROOT}/usr/lib/"
cp -a "${GCC_DIR}"/*.a "${GCC_DIR}"/*.o "${SYSROOT}/usr/lib/gcc/${TRIPLE}/${GCC_VERSION}/"

# Crystal links with lld whenever `ld.lld` is on the PATH, which would break
# native builds (lld can't link Alpine's LTO-only libraries). Keep it off the
# PATH, the cross-compile link points clang at it with `--ld-path`.
mkdir -p "${SYSROOT_BASE}/bin"
cp -L /usr/bin/ld.lld "${SYSROOT_BASE}/bin/ld.lld"
rm /usr/bin/ld.lld

rm -rf "$FULL_ROOT" /tmp/gmp* /tmp/lz4*
echo "cross-compilation sysroot for ${TRIPLE} ready at ${SYSROOT}"
