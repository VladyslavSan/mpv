# videoplayer-ci

This folder is not part of mpv. It lives in a fork of [mpv](https://github.com/mpv-player/mpv)
whose `videoplayer/*` branches add builds of **libmpv for macOS** (universal: arm64 and x86_64)
and **libmpv for Windows** (x86_64, cross-compiled statically with `llvm-mingw`)
for the [VideoPlayer](https://github.com/VladyslavSan/VideoPlayer) app.

Each `videoplayer/<mpv version>` branch is an mpv release tag plus a few commits:

- fixes to mpv that the macOS build needs, each as its own commit (for example, making a cocoa
  build without Swift work);
- this folder, `videoplayer-ci/`, with the scripts that build libmpv and its dependencies from
  pinned upstream sources;
- `.github/workflows/videoplayer-release.yml`, which builds, tests and publishes it.

Everything outside this folder and that workflow file is mpv, under mpv's own licence.

## Releases

A release is made by pushing a tag `vp-v<mpv version>-<revision>`, for example `vp-v0.42.0-1`.
The workflow refuses a tag whose version is not the one in `MPV_VERSION` at the repository root.
A push to a `videoplayer/*` branch runs the same build and tests and publishes nothing.

A release has eight files:

| File | What it is |
|---|---|
| `libmpv-<tag>-macos-universal.tar.gz` | One top folder with the dylibs (real files, no symlinks), `licenses/` and `BUILDINFO` |
| `libmpv-<tag>-macos-universal.tar.gz.sha256` | Its SHA-256 |
| `libmpv-<tag>-windows-x86_64.zip` | `libmpv-2.dll`, `LICENSE.LGPL`, `licenses/` and `BUILDINFO` at top level |
| `libmpv-<tag>-windows-x86_64.zip.sha256` | Its SHA-256 |
| `BUILDINFO` / `BUILDINFO-windows-x86_64` | Versions, SHA-256 of each binary, configure lines and build gates |
| `sources-<tag>.tar.gz` / `sources-windows-<tag>.tar.gz` | The corresponding source for macOS / Windows (LGPL-2.1-or-later) |

## Licence

- The scripts in this folder are MIT licensed (`LICENSE` here). mpv's licence files at the
  repository root are untouched.
- The binaries are **LGPL-2.1-or-later**: mpv built with `-Dgpl=false`, FFmpeg without
  `--enable-gpl` and without `--enable-version3`. Each component keeps its own licence, and the
  texts ship in `licenses/` inside the archive.
- The source of everything in a release is attached to it as `sources-<tag>.tar.gz`.

## Pins

mpv is this repository. Every other dependency is pinned with its URL and SHA-256 (libplacebo:
a git commit) in [`versions.env`](versions.env). `scripts/build.sh --fetch-only` downloads each
one and checks it.

| Component | Version | Licence |
|---|---|---|
| mpv | `MPV_VERSION` at the repository root | LGPL-2.1-or-later (built without GPL code) |
| FFmpeg | 9.0.2 | LGPL-2.1-or-later |
| libplacebo | 7.387.0 | LGPL-2.1-or-later |
| libass | 0.17.5 | ISC |
| FreeType | 2.14.3 | FreeType License |
| HarfBuzz | 14.2.1 | MIT |
| FriBidi | 1.0.16 | LGPL-2.1-or-later |
| LuaJIT | commit `8e6520a7` (v2.1) | MIT |
| uchardet | 0.0.8 | MPL-1.1 / GPL / LGPL (the LGPL option) |
| libjpeg-turbo | 3.1.4.1 | IJG / BSD-3-Clause / zlib |
| dav1d | 1.5.3 | BSD-2-Clause |
| zlib (Windows) | 1.3.1 | zlib |
| libiconv (Windows) | 1.18 | LGPL-2.1-or-later |
| lcms2 (Windows) | 2.17 | MIT |
| SPIRV-Cross (Windows) | vulkan-sdk-1.4.370.0 | Apache-2.0 / MIT |
| shaderc (Windows) | v2026.5 | Apache-2.0 |
| glslang / SPIRV-Tools / SPIRV-Headers (Windows) | shaderc v2026.5 DEPS | BSD / Apache-2.0 / MIT |

## Building locally

Needs Xcode, and `brew install meson nasm` (cmake and pkg-config too, if missing). Run it from
the repository root.

```sh
videoplayer-ci/scripts/build.sh --fetch-only        # download and verify the sources
videoplayer-ci/scripts/build.sh arm64               # build into videoplayer-ci/out/install/arm64
videoplayer-ci/scripts/build.sh x86_64              # cross-compiled on arm64, the same way
videoplayer-ci/scripts/relocate.sh arm64            # the libmpv closure in out/stage/arm64, relocatable
videoplayer-ci/scripts/verify.sh videoplayer-ci/out/stage/arm64 arm64
videoplayer-ci/scripts/smoke.sh videoplayer-ci/out/stage/arm64
videoplayer-ci/scripts/package.sh vp-v0.42.0-0-local   # needs both architectures; writes out/dist/
videoplayer-ci/scripts/verify.sh videoplayer-ci/out/dist/libmpv-vp-v0.42.0-0-local-macos-universal.tar.gz arm64 x86_64
videoplayer-ci/scripts/test-videoplayer.sh <dylib-dir> <videoplayer-checkout> [x86_64]
```

mpv is built from this repository's working tree. `MPV_SRC=<dir>` builds another mpv checkout
instead. The tree is copied, never changed, and without `.git`, `build*`, `videoplayer-ci/` and
`.github/`. No patches are applied to it: changes to mpv are commits on the branch.

The build runs with an empty environment, a PATH that holds only the Apple tools and the build
tools, and pkg-config restricted to its own install folder. Gates fail the build when a configure
result is not what is expected (FFmpeg stays LGPL; mpv has Lua, JPEG, VideoToolbox and CoreAudio;
and so on). `verify.sh` checks the result: install names, dependencies, rpaths, architectures,
minimum macOS version 11.0, signatures, symbols left to dynamic lookup, and a scan of the build
logs for headers and libraries from outside the build.

Layout: `scripts/` build scripts, `versions.env` pins, `sources/` downloads (ignored), `out/`
build output (ignored).
