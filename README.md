# Wine Runtime Packager

Build relocatable arm64 and x86_64 Wine runtimes for macOS 15 or later from
CodeWeavers’ published CrossOver 26.3.0 Wine source. Each runtime includes the
GStreamer plugins and libraries used by Wine and extracts to a `wine-cx/`
directory.

| Runtime | macOS host | Windows PE targets |
| --- | --- | --- |
| `arm64` | Apple Silicon | AArch64, ARM64EC (in ARM64X images where applicable), i386 |
| `x86_64` | Intel or Apple Silicon with Rosetta 2 | x86_64, i386 |

CrossOver is a trademark of CodeWeavers. This project is independent of
CodeWeavers and Apple. The runtime contains open-source components and excludes
Apple’s Game Porting Toolkit (GPTK) and D3DMetal binaries. The build tooling is
licensed under LGPL-2.1-or-later and is provided without warranty. See
[LICENSE](LICENSE) and [Third-party notices](THIRD-PARTY-NOTICES.md).

## Build

1. In GitHub, open **Actions → Build Wine runtime for macOS → Run workflow**,
   select the branch, and run it. The workflow builds both architectures on
   native runners. The workflow must exist on the default branch. Repository
   write access is required to start it.
   [GitHub instructions](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/manually-run-a-workflow)
2. From the successful run, download `wine-runtime-<arch>-<commit>` and
   `wine-runtime-<arch>-sources-<commit>`, using the same architecture and full
   commit SHA for both. Extract the GitHub downloads into the same directory.
   Each contains the same `SHA256SUMS` file. Run `shasum -a 256 -c SHA256SUMS`
   there to verify both archives.
   [GitHub artifact downloads](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts)

For a local build, use a Mac with the matching CPU, the Xcode Command Line
Tools, and native Homebrew (`/opt/homebrew` on Apple Silicon or `/usr/local`
on Intel). Use a fresh, writable build path on a volume with at least 30 GiB
free. Resolve `TMPDIR` before passing it to the script so macOS symlinks such
as `/var` work correctly. The script defaults to arm64. Set `arch=x86_64` for
an Intel build. With `--install-deps`, missing Intel formulae are built from
source. This can add several hours to a first build. [Homebrew support tiers](https://docs.brew.sh/Support-Tiers)

```bash
arch=arm64
build_root="$(mktemp -d "$(cd "${TMPDIR:-/tmp}" && pwd -P)/wine-runtime.XXXXXX")"
bash scripts/build-wine-cx-arm64.sh --arch "$arch" --build-dir "$build_root/work" --install-deps
```

The build writes both archives and `SHA256SUMS` under `"$build_root/work/out"`.
Use `--arch <arch> --print-config` to inspect either target's settings on
Linux or macOS. Linux `--pe-only` builds the arm64 profile's Windows PE
targets for development.

## Package layout

| File | Contents |
| --- | --- |
| `wine-runtime-26.3.0-macos-<arch>-binary.tar.xz` | `wine-cx/` with `bin/wine`, `bin/wineserver`, libraries, GStreamer plugins and scanner, and license and build information. |
| `wine-runtime-26.3.0-macos-<arch>-sources.tar.xz` | `corresponding-source/` with Wine, the packager and patches, Homebrew recipes and sources, and compiler runtime sources. |
| `SHA256SUMS` | SHA-256 digests for both archives. |

## Run Wine

The runtime contains `applemedia` from `gst-plugins-bad` and `gst-libav` with
its FFmpeg dependencies. Set the environment before Wine starts so GStreamer
tries the hardware-only VideoToolbox decoder first, then `vtdec` ahead of
the libav video decoder for compatible streams. Libav remains available for
software decoding. Selection also depends on the host, stream and pipeline.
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

To check Mach-O paths and signatures after extraction, run
`bash scripts/build-wine-cx-arm64.sh --arch "$arch" --audit-package "$runtime"`
from the packager checkout with `arch` set to the runtime architecture.

## Get corresponding source

Use the `*-sources.tar.xz` file from the same run or release and architecture
as your `*-binary.tar.xz`. The binary’s `wine-cx/SOURCES.txt` gives the matching
source filename and SHA-256, the Wine archive and patch checksums, and the
source URL, version and digest for each bundled Homebrew keg. The source
archive contains the Wine inputs, build and install scripts, Homebrew
recipes, fetched sources and build inputs, and the compiler runtime sources.
See [Third-party notices](THIRD-PARTY-NOTICES.md) for redistribution and
rebuild instructions.
