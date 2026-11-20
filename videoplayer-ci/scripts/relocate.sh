#!/bin/bash
# Make the dylibs of one architecture relocatable.
#
#   scripts/relocate.sh <arm64|x86_64>
#
# Walks the dependency graph from libmpv through out/install/<arch>/lib and
# copies every library it needs into out/stage/<arch>, named after its install
# name (so libavcodec.63.1.102.dylib becomes libavcodec.63.dylib). In the copy:
#   - the install name becomes @rpath/<file name>;
#   - every dependency outside the system becomes @rpath/<file name>;
#   - every LC_RPATH is deleted, so the app's own rpaths decide where they load;
#   - the file is signed ad hoc again, because the edits invalidate the signature.
# It also writes BUILDINFO (toolchain, gates, configure lines) beside the dylibs.
# libmpv is the one deliberate rename: libmpv.2.dylib becomes libmpv.dylib.
# The files in out/install are never modified. A dependency that is neither a
# system library nor found in the install folder stops the script.
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

arch="${1:-}"
case "${arch}" in arm64|x86_64) ;; *) die "usage: scripts/relocate.sh <arm64|x86_64>" ;; esac

src="$(get_prefix "${arch}")/lib"
dest="${OUT_DIR}/stage/${arch}"
[ -d "${src}" ] || die "${src} does not exist; run scripts/build.sh ${arch} first"

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
map="${work}/map"          # lines: <install-name basename> TAB <real file>
: > "${map}"

# Every real dylib in the install folder, by install-name basename. Symlinks
# are followed to their target; a file is also listed under its own name.
for f in "${src}"/*.dylib; do
    [ -e "$f" ] || continue
    real="$(realpath "$f")"
    id="$(otool -D "${real}" | tail -n +2)"
    [ -n "${id}" ] && printf '%s\t%s\n' "$(basename "${id}")" "${real}" >> "${map}"
    printf '%s\t%s\n' "$(basename "$f")" "${real}" >> "${map}"
done

lookup() { awk -F'\t' -v k="$1" '$1==k{print $2; exit}' "${map}"; }

rm -rf "${dest}"
mkdir -p "${dest}"

queue_keys=()
queue_real=()
seen=" "

enqueue() {   # <file name in the stage> <real file>
    case "${seen}" in *" $1 "*) return 0 ;; esac
    seen="${seen}$1 "
    queue_keys+=("$1")
    queue_real+=("$2")
}

entry="$(lookup libmpv.dylib)"
[ -n "${entry}" ] || die "libmpv.dylib is not in ${src}"
enqueue libmpv.dylib "${entry}"

i=0
while [ "${i}" -lt "${#queue_keys[@]}" ]; do
    key="${queue_keys[$i]}"
    real="${queue_real[$i]}"
    out="${dest}/${key}"
    i=$((i + 1))

    cp "${real}" "${out}"
    chmod u+w "${out}"
    install_name_tool -id "@rpath/${key}" "${out}"

    # Delete every LC_RPATH. The list is read first, then edited.
    while IFS= read -r rp; do
        [ -n "${rp}" ] || continue
        install_name_tool -delete_rpath "${rp}" "${out}"
    done < <(otool -l "${out}" | awk '/cmd LC_RPATH/{f=1} f && $1=="path"{print $2; f=0}')

    # Rewrite the dependencies. The first line of otool -L is the file itself.
    while IFS= read -r dep; do
        [ -n "${dep}" ] || continue
        case "${dep}" in
            /usr/lib/*|/System/Library/*) continue ;;
        esac
        base="$(basename "${dep}")"
        target="$(lookup "${base}")"
        [ -n "${target}" ] || die "${key} needs ${dep}, which is not a system library and not in ${src}"
        target_key="$(basename "$(otool -D "${target}" | tail -n +2)")"
        [ "${target_key}" = "libmpv.2.dylib" ] && target_key="libmpv.dylib"
        install_name_tool -change "${dep}" "@rpath/${target_key}" "${out}"
        enqueue "${target_key}" "${target}"
    done < <(otool -L "${out}" | tail -n +2 | awk '{print $1}')

    codesign --force --sign - "${out}" 2>/dev/null
done

# BUILDINFO of this architecture: the toolchain and every gate and configure
# line the build recorded. package.sh merges the two architectures' files.
{
    echo "arch: ${arch}"
    echo "macOS (build machine): $(sw_vers -productVersion), $(uname -m)"
    echo "Xcode: $(xcodebuild -version 2>/dev/null | tr '\n' ' ')"
    echo "SDK: $(basename "${MACOS_SDK}")"
    echo "compiler: $("${CC}" --version | head -1)"
    echo "deployment target: ${MACOSX_DEPLOYMENT_TARGET}"
    if [ -f "${OUT_DIR}/gates/${arch}.txt" ]; then
        cat "${OUT_DIR}/gates/${arch}.txt"
    else
        echo "no gate record found (out/gates/${arch}.txt)"
    fi
} > "${dest}/BUILDINFO"

echo "relocated ${#queue_keys[@]} libraries into ${dest#"${ROOT_DIR}"/}:"
( cd "${dest}" && ls -l | tail -n +2 | awk '{printf "  %9d  %s\n", $5, $9}' )
