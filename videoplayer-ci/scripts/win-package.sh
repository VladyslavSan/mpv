#!/bin/bash
# Package the staged Windows libmpv-2.dll, licenses, BUILDINFO, and sources.
#
#   scripts/win-package.sh [tag]
#
# Writes:
#   out/dist/libmpv-<tag>-windows-x86_64.zip
#   out/dist/libmpv-<tag>-windows-x86_64.zip.sha256
#   out/dist/BUILDINFO-windows-x86_64
#   out/dist/sources-windows-<tag>.tar.gz
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/win-common.sh"

tag="${1:-vp-v$(mpv_version)-0-local}"
case "${tag}" in
    vp-v[0-9]*) ;;
    *) die "tag must look like vp-v0.42.0-1, got: ${tag}" ;;
esac

stage="${OUT_DIR}/stage/${WIN_ARCH}"
[ -f "${stage}/libmpv-2.dll" ] || die "out/stage/${WIN_ARCH}/libmpv-2.dll missing; run win-build.sh x86_64 first"

pkg="${OUT_DIR}/win-pkg"
dist="${OUT_DIR}/dist"
epoch="${SOURCE_DATE_EPOCH:-$(date +%s)}"
rm -rf "${pkg}"
mkdir -p "${pkg}/licenses" "${dist}"
cp "${stage}/libmpv-2.dll" "${pkg}/libmpv-2.dll"

license_files() {
    case "$1" in
        zlib)          echo "LICENSE" ;;
        libiconv)      echo "COPYING.LIB" ;;
        freetype)      echo "LICENSE.TXT docs/FTL.TXT" ;;
        fribidi)       echo "COPYING" ;;
        harfbuzz)      echo "COPYING" ;;
        libass)        echo "COPYING" ;;
        luajit)        echo "COPYRIGHT" ;;
        uchardet)      echo "COPYING" ;;
        libjpeg-turbo) echo "LICENSE.md README.ijg" ;;
        dav1d)         echo "COPYING" ;;
        lcms2)         echo "LICENSE" ;;
        spirv-cross)   echo "LICENSE" ;;
        shaderc)       echo "LICENSE" ;;
        glslang)       echo "LICENSE.txt" ;;
        spirv-tools)   echo "LICENSE" ;;
        spirv-headers) echo "LICENSE" ;;
        libplacebo)    echo "LICENSE 3rdparty/fast_float/LICENSE-MIT 3rdparty/fast_float/LICENSE-APACHE 3rdparty/fast_float/LICENSE-BOOST" ;;
        ffmpeg)        echo "COPYING.LGPLv2.1 LICENSE.md" ;;
        mpv)           echo "Copyright LICENSE.LGPL" ;;
        *) die "no licence files listed for ${1}" ;;
    esac
}

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

for dep in ${WIN_DEPS} ${WIN_EXTRA_SOURCES}; do
    srcdir="${work}/${dep}"
    mkdir -p "${srcdir}"
    if [ -n "$(source_override "${dep}")" ]; then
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
        [ -f "${srcdir}/${f}" ] || die "${dep}: licence file ${f} not found"
        cp "${srcdir}/${f}" "${pkg}/licenses/${dep}/$(basename "${f}")"
    done
done

cp "${work}/mpv/LICENSE.LGPL" "${pkg}/LICENSE.LGPL"

ensure_mpv_headers
api="$(sed -n 's/^#define MPV_CLIENT_API_VERSION *MPV_MAKE_VERSION(\([0-9]*\), *\([0-9]*\)).*/\1 \2/p' \
    "${EXTRACT_DIR}/mpv/include/mpv/client.h")"
[ -n "${api}" ] || die "cannot read MPV_CLIENT_API_VERSION"
api_major="${api% *}"
api_minor="${api#* }"

{
    echo "libmpv for Windows x86_64 ${tag} (videoplayer-ci)"
    echo "built: $(date -u -d "@${epoch}" '+%Y-%m-%d %H:%M:%S UTC')"
    echo "licence of the binaries: LGPL-2.1-or-later"
    echo "toolchain: llvm-mingw ${LLVM_MINGW_VERSION} (UCRT, x86_64-w64-mingw32)"
    echo "mpv_client_api_version: ${api_major}.${api_minor} ($(( (api_major << 16) | api_minor )))"
    commit="$(git -C "${REPO_DIR}" rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "mpv source: git commit ${commit}"
    echo
    echo "components (see versions.env for URLs and SHA-256):"
    for dep in ${WIN_DEPS} ${WIN_EXTRA_SOURCES}; do
        if is_git_dep "${dep}"; then
            echo "  ${dep} $(dep_var "${dep}" VERSION) (git $(dep_var "${dep}" COMMIT))"
        else
            echo "  ${dep} $(dep_var "${dep}" VERSION)"
        fi
    done
    echo
    echo "files (SHA-256):"
    ( cd "${pkg}" && sha256sum libmpv-2.dll | sed 's/^/  /' )
    echo
    echo "---- win64 ----"
    cat "${stage}/BUILDINFO"
} > "${pkg}/BUILDINFO"

zip_name="libmpv-${tag}-windows-x86_64.zip"
zip_path="${dist}/${zip_name}"
rm -f "${zip_path}" "${zip_path}.sha256"

python3 -c '
import os, sys, zipfile
root, out_zip, epoch = sys.argv[1], sys.argv[2], int(sys.argv[3])
import time
dt = time.gmtime(epoch)[:6]
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as z:
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames.sort()
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            zi = zipfile.ZipInfo(rel, date_time=dt)
            zi.compress_type = zipfile.ZIP_DEFLATED
            zi.external_attr = 0o644 << 16
            with open(full, "rb") as f:
                z.writestr(zi, f.read())
' "${pkg}" "${zip_path}" "${epoch}"

( cd "${dist}" && sha256sum "${zip_name}" > "${zip_name}.sha256" )
cp "${pkg}/BUILDINFO" "${dist}/BUILDINFO-windows-x86_64"

# Corresponding source archive for LGPL compliance (excludes llvm-mingw binary tarball).
stop="libmpv-${tag}-windows-sources"
src_tar="${work}/sources-windows.tar"
( cd "${ROOT_DIR}" && tar --transform="s|^|${stop}/|" \
    --exclude="sources/${LLVM_MINGW_FILE}" \
    --exclude='*.part' \
    -cf "${src_tar}" \
    sources $([ -d patches ] && echo patches) scripts versions.env LICENSE README.md )
mpv_copy="${work}/mpv-source"
copy_mpv_tree "${mpv_copy}"
( cd "${mpv_copy}" && tar --transform="s|^\.|${stop}/mpv|" -rf "${src_tar}" . )
gzip -n -9 -c "${src_tar}" > "${dist}/sources-windows-${tag}.tar.gz"

echo "packaged Windows ${tag}:"
ls -lh "${dist}/${zip_name}" "${dist}/${zip_name}.sha256" "${dist}/BUILDINFO-windows-x86_64" "${dist}/sources-windows-${tag}.tar.gz"
cat "${dist}/${zip_name}.sha256"
