#!/bin/bash
# Make the macOS arm64 release files from out/stage/arm64.
#
#   scripts/package.sh [tag]          tag defaults to vp-v<mpv version>-0-local
#
# Needs out/stage/arm64 (scripts/relocate.sh arm64). Writes:
#   out/arm64/                              the dylibs, licenses/ and BUILDINFO
#   out/dist/libmpv-<tag>-macos-arm64.tar.gz        one top folder, real files only
#   out/dist/libmpv-<tag>-macos-arm64.tar.gz.sha256
#   out/dist/BUILDINFO
#   out/dist/sources-<tag>.tar.gz           the corresponding source
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

tag="${1:-vp-v$(mpv_version)-0-local}"
case "${tag}" in
    vp-v[0-9]*) ;;
    *) die "tag must look like vp-v0.42.0-1, got: ${tag}" ;;
esac
top="libmpv-${tag}-macos-arm64"
pkg="${OUT_DIR}/arm64"
dist="${OUT_DIR}/dist"
epoch="${SOURCE_DATE_EPOCH:-$(date +%s)}"
stamp="$(TZ=UTC date -r "${epoch}" +%Y%m%d%H%M.%S)"

[ -f "${OUT_DIR}/stage/arm64/libmpv.dylib" ] || die "out/stage/arm64 is missing; run scripts/build.sh arm64 and scripts/relocate.sh arm64"

names="$(cd "${OUT_DIR}/stage/arm64" && ls *.dylib)"

rm -rf "${pkg}" "${dist}"
mkdir -p "${pkg}" "${dist}"
for n in ${names}; do
    cp "${OUT_DIR}/stage/arm64/${n}" "${pkg}/${n}"
    codesign --force --sign - "${pkg}/${n}" 2>/dev/null
done

license_files() {
    case "$1" in
        mpv)           echo "Copyright LICENSE.LGPL" ;;
        ffmpeg)        echo "COPYING.LGPLv2.1 LICENSE.md" ;;
        libplacebo)    echo "LICENSE 3rdparty/fast_float/LICENSE-MIT 3rdparty/fast_float/LICENSE-APACHE 3rdparty/fast_float/LICENSE-BOOST" ;;
        libass)        echo "COPYING" ;;
        freetype)      echo "LICENSE.TXT docs/FTL.TXT" ;;
        harfbuzz)      echo "COPYING" ;;
        fribidi)       echo "COPYING" ;;
        luajit)        echo "COPYRIGHT" ;;
        uchardet)      echo "COPYING" ;;
        libjpeg-turbo) echo "LICENSE.md README.ijg" ;;
        dav1d)         echo "COPYING" ;;
        *) die "no licence files listed for ${1}" ;;
    esac
}

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${pkg}/licenses"
for dep in ${DEPS}; do
    srcdir="${work}/${dep}"
    mkdir -p "${srcdir}"
    over="$(source_override "${dep}")"
    if [ -n "${over}" ]; then
        copy_mpv_tree "${srcdir}"
    elif is_git_dep "${dep}"; then
        fetch_dep "${dep}" >/dev/null
        cp -R "${SOURCES_DIR}/${dep}/." "${srcdir}/"
    else
        fetch_dep "${dep}" >/dev/null
        tar -xf "${SOURCES_DIR}/$(dep_var "${dep}" FILE)" -C "${srcdir}" --strip-components=1
    fi
    mkdir -p "${pkg}/licenses/${dep}"
    for f in $(license_files "${dep}"); do
        [ -f "${srcdir}/${f}" ] || die "${dep}: licence file ${f} not found in its source"
        cp "${srcdir}/${f}" "${pkg}/licenses/${dep}/$(basename "${f}")"
    done
done

ensure_mpv_headers
api="$(sed -n 's/^#define MPV_CLIENT_API_VERSION *MPV_MAKE_VERSION(\([0-9]*\), *\([0-9]*\)).*/\1 \2/p' \
        "${EXTRACT_DIR}/mpv/include/mpv/client.h")"
[ -n "${api}" ] || die "cannot read MPV_CLIENT_API_VERSION from the mpv headers"
api_major="${api% *}"
api_minor="${api#* }"

{
    echo "libmpv for macOS arm64 ${tag} (videoplayer-ci)"
    echo "built: $(TZ=UTC date -r "${epoch}" '+%Y-%m-%d %H:%M:%S UTC')"
    echo "licence of the binaries: LGPL-2.1-or-later"
    echo "mpv_client_api_version: ${api_major}.${api_minor} ($(( (api_major << 16) | api_minor )))"
    mpv_dir="$(source_override mpv)"
    commit="$(git -C "${mpv_dir}" rev-parse HEAD 2>/dev/null || echo unknown)"
    if [ -n "$(git -C "${mpv_dir}" status --porcelain -- . ':(exclude)videoplayer-ci' ':(exclude).github' 2>/dev/null)" ]; then
        commit="${commit} (with uncommitted changes)"
    fi
    echo "mpv source: git commit ${commit}"
    echo
    echo "components (see versions.env for URLs and SHA-256):"
    for dep in ${DEPS}; do
        if is_git_dep "${dep}"; then
            echo "  ${dep} $(dep_var "${dep}" VERSION) (git $(dep_var "${dep}" COMMIT))"
        else
            echo "  ${dep} $(dep_var "${dep}" VERSION)"
        fi
    done
    echo
    echo "files (SHA-256 of each arm64 dylib):"
    ( cd "${pkg}" && shasum -a 256 *.dylib | sed 's/^/  /' )
    echo
    echo "---- arm64 ----"
    cat "${OUT_DIR}/stage/arm64/BUILDINFO"
} > "${pkg}/BUILDINFO"

find "${pkg}" -exec touch -h -t "${stamp}" {} +
( cd "${OUT_DIR}" && find arm64 | LC_ALL=C sort > "${work}/list" )
archive="${dist}/${top}.tar.gz"
( cd "${OUT_DIR}" && COPYFILE_DISABLE=1 tar --no-mac-metadata --no-recursion -s "|^arm64|${top}|" \
      --uid 0 --gid 0 --uname root --gname root -cf - -T "${work}/list" ) | gzip -n -9 > "${archive}"
( cd "${dist}" && shasum -a 256 "${top}.tar.gz" > "${top}.tar.gz.sha256" )
cp "${pkg}/BUILDINFO" "${dist}/BUILDINFO"

stop="libmpv-${tag}-sources"
src_tar="${work}/sources.tar"
( cd "${ROOT_DIR}" && COPYFILE_DISABLE=1 tar --no-mac-metadata -s "|^|${stop}/|" \
      --exclude='*.part' --exclude=.DS_Store -cf "${src_tar}" \
      sources $([ -d patches ] && echo patches) scripts versions.env LICENSE README.md )
mpv_copy="${work}/mpv-source"
copy_mpv_tree "${mpv_copy}"
( cd "${mpv_copy}" && COPYFILE_DISABLE=1 tar --no-mac-metadata -s "|^\.|${stop}/mpv|" -rf "${src_tar}" . )
gzip -n -9 -c "${src_tar}" > "${dist}/sources-${tag}.tar.gz"

echo "packaged ${tag}:"
( cd "${dist}" && ls -l | tail -n +2 | awk '{printf "  %12d  %s\n", $5, $9}' && echo && cat "${top}.tar.gz.sha256" )
