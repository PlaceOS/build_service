ARG CRYSTAL_VERSION=latest

FROM placeos/crystal:$CRYSTAL_VERSION AS build
WORKDIR /app

# Set the commit via a build arg
ARG PLACE_COMMIT="DEV"
# Set the platform version via a build arg
ARG PLACE_VERSION="DEV"

# Disable HTTP::Client instrumentation
ENV OTEL_CRYSTAL_DISABLE_INSTRUMENTATION_HTTP_CLIENT=false

# Create a non-privileged user, defaults are appuser:10001
ARG IMAGE_UID="10001"
ENV UID=$IMAGE_UID
ENV USER=appuser

# See https://stackoverflow.com/a/55757473/12429735
RUN adduser \
    --disabled-password \
    --gecos "" \
    --home "/app" \
    --shell "/sbin/nologin" \
    --no-create-home \
    --uid "${UID}" \
    "${USER}"

# - sqlite-static: the service binary is linked statically
# - libunwind-static / xz-static: drivers are compiled *inside the runtime image*
#   with `--link-flags "... -lunwind -llzma"` (see compiler.cr) for fully
#   symbolized stack traces. Alpine's libunwind is built with liblzma support.
# - dash: a single-purpose POSIX shell for the runtime image. The Crystal
#   compiler links through `sh -c` and runs macro `system`/backtick calls and
#   `ldflags` subcommands with a shell, so one has to exist. dash avoids
#   shipping busybox (and its hundreds of applets).
# hadolint ignore=DL3018
RUN apk update && apk upgrade && apk add --no-cache \
    sqlite-dev \
    sqlite-static \
    libunwind-static \
    libunwind-dev \
    xz-static \
    xz-dev \
    dash

# Drivers are built for both amd64 and arm64: natively for this platform and
# cross-compiled for the other, linked by clang + lld against a sysroot of the
# other platform's static libraries (/opt/sysroot/<arch>)
COPY docker/cross-sysroot.sh /tmp/cross-sysroot.sh
RUN sh /tmp/cross-sysroot.sh && rm /tmp/cross-sysroot.sh

# Install shards for caching
COPY shard.* .
RUN shards install --production --ignore-crystal-version --skip-postinstall --skip-executables

# Add src
COPY ./src /app/src

# Build application
# -no-pie: backtraces of a static PIE binary can't be resolved, they print `from ???`
RUN PLACE_COMMIT=$PLACE_COMMIT \
    PLACE_VERSION=$PLACE_VERSION \
    shards build --production --release --error-trace --static --link-flags=-no-pie

# Minimal `uname`, used by driver dependency macros at compile time
COPY docker/uname.c /tmp/uname.c
RUN cc -static -Os -s -o /usr/local/bin/uname /tmp/uname.c

SHELL ["/bin/ash", "-eo", "pipefail", "-c"]

# Assemble the runtime filesystem in /rootfs.
#
# Only what's needed to fetch driver repositories and compile them:
#   * dash as /bin/sh, plus `uname`
#   * crystal (+ stdlib source, libgc), shards, git, pkg-config
#   * the gcc driver, collect2, ld, and lto1 + as (some Alpine static libs,
#     e.g. libgmp.a which crystal always links, contain LTO bytecode).
#     No cc1: C is never compiled, only linked
#   * static libraries and C runtime objects to link static driver binaries
#   * clang, lld and the other platform's sysroot, to cross-compile drivers
#   * shared libraries the above executables load
# hadolint ignore=SC2016
RUN R=/rootfs \
    && TRIPLE="$(gcc -dumpmachine)" \
    && GCC_VERSION="$(gcc -dumpversion)" \
    && GCC_LIB="/usr/lib/gcc/${TRIPLE}/${GCC_VERSION}" \
    && GCC_LIBEXEC="/usr/libexec/gcc/${TRIPLE}/${GCC_VERSION}" \
    && mkdir -p \
        "$R/bin" \
        "$R/usr/bin" \
        "$R/usr/lib" \
        "$R/usr/share" \
        "$R/usr/libexec" \
        "$R/opt" \
        "$R/usr/${TRIPLE}/bin" \
        "$R${GCC_LIB}" \
        "$R${GCC_LIBEXEC}" \
        "$R/etc/ssl/certs" \
        "$R/app" \
        "$R/tmp" \
    # shell and uname
    && cp /usr/bin/dash "$R/bin/sh" \
    && cp /usr/local/bin/uname "$R/bin/uname" \
    # crystal toolchain
    && cp /usr/bin/crystal /usr/bin/shards /usr/bin/git "$R/usr/bin/" \
    && cp -a /usr/share/crystal "$R/usr/share/" \
    && cp -a /usr/lib/crystal "$R/usr/lib/" \
    # pkg-config, used by stdlib `ldflags` (there are fallbacks, but keep parity)
    && cp "$(readlink -f /usr/bin/pkg-config)" "$R/usr/bin/pkgconf" \
    && ln -s pkgconf "$R/usr/bin/pkg-config" \
    && cp -a /usr/lib/pkgconfig "$R/usr/lib/" \
    # linker: gcc driver, collect2, lto plugin + lto1, binutils ld + as
    && cp "$(readlink -f /usr/bin/gcc)" "$R/usr/bin/gcc" \
    && ln -s gcc "$R/usr/bin/cc" \
    && cp "$(readlink -f /usr/bin/ld.bfd)" "$R/usr/bin/ld" \
    && ln -s ../../bin/ld "$R/usr/${TRIPLE}/bin/ld" \
    && cp "$(readlink -f /usr/bin/as)" "$R/usr/bin/as" \
    && ln -s ../../bin/as "$R/usr/${TRIPLE}/bin/as" \
    && cp \
        "${GCC_LIBEXEC}/collect2" \
        "${GCC_LIBEXEC}/lto-wrapper" \
        "${GCC_LIBEXEC}/lto1" \
        "${GCC_LIBEXEC}/liblto_plugin.so" \
        "$R${GCC_LIBEXEC}/" \
    && cp "${GCC_LIB}"/*.o "${GCC_LIB}"/*.a "$R${GCC_LIB}/" \
    # static libraries and C runtime objects (minus the sanitizer runtimes)
    && cp -a /usr/lib/*.o "$R/usr/lib/" \
    && for a in /usr/lib/*.a; do \
        case "${a##*/}" in lib[ahlt]san*|libubsan*) continue;; esac; \
        cp -a "$a" "$R/usr/lib/"; \
        # dependencies' postinstall scripts can build *dynamic* binaries
        # (protobuf runs `shards build`), so provide the matching .so too
        so="${a%.a}.so"; \
        if [ -e "$so" ]; then \
            target="$(readlink -f "$so")"; \
            mkdir -p "$R$(dirname "$target")"; \
            cp "$target" "$R$target"; \
            [ "$target" = "$so" ] || ln -sf "$target" "$R$so"; \
        fi; \
        done \
    && cp /usr/lib/libgcc_s.so /usr/lib/libgcc_s.so.1 "$R/usr/lib/" \
    # cross-compilation: the other platform's sysroot and lld (/opt/sysroot),
    # plus clang as the link driver. Their shared libraries are picked up below
    && cp -a /opt/sysroot "$R/opt/" \
    && CLANG="$(readlink -f /usr/bin/clang)" \
    && mkdir -p "$R$(dirname "$CLANG")" \
    && cp "$CLANG" "$R$CLANG" \
    && ln -s "$CLANG" "$R/usr/bin/clang" \
    # git helpers (https transport etc) and templates
    && cp -a /usr/libexec/git-core "$R/usr/libexec/" \
    && mkdir -p "$R/usr/share/git-core" \
    && cp -a /usr/share/git-core/templates "$R/usr/share/git-core/" \
    # shared libraries the executables need (incl. the musl loader)
    && find "$R" -type f -perm -u+x -o -type f -name '*.so*' \
        | xargs -n1 sh -c 'ldd "$0" 2>/dev/null || true' \
        | tr -s '[:blank:]' '\n' \
        | grep '^/' \
        | sort -u \
        | while read -r lib; do \
            # copy each library once, other paths to it (i.e. libLLVM via
            # both /usr/lib and /usr/lib/llvm*/lib) become symlinks. The
            # path may already resolve to the copy, /lib is /usr/lib
            target="$(readlink -f "$lib")"; \
            mkdir -p "$R$(dirname "$target")" "$R$(dirname "$lib")"; \
            [ -e "$R$target" ] || cp "$target" "$R$target"; \
            [ -e "$R$lib" ] || ln -s "$target" "$R$lib"; \
            done \
    # the musl loader. `crystal` runs `ldd --version` to detect the host libc
    # (without it, it assumes a -gnu target); the loader acts as ldd when
    # invoked by that name, which is all Alpine's ldd script does anyway
    && cp -a /lib/ld-musl-* "$R/lib/" \
    && ln -s "$(ls /lib/ld-musl-*.so.1)" "$R/usr/bin/ldd" \
    # system configuration
    && cp /etc/passwd /etc/group "$R/etc/" \
    && cp /etc/ssl/certs/ca-certificates.crt "$R/etc/ssl/certs/" \
    && cp -a /usr/share/zoneinfo "$R/usr/share/" \
    && git config --file "$R/etc/gitconfig" http.sslCAInfo /etc/ssl/certs/ca-certificates.crt \
    # the service
    && cp /app/bin/build-api "$R/app/" \
    # writable locations: /tmp for checkouts/builds, /app for the
    # job database and the crystal / shards caches ($HOME)
    && chmod 1777 "$R/tmp" \
    && chown -R "${UID}:${UID}" "$R/app"

# Build a minimal docker image
FROM scratch

COPY --from=build /rootfs /

ENV HOME="/app"
ENV PATH="/usr/bin:/bin"
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
ENV GIT_SSL_CAINFO=/etc/ssl/certs/ca-certificates.crt

WORKDIR /app

# Use an unprivileged user
USER appuser:appuser

# Health check for the app
HEALTHCHECK CMD ["/app/build-api", "-c", "http://127.0.0.1:3000/api/build/v1"]

# Expose the app port
EXPOSE 3000
ENTRYPOINT ["/app/build-api"]
CMD ["/app/build-api", "-b", "0.0.0.0", "-p", "3000"]
