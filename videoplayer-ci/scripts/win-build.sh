#!/bin/bash
# Cross-build libmpv-2.dll (x86_64, LGPL-2.1-or-later) and all dependencies
# statically using llvm-mingw UCRT on Linux.
#
#   scripts/win-build.sh --fetch-only
#   scripts/win-build.sh x86_64 [dep...]
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/win-common.sh"

usage() {
    cat >&2 <<USAGE
usage: scripts/win-build.sh --fetch-only
       scripts/win-build.sh x86_64 [dep...]
dependencies, in build order: ${WIN_DEPS}
USAGE
    exit 2
}

prepare() {
    local src
    use_win_env
    src="$(extract_source "$1")"
    apply_patches "$1" "${src}"
}

autotools_build() {
    local dep="$1" prefix build
    shift
    prefix="$(get_prefix)"
    build="$(get_build_dir "${dep}")"
    rm -rf "${build}"
    mkdir -p "${build}"
    ( cd "${build}" &&
      "${EXTRACT_DIR}/${dep}/configure" --prefix="${prefix}" --host="${WIN_TARGET}" \
          --enable-static --disable-shared "$@" &&
      make -j"${JOBS}" &&
      make install )
}

build_zlib() {
    local prefix src
    prepare zlib
    prefix="$(get_prefix)"
    src="$(get_build_dir zlib)"
    rm -rf "${src}"
    mkdir -p "$(dirname "${src}")"
    cp -R "${EXTRACT_DIR}/zlib" "${src}"
    make -C "${src}" -f win32/Makefile.gcc -j"${JOBS}" \
        PREFIX="${WIN_TARGET}-" \
        CC="${CC}" AR="${AR}" RC="${WINDRES}" \
        CFLAGS="-O2 -D_WIN32_WINNT=0x0A00" \
        SHARED_MODE=0 libz.a
    mkdir -p "${prefix}/include" "${prefix}/lib/pkgconfig"
    cp "${src}/zlib.h" "${src}/zconf.h" "${prefix}/include/"
    cp "${src}/libz.a" "${prefix}/lib/"
    cat > "${prefix}/lib/pkgconfig/zlib.pc" <<EOF
prefix=${prefix}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include

Name: zlib
Description: zlib compression library
Version: ${ZLIB_VERSION}
Libs: -L\${libdir} -lz
Cflags: -I\${includedir}
EOF
}

build_libiconv() {
    prepare libiconv
    autotools_build libiconv --disable-nls --disable-rpath
}

build_freetype() {
    prepare freetype
    autotools_build freetype \
        --without-harfbuzz --without-png --without-brotli --without-bzip2 --with-zlib
}

build_fribidi() {
    prepare fribidi
    meson_setup fribidi --default-library=static -Ddocs=false -Dtests=false -Dbin=false
    meson_build fribidi
}

build_harfbuzz() {
    prepare harfbuzz
    meson_setup harfbuzz --default-library=static \
        -Dauto_features=disabled -Dfreetype=enabled \
        -Draster=disabled -Dvector=disabled -Dgpu=disabled -Dsubset=disabled \
        -Dgpu_demo=disabled -Dtests=disabled -Ddocs=disabled -Dintrospection=disabled \
        -Dutilities=disabled -Dbenchmark=disabled
    meson_build harfbuzz
}

build_libass() {
    prepare libass
    autotools_build libass \
        --disable-fontconfig --enable-directwrite --disable-libunibreak
}

build_luajit() {
    local prefix src
    prepare luajit
    prefix="$(get_prefix)"
    src="$(get_build_dir luajit)"
    rm -rf "${src}"
    mkdir -p "$(dirname "${src}")"
    cp -R "${EXTRACT_DIR}/luajit" "${src}"
    sed -i '/^Libs\.private/d' "${src}/etc/luajit.pc"
    env -u CFLAGS -u CXXFLAGS -u LDFLAGS make -C "${src}" -j"${JOBS}" \
        TARGET_SYS=Windows PREFIX="${prefix}" \
        HOST_CC="cc" HOST_CFLAGS="-O2" \
        CROSS="${WIN_TARGET}-" TARGET_CFLAGS="-O2 -D_WIN32_WINNT=0x0A00" \
        BUILDMODE=static XCFLAGS=-DLUAJIT_ENABLE_LUA52COMPAT \
        FILE_T=luajit.exe INSTALL_DEP=src/luajit.exe \
        amalg install
}

build_uchardet() {
    prepare uchardet
    cmake_configure uchardet -DBUILD_SHARED_LIBS=OFF -DBUILD_STATIC=ON \
        -DBUILD_BINARY=OFF -DCMAKE_POLICY_VERSION_MINIMUM=3.5
    cmake_build uchardet
}

build_libjpeg_turbo() {
    prepare libjpeg-turbo
    cmake_configure libjpeg-turbo -DENABLE_SHARED=OFF -DENABLE_STATIC=ON \
        -DWITH_TURBOJPEG=OFF -DCMAKE_INSTALL_DEFAULT_LIBDIR=lib
    cmake_build libjpeg-turbo
}

build_dav1d() {
    prepare dav1d
    meson_setup dav1d --default-library=static \
        -Denable_tools=false -Denable_tests=false -Denable_examples=false
    meson_build dav1d
}

build_lcms2() {
    prepare lcms2
    meson_setup lcms2 --default-library=static \
        -Dtests=disabled -Dutils=false -Djpeg=disabled -Dtiff=disabled
    meson_build lcms2
}

build_spirv_cross() {
    local prefix
    prepare spirv-cross
    prefix="$(get_prefix)"
    cmake_configure spirv-cross \
        -DSPIRV_CROSS_STATIC=ON -DSPIRV_CROSS_SHARED=OFF \
        -DSPIRV_CROSS_CLI=OFF -DSPIRV_CROSS_ENABLE_TESTS=OFF \
        -DSPIRV_CROSS_ENABLE_HLSL=ON -DSPIRV_CROSS_ENABLE_GLSL=ON \
        -DSPIRV_CROSS_ENABLE_C_API=ON -DSPIRV_CROSS_ENABLE_MSL=OFF \
        -DSPIRV_CROSS_ENABLE_CPP=OFF -DSPIRV_CROSS_ENABLE_REFLECT=OFF \
        -DSPIRV_CROSS_ENABLE_UTIL=OFF
    cmake_build spirv-cross
    mkdir -p "${prefix}/lib/pkgconfig"
    cat > "${prefix}/lib/pkgconfig/spirv-cross-c-shared.pc" <<EOF
prefix=${prefix}
exec_prefix=\${prefix}
libdir=\${prefix}/lib
includedir=\${prefix}/include/spirv_cross

Name: spirv-cross-c-shared
Description: Static SPIRV-Cross C API (GLSL + HLSL)
Version: ${SPIRV_CROSS_VERSION#vulkan-sdk-}
Libs: -L\${libdir} -lspirv-cross-c -lspirv-cross-glsl -lspirv-cross-hlsl -lspirv-cross-core
Libs.private: -lc++ -lunwind
Cflags: -I\${includedir} -DSPIRV_CROSS_C_API_DISABLE_DLLIMPORT
EOF
}

build_shaderc() {
    local prefix src
    prepare shaderc
    prefix="$(get_prefix)"
    src="${EXTRACT_DIR}/shaderc"
    mkdir -p "${src}/third_party/glslang" "${src}/third_party/spirv-tools" "${src}/third_party/spirv-headers"
    tar -xf "${SOURCES_DIR}/${GLSLANG_FILE}" -C "${src}/third_party/glslang" --strip-components=1
    tar -xf "${SOURCES_DIR}/${SPIRV_TOOLS_FILE}" -C "${src}/third_party/spirv-tools" --strip-components=1
    tar -xf "${SOURCES_DIR}/${SPIRV_HEADERS_FILE}" -C "${src}/third_party/spirv-headers" --strip-components=1

    cmake_configure shaderc \
        -DBUILD_SHARED_LIBS=OFF \
        -DSHADERC_SKIP_TESTS=ON \
        -DSHADERC_SKIP_EXAMPLES=ON \
        -DSHADERC_SKIP_EXECUTABLES=ON \
        -DSHADERC_SKIP_COPYRIGHT_CHECK=ON \
        -DSHADERC_ENABLE_HLSL=OFF \
        -DSHADERC_ENABLE_WERROR_COMPILE=OFF \
        -DSPIRV_SKIP_EXECUTABLES=ON \
        -DSPIRV_SKIP_TESTS=ON \
        -DENABLE_GLSLANG_BINARIES=OFF \
        -DENABLE_HLSL=OFF \
        -DGLSLANG_TESTS=OFF
    cmake_build shaderc

    # Use the single combined archive under the standard pkg-config name.
    cp "${prefix}/lib/pkgconfig/shaderc_combined.pc" "${prefix}/lib/pkgconfig/shaderc.pc"
    if ! grep -q '^Libs\.private:' "${prefix}/lib/pkgconfig/shaderc.pc"; then
        echo "Libs.private: -lc++ -lunwind" >> "${prefix}/lib/pkgconfig/shaderc.pc"
    fi
}

build_libplacebo() {
    local build
    prepare libplacebo
    build="$(get_build_dir libplacebo)"
    meson_setup libplacebo --default-library=static --prefer-static \
        -Dd3d11=enabled -Dshaderc=enabled -Dlcms=enabled \
        -Ddovi=enabled -Dlibdovi=disabled \
        -Dvulkan=disabled -Dopengl=disabled -Dglslang=disabled \
        -Dunwind=disabled -Dxxhash=disabled \
        -Ddemos=false -Dtests=false
    meson_build libplacebo

    local cfg="${build}/src/include/libplacebo/config.h"
    gate_define PL_HAVE_D3D11 1 "${cfg}"
    gate_define PL_HAVE_SHADERC 1 "${cfg}"
    gate_define PL_HAVE_LCMS 1 "${cfg}"
    gate_define PL_HAVE_DOVI 1 "${cfg}"
}

build_ffmpeg() {
    local prefix build
    prepare ffmpeg
    prefix="$(get_prefix)"
    build="$(get_build_dir ffmpeg)"
    rm -rf "${build}"
    mkdir -p "${build}"
    local cfg=(
        --prefix="${prefix}"
        --target-os=mingw32 --arch=x86_64
        --enable-cross-compile --cross-prefix="${WIN_TARGET}-"
        --cc="${CC}" --cxx="${CXX}" --nm="${NM}" --ar="${AR}" --ranlib="${RANLIB}" --strip="${STRIP}"
        --pkg-config=pkg-config --pkg-config-flags="--static"
        --extra-cflags="-O2 -D_WIN32_WINNT=0x0A00 -I${prefix}/include"
        --extra-ldflags="-L${prefix}/lib"
        --extra-libs="-liconv -lz"
        --enable-static --disable-shared --disable-programs --disable-doc --disable-debug
        --disable-avdevice --disable-autodetect
        --enable-w32threads --enable-zlib --enable-iconv
        --enable-schannel
        --enable-d3d11va --enable-dxva2 --enable-libdav1d
        --disable-encoders --enable-encoder=mjpeg,png --disable-muxers
    )
    record_info "ffmpeg configure: ${cfg[*]}"
    ( cd "${build}" && "${EXTRACT_DIR}/ffmpeg/configure" "${cfg[@]}" ) || {
        tail -n 60 "${build}/ffbuild/config.log" >&2 || true
        exit 1
    }

    local cfgh="${build}/config.h" comp="${build}/config_components.h" n
    for n in CONFIG_SCALE_FILTER CONFIG_MJPEG_ENCODER CONFIG_PNG_ENCODER \
             CONFIG_HTTPS_PROTOCOL CONFIG_H264_D3D11VA_HWACCEL \
             CONFIG_HEVC_D3D11VA_HWACCEL CONFIG_LIBDAV1D_DECODER; do
        gate_define "${n}" 1 "${comp}" "${cfgh}"
    done
    for n in CONFIG_SCHANNEL CONFIG_ZLIB CONFIG_ICONV HAVE_W32THREADS; do
        gate_define "${n}" 1 "${cfgh}" "${comp}"
    done
    gate_define CONFIG_GPL 0 "${cfgh}"
    gate_define CONFIG_VERSION3 0 "${cfgh}"

    ( cd "${build}" && make -j"${JOBS}" && make install )
}

build_mpv() {
    local prefix build stage
    prepare mpv
    prefix="$(get_prefix)"
    build="$(get_build_dir mpv)"
    stage="${OUT_DIR}/stage/${WIN_ARCH}"

    local opts=(
        --default-library=shared --prefer-static
        -Dauto_features=disabled -Dlibmpv=true -Dcplayer=false -Dgpl=false -Dtests=false
        -Dbuild-date=false
        -Dmanpage-build=disabled -Dhtml-build=disabled -Dpdf-build=disabled
        -Dd3d11=enabled -Dd3d-hwaccel=enabled -Dd3d9-hwaccel=enabled
        -Dgl=disabled
        -Dshaderc=enabled -Dspirv-cross=enabled -Dlcms2=enabled
        -Dwasapi=enabled -Dwin32-threads=enabled
        -Dlua=luajit -Djpeg=enabled -Duchardet=enabled -Diconv=enabled -Dzlib=enabled
        -Dvector=enabled
        -Dvulkan=disabled -Dlibcurl=disabled -Djavascript=disabled
    )
    record_info "mpv meson options: ${opts[*]}"
    # libiconv lives in our prefix (meson issue #10172). Link C++/unwind/winpthread
    # statically so libmpv-2.dll depends only on Windows system DLLs.
    MESON_EXTRA_LDFLAGS="-L${prefix}/lib -liconv -Wl,-Bstatic -lc++ -lunwind -lwinpthread -Wl,-Bdynamic" \
        meson_setup mpv "${opts[@]}"

    local cfg="${build}/config.h" n
    for n in HAVE_D3D11 HAVE_D3D_HWACCEL HAVE_SHADERC HAVE_SPIRV_CROSS \
             HAVE_LCMS2 HAVE_WASAPI HAVE_LUA HAVE_JPEG HAVE_UCHARDET \
             HAVE_ICONV HAVE_ZLIB; do
        gate_define "${n}" 1 "${cfg}"
    done
    for n in HAVE_GPL HAVE_VULKAN HAVE_LIBCURL; do
        gate_define "${n}" 0 "${cfg}"
    done

    meson_build mpv

    rm -rf "${stage}"
    mkdir -p "${stage}"
    local dll
    dll="$(find "${build}" -maxdepth 2 -name 'libmpv-2.dll' | head -n 1)"
    [ -f "${dll}" ] || die "libmpv-2.dll not found under ${build}"
    cp "${dll}" "${stage}/libmpv-2.dll"
    "${STRIP}" --strip-unneeded "${stage}/libmpv-2.dll"
    cp "${OUT_DIR}/gates/${WIN_ARCH}.txt" "${stage}/BUILDINFO"
}

build_dep() {
    local dep="$1" logfile start rc
    logfile="${OUT_DIR}/logs/${WIN_ARCH}/${dep}.log"
    mkdir -p "$(dirname "${logfile}")"
    log "build    ${dep} (${WIN_ARCH}); log: out/logs/${WIN_ARCH}/${dep}.log"
    start="$(date +%s)"
    set +e
    ( set -e; "build_${dep//-/_}" ) > "${logfile}" 2>&1
    rc=$?
    set -e
    BUILD_SECONDS=$(( $(date +%s) - start ))
    if [ "${rc}" -ne 0 ]; then
        echo "---- last 60 lines of ${logfile} ----" >&2
        tail -n 60 "${logfile}" >&2
        die "build of ${dep} failed after ${BUILD_SECONDS}s (exit ${rc})"
    fi
    log "done     ${dep} in ${BUILD_SECONDS}s"
}

fetch_all() {
    local dep
    for dep in llvm-mingw ${WIN_DEPS} ${WIN_EXTRA_SOURCES}; do
        fetch_dep "${dep}"
    done
    log "all Windows sources present and verified"
}

check_tools() {
    local t
    for t in curl sha256sum git tar patch cmake ninja meson pkg-config make; do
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
    x86_64)
        shift
        wanted="${*:-${WIN_DEPS}}"
        for dep in ${wanted}; do
            case " ${WIN_DEPS} " in
                *" ${dep} "*) ;;
                *) die "unknown Windows dependency: ${dep} (known: ${WIN_DEPS})" ;;
            esac
        done
        fetch_all
        fetch_toolchain
        mkdir -p "${OUT_DIR}/gates"
        [ "${wanted}" != "${WIN_DEPS}" ] || rm -f "${OUT_DIR}/gates/${WIN_ARCH}.txt"
        times=""
        for dep in ${wanted}; do
            build_dep "${dep}"
            times="${times}$(printf '%-16s %5ss\n' "${dep}" "${BUILD_SECONDS}")"
        done
        echo "build times (${WIN_ARCH}):"
        printf '%s' "${times}"
        ;;
    -h|--help)
        usage
        ;;
    *)
        usage
        ;;
esac
