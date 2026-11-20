#!/bin/bash
# Shared helpers, sourced by the other scripts in this directory. Do not run it.
#
# The overall design (one helper file, one versions file, patches applied from
# patches/<dep>/ in sorted order, a sanitised build environment) follows
# iina/deps-buildscripts at tag iina-1.5.0-release. The helpers here are
# written for this repository and differ from IINA's. Credit to the IINA
# authors for the approach.
#
# Needs bash 3.2 (the macOS system bash): no associative arrays, no mapfile.

# Guard against double sourcing.
[ -n "${_LIBMPV_MACOS_COMMON:-}" ] && return 0
_LIBMPV_MACOS_COMMON=1

_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Byte-wise glob sorting, so "sorted order" is the same on every machine.
export LC_ALL=C

# ---------------------------------------------------------------------------
# Layout
# ---------------------------------------------------------------------------

ROOT_DIR="$(cd "${_COMMON_DIR}/.." && pwd)"        # videoplayer-ci/
REPO_DIR="$(cd "${ROOT_DIR}/.." && pwd)"           # the mpv fork this folder lives in
SOURCES_DIR="${ROOT_DIR}/sources"   # pristine downloads and the libplacebo clone
OUT_DIR="${ROOT_DIR}/out"           # everything produced; safe to delete
EXTRACT_DIR="${OUT_DIR}/src"        # patched, extracted trees
PATCHES_DIR="${ROOT_DIR}/patches"
export ROOT_DIR REPO_DIR SOURCES_DIR OUT_DIR EXTRACT_DIR PATCHES_DIR

# Dependencies in build order. Each one needs a build_<name> function in
# build.sh (a dash in the name becomes an underscore) and a block in
# versions.env. libplacebo is the only one cloned from git.
DEPS="freetype fribidi harfbuzz libass luajit uchardet libjpeg-turbo dav1d libplacebo ffmpeg mpv"
GIT_DEPS="libplacebo"
export DEPS GIT_DEPS

# shellcheck source=../versions.env
source "${ROOT_DIR}/versions.env"

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

log() {
    echo "[$(date '+%H:%M:%S')] $*"
}

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# ---------------------------------------------------------------------------
# Deployment target and SDK. Change the target here and nowhere else.
# ---------------------------------------------------------------------------

export MACOSX_DEPLOYMENT_TARGET="11.0"

# A stale SDKROOT from the caller must not pick the SDK for us.
unset SDKROOT
MACOS_SDK="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null)" ||
    die "xcrun cannot find a macOS SDK. Install Xcode or the Command Line Tools."
[ -d "${MACOS_SDK}" ] || die "macOS SDK directory does not exist: ${MACOS_SDK}"
export MACOS_SDK
export SDKROOT="${MACOS_SDK}"

# ---------------------------------------------------------------------------
# Environment sanitising. Anything below could point a build at a library or a
# header outside this tree (a Homebrew prefix, a Vulkan SDK, a pyenv shim).
# Per-architecture search paths are set later, per dependency.
# ---------------------------------------------------------------------------

sanitise_environment() {
    local v
    for v in PKG_CONFIG_PATH PKG_CONFIG_LIBDIR PKG_CONFIG_SYSROOT_DIR \
             CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH OBJC_INCLUDE_PATH \
             LIBRARY_PATH FRAMEWORK_PATH \
             CMAKE_PREFIX_PATH CMAKE_FIND_ROOT_PATH CMAKE_INCLUDE_PATH CMAKE_LIBRARY_PATH \
             CFLAGS CXXFLAGS OBJCFLAGS CPPFLAGS LDFLAGS \
             CC CXX OBJC LD AR \
             VULKAN_SDK VK_ICD_FILENAMES VK_LAYER_PATH VK_ADD_LAYER_PATH; do
        unset "$v"
    done
    # Every DYLD_* variable, whatever its name.
    for v in $(env | sed -n 's/^\(DYLD_[A-Za-z0-9_]*\)=.*/\1/p'); do
        unset "$v"
    done

    # The Xcode toolchain compilers, so a Homebrew llvm earlier on PATH cannot
    # take over.
    CC="$(xcrun --sdk macosx -f clang)" || die "xcrun cannot find clang"
    CXX="$(xcrun --sdk macosx -f clang++)" || die "xcrun cannot find clang++"
    export CC CXX
}
sanitise_environment

# ---------------------------------------------------------------------------
# Dependency table helpers
# ---------------------------------------------------------------------------

# dep_var <dep> <SUFFIX>  ->  value of <DEP>_<SUFFIX> (dash becomes underscore)
dep_var() {
    if [ "$1" = mpv ] && [ "$2" = VERSION ]; then mpv_version; return; fi
    local name
    name="$(echo "$1" | tr '[:lower:]-' '[:upper:]_')_$2"
    # Indirect expansion; an unset variable is an error, not an empty string.
    [ -n "${!name:-}" ] || die "versions.env does not define ${name}"
    echo "${!name}"
}

is_git_dep() {
    case " ${GIT_DEPS} " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# ---------------------------------------------------------------------------
# Download and verify
# ---------------------------------------------------------------------------

sha256_of() {
    shasum -a 256 "$1" | awk '{print $1}'
}

# download_and_verify <url> <sha256> <filename>
# Leaves SOURCES_DIR/<filename> in place with the expected SHA-256, or dies.
#   - A cached file with the right hash is kept and nothing is downloaded.
#   - A cached file with the wrong hash is deleted and fetched again.
#   - A download with the wrong hash is deleted and the script dies. Nothing
#     unverified is ever left under its final name: the download goes to a
#     temporary name first.
download_and_verify() {
    local url="$1" expected="$2" filename="$3"
    local dest="${SOURCES_DIR}/${filename}"
    local part="${dest}.part"
    local actual

    mkdir -p "${SOURCES_DIR}"

    if [ -f "${dest}" ]; then
        actual="$(sha256_of "${dest}")"
        if [ "${actual}" = "${expected}" ]; then
            log "cached    ${filename}"
            return 0
        fi
        log "MISMATCH  ${filename}: cached file has SHA-256 ${actual}, expected ${expected}; fetching again"
        rm -f "${dest}"
    fi

    log "download  ${filename}"
    rm -f "${part}"
    if ! curl -fsSL --retry 3 --retry-delay 5 --retry-connrefused -o "${part}" "${url}"; then
        rm -f "${part}"
        die "download failed: ${url}"
    fi

    actual="$(sha256_of "${part}")"
    if [ "${actual}" != "${expected}" ]; then
        rm -f "${part}"
        echo "ERROR: SHA-256 mismatch for ${filename}" >&2
        echo "  url:      ${url}" >&2
        echo "  expected: ${expected}" >&2
        echo "  got:      ${actual}" >&2
        exit 1
    fi
    mv "${part}" "${dest}"
    log "verified  ${filename}"
}

# git_checkout_valid <dir> <commit>
# True when <dir> is a clean clone at <commit> with every submodule checked out.
git_checkout_valid() {
    local dir="$1" commit="$2"
    [ -e "${dir}/.git" ] || return 1
    [ "$(git -C "${dir}" rev-parse HEAD 2>/dev/null)" = "${commit}" ] || return 1
    # Submodule status: "-" not initialised, "+" other commit, "U" conflict.
    if git -C "${dir}" submodule status --recursive 2>/dev/null | grep -q '^[-+U]'; then
        return 1
    fi
    # Local edits, including inside submodules.
    [ -z "$(git -C "${dir}" status --porcelain 2>/dev/null)" ] || return 1
    return 0
}

# git_fetch_and_verify <dep>
# Clones <DEP>_REPO at <DEP>_TAG with submodules into SOURCES_DIR/<dep>, then
# insists that HEAD is exactly <DEP>_COMMIT. A tag can move; the commit is the pin.
git_fetch_and_verify() {
    local dep="$1" repo tag commit
    repo="$(dep_var "${dep}" REPO)"
    tag="$(dep_var "${dep}" TAG)"
    commit="$(dep_var "${dep}" COMMIT)"
    local dest="${SOURCES_DIR}/${dep}"
    local tmp="${SOURCES_DIR}/${dep}.part"
    local attempt head

    mkdir -p "${SOURCES_DIR}"

    if [ -e "${dest}" ]; then
        if git_checkout_valid "${dest}" "${commit}"; then
            log "cached    ${dep} (git ${commit})"
            return 0
        fi
        log "MISMATCH  ${dep}: existing clone is not clean at ${commit}; cloning again"
        rm -rf "${dest}"
    fi

    log "clone     ${dep} ${tag} (with submodules)"
    for attempt in 1 2 3; do
        rm -rf "${tmp}"
        if git -c advice.detachedHead=false clone --quiet --branch "${tag}" --depth 1 \
               --recurse-submodules --shallow-submodules "${repo}" "${tmp}"; then
            break
        fi
        rm -rf "${tmp}"
        [ "${attempt}" -lt 3 ] || die "git clone failed: ${repo} ${tag}"
        log "clone failed (attempt ${attempt}); retrying"
        sleep 5
    done

    head="$(git -C "${tmp}" rev-parse HEAD)"
    if [ "${head}" != "${commit}" ]; then
        rm -rf "${tmp}"
        echo "ERROR: ${dep} ${tag} is not the pinned commit" >&2
        echo "  expected: ${commit}" >&2
        echo "  got:      ${head}" >&2
        exit 1
    fi
    git_checkout_valid "${tmp}" "${commit}" ||
        { rm -rf "${tmp}"; die "${dep}: clone is dirty or a submodule is missing"; }
    mv "${tmp}" "${dest}"
    log "verified  ${dep} (git ${commit})"
}

# source_override <dep>
# mpv is not downloaded: it is the repository this folder lives in. This prints
# the folder to build mpv from, which is REPO_DIR, or MPV_SRC=<dir> for another
# mpv checkout. It prints nothing for any other dependency. The folder is copied,
# never modified. patches/ is not applied to it: changes to mpv are commits.
source_override() {
    local dep="$1" dir
    [ "${dep}" = mpv ] || return 0
    dir="$(cd "${MPV_SRC:-${REPO_DIR}}" 2>/dev/null && pwd)" || die "MPV_SRC is not a folder: ${MPV_SRC}"
    [ -f "${dir}/meson.build" ] && [ -f "${dir}/include/mpv/client.h" ] || die "not an mpv checkout (no meson.build or include/mpv/client.h): ${dir}"
    echo "${dir}"
}

# mpv_version   The version in the mpv tree, from its MPV_VERSION file.
mpv_version() {
    local dir
    dir="$(source_override mpv)"
    [ -f "${dir}/MPV_VERSION" ] || die "no MPV_VERSION file in ${dir}"
    tr -d '[:space:]' < "${dir}/MPV_VERSION"
}

# copy_mpv_tree <dest>
# Copies the mpv source to <dest>, without what is not mpv: git data, build
# folders, this folder (videoplayer-ci/) and the repository's own CI (.github/).
copy_mpv_tree() {
    local dest="$1" src
    src="$(source_override mpv)"
    mkdir -p "${dest}"
    ( cd "${src}" && COPYFILE_DISABLE=1 tar --no-mac-metadata -cf - \
          --exclude=.git --exclude=.DS_Store \
          --exclude='./build' --exclude='./build-*' \
          --exclude='./videoplayer-ci' --exclude='./.github' . ) |
        tar -xf - -C "${dest}"
}

# fetch_dep <dep>   Fetch and verify one dependency, whatever its kind.
fetch_dep() {
    local dep="$1" over
    over="$(source_override "${dep}")"
    if [ -n "${over}" ]; then
        log "source    ${dep} $(mpv_version): the repository checkout, nothing to fetch"
        return 0
    fi
    if is_git_dep "${dep}"; then
        git_fetch_and_verify "${dep}"
    else
        download_and_verify "$(dep_var "${dep}" URL)" "$(dep_var "${dep}" SHA256)" "$(dep_var "${dep}" FILE)"
    fi
}

# ---------------------------------------------------------------------------
# Source extraction and patching
# ---------------------------------------------------------------------------

# extract_source <dep>
# Unpacks the verified source of <dep> into EXTRACT_DIR/<dep>, replacing any
# earlier copy, and prints that directory. SOURCES_DIR is never modified.
extract_source() {
    local dep="$1"
    local dest="${EXTRACT_DIR}/${dep}"
    local tmp="${EXTRACT_DIR}/.${dep}.extract"

    rm -rf "${dest}" "${tmp}"
    mkdir -p "${tmp}"

    local over
    over="$(source_override "${dep}")"
    if [ -n "${over}" ]; then
        copy_mpv_tree "${tmp}/${dep}"
    elif is_git_dep "${dep}"; then
        [ -d "${SOURCES_DIR}/${dep}" ] || die "${dep} is not fetched; run scripts/build.sh --fetch-only"
        cp -R "${SOURCES_DIR}/${dep}/." "${tmp}/${dep}"
    else
        local tarball="${SOURCES_DIR}/$(dep_var "${dep}" FILE)"
        [ -f "${tarball}" ] || die "${tarball} is missing; run scripts/build.sh --fetch-only"
        tar -xf "${tarball}" -C "${tmp}" || { rm -rf "${tmp}"; die "cannot extract ${tarball}"; }
    fi

    # The archive must hold exactly one top-level directory, whatever its name.
    local entries=("${tmp}"/*)
    if [ "${#entries[@]}" -ne 1 ] || [ ! -d "${entries[0]}" ]; then
        rm -rf "${tmp}"
        die "${dep}: expected exactly one top-level directory in the source"
    fi
    mv "${entries[0]}" "${dest}"
    rm -rf "${tmp}"
    echo "${dest}"
}

# apply_patches <dep> <source-dir>
# Applies patches/<dep>/*.patch in sorted order with -p1. No patches is fine.
apply_patches() {
    local dep="$1" src_dir="$2"
    local dir="${PATCHES_DIR}/${dep}"
    local p

    if [ -n "$(source_override "${dep}")" ]; then
        log "patch     ${dep}: none applied; changes to mpv are commits in the checkout"
        return 0
    fi

    [ -d "${dir}" ] || return 0
    for p in "${dir}"/*.patch; do
        [ -e "${p}" ] || return 0   # the glob matched nothing
        log "patch     ${dep}: $(basename "${p}")"
        patch --forward --batch -d "${src_dir}" -p1 < "${p}" ||
            die "patch failed: ${p}"
    done
}

# ---------------------------------------------------------------------------
# Tools. The build runs with a PATH that holds only the Apple tools and the
# few build tools we need, so nothing else on the machine (pyenv shims, a Vulkan
# SDK, Homebrew's own pkg-config files and llvm) can be picked up by accident.
# ---------------------------------------------------------------------------

BUILD_TOOLS="meson ninja nasm cmake pkg-config"

# restrict_path
# Writes a small wrapper script for each of BUILD_TOOLS into out/tools/bin,
# then sets PATH to that folder plus the system folders.
restrict_path() {
    local bin="${OUT_DIR}/tools/bin" t real
    rm -rf "${bin}"
    mkdir -p "${bin}"
    for t in ${BUILD_TOOLS}; do
        real="$(command -v "$t")" || die "build tool not found: ${t} (install it, for example with: brew install meson nasm)"
        printf '#!/bin/sh\nexec "%s" "$@"\n' "${real}" > "${bin}/${t}"
        chmod +x "${bin}/${t}"
    done
    export PATH="${bin}:/usr/bin:/bin:/usr/sbin:/sbin"
}

JOBS="$(sysctl -n hw.ncpu)"
export JOBS

# ---------------------------------------------------------------------------
# Per-architecture environment
# ---------------------------------------------------------------------------

get_prefix()    { echo "${OUT_DIR}/install/$1"; }
get_build_dir() { echo "${OUT_DIR}/build/$1/$2"; }    # <dep> <arch>

is_native() { [ "$1" = "$(uname -m)" ]; }

host_triple() {
    case "$1" in
        arm64)  echo "aarch64-apple-darwin" ;;
        x86_64) echo "x86_64-apple-darwin" ;;
        *) die "unknown architecture: $1" ;;
    esac
}

# Flags every C, C++ and Objective-C compile and link gets.
arch_flags() {
    echo "-arch $1 -mmacosx-version-min=${MACOSX_DEPLOYMENT_TARGET} -isysroot ${MACOS_SDK}"
}

# use_arch_env <arch>
# Sets the compiler flags and the pkg-config search path for the target. The
# search path is a LIBDIR, so pkg-config looks nowhere else. Call it in the
# subshell of one dependency build, never in the main shell.
use_arch_env() {
    local arch="$1" prefix flags
    prefix="$(get_prefix "${arch}")"
    flags="$(arch_flags "${arch}")"
    mkdir -p "${prefix}/lib/pkgconfig"
    export CFLAGS="${flags} -O2"
    export CXXFLAGS="${flags} -O2"
    export OBJCFLAGS="${flags} -O2"
    export LDFLAGS="${flags}"
    export PKG_CONFIG_LIBDIR="${prefix}/lib/pkgconfig"
    unset PKG_CONFIG_PATH
}

# write_meson_file <arch> <name> [extra C flag]...
# Generates out/meson/<name>-<arch>.ini and prints its path. The same file
# works for a native build (--native-file) and a cross build (--cross-file).
write_meson_file() {
    local arch="$1" name="$2"
    shift 2
    local file="${OUT_DIR}/meson/${name}-${arch}.ini"
    local prefix flags a args="" largs="" extra=""
    prefix="$(get_prefix "${arch}")"
    for a in $(arch_flags "${arch}"); do
        args="${args}'${a}', "
    done
    largs="${args}"
    for a in "$@"; do
        extra="${extra}'${a}', "
    done
    for a in ${MESON_EXTRA_LDFLAGS:-}; do
        largs="${largs}'${a}', "
    done
    mkdir -p "${OUT_DIR}/meson"
    {
        echo "# Generated by scripts/common.sh. Do not edit."
        echo "[binaries]"
        echo "c = '${CC}'"
        echo "cpp = '${CXX}'"
        echo "objc = '${CC}'"
        echo "objcpp = '${CXX}'"
        echo "ar = '$(xcrun --sdk macosx -f ar)'"
        echo "strip = '$(xcrun --sdk macosx -f strip)'"
        echo "pkg-config = 'pkg-config'"
        echo "# No cmake: stops meson from searching other prefixes through cmake."
        echo "cmake = 'false'"
        echo
        echo "[built-in options]"
        echo "c_args = [${args}${extra}]"
        echo "c_link_args = [${largs}]"
        echo "cpp_args = [${args}${extra}]"
        echo "cpp_link_args = [${largs}]"
        echo "objc_args = [${args}${extra}]"
        echo "objc_link_args = [${largs}]"
        echo "objcpp_args = [${args}${extra}]"
        echo "objcpp_link_args = [${largs}]"
        echo
        echo "[properties]"
        echo "pkg_config_libdir = ['${prefix}/lib/pkgconfig']"
        echo "needs_exe_wrapper = false"
        echo
        echo "[host_machine]"
        echo "system = 'darwin'"
        echo "subsystem = 'macos'"
        echo "cpu_family = '$([ "${arch}" = arm64 ] && echo aarch64 || echo x86_64)'"
        echo "cpu = '${arch}'"
        echo "endian = 'little'"
    } > "${file}"
    echo "${file}"
}

# meson_setup <dep> <arch> [meson options...]
# Configures an out-of-tree meson build of the extracted <dep> source. Extra C
# flags for the machine file go in MESON_EXTRA_CFLAGS, extra link flags in
# MESON_EXTRA_LDFLAGS (both space separated).
# The compiler flag variables are unset around the call: meson reads them too,
# and the machine file already holds the same flags.
meson_setup() {
    local dep="$1" arch="$2"
    shift 2
    local src="${EXTRACT_DIR}/${dep}"
    local build prefix file kind
    build="$(get_build_dir "${dep}" "${arch}")"
    prefix="$(get_prefix "${arch}")"
    # shellcheck disable=SC2086
    file="$(write_meson_file "${arch}" "${dep}" ${MESON_EXTRA_CFLAGS:-})"
    if is_native "${arch}"; then kind="--native-file"; else kind="--cross-file"; fi
    rm -rf "${build}"
    env -u CFLAGS -u CXXFLAGS -u OBJCFLAGS -u LDFLAGS \
        meson setup "${build}" "${src}" "${kind}=${file}" \
            --prefix="${prefix}" --libdir=lib \
            --default-library=shared --buildtype=release \
            --wrap-mode=nodownload "$@"
}

# meson_build <dep> <arch>   Compiles and installs a configured meson build.
meson_build() {
    local build
    build="$(get_build_dir "$1" "$2")"
    ninja -C "${build}" -j"${JOBS}"
    ninja -C "${build}" install
}

# cmake_configure <dep> <arch> [cmake options...]
# Configures an out-of-tree cmake build of the extracted <dep> source. cmake
# can only find things under the install prefix and the SDK.
cmake_configure() {
    local dep="$1" arch="$2"
    shift 2
    local src="${EXTRACT_DIR}/${dep}" build prefix
    build="$(get_build_dir "${dep}" "${arch}")"
    prefix="$(get_prefix "${arch}")"
    rm -rf "${build}"
    cmake -S "${src}" -B "${build}" \
        -DCMAKE_INSTALL_PREFIX="${prefix}" \
        -DCMAKE_PREFIX_PATH="${prefix}" \
        -DCMAKE_OSX_ARCHITECTURES="${arch}" \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET}" \
        -DCMAKE_OSX_SYSROOT="${MACOS_SDK}" \
        -DCMAKE_C_COMPILER="${CC}" -DCMAKE_CXX_COMPILER="${CXX}" \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=ON \
        -DCMAKE_FIND_ROOT_PATH="${prefix};${MACOS_SDK}" \
        -DCMAKE_FIND_ROOT_PATH_MODE_LIBRARY=ONLY \
        -DCMAKE_FIND_ROOT_PATH_MODE_INCLUDE=ONLY \
        -DCMAKE_FIND_ROOT_PATH_MODE_PACKAGE=ONLY \
        -DCMAKE_FIND_FRAMEWORK=LAST \
        -DCMAKE_IGNORE_PREFIX_PATH="/opt/homebrew;/usr/local" \
        "$@"
}

# cmake_build <dep> <arch>   Compiles and installs a configured cmake build.
cmake_build() {
    local build
    build="$(get_build_dir "$1" "$2")"
    cmake --build "${build}" -j"${JOBS}"
    cmake --install "${build}"
}

# ---------------------------------------------------------------------------
# Gates
# ---------------------------------------------------------------------------

# gate_define <arch> <name> <value> <file>...
# Passes when one of the files holds exactly "#define <name> <value>". Every
# result is appended to out/gates/<arch>.txt, which package.sh copies into
# BUILDINFO. A failed gate stops the build.
gate_define() {
    local arch="$1" name="$2" want="$3"
    shift 3
    local f
    mkdir -p "${OUT_DIR}/gates"
    for f in "$@"; do
        if grep -qE "^#define ${name} ${want}\$" "${f}" 2>/dev/null; then
            echo "gate ok    ${name} ${want}  ($(basename "${f}"))" | tee -a "${OUT_DIR}/gates/${arch}.txt"
            return 0
        fi
    done
    echo "gate FAIL  ${name} is not ${want} in: $(for f in "$@"; do basename "$f"; done | tr '\n' ' ')" | tee -a "${OUT_DIR}/gates/${arch}.txt" >&2
    return 1
}

# record_info <arch> <line>
# Appends a line to out/gates/<arch>.txt, which relocate.sh and package.sh copy
# into BUILDINFO. Local paths are replaced so the text is the same everywhere.
record_info() {
    local arch="$1"
    shift
    mkdir -p "${OUT_DIR}/gates"
    echo "$*" | sed -e "s|${MACOS_SDK}|<sdk>|g" -e "s|${CC}|clang|g" -e "s|${CXX}|clang++|g" \
                   -e "s|${ROOT_DIR}|<root>|g" >> "${OUT_DIR}/gates/${arch}.txt"
}

# ensure_mpv_headers   Makes sure EXTRACT_DIR/mpv/include/mpv exists.
ensure_mpv_headers() {
    if [ ! -f "${EXTRACT_DIR}/mpv/include/mpv/client.h" ]; then
        fetch_dep mpv >/dev/null
        extract_source mpv >/dev/null
    fi
}
