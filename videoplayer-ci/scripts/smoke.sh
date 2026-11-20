#!/bin/bash
# Build the smoke test against a folder of dylibs and run it.
#
#   scripts/smoke.sh <dylib-dir> [arch]
#
# <arch> defaults to the machine's. x86_64 on an arm64 Mac runs under Rosetta.
# Headers come from the mpv source tree (out/src/mpv/include), which is
# extracted from the verified tarball when missing.
#
# Network checks (TLS against badssl.com): they run when the network is up.
#   SMOKE_REQUIRE_NETWORK=1   no network is a failure
#   SMOKE_NETWORK_SOFT=1      a failing TLS check only warns (for CI)
set -euo pipefail

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

[ $# -ge 1 ] || die "usage: scripts/smoke.sh <dylib-dir> [arch]"
dylibs="$(cd "$1" && pwd)"
arch="${2:-$(uname -m)}"
case "${arch}" in arm64|x86_64) ;; *) die "unknown architecture: ${arch}" ;; esac
[ -f "${dylibs}/libmpv.dylib" ] || die "no libmpv.dylib in ${dylibs}"

ensure_mpv_headers

run=()
if [ "${arch}" != "$(uname -m)" ]; then
    arch -x86_64 /usr/bin/true 2>/dev/null || die "cannot run x86_64 here (Rosetta is not installed)"
    run=(arch -x86_64)
fi

work="${OUT_DIR}/smoke/${arch}"
rm -rf "${work}"
mkdir -p "${work}"
flags="$(arch_flags "${arch}")"
# shellcheck disable=SC2086
"${CC}" ${flags} -Wall -Wno-deprecated-declarations -I"${EXTRACT_DIR}/mpv/include" \
    "${_COMMON_DIR}/smoke.c" -o "${work}/smoke" \
    -L"${dylibs}" -lmpv -framework OpenGL -framework CoreFoundation \
    -Wl,-rpath,"${dylibs}"

net=hard
if curl -s -o /dev/null --max-time 10 https://badssl.com/; then
    [ "${SMOKE_NETWORK_SOFT:-0}" != 1 ] || net=soft
else
    if [ "${SMOKE_REQUIRE_NETWORK:-0}" = 1 ]; then die "no network, and SMOKE_REQUIRE_NETWORK=1"; fi
    net=skip
fi

"${run[@]+"${run[@]}"}" "${work}/smoke" "${work}" "${net}"
