# Third-party notices

## Wine

The arm64 and x86_64 builds use Wine 11.0 from the `sources/wine` tree in
CodeWeavers’ CrossOver 26.3.0 open-source archive. Wine is LGPL-2.1-or-later. The binary
archive carries the Wine tree’s `LICENSE` and `COPYING.LIB`. Component
copyright and license notices are preserved in the corresponding source.
[CodeWeavers source page](https://www.codeweavers.com/crossover/source)

- [CrossOver 26.3.0 source archive](https://media.codeweavers.com/pub/crossover/source/crossover-sources-26.3.0.tar.gz), SHA-256 `ac99c8ca4b3848f3e81784135f023df266b61c2345726ea55a50b3e030dd6872`.
- Shared macOS host patch `packager/patches/wine/0002-arm64-macos-host.patch` in the corresponding source, SHA-256 `691fc7076b3ee2431a296990895883a9b2f41538e4301712add63ce933e9c9c9`. It enables arm64 host support and preserves Wine’s x86_64 loader layout.
- Shared macOS Dock and Game Mode patch `packager/patches/wine/0003-macos-dock-and-game-mode.patch` in the corresponding source, SHA-256 `21f2c0a7134212efe09fb5c94d2a0accd5ee11743eb42592d3cd400ba8cc499e`. It adds per-executable application bundles, selectable with `WINEMAC_LOADER_ALIAS=bundle|flat|none`, and an opt-in accessory activation policy.
- Shared macOS popup focus patch `packager/patches/wine/0004-macos-popup-outside-click.patch` in the corresponding source, SHA-256 `d91c56d27a4ba32d3116d8dfc39c80c93d1587d4405036e521370c20850a7c24`. It lets external clicks dismiss eligible Windows popups while the macOS app is inactive.
- Shared macOS tray foreground patch `packager/patches/wine/0005-tray-foreground-grant.patch` in the corresponding source, SHA-256 `0d80dad20681bb19c16e7e9eda091f76e9c680fe60a8cd592965b5887afb1496`. It lets a native tray click grant one foreground activation for up to two seconds on the Wine desktop.

## Homebrew libraries and GStreamer

Each runtime bundles libraries from native Homebrew. Its `BUNDLED-HOMEBREW.tsv`
records the Cellar owner and exact keg version of every bundled Homebrew
file, including aliases. `LICENSES/Homebrew/` contains the
formula license expression and notices from the Cellar and the verified
upstream source. Intel builds can use kegs built from source. Packaging
requires license texts for each bundled keg and checks the individual
license files for the shipped GStreamer components
and compiler runtimes. The source archive includes installed
formula recipes, bottle metadata when available, the fetched upstream source,
resources and patches. `SOURCE-SHA256SUMS` records hashes of the packaged
source inputs. [Homebrew formula documentation](https://docs.brew.sh/Formula-Cookbook.html)

Homebrew’s `gstreamer` formula supplies GStreamer core, the scanner, and plugin
families including `gst-plugins-bad` and `gst-libav`. The native
`applemedia` plugin uses macOS VideoToolbox. The `gst-libav` plugin uses
Homebrew’s GPL-enabled FFmpeg. The packaged recipe and license inventory
record the terms and configuration for the actual build. Preserve the FFmpeg
and dependent-library license and source material when redistributing.
[GStreamer licensing](https://gstreamer.freedesktop.org/documentation/frequently-asked-questions/licensing.html),
[FFmpeg licensing](https://www.ffmpeg.org/legal.html),
[Homebrew FFmpeg](https://formulae.brew.sh/formula/ffmpeg)

## Compiler runtime inputs

The PE build uses the llvm-mingw 20260922 UCRT toolchain. PE code may
incorporate LLVM runtime and MinGW-w64 code. The source archive contains the
llvm-mingw build scripts and matching LLVM and MinGW-w64 source snapshots.
LLVM is primarily Apache-2.0 with LLVM exception. MinGW-w64 has per-file
terms and notices. The bundle includes notices from these inputs.
[llvm-mingw release](https://github.com/mstorsjo/llvm-mingw/releases/tag/20260922),
[LLVM licensing](https://llvm.org/docs/DeveloperPolicy.html#new-llvm-project-license-framework)

## Distribute and rebuild

Provide the exact matching source with equivalent download access from the
same place as the binary, at no extra charge. This is the network-download
approach under LGPL v2.1 §§4 and 6(d), GPL v2 §3, and GPL v3 §6(d) where
applicable. It keeps the recipes and source available with the binary even
if upstream assets change. Pair artifacts from the same build and architecture.
The workflow uploads source first and retains both for 14 days. For a release,
keep the binary, source, and checksums together for as long as the binary is
offered. Preserve the applicable terms and the ability to replace or relink
LGPL components.
[LGPL v2.1](https://spdx.org/licenses/LGPL-2.1-or-later.html),
[GPL v2](https://spdx.org/licenses/GPL-2.0-or-later.html),
[GPL v3](https://spdx.org/licenses/GPL-3.0-or-later.html)

If a host limits file size, split the source archive into numbered parts or
serve it from a stable source mirror with equivalent access. List the parts in
order and publish SHA-256 checksums for each part and for the reconstructed
archive on the binary download page. Recipients concatenate the parts in that
order, then verify the archive against `SOURCES.txt`. Keep source accessible
through the same terms as the binary on the download page.

To rebuild, extract the source archive and verify it with
`shasum -a 256 -c SOURCE-SHA256SUMS` from its top-level directory. The
`packager/` directory contains the scripts and patches. Select the matching
architecture with `--arch arm64` or `--arch x86_64` on the corresponding
native build host. Pass the Wine archive under `wine/` with `--source-archive`.
The build applies the patches in the order listed above and configures Wine. The `homebrew/<formula>/<version>/`
directories hold the matching upstream sources, formula recipes and build
inputs for reconstructing or modifying the corresponding Homebrew libraries.
Use the recorded keg versions when rebuilding the same combination of
libraries. Build from a fresh work directory when preparing an archive for
redistribution.
