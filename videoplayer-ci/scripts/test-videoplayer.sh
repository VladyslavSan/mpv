#!/bin/bash
# Run the VideoPlayer test suite against a folder of dylibs.
#
#   scripts/test-videoplayer.sh <dylib-dir> <videoplayer-checkout> [x86_64]
#
# Runs `cargo test -- --include-ignored --nocapture` with MPV_LIB_DIR pointing
# at <dylib-dir>. With x86_64 it passes --target x86_64-apple-darwin, which on an
# arm64 Mac builds an Intel test binary that runs under Rosetta, and first checks
# that the libmpv in <dylib-dir> really is x86_64. The output goes to out/test-videoplayer.log and the screen.
# The script fails when cargo fails, and also when the output has a line that
# starts with "skipped:": without the ffmpeg tool the thumbnail and preview
# tests return early and pass without running anything.
#
#   CARGO_TEST_FLAGS   extra cargo flags, for example "--release" or
#                      "--target x86_64-apple-darwin"
#   TEST_ARGS          extra test-harness flags. The two demo-server tests log in
#                      to the same public demo account, and one's logout ends the
#                      other's session, so a parallel run can fail with a 401.
#                      "--test-threads=1" avoids that.
set -euo pipefail

# This script does not source common.sh: that file sets a build environment for
# libmpv (deployment target, compiler paths) that must not leak into the
# build of the app.
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/out"
die() { echo "ERROR: $*" >&2; exit 1; }

[ $# -ge 2 ] && [ $# -le 3 ] || die "usage: scripts/test-videoplayer.sh <dylib-dir> <videoplayer-checkout> [x86_64]"
dylibs="$(cd "$1" && pwd)"
checkout="$(cd "$2" && pwd)"
[ -f "${dylibs}/libmpv.dylib" ] || die "no libmpv.dylib in ${dylibs}"
[ -f "${checkout}/Cargo.toml" ] || die "no Cargo.toml in ${checkout}"
target_flags=""
case "${3:-}" in
    "") ;;
    x86_64)
        [ "$(lipo -archs "${dylibs}/libmpv.dylib")" = x86_64 ] || die "libmpv.dylib in ${dylibs} is not x86_64 only"
        arch -x86_64 /usr/bin/true 2>/dev/null || die "cannot run x86_64 here (Rosetta is not installed)"
        target_flags="--target x86_64-apple-darwin" ;;
    *) die "unknown architecture: $3" ;;
esac
command -v ffmpeg >/dev/null || die "ffmpeg is not on PATH; the tests use it to make a test clip (it is not linked)"

mkdir -p "${OUT_DIR}"
log="${OUT_DIR}/test-videoplayer.log"

set +e
( cd "${checkout}" && MPV_LIB_DIR="${dylibs}" \
    cargo test ${target_flags} ${CARGO_TEST_FLAGS:-} -- --include-ignored --nocapture ${TEST_ARGS:-} ) 2>&1 | tee "${log}"
status=${PIPESTATUS[0]}
set -e

if grep -q '^skipped:' "${log}"; then
    echo "VERDICT: test-videoplayer FAILED: a test was skipped (see 'skipped:' in ${log#"${ROOT_DIR}"/})" >&2
    exit 1
fi
if [ "${status}" -ne 0 ]; then
    echo "VERDICT: test-videoplayer FAILED: cargo test exited ${status}" >&2
    exit 1
fi
echo "VERDICT: test-videoplayer OK"
