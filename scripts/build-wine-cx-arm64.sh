#!/usr/bin/env bash
set -euo pipefail

cx_version=26.3.0
cx_sha=ac99c8ca4b3848f3e81784135f023df266b61c2345726ea55a50b3e030dd6872
cx_archive=crossover-sources-$cx_version.tar.gz
cx_url=https://media.codeweavers.com/pub/crossover/source/$cx_archive
wine_patches=(0002-arm64-macos-host.patch 0003-macos-dock-and-game-mode.patch 0004-macos-popup-outside-click.patch 0005-tray-foreground-grant.patch)
wine_patch_shas=(
    691fc7076b3ee2431a296990895883a9b2f41538e4301712add63ce933e9c9c9
    21f2c0a7134212efe09fb5c94d2a0accd5ee11743eb42592d3cd400ba8cc499e
    d91c56d27a4ba32d3116d8dfc39c80c93d1587d4405036e521370c20850a7c24
    0d80dad20681bb19c16e7e9eda091f76e9c680fe60a8cd592965b5887afb1496
)
# Release digests are published in the assets API. LLVM 23.1 includes ARM64EC and ARM64X.
# https://github.com/mstorsjo/llvm-mingw/releases/tag/20260922
# https://api.github.com/repos/mstorsjo/llvm-mingw/releases/tags/20260922
llvm_version=20260922
macos_min=15.0
formulae=(bison flex pkgconf xz freetype gnutls sdl2-compat sdl3 molten-vk gstreamer unixodbc)

usage() {
    cat <<'HELP'
Usage: build-wine-cx-arm64.sh [--arch arm64|x86_64] [--build-dir DIR] [--jobs N] [--min-free-gib N]
                              [--source-archive FILE] [--install-deps] [--pe-only] [--clean]
       build-wine-cx-arm64.sh [--arch arm64|x86_64] --audit-package DIR
       build-wine-cx-arm64.sh [--arch arm64|x86_64] --print-config
       build-wine-cx-arm64.sh --print-formulae

  --arch ARCH            Target architecture for native macOS builds (default: arm64).
  --build-dir DIR        Absolute, symlink-free working and output directory.
                         Default: wine-runtime-<arch>-work under the current directory.
                         Choose a new directory or reuse one initialized by this script.
  --jobs N               Parallel make jobs (default: 4 on macOS, 3 on Linux).
  --min-free-gib N       Required free GiB (default: 30 on macOS, 12 on Linux).
  --source-archive FILE  Use a local copy of the pinned CrossOver source archive.
  --install-deps         Install missing Homebrew formulae. CI=true also permits installation.
  --pe-only              Build the arm64 profile's Windows PE targets and host tools on Linux.
  --clean                Remove build intermediates. Keep verified archives, logs and out/.
  --audit-package DIR    Verify the extracted wine-cx directory's Mach-O paths and signatures.
  --print-config         Print the architecture, Homebrew prefix and archive names without building.
  --print-formulae       Print the direct Homebrew dependency list, one formula per line.
HELP
}

die() { printf 'error: %s\n' "$*" >&2; exit 1; }

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
target_arch=arm64
build_dir=
jobs=
min_free=
source_archive=
audit_dir=
print_config=false
install_deps=false
pe_only=false
clean=false
while (($#)); do
    case $1 in
        --arch|--build-dir|--jobs|--min-free-gib|--source-archive|--audit-package)
            if (($# < 2)) || [[ -z $2 || $2 == --* ]]; then die "$1 requires a value"; fi
            case $1 in
                --arch) target_arch=$2 ;;
                --build-dir) build_dir=$2 ;;
                --jobs) jobs=$2 ;;
                --min-free-gib) min_free=$2 ;;
                --source-archive) source_archive=$2 ;;
                --audit-package) audit_dir=$2 ;;
            esac
            shift 2 ;;
        --print-config) print_config=true; shift ;;
        --print-formulae) printf '%s\n' "${formulae[@]}"; exit ;;
        --install-deps) install_deps=true; shift ;;
        --pe-only) pe_only=true; shift ;;
        --clean) clean=true; shift ;;
        -h|--help) usage; exit ;;
        *) die "unknown option: $1 (see --help)" ;;
    esac
done

case $target_arch in
    arm64)
        unix_arch=aarch64
        pe_archs=aarch64,arm64ec,i386
        pe_probe_target=arm64ec-windows
        expected_brew_prefix=/opt/homebrew
        pe_arch_note=' (ARM64EC code is linked into ARM64X images where applicable)' ;;
    x86_64)
        unix_arch=x86_64
        pe_archs=x86_64,i386
        pe_probe_target=x86_64-windows
        expected_brew_prefix=/usr/local
        pe_arch_note= ;;
    *) die "unsupported architecture: $target_arch (expected arm64 or x86_64)" ;;
esac
if $pe_only && [[ $target_arch != arm64 ]]; then
    die "--pe-only requires --arch arm64"
fi
archive_base=wine-runtime-$cx_version-macos-$target_arch
archive=$archive_base-binary.tar.xz
source_name=$archive_base-sources.tar.xz
if $print_config; then
    printf '%s\n' "architecture=$target_arch" "unix_arch=$unix_arch" "pe_archs=$pe_archs" \
        "homebrew_prefix=$expected_brew_prefix" "binary_archive=$archive" "source_archive=$source_name"
    exit
fi
if [[ -n $audit_dir ]]; then
    exec python3 "$script_dir/wine-cx-macho.py" --arch "$target_arch" audit "$audit_dir"
fi

build_dir=${build_dir:-$PWD/wine-runtime-$target_arch-work}
host_os=$(uname -s)
host_arch=$(uname -m)
if ! $clean; then
    case "$host_os:$host_arch:$target_arch:$pe_only" in
        Darwin:arm64:arm64:false|Darwin:x86_64:x86_64:false)
            macos_version=$(sw_vers -productVersion) || die "could not read the macOS version"
            [[ $macos_version =~ ^([0-9]{1,4})(\.[0-9]+)*$ ]] || die "unrecognized macOS version: $macos_version"
            ((10#${BASH_REMATCH[1]} >= ${macos_min%%.*})) ||
                die "macOS $macos_min or later is required (found $macos_version)"
            llvm_platform=macos-universal
            llvm_sha=52e5f5a7b131021d0c39a37a38fa380a1da7885cd04bd61afd0cd4ecfb8bc1f3
            jobs=${jobs:-4}
            min_free=${min_free:-30} ;;
        Linux:x86_64:arm64:true)
            llvm_platform=ubuntu-22.04-x86_64
            llvm_sha=bb7bb7654b33d5aa8712acb837c963b2e0c56352560c76105270a3268c665c21 ;;
        Linux:aarch64:arm64:true)
            llvm_platform=ubuntu-22.04-aarch64
            llvm_sha=07d21263c56bfe9a713db6fdb3f7434bf4c121a005e40397d3b4c0170fb06769 ;;
        *) die "use native $target_arch macOS for a full build or Linux x86_64/aarch64 with --pe-only" ;;
    esac
    jobs=${jobs:-3}
    min_free=${min_free:-12}
    [[ $jobs =~ ^[1-9][0-9]{0,2}$ ]] || die "--jobs must be an integer from 1 to 999"
    [[ $min_free =~ ^[1-9][0-9]{0,5}$ ]] || die "--min-free-gib must be a positive integer"
    if [[ $host_os == Linux ]] && ((jobs > 3)); then
        die "Linux --pe-only allows at most 3 make jobs"
    fi
fi
[[ $EUID != 0 ]] || die "run as a regular user with a writable build directory"
if [[ -n $source_archive ]]; then
    [[ -r $source_archive && -f $source_archive ]] || die "unreadable source archive: $source_archive"
    [[ $source_archive = /* ]] || source_archive=$PWD/$source_archive
fi

home_dir=~
home_physical=$(cd -P -- "$home_dir" && pwd -P) || die "cannot resolve your home directory: $home_dir"
check_build_dir() {
    local dir=$1 path home parent component
    local -a components
    [[ $dir == /* ]] || die "choose an absolute build directory: $dir"
    [[ $dir != *[!a-zA-Z0-9/_.-]* && $dir/ != *//* &&
       $dir/ != */./* && $dir/ != */../* ]] || die "unsupported build directory path: $dir"
    # Apple Silicon system volumes commonly use case-insensitive paths.
    path=$(printf '%s' "$dir" | tr '[:upper:]' '[:lower:]')
    for home in "$home_dir" "$home_physical"; do
        home=$(printf '%s' "${home%/}" | tr '[:upper:]' '[:lower:]')
        [[ $home != "$path" && $home != "$path/"* ]] || die "protected build directory: $dir"
    done
    case $path in
        /tmp/*|/var/tmp/*|/private/tmp/*|/private/var/tmp/*|/private/var/folders/*) ;;
        /applications|/applications/*|/bin|/bin/*|/boot|/boot/*|/cores|/cores/*|\
        /dev|/dev/*|/etc|/etc/*|/library|/library/*|/lib|/lib/*|/lib32|/lib32/*|\
        /lib64|/lib64/*|/libx32|/libx32/*|/network|/network/*|/opt|/opt/*|\
        /private|/private/*|/proc|/proc/*|\
        /root|/root/*|/run|/run/*|/sbin|/sbin/*|/sys|/sys/*|/system|/system/*|\
        /usr|/usr/*|/var|/var/*|/home|/users|/tmp|/volumes|/mnt|/media|/lost+found|/lost+found/*)
            die "protected build directory: $dir" ;;
    esac
    IFS=/ read -r -a components <<< "${dir#/}"
    parent=
    for component in "${components[@]}"; do
        parent=$parent/$component
        [[ ! -L $parent ]] || die "symlink in build directory path: $parent"
        [[ ! -e $parent || -d $parent ]] || die "not a directory: $parent"
    done
}

while [[ $build_dir != / && $build_dir == */ ]]; do build_dir=${build_dir%/}; done
[[ $build_dir != / ]] || die "protected build directory: $build_dir"
check_build_dir "$build_dir"
marker_text="wine-cx-$target_arch build directory"
created=false
if [[ ! -d $build_dir ]]; then
    $clean && die "build directory does not exist: $build_dir"
    mkdir -p -- "${build_dir%/*}/" || die "choose a build directory writable by your account"
    if mkdir -m 700 -- "$build_dir"; then created=true; fi
fi
# Check the original path again before using its physical spelling.
check_build_dir "$build_dir"
build_dir=$(cd -P -- "$build_dir" && pwd -P) || die "cannot resolve build directory"
check_build_dir "$build_dir"
marker=$build_dir/.wine-cx-$target_arch
if $created; then
    (set -C; printf '%s\n' "$marker_text" > "$marker")
fi
[[ ! -L $marker && -f $marker && $(cat "$marker") == "$marker_text" ]] ||
    die "missing or unrecognized build directory marker: $marker"
# An atomic lock also keeps cleaning, extracting and packaging from racing.
lock=$build_dir/.lock
mkdir "$lock" 2>/dev/null || die "another build holds $lock (remove the empty lock only if the previous process has stopped)"
cache=$build_dir/cache
work=$build_dir/work
stage=$build_dir/stage
logs=$build_dir/logs
out=$build_dir/out
temporary_file=
report_exit() {
    status=$?
    trap - EXIT
    if [[ -n $temporary_file ]]; then rm -f -- "$temporary_file" || true; fi
    printf '\nBuild directory usage (KiB):\n'
    for directory in "$cache" "$work" "$stage" "$logs" "$out"; do
        if [[ -d $directory ]]; then du -sk "$directory" || true; fi
    done
    rmdir "$lock" || true
    exit "$status"
}
trap 'rmdir "$lock"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for directory in "$cache" "$work" "$stage" "$logs" "$out"; do
    [[ ! -L $directory ]] || die "refusing a symlink as a managed directory: $directory"
    [[ ! -e $directory || -d $directory ]] || die "not a managed directory: $directory"
done
trap report_exit EXIT
if $clean; then
    rm -rf -- "$work" "$stage"
    for partial in "$cache"/*.part "$cache"/*.part.?????? "$out"/*.part "$out"/*.part.??????; do
        rm -f -- "$partial"
    done
    exit
fi

source_root=$work/cx-$cx_version
llvm_root=$work/llvm-mingw-$llvm_version-$llvm_platform
obj=$work/macos
if $pe_only; then obj=$work/pe; fi

check_toolchain_link() {
    local link=$1 target parent hops=0
    # The verified llvm-mingw archive contains relative aliases and include
    # directory links. Resolve those without allowing them to leave the tree.
    while [[ -L $link ]]; do
        ((hops += 1))
        ((hops <= 40)) || return 1
        target=$(readlink "$link") || return 1
        [[ $target != /* ]] || return 1
        link=${link%/*}/$target
        parent=$(cd -P -- "${link%/*}" && pwd -P) || return 1
        [[ $parent == "$llvm_root" || $parent == "$llvm_root/"* ]] || return 1
        link=$parent/${link##*/}
    done
    if [[ -d $link ]]; then
        link=$(cd -P -- "$link" && pwd -P) || return 1
        [[ $link == "$llvm_root" || $link == "$llvm_root/"* ]] || return 1
    fi
    [[ -e $link ]]
}

for directory in "$cache" "$work" "$logs" "$out"; do
    [[ -d $directory ]] || continue
    # Never traverse a link while enumerating. Partial extractions are removed
    # with rm -rf, which unlinks entries without following their targets.
    find -P "$directory" \( -path "$source_root.part" -o -path "$llvm_root.part" \) -prune \
        -o -type l -print0 | while IFS= read -r -d '' link; do
        case $link in
            "$llvm_root/"*) check_toolchain_link "$link" && continue ;;
            "$obj/nls/"*.nls|"$obj/fonts/"*.ttf)
                # Wine's makedep points these read-only assets back at the source.
                source_file=$source_root/sources/wine/${link#"$obj/"}
                [[ $(readlink "$link") == "$source_file" && -f $source_file ]] && continue ;;
            "$obj/tools/winegcc/winecpp"|"$obj/tools/winegcc/wineg++")
                [[ $(readlink "$link") == winegcc ]] && continue ;;
        esac
        die "unsafe symlink in resumed build: $link"
    done
done

need() {
    for command; do
        command -v "$command" >/dev/null || die "required tool missing: $command"
    done
}

# Refuse inherited settings that could add host libraries or overwrite the job limit.
unset MAKEFLAGS MFLAGS GNUMAKEFLAGS CONFIG_SITE CDPATH
unset CPATH C_INCLUDE_PATH CPLUS_INCLUDE_PATH LIBRARY_PATH PKG_CONFIG_PATH PKG_CONFIG_LIBDIR
unset CC CXX CPP LDFLAGS CPPFLAGS CFLAGS CXXFLAGS CROSSLDFLAGS CROSSCFLAGS
unset SDKROOT MACOSX_DEPLOYMENT_TARGET DYLD_LIBRARY_PATH DYLD_FALLBACK_LIBRARY_PATH DYLD_INSERT_LIBRARIES
export LC_ALL=C

free_kib=$(df -Pk "$build_dir" | awk 'NR == 2 { print $4 }')
[[ $free_kib =~ ^[0-9]+$ ]] || die "could not check free disk space under $build_dir"
((free_kib >= min_free * 1024 * 1024)) ||
    die "build volume has $((free_kib / 1024 / 1024)) GiB free; need $min_free GiB (set --min-free-gib to override)"
mkdir -p "$cache" "$work" "$logs" "$out"
printf 'Host %s/%s, make jobs %s, free disk %s GiB\n' "$host_os" "$host_arch" "$jobs" "$((free_kib / 1024 / 1024))"

if [[ $host_os == Darwin ]]; then
    need xcode-select xcrun
    if ! xcode-select -p >/dev/null 2>&1 || ! xcrun --sdk macosx --find clang >/dev/null 2>&1; then
        die "install Xcode Command Line Tools with xcode-select --install"
    fi
    need brew
    export HOMEBREW_NO_AUTO_UPDATE=1
    brew_prefix=$(brew --prefix)
    [[ $brew_prefix == "$expected_brew_prefix" ]] || die "use native $target_arch Homebrew from $expected_brew_prefix"
    installed_formulae=$(brew list --formula) || die "could not list installed Homebrew formulae"
    brew_prefixes=()
    missing=()
    for formula in "${formulae[@]}"; do
        formula_prefix=$(brew --prefix --installed "$formula" 2>/dev/null) || {
            [[ $'\n'$installed_formulae$'\n' != *$'\n'"$formula"$'\n'* ]] ||
                die "installed Homebrew formula has no usable prefix: $formula"
            missing+=("$formula")
            continue
        }
        [[ -d $formula_prefix ]] || die "Homebrew formula prefix does not exist: $formula_prefix"
        brew_prefixes+=("$formula_prefix")
    done
    if [[ -n ${missing[0]:-} ]]; then
        if ! $install_deps && [[ ${CI:-} != true ]]; then
            printf 'Missing Homebrew formulae: %s\n' "${missing[*]}" >&2
            die "rerun with --install-deps to install the missing formulae"
        fi
        # Intel Homebrew owns the directories under /usr/local, not /usr/local itself.
        brew_cellar=$(brew --cellar)
        [[ -d $brew_cellar ]] || mkdir -p "$brew_cellar" 2>/dev/null || true
        for brew_dir in "$brew_cellar" "$(brew --repository)" "$brew_prefix/bin" "$brew_prefix/lib"; do
            [[ ! -e $brew_dir || -w $brew_dir ]] || {
                ls -ld "$brew_dir" >&2
                die "Homebrew is not writable by this account: $brew_dir"
            }
        done
        printf 'Installing missing Homebrew formulae: %s\n' "${missing[*]}"
        brew_install_flag=--force-bottle
        if [[ $target_arch == x86_64 ]]; then
            # Homebrew core no longer publishes Intel macOS bottles for this set.
            brew_install_flag=--build-from-source
        fi
        if [[ ${GITHUB_ACTIONS:-} == true && ${CI:-} == true ]]; then
            # The ephemeral runner can update prerequisites and repair linkage.
            HOMEBREW_NO_INSTALL_CLEANUP=1 brew install "$brew_install_flag" "${formulae[@]}" ||
                die "Homebrew could not install the CI dependency set"
        else
            # Avoid changing installed prerequisites on a developer machine.
            dependency_flags=(--union --formula)
            if [[ $target_arch == x86_64 ]]; then dependency_flags+=(--include-build); fi
            dependencies=$(brew deps "${dependency_flags[@]}" "${missing[@]}") ||
                die "could not check Homebrew dependencies"
            outdated_formulae=$(brew outdated --quiet --formula) ||
                die "could not check outdated Homebrew formulae"
            while IFS= read -r dependency; do
                [[ -n $dependency ]] || continue
                if [[ $'\n'$outdated_formulae$'\n' == *$'\n'"$dependency"$'\n'* ]] ||
                   { [[ $'\n'$installed_formulae$'\n' == *$'\n'"$dependency"$'\n'* ]] &&
                     ! brew --prefix --installed "$dependency" >/dev/null 2>&1; }; then
                    die "installing missing formulae could change the installed Homebrew prerequisite $dependency"
                fi
            done <<< "$dependencies"
            HOMEBREW_NO_INSTALL_UPGRADE=1 HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK=1 \
                HOMEBREW_NO_INSTALL_CLEANUP=1 brew install "$brew_install_flag" "${missing[@]}" ||
                die "Homebrew could not install the dependencies without elevated access"
        fi
        brew_prefixes=()
        for formula in "${formulae[@]}"; do
            brew_prefixes+=("$(brew --prefix --installed "$formula")")
        done
    fi
    export PATH="${brew_prefixes[0]}/bin:${brew_prefixes[1]}/bin:$brew_prefix/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    need otool install_name_tool codesign lipo python3
    cc=$(xcrun --sdk macosx --find clang)
    # The toolchain clang is called by path, not through xcrun, so it does
    # not find the SDK by itself; without a sysroot the link test fails.
    SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
    export SDKROOT MACOSX_DEPLOYMENT_TARGET=15.0
else
    need cc c++
    cc=$(command -v cc)
fi
need curl shasum tar xz make bison flex awk patch
mkdir -p "$work/tmp"
export TMPDIR="$work/tmp"

verify() {
    local archive=$1 checksum=$2
    (cd "$(dirname "$archive")" && printf '%s  %s\n' "$checksum" "$(basename "$archive")" | shasum -a 256 -c -)
}

fetch() {
    local url=$1 archive=$2 checksum=$3
    if [[ ! -f $archive ]]; then
        temporary_file=$(mktemp "$archive.part.XXXXXX")
        curl -fsSL --retry 3 --connect-timeout 20 -o "$temporary_file" "$url"
        verify "$temporary_file" "$checksum" || die "checksum mismatch for $url"
        mv -f -- "$temporary_file" "$archive"
        temporary_file=
    else
        verify "$archive" "$checksum" || die "checksum mismatch; remove or replace $archive"
    fi
}

extract() {
    local archive=$1 target=$2
    shift 2
    [[ -d $target ]] && return 0
    rm -rf -- "$target.part"
    mkdir "$target.part"
    tar -xf "$archive" -C "$target.part" "$@"
    mv -- "$target.part" "$target"
}

if [[ -n $source_archive ]]; then
    verify "$source_archive" "$cx_sha" || die "checksum mismatch for $source_archive"
else
    source_archive=$cache/$cx_archive
    fetch "$cx_url" "$source_archive" "$cx_sha"
fi
extract "$source_archive" "$source_root" sources/wine
wine_src=$source_root/sources/wine

patch_files=()
for i in "${!wine_patches[@]}"; do
    patch_name=${wine_patches[i]}
    patch_file=$script_dir/../patches/wine/$patch_name
    verify "$patch_file" "${wine_patch_shas[i]}" || die "checksum mismatch for $patch_file"
    patch_files+=("$patch_file")
    # A verified patch can already be present in a resumed source tree.
    if ! patch --dry-run -f -R -F0 -p1 -d "$wine_src" < "$patch_file" >/dev/null; then
        patch --dry-run -f -F0 -p1 -d "$wine_src" < "$patch_file" ||
            die "source does not match $patch_name with zero fuzz; use a fresh build directory"
        patch -f -F0 -p1 -d "$wine_src" < "$patch_file" ||
            die "could not apply $patch_name with zero fuzz; use a fresh build directory"
    fi
done

llvm_archive=llvm-mingw-$llvm_version-ucrt-$llvm_platform.tar.xz
llvm_url=https://github.com/mstorsjo/llvm-mingw/releases/download/$llvm_version/$llvm_archive
fetch "$llvm_url" \
    "$cache/$llvm_archive" "$llvm_sha"
extract "$cache/$llvm_archive" "$llvm_root" --strip-components=1
export PATH="$llvm_root/bin:$PATH"
"$llvm_root/bin/clang" --target="$pe_probe_target" --no-default-config --version | sed -n '1,2p'

prefix=$stage/wine-cx
mkdir -p "$obj"
# Keep PE objects small. Darwin link commands need room for install name edits.
export CROSSCFLAGS="-O2"
# A bare Clang driver lets configure select Wine's MSVC ABI targets. The
# llvm-mingw GNU ARM64EC wrapper defines __GNUC__ and __x86_64__ together,
# sending this Wine revision into the x86 inline asm paths in winnt.h.
# x86_64 builds use the GNU (mingw) ABI wrappers instead: with MSVC ABI PE
# modules, kernelbase.dll and dxgi.dll among others crash Steam's CEF
# webhelper and keep Steam from logging in, while GNU ABI modules work.
# WINE_PE_GCC_BIN names a directory holding the mingw-w64 GCC drivers
# (x86_64-w64-mingw32-gcc, i686-w64-mingw32-gcc); x86_64 builds then compile
# PE modules with GCC, as the last runtime Steam logged in with did.
pe_mingw="$llvm_root/bin/clang"
pe_cc=()
if [[ $target_arch == x86_64 ]]; then
    pe_mingw=llvm-mingw
    if [[ -n ${WINE_PE_GCC_BIN:-} ]]; then
        pe_mingw=gcc
        for driver in x86_64-w64-mingw32-gcc i686-w64-mingw32-gcc; do
            [[ -x $WINE_PE_GCC_BIN/$driver ]] || die "WINE_PE_GCC_BIN has no $driver"
            "$WINE_PE_GCC_BIN/$driver" --version | sed -n 1p
        done
        # winebuild runs <triple>-as, -ld and friends from PATH. Put the GCC
        # binutils ahead of the llvm-mingw wrappers, which stay for llvm-readobj.
        gcc_tools=$work/mingw-gcc-bin
        rm -rf "$gcc_tools"
        mkdir -p "$gcc_tools"
        for tool in "$WINE_PE_GCC_BIN"/x86_64-w64-mingw32-* "$WINE_PE_GCC_BIN"/i686-w64-mingw32-*; do
            ln -s "$tool" "$gcc_tools/${tool##*/}"
        done
        [[ -x $gcc_tools/x86_64-w64-mingw32-as && -x $gcc_tools/i686-w64-mingw32-as ]] \
            || die "WINE_PE_GCC_BIN has no mingw-w64 binutils"
        export PATH="$gcc_tools:$PATH"
        pe_cc=(x86_64_CC="$WINE_PE_GCC_BIN/x86_64-w64-mingw32-gcc"
            i386_CC="$WINE_PE_GCC_BIN/i686-w64-mingw32-gcc")
    fi
fi
config=(
    --prefix="$prefix" --enable-archs="$pe_archs" --with-mingw="$pe_mingw"
    --disable-tests --without-alsa --without-capi --without-dbus --without-oss
    --without-pulse --without-udev --without-v4l2 --without-x --without-wayland
    ${pe_cc[@]+"${pe_cc[@]}"}
)
if $pe_only; then
    config+=(--without-freetype --without-gstreamer --without-sdl --without-gnutls --without-vulkan)
else
    export CFLAGS="-g -O2 -ffile-prefix-map=$build_dir=/wine-build"
    export CROSSCFLAGS="$CROSSCFLAGS -ffile-prefix-map=$build_dir=/wine-build"
    export CPPFLAGS="" LDFLAGS="-Wl,-headerpad_max_install_names" PKG_CONFIG_LIBDIR=""
    for formula_prefix in "${brew_prefixes[@]}"; do
        CPPFLAGS="$CPPFLAGS -I$formula_prefix/include"
        LDFLAGS="$LDFLAGS -L$formula_prefix/lib"
        PKG_CONFIG_LIBDIR="${PKG_CONFIG_LIBDIR:+$PKG_CONFIG_LIBDIR:}$formula_prefix/lib/pkgconfig:$formula_prefix/share/pkgconfig"
    done
    # GStreamer and the other .pc files reference transitive dependencies.
    # Include keg-only dependency metadata as well as Homebrew's linked .pc files.
    PKG_CONFIG_LIBDIR="$PKG_CONFIG_LIBDIR:$brew_prefix/lib/pkgconfig:$brew_prefix/share/pkgconfig"
    dependency_formulae=$(brew deps --union --installed --formula "${formulae[@]}")
    while IFS= read -r formula; do
        [[ -n $formula ]] || continue
        formula_prefix=$brew_prefix/opt/${formula##*/}
        PKG_CONFIG_LIBDIR="$PKG_CONFIG_LIBDIR:$formula_prefix/lib/pkgconfig:$formula_prefix/share/pkgconfig"
    done <<< "$dependency_formulae"
    # zlib, bzip2 and libffi come from macOS itself (uses_from_macos). Homebrew
    # ships their .pc files per macOS major version; they resolve to /usr/lib.
    macos_pc_dir="$(brew --repository)/Library/Homebrew/os/mac/pkgconfig/$(sw_vers -productVersion | cut -d. -f1)"
    [[ -d $macos_pc_dir ]] || die "Homebrew system pkg-config directory not found: $macos_pc_dir"
    PKG_CONFIG_LIBDIR="$PKG_CONFIG_LIBDIR:$macos_pc_dir"
    pkg_modules=(freetype2 gnutls sdl2 gstreamer-1.0 gstreamer-video-1.0 gstreamer-audio-1.0 gstreamer-tag-1.0)
    need pkg-config
    pkg-config --print-errors --exists "${pkg_modules[@]}" ||
        die "Homebrew pkg-config metadata is incomplete; check the formulae and their dependencies"
    config+=(--with-freetype --with-gstreamer --with-sdl --with-gnutls --with-vulkan)
fi
run_logged() {
    local logfile=$1 start
    shift
    start=$(date +%s)
    printf '%s -> %s\n' "$1" "$logfile"
    fresh_log "$logfile"
    if ! "$@" >"$logfile" 2>&1; then
        tail -n 60 "$logfile" >&2
        die "failed after $(($(date +%s) - start)) seconds; see $logfile"
    fi
    printf '%s completed in %s seconds\n' "$1" "$(($(date +%s) - start))"
}

in_subshell() {
    ( "$@" )
}

fresh_log() {
    # Reopening a resumed log would also truncate any hard links to it.
    rm -f -- "$1" || die "could not replace log: $1"
}

# Save a configuration signature only after configure has generated the Makefile.
# Re-run configure after toolchain/options changes, while retaining the make tree
# on ordinary retries.
temporary_file=$(mktemp "$obj/configuration.next.XXXXXX")
{
    printf '%s\n' "$cx_sha" "${wine_patch_shas[@]}" "$llvm_sha" "$cc" "${CFLAGS:-}" "$CROSSCFLAGS" "${config[@]}"
    if ! $pe_only; then
        for formula in "${formulae[@]}"; do brew list --versions "$formula"; done
        pkg-config --modversion "${pkg_modules[@]}"
        xcrun --sdk macosx --show-sdk-version
    fi
} > "$temporary_file"
if [[ ! -f $obj/Makefile ]] || ! cmp -s "$temporary_file" "$obj/configuration"; then
    (
        cd "$obj"
        # Keep a snapshot with the build logs, including on configure failure.
        fresh_log "$obj/config.log"
        trap 'status=$?
        if [[ -f config.log ]]; then
            fresh_log "$logs/config.log"
            cp config.log "$logs/config.log"
            if ((status != 0)); then tail -n 60 config.log >&2; fi
        fi' EXIT
        run_logged "$logs/configure.out" env CC="$cc" "$wine_src/configure" "${config[@]}"
    )
    mv -- "$temporary_file" "$obj/configuration"
    grep -E '^(x86_64|i386|aarch64|arm64ec)_(CC|EXTRACFLAGS) =' "$obj/Makefile" || true
else
    rm -- "$temporary_file"
    printf 'Using existing configuration: %s\n' "$obj/Makefile"
fi
temporary_file=
awk -v expected="${pe_archs//,/ }" '
    /^PE_ARCHS[[:space:]]*=/ {
        print
        sub(/^[^=]*=/, "")
        $1 = $1
        found = ($0 == expected)
    }
    END { exit !found }' "$obj/Makefile" || die "Wine did not configure the requested PE architectures: $pe_archs"

if $pe_only; then
    # Wine has no top-level PE-only target. Select the PE prerequisites of
    # the generated all rule. Make still builds the host tools they require.
    awk '
        /^all:/ { in_all=1 }
        in_all {
            for (i=1; i<=NF; i++) {
                if ($i ~ /\/(aarch64|arm64ec|i386)-windows\//) print $i
            }
            if ($NF != "\\") in_all=0
        }
    ' "$obj/Makefile" > "$obj/pe-targets.list"
    for arch in aarch64 i386; do
        count=$(awk -v path="/$arch-windows/" 'index($0,path) { count++ } END { print count+0 }' "$obj/pe-targets.list")
        ((count > 0)) || die "no $arch PE targets found"
        printf 'PE targets %s: %s\n' "$arch" "$count"
    done
    {
        printf 'include Makefile\n.PHONY: wine-cx-pe-only\n'
        printf 'wine-cx-pe-only: dlls/ntdll/aarch64-windows/ntdll.dll dlls/ntdll/i386-windows/ntdll.dll\n'
        while IFS= read -r target; do printf 'wine-cx-pe-only: %s\n' "$target"; done < "$obj/pe-targets.list"
    } > "$obj/pe-targets.mk"
    run_logged "$logs/make.out" make -C "$obj" -j"$jobs" -f pe-targets.mk wine-cx-pe-only
    while IFS= read -r target; do
        [[ -f $obj/$target ]] || die "PE output missing: $target"
    done < "$obj/pe-targets.list"
    # In the source's ARM64X setup, ARM64EC is linked into aarch64-windows.
    # Prove that an EC object was actually compiled and used in the hybrid DLL.
    ec_object=$obj/dlls/ntdll/arm64ec-windows/actctx.o
    [[ -f $ec_object ]] || die "expected ARM64EC object was not built: $ec_object"
    fresh_log "$logs/arm64ec.out"
    llvm-readobj --file-headers "$ec_object" > "$logs/arm64ec.out"
    awk '/IMAGE_FILE_MACHINE_ARM64EC/ { print; found=1 } END { exit !found }' "$logs/arm64ec.out" ||
        die "expected an ARM64EC COFF object"
    fresh_log "$logs/arm64x.out"
    llvm-readobj --file-headers --coff-load-config "$obj/dlls/ntdll/aarch64-windows/ntdll.dll" > "$logs/arm64x.out"
    awk '
        !machine && $1 == "Machine:" && $2 ~ /^IMAGE_FILE_MACHINE_ARM64X?$/ { print; machine=1 }
        !hybrid && $1 == "Arm64X" && $2 == "[" { print "  ARM64X dynamic relocations present"; hybrid=1 }
        END { exit !(machine && hybrid) }
    ' "$logs/arm64x.out" || die "aarch64 ntdll is missing ARM64X hybrid relocations"
    fresh_log "$logs/i386.out"
    llvm-readobj --file-headers "$obj/dlls/ntdll/i386-windows/ntdll.dll" > "$logs/i386.out"
    awk '/IMAGE_FILE_MACHINE_I386/ { print; found=1 } END { exit !found }' "$logs/i386.out" ||
        die "expected an i386 PE image"
    printf 'Linux PE build complete: %s\n' "$obj"
    exit
fi

awk -v expected="$unix_arch" '/^HOST_ARCH[[:space:]]*=/ { print; found=($3==expected) }
     END { exit !found }' "$obj/Makefile" || die "Wine's Unix build did not configure as $unix_arch"
# Rewrite the actual Darwin configure results before compiling the dlopen callers.
python3 "$script_dir/wine-cx-macho.py" configure "$obj/include/config.h" "$brew_prefix" \
    "$(xcrun --sdk macosx --show-sdk-path)"

run_logged "$logs/make.out" make -C "$obj" -j"$jobs"
rm -rf -- "$stage"
run_logged "$logs/install.out" make -C "$obj" -j"$jobs" install
[[ -f $prefix/lib/wine/$unix_arch-unix/winegstreamer.so ]] || die "winegstreamer.so was not installed"

cat > "$prefix/BUILD-INFO.txt" <<INFO
Wine built from CodeWeavers CrossOver $cx_version source (LGPL-2.1-or-later)
source: $cx_url
source sha256: $cx_sha
$(for i in "${!wine_patches[@]}"; do
    printf 'patch sha256 (%s): %s\n' "${wine_patches[i]}" "${wine_patch_shas[i]}"
done)
llvm-mingw: $llvm_version ($llvm_platform)
PE compiler driver: $pe_mingw$(if [[ $pe_mingw == gcc ]]; then printf ' (%s)' "$("$WINE_PE_GCC_BIN/x86_64-w64-mingw32-gcc" --version | sed -n 1p)"; fi)
llvm-mingw sha256: $llvm_sha
Unix architecture: $unix_arch
PE architectures: $pe_archs$pe_arch_note
GStreamer and its scanner are bundled. For Media Foundation video, set:
  GST_PLUGIN_SYSTEM_PATH=<this dir>/lib/gstreamer-1.0
  GST_PLUGIN_SCANNER=<this dir>/libexec/gstreamer-1.0/gst-plugin-scanner
  GST_REGISTRY=<a writable path>/gst-registry.bin
  GST_PLUGIN_FEATURE_RANK=vtdec_hw:MAX,vtdec:1024
Set DYLD_FALLBACK_LIBRARY_PATH=<this dir>/lib for bare-name library lookups.
See BUNDLED-DEPENDENCIES.tsv for the configured and bundled dependencies.
See BUNDLED-HOMEBREW.tsv for Cellar owners and SOURCES.txt for corresponding source.
INFO
verify "$wine_src/LICENSE" ae025f125a5d639f0f7abe5146efa1e3d7453cc10b744b2910806fa3f46626ef ||
    die "missing or changed Wine license notice"
verify "$wine_src/COPYING.LIB" e237fa56668030e928551ddd60f05df5fe957f75eab874bbd017e085ed722e7c ||
    die "missing or changed Wine LGPL text"
cp "$wine_src/"{COPYING*,LICENSE*} "$prefix/"
[[ -x $prefix/bin/wine && -x $prefix/bin/wineserver ]] || die "missing Wine loader or wineserver"

bundle_macho() {
    python3 "$script_dir/wine-cx-macho.py" --arch "$target_arch" bundle "$prefix" "$brew_prefix" \
        "$(brew --prefix gstreamer)" "$obj/include/config.h"
}
run_logged "$logs/bundle.out" bundle_macho

run_smoke_wineboot() {
    local smoke_prefix=$1 debug=$2 timeout=$3 status=0
    rm -rf -- "$smoke_prefix" || return
    if [[ $target_arch == x86_64 ]]; then
        # Explorer starts during prefix bootstrap, so select the null driver
        # before the first wineserver reads the prefix registry.
        mkdir -p -- "$smoke_prefix" || return
        cat > "$smoke_prefix/user.reg" <<'REG' || return
WINE REGISTRY Version 2

[Software\\Wine\\Drivers]
"Graphics"="null"
REG
    fi
    WINEPREFIX=$smoke_prefix WINEDEBUG=$debug WINEDLLOVERRIDES="mscoree=;mshtml=" \
        perl -e 'alarm shift; exec @ARGV or die "exec: $!\n"' "$timeout" \
        "$prefix/bin/wine" wineboot --init || status=$?
    WINEPREFIX=$smoke_prefix "$prefix/bin/wineserver" -k 2>/dev/null || true
    return "$status"
}

check_package() {
    local element hw_rank vt_rank av_rank dll
    unset GST_PLUGIN_PATH GST_PLUGIN_PATH_1_0 GST_PLUGIN_SYSTEM_PATH_1_0 GST_PLUGIN_SCANNER_1_0 GST_REGISTRY_1_0
    unset WINEDLLPATH WINELOADER WINESERVER WINEPREFIX
    export DYLD_FALLBACK_LIBRARY_PATH="$prefix/lib"
    export GST_PLUGIN_SYSTEM_PATH="$prefix/lib/gstreamer-1.0"
    export GST_PLUGIN_SCANNER="$prefix/libexec/gstreamer-1.0/gst-plugin-scanner"
    export GST_REGISTRY="$work/gst-registry.bin"
    export GST_PLUGIN_FEATURE_RANK=vtdec_hw:MAX,vtdec:1024
    rm -f -- "$GST_REGISTRY"
    for element in decodebin qtdemux h264parse vtdec vtdec_hw avdec_h264 avdec_aac aacparse \
        videoconvert videoflip deinterlace audioconvert audioresample appsink; do
        "$prefix/bin/gst-inspect-1.0" --exists "$element" ||
            die "missing bundled GStreamer element: $element"
        printf 'GStreamer element available: %s\n' "$element"
    done
    hw_rank=$(element_rank vtdec_hw)
    vt_rank=$(element_rank vtdec)
    av_rank=$(element_rank avdec_h264)
    if [[ ! $hw_rank =~ ^[0-9]+$ || ! $vt_rank =~ ^[0-9]+$ || ! $av_rank =~ ^[0-9]+$ ]] ||
        ((hw_rank <= vt_rank || vt_rank <= av_rank)); then
        die "Unexpected decoder ranks (vtdec_hw=$hw_rank, vtdec=$vt_rank, avdec_h264=$av_rank)"
    fi
    printf 'GStreamer ranks: vtdec_hw=%s, vtdec=%s, avdec_h264=%s\n' "$hw_rank" "$vt_rank" "$av_rank"
    "$prefix/bin/wine" --version || die "wine --version failed"
    if [[ $target_arch == x86_64 ]]; then
        check_x86_64_loader_layout "$prefix/lib/wine/$unix_arch-unix/wine"
    else
        check_arm64_loader_layout "$prefix/lib/wine/$unix_arch-unix/wine"
    fi
    # --version never runs the Unix loader, so start a real prefix.
    local smoke_prefix=$work/smoke-prefix status=0
    run_smoke_wineboot "$smoke_prefix" -all 900 || status=$?
    if ((status != 0)); then
        # Keep module and startup diagnostics without tracing every fault or syscall.
        fresh_log "$logs/wineboot-trace.out"
        run_smoke_wineboot "$smoke_prefix" err+all,+module,+loaddll,+wineboot,+explorer,+macdrv 300 \
            >"$logs/wineboot-trace.out" 2>&1 || true
        head -n 80 "$logs/wineboot-trace.out"
        printf '...\n'
        tail -n 120 "$logs/wineboot-trace.out"
        if [[ ${WINE_SMOKE_NONFATAL:-} == 1 ]]; then
            # Hosted Intel runners hang in explorer.exe during prefix bootstrap even with
            # the null driver. Ship the build marked unverified so a real Mac can test it.
            printf 'wineboot --init failed with status %s: UNVERIFIED (not a pass)\n' "$status" > "$work/smoke-status"
            [[ -z ${GITHUB_ACTIONS:-} ]] ||
                printf '::warning::wineboot smoke test failed with status %s; the runtime is UNVERIFIED\n' "$status"
            return 0
        fi
        die "wineboot --init failed with status $status"
    fi
    [[ -s $smoke_prefix/system.reg ]] || die "wineboot --init did not create a prefix"
    if [[ $target_arch == x86_64 ]]; then
        for dll in ntdll.dll kernel32.dll; do
            [[ -s $smoke_prefix/drive_c/windows/system32/$dll ]] ||
                die "wineboot --init left system32/$dll missing or empty"
        done
    fi
    printf 'wineboot --init created a prefix\n' | tee "$work/smoke-status"
}
check_arm64_loader_layout() {
    # arm64 macOS kills executables with a __PAGEZERO under 4 GiB or 4 KiB-aligned segments.
    otool -l "$1" | perl -ne '
        $segment = $1 if /^\s*segname (\S+)/;
        $address = hex $1 if /^\s*vmaddr (0x[0-9a-f]+)/;
        if (/^\s*vmsize (0x[0-9a-f]+)/) {
            if ($segment eq "__PAGEZERO") { $pagezero = hex $1 }
            elsif ($address % 16384) { warn "misaligned segment $segment\n"; $bad = 1 }
        }
        END {
            if ($pagezero < 4294967296) { warn "__PAGEZERO is smaller than 4 GiB\n"; $bad = 1 }
            exit $bad;
        }' || die "the Unix loader has a layout that arm64 macOS rejects: $1"
    printf 'Unix loader layout: 4 GiB __PAGEZERO, 16 KiB segment alignment\n'
}
check_x86_64_loader_layout() {
    # With -no_huge, Wine reserves its address ranges in zero-fill segments.
    otool -arch x86_64 -hvl "$1" | perl -ne '
        $segment = $1 if /^\s*segname (\S+)/;
        $address{$segment} = hex $1 if /^\s*vmaddr (0x[0-9a-f]+)/;
        $size{$segment} = hex $1 if /^\s*vmsize (0x[0-9a-f]+)/;
        $bad = 1 if /\b(?:PIE|LC_DYLD_CHAINED_FIXUPS)\b/;
        END {
            warn "expected a non-PIE loader without chained fixups\n" if $bad;
            for $check (["__PAGEZERO", 0, 0x1000], ["WINE_RESERVE", 0x1000, 0x1fffff000],
                        ["__TEXT", 0x200000000, 1], ["WINE_TOP_DOWN", 0x7ff000000000, 0x1ff0000]) {
                ($name, $start, $min_size) = @$check;
                if (($address{$name} // -1) != $start || ($size{$name} // 0) < $min_size) {
                    warn sprintf "expected %s at %#x with size at least %#x\n", $name, $start, $min_size;
                    $bad = 1;
                }
            }
            exit $bad;
        }' || die "the x86_64 Unix loader is missing the expected fixed layout: $1"
    printf 'Unix loader layout: x86_64 image base and Wine reservation segments verified\n'
}
element_rank() {
    "$prefix/bin/gst-inspect-1.0" "$1" |
        awk '/^[[:space:]]+Rank[[:space:]]/ && match($0, /\([0-9]+\)/) {
            print substr($0, RSTART + 1, RLENGTH - 2)
        }'
}
# A subshell keeps die inside check_package from skipping the log tail.
run_logged "$logs/check-package.out" in_subshell check_package

sources=$stage/corresponding-source
repo_dir=$script_dir/..
mkdir -p "$sources/wine" "$sources/toolchain" "$sources/packager/.github/workflows"
cp "$source_archive" "$sources/wine/$cx_archive"
cp "$repo_dir/LICENSE" "$repo_dir/README.md" "$repo_dir/THIRD-PARTY-NOTICES.md" "$sources/packager/"
cp "$repo_dir/THIRD-PARTY-NOTICES.md" "$prefix/"
mkdir -p "$sources/packager/scripts" "$sources/packager/patches/wine" "$sources/packager/licenses"
cp "$repo_dir/licenses/Unicode-3.0.txt" "$sources/packager/licenses/"
cp "$script_dir/"{build-wine-cx-arm64.sh,wine-cx-macho.py,package-source.py} \
    "$sources/packager/scripts/"
cp "${patch_files[@]}" "$sources/packager/patches/wine/"
cp "$repo_dir/.github/workflows/build.yml" "$sources/packager/.github/workflows/"
mkdir "$prefix/LICENSES"
verify "$repo_dir/LICENSE" 20e50fe7aae3e56378ebf0417d9de904f55a0e61e4df315333e632a4d3555d95 ||
    die "missing or changed packager LGPL text"
cp "$repo_dir/LICENSE" "$prefix/LICENSES/Packager-LGPL-2.1.txt"

{
    printf 'Wine prefix smoke test (wineboot --init on the build runner): '
    cat "$work/smoke-status" 2>/dev/null || printf 'not run\n'
} > "$prefix/SMOKE-TEST.txt"

cat > "$prefix/SOURCES.txt" <<INFO
Corresponding source archive: $source_name
Follow THIRD-PARTY-NOTICES.md for equivalent source access and rebuild details.

Wine source URL: $cx_url
Wine source SHA-256: $cx_sha
$(for i in "${!wine_patches[@]}"; do
    printf 'Patch: packager/patches/wine/%s\nPatch SHA-256: %s\n' "${wine_patches[i]}" "${wine_patch_shas[i]}"
done)
Unpack sources/wine from wine/$cx_archive and apply the patches in the order above with patch -p1.
Cross compiler binary (build input): $llvm_url
Cross compiler binary SHA-256: $llvm_sha

Toolchain source URL, SHA-256 and path:
INFO

collect_toolchain_source() {
    local name=$1 url=$2 digest=$3
    fetch "$url" "$cache/$name" "$digest"
    cp "$cache/$name" "$sources/toolchain/"
    printf '%s\t%s\ttoolchain/%s\n' "$url" "$digest" "$name" >> "$prefix/SOURCES.txt"
}
collect_toolchain_source "llvm-mingw-$llvm_version.tar.gz" \
    "https://codeload.github.com/mstorsjo/llvm-mingw/tar.gz/refs/tags/$llvm_version" \
    9e430702df67673bb9632253d3f63868e1c13d15ef21deb350b953282b767627
collect_toolchain_source llvm-project-23.1.2.tar.gz \
    https://codeload.github.com/llvm/llvm-project/tar.gz/refs/tags/llvmorg-23.1.2 \
    75788d759e6987a910975b902f554dc77c08b076b945b2cebde54116d8e831ca
collect_toolchain_source mingw-w64-57b5950.tar.gz \
    https://codeload.github.com/mingw-w64/mingw-w64/tar.gz/57b595039040eaa15bece85b7cc71d952281b269 \
    a68816e314290facd5da1ac96c7eead7e6de6ea4f709a1fbdcf8185497c57eb2

run_logged "$logs/source-package.out" python3 "$script_dir/package-source.py" \
    "$prefix" "$(brew --cellar)" "$sources"
cp "$prefix/SOURCES.txt" "$prefix/BUNDLED-HOMEBREW.tsv" "$sources/"
cp -R "$prefix/LICENSES" "$sources/"
(
    cd "$sources"
    find . -type f -exec shasum -a 256 {} + > "$stage/SOURCE-SHA256SUMS"
    mv -- "$stage/SOURCE-SHA256SUMS" .
)

# Keep the new pair under staging until both archives are readable and hashed.
package_archive() {
    local member=$1 output=$2
    COPYFILE_DISABLE=1 tar -C "$stage" -cf - "$member" | xz -T1 -3 > "$stage/$output"
    tar -tf "$stage/$output" > /dev/null
}
package_archive corresponding-source "$source_name"
source_digest=$(shasum -a 256 "$stage/$source_name")
printf '\nCorresponding source archive SHA-256: %s\n' "${source_digest%% *}" >> "$prefix/SOURCES.txt"
package_archive wine-cx "$archive"
(
    cd "$stage"
    shasum -a 256 "$archive" "$source_name" > SHA256SUMS
    shasum -a 256 -c SHA256SUMS
    mv -f -- "$archive" "$source_name" "$out/"
    mv -f -- SHA256SUMS "$out/"
)
printf 'Binary and corresponding source ready: %s\n' "$out"
