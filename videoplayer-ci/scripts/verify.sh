#!/bin/bash
# Check a folder of dylibs against the rules that make it safe to ship.
#
#   scripts/verify.sh <dir|archive.tar.gz> <arch>...
#
# With an archive it checks the shape (one top folder named libmpv-<tag>-macos-
# universal, regular files and folders only, no ._* entries), unpacks it, and
# runs the rules below on the folder inside.
#
# Exits non-zero when any rule is broken, after listing every violation.
#   - every entry is a regular Mach-O dylib, not a symlink (BUILDINFO and a
#     licenses/ folder are also allowed);
#   - the file name equals the install name's, which is @rpath/<file name>;
#   - every dependency is @rpath/<a file in <dir>> or a system library under
#     /usr/lib or /System/Library. This is a whitelist, so it catches a
#     Homebrew, /usr/local or runner path without naming any of them;
#   - no file is outside the closure of libmpv.dylib;
#   - no LC_RPATH at all;
#   - the architectures are exactly the ones asked for;
#   - minimum macOS version is 11.0 on every slice;
#   - no symbol is left to dynamic lookup;
#   - the code signature is valid;
#   - a header-leak scan of the build logs and pkg-config files, when the build
#     tree of each architecture is present (otool cannot see header leaks).
# Tools: otool, lipo, vtool, nm, codesign, grep, awk.
set -uo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

[ $# -ge 2 ] || die "usage: scripts/verify.sh <dir|archive.tar.gz> <arch>..."

# An archive: check its shape, unpack it, and verify the folder inside.
if [ -f "$1" ]; then
    archive="$1"
    shift
    shape=0
    # Here-strings, not "echo | grep -q": grep -q can quit early and a pipefail
    # shell then sees the broken pipe as a failure.
    shape_bad() { echo "VIOLATION: archive: $*" >&2; shape=$((shape + 1)); }
    listing="$(tar -tzf "${archive}")" || die "cannot read ${archive}"
    tops="$(echo "${listing}" | cut -d/ -f1 | sort -u)"
    [ "$(echo "${tops}" | wc -l | tr -d ' ')" = 1 ] || shape_bad "not exactly one top folder: $(echo "${tops}" | tr '\n' ' ')"
    case "${tops}" in libmpv-*-macos-arm64|libmpv-*-macos-universal) ;; *) shape_bad "top folder '${tops}' is not libmpv-<tag>-macos-arm64" ;; esac
    grep -q -E '(^|/)\._' <<<"${listing}" && shape_bad "has AppleDouble (._*) entries"
    grep -q -E '(^/|(^|/)\.\.(/|$))' <<<"${listing}" && shape_bad "has an absolute or .. path"
    grep -q -E '\.DS_Store' <<<"${listing}" && shape_bad "has .DS_Store"
    kinds="$(tar -tzvf "${archive}" | cut -c1 | sort -u | tr -d '\n')"
    case "${kinds}" in -|d|-d|d-) ;; *) shape_bad "entry types '${kinds}': only regular files and folders are allowed" ;; esac
    grep -qx "${tops}/libmpv.dylib" <<<"${listing}" || shape_bad "${tops}/libmpv.dylib is not in the archive"
    tmp="$(mktemp -d)"
    trap 'rm -rf "${tmp}"' EXIT
    tar -xzf "${archive}" -C "${tmp}"
    rc=0
    "$0" "${tmp}/${tops%%$'\n'*}" "$@" || rc=$?
    if [ "${shape}" -eq 0 ]; then echo "archive shape OK: one top folder, regular files and folders only, no ._* entries"
    else echo "VERDICT: archive shape FAILED (${shape} violations)" >&2; rc=1; fi
    exit "${rc}"
fi

dir="$1"
shift
archs="$*"
[ -d "${dir}" ] || die "not a folder: ${dir}"

violations=0
bad() {
    echo "VIOLATION: $*" >&2
    violations=$((violations + 1))
}

want_archs="$(echo "${archs}" | tr ' ' '\n' | sort | tr '\n' ' ')"
want_minos="${MACOSX_DEPLOYMENT_TARGET}"
files=()

# --- entries ------------------------------------------------------------------
for e in "${dir}"/* "${dir}"/.[!.]*; do
    [ -e "$e" ] || [ -L "$e" ] || continue
    n="$(basename "$e")"
    if [ -L "$e" ]; then bad "${n}: is a symlink"; continue; fi
    case "${n}" in
        BUILDINFO|licenses) continue ;;
        *.dylib) ;;
        *) bad "${n}: unexpected entry"; continue ;;
    esac
    [ -f "$e" ] || { bad "${n}: not a regular file"; continue; }
    files+=("${n}")
done

[ -e "${dir}/libmpv.dylib" ] || bad "libmpv.dylib is missing"

# --- per file -----------------------------------------------------------------
for n in ${files[@]+"${files[@]}"}; do
    f="${dir}/${n}"
    got="$(lipo -archs "${f}" 2>/dev/null | tr ' ' '\n' | sort | tr '\n' ' ')"
    if [ "${got}" != "${want_archs}" ]; then
        bad "${n}: architectures are '${got}', expected '${want_archs}'"
        continue
    fi
    for a in ${archs}; do
        id="$(otool -arch "${a}" -D "${f}" | tail -n +2)"
        [ "${id}" = "@rpath/${n}" ] || bad "${n} (${a}): install name is '${id}', expected '@rpath/${n}'"

        while IFS= read -r dep; do
            case "${dep}" in
                /usr/lib/*|/System/Library/*) ;;
                @rpath/*)
                    [ -f "${dir}/${dep#@rpath/}" ] || bad "${n} (${a}): needs ${dep}, which is not in the folder" ;;
                *) bad "${n} (${a}): dependency outside the whitelist: ${dep}" ;;
            esac
        done < <(otool -arch "${a}" -L "${f}" | tail -n +3 | awk '{print $1}')

        rp="$(otool -arch "${a}" -l "${f}" | grep -c 'cmd LC_RPATH')"
        [ "${rp}" = 0 ] || bad "${n} (${a}): has ${rp} LC_RPATH entries"

        v="$(vtool -arch "${a}" -show-build "${f}" 2>/dev/null)"
        minos="$(echo "${v}" | awk '$1=="minos"{print $2}')"
        plat="$(echo "${v}" | awk '$1=="platform"{print $2}')"
        [ "${minos}" = "${want_minos}" ] || bad "${n} (${a}): minos is '${minos}', expected ${want_minos}"
        [ "${plat}" = "MACOS" ] || bad "${n} (${a}): platform is '${plat}'"
    done
    # mpv links with -undefined dynamic_lookup, which hides a symbol that no
    # library provides until the call runs. Every undefined symbol must name
    # the library it comes from.
    for a in ${archs}; do
        lost="$(nm -arch "${a}" -m "${f}" 2>/dev/null | grep 'dynamically looked up' | awk '{print $3}' | tr '\n' ' ')"
        [ -z "${lost}" ] || bad "${n} (${a}): symbols bound by dynamic lookup, no library provides them: ${lost}"
    done
    codesign --verify --strict "${f}" 2>/dev/null || bad "${n}: code signature is not valid"
done

# --- closure ------------------------------------------------------------------
if [ -f "${dir}/libmpv.dylib" ]; then
    first="${archs%% *}"
    seen=" libmpv.dylib "
    queue=(libmpv.dylib)
    i=0
    while [ "${i}" -lt "${#queue[@]}" ]; do
        cur="${queue[$i]}"
        i=$((i + 1))
        [ -f "${dir}/${cur}" ] || continue
        while IFS= read -r dep; do
            case "${dep}" in
                @rpath/*)
                    b="${dep#@rpath/}"
                    case "${seen}" in *" ${b} "*) ;; *) seen="${seen}${b} "; queue+=("${b}") ;; esac ;;
            esac
        done < <(otool -arch "${first}" -L "${dir}/${cur}" | tail -n +3 | awk '{print $1}')
    done
    for n in ${files[@]+"${files[@]}"}; do
        case "${seen}" in *" ${n} "*) ;; *) bad "${n}: is not used by libmpv.dylib" ;; esac
    done
fi

# --- header-leak scan ---------------------------------------------------------
# A match is a header or library path under a place that is not ours. A tool
# that merely lives there (/opt/homebrew/bin/ninja, python under /opt/homebrew/opt,
# cmake's own modules) is not a leak.
leak_re='/opt/homebrew/(include|lib|Cellar)|/opt/homebrew/opt/[^/ ]*/(include|lib)|/usr/local/(include|lib|Cellar)|/usr/local/opt/[^/ ]*/(include|lib)|Vulkan[S]DK'
for a in ${archs}; do
    prefix="$(get_prefix "${a}")"
    if [ ! -d "${prefix}" ]; then
        echo "header-leak scan (${a}): skipped, no build tree at out/install/${a}"
        continue
    fi
    scanned=0
    for f in "${prefix}"/lib/pkgconfig/*.pc "${prefix}"/lib/*.la \
             "${OUT_DIR}"/build/*/"${a}"/meson-logs/meson-log.txt \
             "${OUT_DIR}"/build/*/"${a}"/CMakeCache.txt \
             "${OUT_DIR}"/build/*/"${a}"/config.log \
             "${OUT_DIR}"/build/ffmpeg/"${a}"/ffbuild/config.mak \
             "${OUT_DIR}"/build/ffmpeg/"${a}"/ffbuild/config.log \
             "${OUT_DIR}"/build/*/"${a}"/config.h; do
        [ -f "$f" ] || continue
        scanned=$((scanned + 1))
        if grep -q -E "${leak_re}" "$f"; then
            bad "header-leak scan (${a}): ${f#"${ROOT_DIR}"/} mentions an outside path:"
            grep -n -E "${leak_re}" "$f" | head -5 >&2
        fi
    done
    echo "header-leak scan (${a}): ${scanned} files scanned"
done

if [ "${violations}" -eq 0 ]; then
    echo "VERDICT: verify OK (${#files[@]} dylibs, archs: ${archs})"
else
    echo "VERDICT: verify FAILED (${violations} violations)" >&2
    exit 1
fi
