#!/bin/bash
# Shared helpers for the Windows x86_64 libmpv cross-build (Linux host +
# llvm-mingw UCRT). Do not run directly.

[ -n "${_LIBMPV_WIN_COMMON:-}" ] && return 0
_LIBMPV_WIN_COMMON=1

_WIN_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export LC_ALL=C

ROOT_DIR="$(cd "${_WIN_COMMON_DIR}/.." && pwd)"
REPO_DIR="$(cd "${ROOT_DIR}/.." && pwd)"
SOURCES_DIR="${ROOT_DIR}/sources"
OUT_DIR="${ROOT_DIR}/out"
EXTRACT_DIR="${OUT_DIR}/win-src"
PATCHES_DIR="${ROOT_DIR}/patches"
TOOLCHAIN_DIR="${OUT_DIR}/toolchain/llvm-mingw"
WIN_TARGET="x86_64-w64-mingw32"
WIN_ARCH="win64"
export ROOT_DIR REPO_DIR SOURCES_DIR OUT_DIR EXTRACT_DIR PATCHES_DIR TOOLCHAIN_DIR WIN_TARGET WIN_ARCH

WIN_DEPS="zlib libiconv freetype fribidi harfbuzz libass luajit uchardet libjpeg-turbo dav1d lcms2 spirv-cross shaderc libplacebo ffmpeg mpv"
WIN_EXTRA_SOURCES="glslang spirv-tools spirv-headers"
GIT_DEPS="libplacebo"
export WIN_DEPS WIN_EXTRA_SOURCES GIT_DEPS

# shellcheck source=../versions.env
source "${ROOT_DIR}/versions.env"

JOBS="${JOBS:-$(nproc 2>/dev/null || echo 4)}"
export JOBS

log() {
    echo "[$(date '+%H:%M:%S')] $*"
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

dep_var() {
    local upper
    upper="$(echo "$1" | tr 'a-z-' 'A-Z_')"
    local var="${upper}_${2}"
    echo "${!var:-}"
}

is_git_dep() {
    case " ${GIT_DEPS} " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

source_override() {
    if [ "$1" = mpv ]; then
        echo "${MPV_SRC:-${REPO_DIR}}"
    fi
}

mpv_version() {
    tr -d '[:space:]' < "${REPO_DIR}/MPV_VERSION"
}

get_prefix() {
    echo "${OUT_DIR}/install/${WIN_ARCH}"
}

get_build_dir() {
    echo "${OUT_DIR}/build/${1}/${WIN_ARCH}"
}

sha256_file() {
    sha256sum "$1" | awk '{print $1}'
}

fetch_dep() {
    local dep="$1"
    mkdir -p "${SOURCES_DIR}"
    if [ -n "$(source_override "${dep}")" ]; then
        return 0
    fi
    if is_git_dep "${dep}"; then
        local repo tag commit dst
        repo="$(dep_var "${dep}" REPO)"
        tag="$(dep_var "${dep}" TAG)"
        commit="$(dep_var "${dep}" COMMIT)"
        dst="${SOURCES_DIR}/${dep}"
        if [ -d "${dst}/.git" ] && [ "$(git -C "${dst}" rev-parse HEAD 2>/dev/null)" = "${commit}" ]; then
            return 0
        fi
        rm -rf "${dst}"
        log "clone    ${dep} (${tag})"
        git clone --depth 1 --branch "${tag}" --recurse-submodules --shallow-submodules "${repo}" "${dst}"
        local got
        got="$(git -C "${dst}" rev-parse HEAD)"
        [ "${got}" = "${commit}" ] || die "${dep}: expected commit ${commit}, got ${got}"
        return 0
    fi

    local url sha file dst
    url="$(dep_var "${dep}" URL)"
    sha="$(dep_var "${dep}" SHA256)"
    file="$(dep_var "${dep}" FILE)"
    [ -n "${url}" ] && [ -n "${sha}" ] && [ -n "${file}" ] || die "missing pin metadata for ${dep}"
    dst="${SOURCES_DIR}/${file}"
    if [ -f "${dst}" ] && [ "$(sha256_file "${dst}")" = "${sha}" ]; then
        return 0
    fi
    rm -f "${dst}" "${dst}.part"
    log "fetch    ${dep} (${file})"
    curl -fSL --retry 3 --retry-delay 2 -o "${dst}.part" "${url}"
    local got
    got="$(sha256_file "${dst}.part")"
    [ "${got}" = "${sha}" ] || { rm -f "${dst}.part"; die "${dep}: SHA-256 mismatch (got ${got}, expected ${sha})"; }
    mv "${dst}.part" "${dst}"
}

fetch_toolchain() {
    if [ -n "${LLVM_MINGW_DIR:-}" ]; then
        TOOLCHAIN_DIR="${LLVM_MINGW_DIR}"
        export TOOLCHAIN_DIR
        [ -x "${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-clang" ] || die "LLVM_MINGW_DIR does not contain ${WIN_TARGET}-clang"
        return 0
    fi
    fetch_dep llvm-mingw
    if [ -x "${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-clang" ]; then
        return 0
    fi
    log "unpack   llvm-mingw (${LLVM_MINGW_VERSION})"
    rm -rf "${TOOLCHAIN_DIR}"
    mkdir -p "${TOOLCHAIN_DIR}"
    tar -xf "${SOURCES_DIR}/${LLVM_MINGW_FILE}" -C "${TOOLCHAIN_DIR}" --strip-components=1
    [ -x "${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-clang" ] || die "failed to unpack llvm-mingw"
}

copy_mpv_tree() {
    local dst="$1" src
    src="$(source_override mpv)"
    rm -rf "${dst}"
    mkdir -p "${dst}"
    ( cd "${src}" && tar \
        --exclude='./.git' \
        --exclude='./.github' \
        --exclude='./videoplayer-ci' \
        --exclude='./build' \
        --exclude='./build-*' \
        -cf - . ) | tar -xf - -C "${dst}"
}

extract_source() {
    local dep="$1"
    local dst="${EXTRACT_DIR}/${dep}"
    rm -rf "${dst}"
    mkdir -p "${dst}"
    if [ -n "$(source_override "${dep}")" ]; then
        copy_mpv_tree "${dst}"
    elif is_git_dep "${dep}"; then
        cp -R "${SOURCES_DIR}/${dep}/." "${dst}/"
    else
        local file
        file="$(dep_var "${dep}" FILE)"
        tar -xf "${SOURCES_DIR}/${file}" -C "${dst}" --strip-components=1
    fi
    echo "${dst}"
}

apply_patches() {
    local dep="$1" src="$2" pdir
    pdir="${PATCHES_DIR}/${dep}"
    [ -d "${pdir}" ] || return 0
    for p in "${pdir}"/*.patch; do
        [ -f "$p" ] || continue
        log "patch    ${dep}: $(basename "$p")"
        patch -d "${src}" -p1 < "$p"
    done
}

use_win_env() {
    local prefix
    prefix="$(get_prefix)"
    mkdir -p "${prefix}/include" "${prefix}/lib/pkgconfig"

    export PATH="${TOOLCHAIN_DIR}/bin:${HOME}/.local/bin:/usr/local/bin:/usr/bin:/bin"
    export CC="${WIN_TARGET}-clang"
    export CXX="${WIN_TARGET}-clang++"
    export AR="${WIN_TARGET}-ar"
    export RANLIB="${WIN_TARGET}-ranlib"
    export NM="${WIN_TARGET}-nm"
    export STRIP="${WIN_TARGET}-strip"
    export WINDRES="${WIN_TARGET}-windres"
    export DLLTOOL="${WIN_TARGET}-dlltool"
    export PKG_CONFIG_PATH=""
    export PKG_CONFIG_LIBDIR="${prefix}/lib/pkgconfig"
    export PKG_CONFIG_SYSROOT_DIR=""
    export CFLAGS="-O2 -D_WIN32_WINNT=0x0A00 -I${prefix}/include"
    export CXXFLAGS="-O2 -D_WIN32_WINNT=0x0A00 -I${prefix}/include"
    export LDFLAGS="-L${prefix}/lib"
    unset CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH CMAKE_PREFIX_PATH
}

write_meson_cross() {
    local dep="$1" prefix file extra_c extra_l
    prefix="$(get_prefix)"
    file="${OUT_DIR}/cross/${dep}.meson"
    mkdir -p "$(dirname "${file}")"
    extra_c="${MESON_EXTRA_CFLAGS:-}"
    extra_l="${MESON_EXTRA_LDFLAGS:-}"

    local c_args="'-O2', '-D_WIN32_WINNT=0x0A00', '-I${prefix}/include'"
    local l_args="'-L${prefix}/lib'"
    local tok
    for tok in ${extra_c}; do
        c_args="${c_args}, '${tok}'"
    done
    for tok in ${extra_l}; do
        l_args="${l_args}, '${tok}'"
    done

    {
        echo "[binaries]"
        echo "c = '${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-clang'"
        echo "cpp = '${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-clang++'"
        echo "ar = '${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-ar'"
        echo "strip = '${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-strip'"
        echo "windres = '${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-windres'"
        echo "pkgconfig = 'pkg-config'"
        echo
        echo "[built-in options]"
        echo "c_args = [${c_args}]"
        echo "cpp_args = [${c_args}]"
        echo "c_link_args = [${l_args}]"
        echo "cpp_link_args = [${l_args}]"
        echo
        echo "[properties]"
        echo "pkg_config_libdir = ['${prefix}/lib/pkgconfig']"
        echo "needs_exe_wrapper = true"
        echo
        echo "[host_machine]"
        echo "system = 'windows'"
        echo "cpu_family = 'x86_64'"
        echo "cpu = 'x86_64'"
        echo "endian = 'little'"
    } > "${file}"
    echo "${file}"
}

write_cmake_toolchain() {
    local prefix file
    prefix="$(get_prefix)"
    file="${OUT_DIR}/cross/win64.cmake"
    mkdir -p "$(dirname "${file}")"
    {
        echo "set(CMAKE_SYSTEM_NAME Windows)"
        echo "set(CMAKE_SYSTEM_PROCESSOR x86_64)"
        echo "set(CMAKE_C_COMPILER \"${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-clang\")"
        echo "set(CMAKE_CXX_COMPILER \"${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-clang++\")"
        echo "set(CMAKE_RC_COMPILER \"${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-windres\")"
        echo "set(CMAKE_AR \"${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-ar\")"
        echo "set(CMAKE_RANLIB \"${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-ranlib\")"
        echo "set(CMAKE_FIND_ROOT_PATH \"${prefix};${TOOLCHAIN_DIR}/${WIN_TARGET}\")"
        echo "set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)"
        echo "set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)"
        echo "set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)"
        echo "set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)"
    } > "${file}"
    echo "${file}"
}

meson_setup() {
    local dep="$1"
    shift
    local src="${EXTRACT_DIR}/${dep}"
    local build prefix cross
    build="$(get_build_dir "${dep}")"
    prefix="$(get_prefix)"
    cross="$(write_meson_cross "${dep}")"
    rm -rf "${build}"
    env -u CFLAGS -u CXXFLAGS -u LDFLAGS \
        meson setup "${build}" "${src}" --cross-file="${cross}" \
        --prefix="${prefix}" --libdir=lib \
        --buildtype=release \
        --wrap-mode=nodownload "$@"
}

meson_build() {
    local build
    build="$(get_build_dir "$1")"
    ninja -C "${build}" -j"${JOBS}"
    ninja -C "${build}" install
}

cmake_configure() {
    local dep="$1"
    shift
    local src="${EXTRACT_DIR}/${dep}"
    local build prefix tc
    build="$(get_build_dir "${dep}")"
    prefix="$(get_prefix)"
    tc="$(write_cmake_toolchain)"
    rm -rf "${build}"
    cmake -S "${src}" -B "${build}" -G Ninja \
        -DCMAKE_TOOLCHAIN_FILE="${tc}" \
        -DCMAKE_INSTALL_PREFIX="${prefix}" \
        -DCMAKE_INSTALL_LIBDIR=lib \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_C_FLAGS="-O2 -D_WIN32_WINNT=0x0A00" \
        -DCMAKE_CXX_FLAGS="-O2 -D_WIN32_WINNT=0x0A00" \
        "$@"
}

cmake_build() {
    local build
    build="$(get_build_dir "$1")"
    cmake --build "${build}" -j"${JOBS}"
    cmake --install "${build}"
}

gate_define() {
    local name="$1" want="$2"
    shift 2
    local f
    mkdir -p "${OUT_DIR}/gates"
    for f in "$@"; do
        if grep -qE "^#define ${name} ${want}\$" "${f}" 2>/dev/null; then
            echo "gate ok    ${name} ${want}  ($(basename "${f}"))" | tee -a "${OUT_DIR}/gates/${WIN_ARCH}.txt"
            return 0
        fi
    done
    echo "gate FAIL  ${name} is not ${want} in: $(for f in "$@"; do basename "$f"; done | tr '\n' ' ')" | tee -a "${OUT_DIR}/gates/${WIN_ARCH}.txt" >&2
    return 1
}

record_info() {
    mkdir -p "${OUT_DIR}/gates"
    echo "$*" | sed -e "s|${TOOLCHAIN_DIR}|<toolchain>|g" -e "s|${ROOT_DIR}|<root>|g" \
        >> "${OUT_DIR}/gates/${WIN_ARCH}.txt"
}

ensure_mpv_headers() {
    if [ ! -f "${EXTRACT_DIR}/mpv/include/mpv/client.h" ]; then
        extract_source mpv >/dev/null
    fi
}
