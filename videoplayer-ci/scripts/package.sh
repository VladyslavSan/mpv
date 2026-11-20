#!/bin/bash
# Make the release files from the two relocated architectures.
#
#   scripts/package.sh [tag]          tag defaults to vp-v<mpv version>-0-local
#
# Needs out/stage/arm64 and out/stage/x86_64 (scripts/relocate.sh). Writes
#   out/universal/                     the dylibs (lipo), licenses/ and BUILDINFO
#   out/dist/libmpv-<tag>-macos-universal.tar.gz        one top folder, real files only
#   out/dist/libmpv-<tag>-macos-universal.tar.gz.sha256
#   out/dist/BUILDINFO
#   out/dist/sources-<tag>.tar.gz      the corresponding source
# SOURCE_DATE_EPOCH, when set, fixes the file times, so the same input gives the
# same archive. The mpv source (the repository, or MPV_SRC) goes into the sources.
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

tag="${1:-vp-v$(mpv_version)-0-local}"
case "${tag}" in
    vp-v[0-9]*) ;;
    *) die "tag must look like vp-v0.42.0-1, got: ${tag}" ;;
esac
top="libmpv-${tag}-macos-universal"
uni="${OUT_DIR}/universal"
dist="${OUT_DIR}/dist"
epoch="${SOURCE_DATE_EPOCH:-$(date +%s)}"
stamp="$(TZ=UTC date -r "${epoch}" +%Y%m%d%H%M.%S)"

for a in arm64 x86_64; do
    [ -f "${OUT_DIR}/stage/${a}/libmpv.dylib" ] || die "out/stage/${a} is missing; run scripts/build.sh ${a} and scripts/relocate.sh ${a}"
done

# --- lipo ---------------------------------------------------------------------
names_a="$(cd "${OUT_DIR}/stage/arm64" && ls *.dylib)"
names_x="$(cd "${OUT_DIR}/stage/x86_64" && ls *.dylib)"
[ "${names_a}" = "${names_x}" ] || die "the two architectures do not hold the same libraries"

rm -rf "${uni}" "${dist}"
mkdir -p "${uni}" "${dist}"
for n in ${names_a}; do
    lipo -create -output "${uni}/${n}" "${OUT_DIR}/stage/arm64/${n}" "${OUT_DIR}/stage/x86_64/${n}"
    # After lipo, and after every install_name_tool edit: arm64 refuses to load
    # a file whose signature is invalid.
    codesign --force --sign - "${uni}/${n}" 2>/dev/null
done

# --- licences -----------------------------------------------------------------
# <dep>: files in its source, relative to the source root.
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
mkdir -p "${uni}/licenses"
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
    mkdir -p "${uni}/licenses/${dep}"
    for f in $(license_files "${dep}"); do
        [ -f "${srcdir}/${f}" ] || die "${dep}: licence file ${f} not found in its source"
        cp "${srcdir}/${f}" "${uni}/licenses/${dep}/$(basename "${f}")"
    done
done

# --- BUILDINFO ----------------------------------------------------------------
ensure_mpv_headers
api="$(sed -n 's/^#define MPV_CLIENT_API_VERSION *MPV_MAKE_VERSION(\([0-9]*\), *\([0-9]*\)).*/\1 \2/p' \
        "${EXTRACT_DIR}/mpv/include/mpv/client.h")"
[ -n "${api}" ] || die "cannot read MPV_CLIENT_API_VERSION from the mpv headers"
api_major="${api% *}"
api_minor="${api#* }"

{
    echo "libmpv for macOS ${tag} (videoplayer-ci)"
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
    echo "files (SHA-256 of each universal dylib):"
    ( cd "${uni}" && shasum -a 256 *.dylib | sed 's/^/  /' )
    for a in arm64 x86_64; do
        echo
        echo "---- ${a} ----"
        cat "${OUT_DIR}/stage/${a}/BUILDINFO"
    done
} > "${uni}/BUILDINFO"

# --- archive ------------------------------------------------------------------
# Sorted entries, fixed owner and times, no AppleDouble files: a "._libmpv.dylib"
# in the archive would be unpacked as a dylib of its own.
find "${uni}" -exec touch -h -t "${stamp}" {} +
( cd "${OUT_DIR}" && find universal | LC_ALL=C sort > "${work}/list" )
archive="${dist}/${top}.tar.gz"
( cd "${OUT_DIR}" && COPYFILE_DISABLE=1 tar --no-mac-metadata --no-recursion -s "|^universal|${top}|" \
      --uid 0 --gid 0 --uname root --gname root -cf - -T "${work}/list" ) | gzip -n -9 > "${archive}"
( cd "${dist}" && shasum -a 256 "${top}.tar.gz" > "${top}.tar.gz.sha256" )
cp "${uni}/BUILDINFO" "${dist}/BUILDINFO"

# --- sources ------------------------------------------------------------------
# The corresponding source for the LGPL: every upstream archive and the libplacebo
# clone as fetched, the mpv source as built, the patches (if any) and these scripts.
stop="libmpv-${tag}-sources"
src_tar="${work}/sources.tar"
( cd "${ROOT_DIR}" && COPYFILE_DISABLE=1 tar --no-mac-metadata -s "|^|${stop}/|" \
      --exclude='*.part' --exclude=.DS_Store -cf "${src_tar}" \
      sources $([ -d patches ] && echo patches) scripts versions.env LICENSE README.md )
# The mpv source, as built (the fork's own commits included).
mpv_copy="${work}/mpv-source"
copy_mpv_tree "${mpv_copy}"
( cd "${mpv_copy}" && COPYFILE_DISABLE=1 tar --no-mac-metadata -s "|^\.|${stop}/mpv|" -rf "${src_tar}" . )
gzip -n -9 -c "${src_tar}" > "${dist}/sources-${tag}.tar.gz"

echo "packaged ${tag}:"
( cd "${dist}" && ls -l | tail -n +2 | awk '{printf "  %12d  %s\n", $5, $9}' && echo && cat "${top}.tar.gz.sha256" )
