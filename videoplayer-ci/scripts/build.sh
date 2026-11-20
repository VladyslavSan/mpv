#!/bin/bash
# Build libmpv and its dependencies.
#
#   scripts/build.sh --fetch-only        download and verify every source
#   scripts/build.sh <arch> [dep...]     fetch, then build for arm64 or x86_64
#
# mpv is built from the repository this folder lives in. MPV_SRC=<dir> builds it
# from another mpv checkout instead.
# With no <dep> every dependency is built in order. Output goes to
# out/install/<arch>; logs go to out/logs/<arch>/<dep>.log.
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

usage() {
    cat >&2 <<USAGE
usage: scripts/build.sh --fetch-only
       scripts/build.sh <arm64|x86_64> [dep...]
dependencies, in build order: ${DEPS}
USAGE
    exit 2
}

# Each build_<dep> function takes the target architecture as $1 and installs
# into out/install/<arch>. build_dep runs it in a subshell with errexit on.
# Sources come from extract_source and apply_patches, so sources/ stays pristine.
# Versions and pins are in versions.env.

# prepare <dep> <arch>   Extract and patch the source, and set the arch environment.
prepare() {
    local src
    use_arch_env "$2"
    src="$(extract_source "$1")"
    apply_patches "$1" "${src}"
}

# Autotools build in its own folder. Arguments after the arch go to configure.
autotools_build() {
    local dep="$1" arch="$2" prefix build
    shift 2
    prefix="$(get_prefix "${arch}")"
    build="$(get_build_dir "${dep}" "${arch}")"
    rm -rf "${build}"
    mkdir -p "${build}"
    ( cd "${build}" &&
      "${EXTRACT_DIR}/${dep}/configure" --prefix="${prefix}" --host="$(host_triple "${arch}")" \
          --enable-shared --disable-static "$@" &&
      make -j"${JOBS}" &&
      make install )
}

build_freetype() {
    prepare freetype "$1"
    # --without-harfbuzz breaks the freetype <-> harfbuzz cycle: harfbuzz is
    # built after freetype and picks it up.
    autotools_build freetype "$1" \
        --without-harfbuzz --without-png --without-brotli --without-bzip2 --with-zlib
}

build_fribidi() {
    prepare fribidi "$1"
    meson_setup fribidi "$1" -Ddocs=false -Dtests=false -Dbin=false
    meson_build fribidi "$1"
}

build_harfbuzz() {
    prepare harfbuzz "$1"
    # Fence by predicate: every automatic feature off, then only freetype on.
    # The raster, vector, gpu and subset libraries are on by default and would
    # each add a dylib that nothing here uses.
    meson_setup harfbuzz "$1" -Dauto_features=disabled -Dfreetype=enabled \
        -Draster=disabled -Dvector=disabled -Dgpu=disabled -Dsubset=disabled \
        -Dgpu_demo=disabled -Dtests=disabled -Ddocs=disabled -Dintrospection=disabled \
        -Dutilities=disabled -Dbenchmark=disabled
    meson_build harfbuzz "$1"
}

build_libass() {
    prepare libass "$1"
    # CoreText is the font provider, so no fontconfig.
    autotools_build libass "$1" \
        --disable-fontconfig --enable-coretext --disable-libunibreak
}

build_luajit() {
    local arch="$1" prefix src
    prepare luajit "${arch}"
    prefix="$(get_prefix "${arch}")"
    # LuaJIT builds in its source tree, so each architecture gets its own copy.
    src="$(get_build_dir luajit "${arch}")"
    rm -rf "${src}"
    mkdir -p "$(dirname "${src}")"
    cp -R "${EXTRACT_DIR}/luajit" "${src}"
    # The target flags go through TARGET_FLAGS only, so the host tools
    # (minilua, buildvm) stay native when the target is not. CFLAGS and LDFLAGS
    # are blank for the same reason.
    env -u CFLAGS -u LDFLAGS make -C "${src}" -j"${JOBS}" amalg \
        CC="${CC}" HOST_CC="${CC}" \
        TARGET_FLAGS="$(arch_flags "${arch}")" \
        PREFIX="${prefix}"
    env -u CFLAGS -u LDFLAGS make -C "${src}" install PREFIX="${prefix}"
}

build_uchardet() {
    prepare uchardet "$1"
    cmake_configure uchardet "$1" -DBUILD_STATIC=OFF -DBUILD_BINARY=OFF \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5
    cmake_build uchardet "$1"
}

build_libjpeg_turbo() {
    local extra=""
    prepare libjpeg-turbo "$1"
    # Without this a cross build to x86_64 would pick the arm64 SIMD code.
    is_native "$1" || extra="-DCMAKE_SYSTEM_PROCESSOR=$1"
    # shellcheck disable=SC2086
    cmake_configure libjpeg-turbo "$1" -DENABLE_SHARED=ON -DENABLE_STATIC=OFF \
        -DWITH_TURBOJPEG=OFF -DCMAKE_INSTALL_DEFAULT_LIBDIR=lib ${extra}
    cmake_build libjpeg-turbo "$1"
}

build_dav1d() {
    prepare dav1d "$1"
    meson_setup dav1d "$1" -Denable_tools=false -Denable_tests=false -Denable_examples=false
    meson_build dav1d "$1"
}

build_libplacebo() {
    prepare libplacebo "$1"
    # mpv links libplacebo even on the OpenGL-only path. Built shared: a static
    # build would lose the -lc++ in Libs.private and the mpv link would fail.
    meson_setup libplacebo "$1" -Dvulkan=disabled -Dopengl=enabled -Dd3d11=disabled \
        -Dglslang=disabled -Dshaderc=disabled -Dlcms=disabled -Dlibdovi=disabled \
        -Dunwind=disabled -Dxxhash=disabled -Ddemos=false -Dtests=false
    meson_build libplacebo "$1"
}

build_ffmpeg() {
    local arch="$1" prefix build flags
    local cross=()
    prepare ffmpeg "${arch}"
    prefix="$(get_prefix "${arch}")"
    build="$(get_build_dir ffmpeg "${arch}")"
    flags="$(arch_flags "${arch}")"
    is_native "${arch}" || cross=(--enable-cross-compile)
    rm -rf "${build}"
    mkdir -p "${build}"
    # --extra-libs=-liconv: with --disable-autodetect configure probes iconv in
    # libc only, and on macOS it lives in libiconv, so the link would fail.
    # LGPL build: no --enable-gpl, no --enable-version3. --disable-autodetect
    # turns every optional library off; each one we want is named. Filters,
    # demuxers, decoders and protocols stay at their defaults on purpose: the
    # app needs the scale filter, and cutting filters is what broke the
    # previous libmpv.
    local cfg=(
        --prefix="${prefix}" --target-os=darwin --arch="${arch}" "${cross[@]+"${cross[@]}"}"
        --cc="${CC}" --cxx="${CXX}" --pkg-config=pkg-config
        --extra-cflags="${flags} -I${prefix}/include -Werror=unguarded-availability-new"
        --extra-ldflags="${flags} -L${prefix}/lib -Wl,-headerpad_max_install_names"
        --enable-shared --disable-static --disable-programs --disable-doc --disable-debug
        --disable-avdevice --disable-autodetect
        --enable-pthreads --enable-zlib --enable-iconv --extra-libs=-liconv
        --enable-securetransport
        --enable-videotoolbox --enable-audiotoolbox --enable-libdav1d
        --disable-encoders --enable-encoder=mjpeg,png --disable-muxers
    )
    record_info "${arch}" "ffmpeg configure: ${cfg[*]}"
    ( cd "${build}" && "${EXTRACT_DIR}/ffmpeg/configure" "${cfg[@]}" )

    local cfgh="${build}/config.h" comp="${build}/config_components.h"
    local n
    # The buffer and buffersink filters have no CONFIG_ switch: FFmpeg always
    # builds them. scripts/smoke.c proves them, because it runs a lavfi graph.
    for n in CONFIG_SCALE_FILTER \
             CONFIG_MJPEG_ENCODER CONFIG_PNG_ENCODER CONFIG_HTTPS_PROTOCOL \
             CONFIG_H264_VIDEOTOOLBOX_HWACCEL CONFIG_HEVC_VIDEOTOOLBOX_HWACCEL \
             CONFIG_LIBDAV1D_DECODER; do
        gate_define "${arch}" "${n}" 1 "${comp}" "${cfgh}"
    done
    for n in CONFIG_SECURETRANSPORT CONFIG_ZLIB HAVE_PTHREADS; do
        gate_define "${arch}" "${n}" 1 "${cfgh}" "${comp}"
    done
    gate_define "${arch}" CONFIG_GPL 0 "${cfgh}"
    gate_define "${arch}" CONFIG_VERSION3 0 "${cfgh}"

    ( cd "${build}" && make -j"${JOBS}" && make install )
}

build_mpv() {
    local arch="$1" build
    prepare mpv "${arch}"
    build="$(get_build_dir mpv "${arch}")"
    # Fence by predicate: every automatic feature off, then switch on only what
    # the app needs. A forgotten one (coreaudio, say) would mean silence, not a
    # build error, so the gates below check each by name.
    local opts=(
        -Dauto_features=disabled -Dlibmpv=true -Dcplayer=false -Dgpl=false -Dtests=false
        -Dbuild-date=false
        -Dmanpage-build=disabled -Dhtml-build=disabled -Dpdf-build=disabled
        -Dcocoa=enabled -Dgl=enabled -Dgl-cocoa=enabled -Dplain-gl=enabled
        -Dvideotoolbox-gl=enabled -Dcoreaudio=enabled
        -Dlua=luajit -Djpeg=enabled -Duchardet=enabled -Diconv=enabled -Dzlib=enabled
        -Dvector=enabled
        -Dswift-build=disabled -Dmacos-cocoa-cb=disabled -Dmacos-media-player=disabled
        -Dmacos-touchbar=disabled
        -Dvulkan=disabled -Dvideotoolbox-pl=disabled -Dlibcurl=disabled -Djavascript=disabled
    )
    record_info "${arch}" "mpv meson options: ${opts[*]}"
    # IOSurface: the videotoolbox-gl code calls it, but mpv does not link the
    # framework; its -undefined dynamic_lookup hides the omission until run time.
    MESON_EXTRA_CFLAGS="-Werror=unguarded-availability-new" \
    MESON_EXTRA_LDFLAGS="-framework IOSurface" \
    meson_setup mpv "${arch}" "${opts[@]}"

    local cfg="${build}/config.h" n
    for n in HAVE_LUA HAVE_JPEG HAVE_GL_COCOA HAVE_VIDEOTOOLBOX_GL HAVE_COREAUDIO \
             HAVE_UCHARDET HAVE_ICONV HAVE_ZLIB; do
        gate_define "${arch}" "${n}" 1 "${cfg}"
    done
    for n in HAVE_GPL HAVE_VULKAN HAVE_LIBCURL; do
        gate_define "${arch}" "${n}" 0 "${cfg}"
    done

    meson_build mpv "${arch}"
}

# build_dep <dep> <arch>
# Runs build_<dep> in a subshell with errexit on and its output in
# out/logs/<arch>/<dep>.log. Prints the log tail when it fails. Sets
# BUILD_SECONDS.
build_dep() {
    local dep="$1" arch="$2" log start rc
    log="${OUT_DIR}/logs/${arch}/${dep}.log"
    mkdir -p "$(dirname "${log}")"
    log "build     ${dep} (${arch}); log: out/logs/${arch}/${dep}.log"
    start="$(date +%s)"
    set +e
    ( set -e; "build_${dep//-/_}" "${arch}" ) > "${log}" 2>&1
    rc=$?
    set -e
    BUILD_SECONDS=$(( $(date +%s) - start ))
    if [ "${rc}" -ne 0 ]; then
        echo "---- last 40 lines of ${log} ----" >&2
        tail -n 40 "${log}" >&2
        die "build of ${dep} failed after ${BUILD_SECONDS}s (exit ${rc})"
    fi
    log "done      ${dep} in ${BUILD_SECONDS}s"
}

fetch_all() {
    local dep
    for dep in ${DEPS}; do
        fetch_dep "${dep}"
    done
    log "all sources present and verified"
}

check_tools() {
    local t
    for t in curl shasum git tar patch; do
        command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"
    done
}

[ $# -ge 1 ] || usage
check_tools

case "$1" in
    --fetch-only)
        [ $# -eq 1 ] || usage
        fetch_all
        ;;
    arm64|x86_64)
        arch="$1"
        shift
        wanted="${*:-${DEPS}}"
        for dep in ${wanted}; do
            case " ${DEPS} " in
                *" ${dep} "*) ;;
                *) die "unknown dependency: ${dep} (known: ${DEPS})" ;;
            esac
        done
        if [ -z "${LIBMPV_MACOS_CLEAN_ENV:-}" ]; then
            fetch_all
            restrict_path
            # Start again with an empty environment: only what a build needs is
            # passed on, so nothing else in the caller's shell (a Vulkan SDK
            # variable, a pyenv setting) can reach a configure script.
            # shellcheck disable=SC2046
            exec env -i HOME="${HOME}" PATH="${PATH}" TERM="${TERM:-dumb}" \
                LIBMPV_MACOS_CLEAN_ENV=1 \
                $([ -z "${MPV_SRC:-}" ] || echo "MPV_SRC=${MPV_SRC}") \
                $([ -z "${TMPDIR:-}" ] || echo "TMPDIR=${TMPDIR}") \
                $([ -z "${DEVELOPER_DIR:-}" ] || echo "DEVELOPER_DIR=${DEVELOPER_DIR}") \
                "${BASH_SOURCE[0]}" "${arch}" ${wanted}
        fi
        mkdir -p "${OUT_DIR}/gates"
        # A full build starts a fresh gate record; a partial one adds to it.
        [ "${wanted}" != "${DEPS}" ] || rm -f "${OUT_DIR}/gates/${arch}.txt"
        times=""
        for dep in ${wanted}; do
            build_dep "${dep}" "${arch}"
            times="${times}$(printf '%-16s %5ss' "${dep}" "${BUILD_SECONDS}")
"
        done
        echo "build times (${arch}):"
        printf '%s' "${times}"
        ;;
    -h|--help)
        usage
        ;;
    *)
        usage
        ;;
esac
