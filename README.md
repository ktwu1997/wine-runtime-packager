# Wine Runtime Packager

Build a relocatable Wine runtime for Apple Silicon on macOS 15 or later. The
packager builds Wine from CodeWeavers’ published CrossOver 26.3.0 Wine source
with a macOS arm64 host patch. It bundles the GStreamer plugins and libraries
used by Wine. The runtime archive extracts to a
`wine-cx/` directory.

CrossOver is a trademark of CodeWeavers. This project is independent of
CodeWeavers and Apple. The runtime contains open-source components and excludes
Apple’s Game Porting Toolkit (GPTK) and D3DMetal binaries. The build tooling is
licensed under LGPL-2.1-or-later and is provided without warranty. See
[LICENSE](LICENSE) and [Third-party notices](THIRD-PARTY-NOTICES.md).

## Build

1. In GitHub, open **Actions → Build Wine runtime for macOS arm64 → Run
   workflow**, select the branch, and run it. The workflow must exist on the
   default branch. Repository write access is required to start the workflow.
   [GitHub instructions](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow)
2. From the successful run, download `wine-runtime-arm64-<commit>` and
   `wine-runtime-arm64-sources-<commit>`, where `<commit>` is the full commit
   SHA. Extract the GitHub downloads into the same directory. Each contains
   the same `SHA256SUMS` file. Run `shasum -a 256 -c SHA256SUMS` there to
   verify both archives.
   [GitHub artifact downloads](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts)

For a local build, use native arm64 Homebrew, the Xcode Command Line Tools, and
a fresh, writable build path on a volume with at least 30 GiB free. Resolve
`TMPDIR` before passing it to the script so macOS symlinks such as `/var`
work correctly.

```bash
build_root="$(mktemp -d "$(cd "${TMPDIR:-/tmp}" && pwd -P)/wine-runtime.XXXXXX")"
bash scripts/build-wine-cx-arm64.sh --build-dir "$build_root/work" --install-deps
```

The build writes both archives and `SHA256SUMS` under `"$build_root/work/out"`.
Linux `--pe-only` builds the Windows PE targets for development. The macOS
build uses the SDK installed with Xcode Command Line Tools. The archives
contain the runtime and its corresponding source.

## Package layout

| File | Contents |
| --- | --- |
| `wine-runtime-<version>-macos-arm64-binary.tar.xz` | `wine-cx/` with `bin/wine`, `bin/wineserver`, libraries, GStreamer plugins and scanner, and license and build information. |
| `wine-runtime-<version>-macos-arm64-sources.tar.xz` | `corresponding-source/` with Wine, the packager and patch, Homebrew recipes and sources, and compiler runtime sources. |
| `SHA256SUMS` | SHA-256 digests for both archives. |

## Run Wine

The runtime contains `applemedia` from `gst-plugins-bad` and `gst-libav` with
its FFmpeg dependencies. Set the environment before Wine starts so GStreamer
tries the hardware-only VideoToolbox decoder first, then `vtdec` ahead of
the libav video decoder for compatible streams. Libav remains available for
software decoding. Selection also depends on the stream and pipeline. Compare
both paths on an Apple Silicon Mac before choosing a performance default.
[GStreamer rank syntax](https://gstreamer.freedesktop.org/documentation/gstreamer/running.html),
[VideoToolbox hardware decoder](https://gstreamer.freedesktop.org/documentation/applemedia/vtdec_hw.html)

Extract the verified runtime archive, then run the following from its parent
directory. Set `GST_REGISTRY` to a writable file location.

```bash
runtime="$PWD/wine-cx"
export DYLD_FALLBACK_LIBRARY_PATH="$runtime/lib"
export GST_PLUGIN_SYSTEM_PATH="$runtime/lib/gstreamer-1.0"
export GST_PLUGIN_SCANNER="$runtime/libexec/gstreamer-1.0/gst-plugin-scanner"
export GST_REGISTRY="$runtime/gst-registry.bin"
export GST_PLUGIN_FEATURE_RANK=vtdec_hw:MAX,vtdec:1024
"$runtime/bin/wine" program.exe
```

## Get corresponding source

Use the `*-sources.tar.xz` file from the same run or release as your
`*-binary.tar.xz`. The binary’s `wine-cx/SOURCES.txt` gives the matching
source filename and SHA-256, the Wine archive and patch checksums, and the
source URL, version and digest for each bundled Homebrew keg. The source
archive contains the Wine inputs, build and install scripts, Homebrew
recipes, fetched sources and build inputs, and the compiler runtime sources.
See [Third-party notices](THIRD-PARTY-NOTICES.md) for redistribution and
rebuild instructions.
