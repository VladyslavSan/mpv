#!/bin/bash
# Verify a staged Windows libmpv folder or packaged .zip archive.
#
#   scripts/win-verify.sh <dir|archive.zip>
#
# Checks:
#   - zip shape (libmpv-2.dll, LICENSE.LGPL, BUILDINFO, licenses/ at top level)
#   - PE32+ x86_64 format
#   - DLL import whitelist: ONLY Windows system DLLs (fails on libc++.dll,
#     libwinpthread-1.dll, libstdc++-6.dll, libgcc_s_seh-1.dll, etc.)
#   - required mpv_* exports present
#   - header-leak scan of Windows build logs / pkg-config files when present
set -uo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/win-common.sh"

[ $# -eq 1 ] || die "usage: scripts/win-verify.sh <dir|archive.zip>"

if [ -f "$1" ]; then
    archive="$1"
    tmp="$(mktemp -d)"
    trap 'rm -rf "${tmp}"' EXIT
    listing="$(python3 -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    for info in z.infolist():
        name = info.filename
        if name.startswith("/") or ".." in name.split("/"):
            sys.exit(f"bad zip path: {name}")
        print(name)
' "${archive}")" || die "invalid zip archive: ${archive}"
    grep -qx "libmpv-2.dll" <<<"${listing}" || die "archive missing libmpv-2.dll at top level"
    grep -qx "LICENSE.LGPL" <<<"${listing}" || die "archive missing LICENSE.LGPL at top level"
    grep -qx "BUILDINFO" <<<"${listing}" || die "archive missing BUILDINFO at top level"
    grep -q "^licenses/" <<<"${listing}" || die "archive missing licenses/ directory"
    python3 -c '
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    z.extractall(sys.argv[2])
' "${archive}" "${tmp}"
    echo "zip shape OK: libmpv-2.dll, LICENSE.LGPL, BUILDINFO, licenses/"
    dir="${tmp}"
else
    dir="$1"
fi

[ -d "${dir}" ] || die "not a folder: ${dir}"
dll="${dir}/libmpv-2.dll"
[ -f "${dll}" ] || die "libmpv-2.dll missing in ${dir}"

violations=0
bad() {
    echo "VIOLATION: $*" >&2
    violations=$((violations + 1))
}

objdump="${TOOLCHAIN_DIR}/bin/${WIN_TARGET}-objdump"
[ -x "${objdump}" ] || objdump="llvm-objdump"

# --- PE format ---------------------------------------------------------------
header="$("${objdump}" -f "${dll}" 2>/dev/null || true)"
grep -qE 'pei?-x86-64' <<<"${header}" || bad "libmpv-2.dll is not PE32+ x86_64: ${header}"

# --- DLL import whitelist ----------------------------------------------------
imports="$("${objdump}" -p "${dll}" 2>/dev/null | sed -n 's/^[[:space:]]*DLL Name:[[:space:]]*//p')"
[ -n "${imports}" ] || bad "could not read DLL imports from libmpv-2.dll"
while IFS= read -r imp; do
    [ -z "${imp}" ] && continue
    lower="$(echo "${imp}" | tr 'A-Z' 'a-z')"
    case "${lower}" in
        api-ms-win-*|ext-ms-win-*) ;;
        kernel32.dll|user32.dll|gdi32.dll|advapi32.dll|shell32.dll|ole32.dll|\
        oleaut32.dll|uuid.dll|version.dll|winmm.dll|ws2_32.dll|crypt32.dll|\
        secur32.dll|bcrypt.dll|ncrypt.dll|shlwapi.dll|comdlg32.dll|imm32.dll|\
        dwmapi.dll|uxtheme.dll|avrt.dll|d3d11.dll|dxgi.dll|d2d1.dll|dwrite.dll|\
        windowscodecs.dll|cfgmgr32.dll|setupapi.dll|propsys.dll|mfplat.dll|\
        mscms.dll|ucrtbase.dll|msvcrt.dll|ntdll.dll|iphlpapi.dll|rpcrt4.dll|\
        powrprof.dll|winhttp.dll|normaliz.dll|dnsapi.dll|shcore.dll|\
        dxva2.dll|d3d9.dll|comctl32.dll|mmdevapi.dll|kspublic.dll|gdiplus.dll) ;;
        *) bad "non-system DLL import: ${imp}" ;;
    esac
done <<< "${imports}"

# --- Required mpv exports ----------------------------------------------------
exports="$("${objdump}" -p "${dll}" 2>/dev/null)"
for sym in mpv_create mpv_initialize mpv_command mpv_set_option_string \
           mpv_set_property_string mpv_get_property_string mpv_wait_event \
           mpv_client_api_version mpv_terminate_destroy mpv_destroy; do
    grep -qE "[[:space:]]${sym}\$" <<<"${exports}" || bad "missing export: ${sym}"
done

# --- Header-leak scan --------------------------------------------------------
prefix="$(get_prefix)"
if [ -d "${prefix}/lib/pkgconfig" ]; then
    leak_re='/usr/include/(freetype|harfbuzz|fribidi|ass|libav|dav1d|lcms2|spirv|shaderc|placebo|luajit|uchardet)'
    scanned=0
    for f in "${prefix}"/lib/pkgconfig/*.pc \
             "${OUT_DIR}"/build/*/"${WIN_ARCH}"/meson-logs/meson-log.txt \
             "${OUT_DIR}"/build/*/"${WIN_ARCH}"/CMakeCache.txt \
             "${OUT_DIR}"/build/ffmpeg/"${WIN_ARCH}"/ffbuild/config.mak; do
        [ -f "$f" ] || continue
        scanned=$((scanned + 1))
        if grep -qE "${leak_re}" "$f"; then
            bad "header-leak scan: ${f#"${ROOT_DIR}"/} references host Linux headers"
            grep -nE "${leak_re}" "$f" | head -5 >&2
        fi
    done
    echo "header-leak scan (win64): ${scanned} files scanned"
else
    echo "header-leak scan (win64): skipped, no build tree at out/install/${WIN_ARCH}"
fi

if [ "${violations}" -eq 0 ]; then
    echo "VERDICT: win-verify OK (imports: $(echo "${imports}" | tr '\n' ' '))"
else
    echo "VERDICT: win-verify FAILED (${violations} violations)" >&2
    exit 1
fi
