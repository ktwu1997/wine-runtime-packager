#!/usr/bin/env bash
set -euo pipefail
script=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/build-wine-cx-arm64.sh
tmp=$(mktemp -d "$(cd "${TMPDIR:-/tmp}" && pwd -P)/wine-runtime-build-dir.XXXXXX")
trap '/bin/rm -rf -- "$tmp"' EXIT
failures=0
marker() {
    mkdir -p "$1/work"
    printf '%s\n' 'wine-cx-arm64 build directory' > "$1/.wine-cx-arm64"
    printf '%s\n' sentinel > "$1/work/sentinel"
}
reject() {
    local label=$1 expected=$2 status=0
    shift 2
    "$@" > "$tmp/case.log" 2>&1 || status=$?
    if ((status != 0)) && grep -Fq -- "$expected" "$tmp/case.log"; then
        printf 'PASS %s (exit %s)\n' "$label" "$status"
    else
        printf 'FAIL %s (exit %s, wanted %s)\n' "$label" "$status" "$expected"
        cat "$tmp/case.log"
        failures=$((failures + 1))
    fi
}
assert_file() {
    if [[ ! -f $1 ]]; then
        printf 'FAIL missing sentinel: %s\n' "$1"
        failures=$((failures + 1))
    fi
}

# The baseline can delete through the root link. Contain all fixture deletions.
mkdir "$tmp/bin"
cat > "$tmp/bin/rm" <<'EOF_RM'
#!/usr/bin/env bash
for arg; do
    case $arg in
        -*) ;;
        "$WINE_TEST_TMP"/*) ;;
        *) exit 91 ;;
    esac
done
exec /bin/rm "$@"
EOF_RM
chmod +x "$tmp/bin/rm"
export WINE_TEST_TMP=$tmp
export PATH="$tmp/bin:$PATH"
cd "$tmp"
for target in arm64 x86_64; do
    case $target in
        arm64) unix=aarch64; pe=aarch64,arm64ec,i386; brew=/opt/homebrew ;;
        x86_64) unix=x86_64; pe=x86_64,i386; brew=/usr/local ;;
    esac
    config=$(bash "$script" --arch "$target" --print-config)
    expected="architecture=$target
unix_arch=$unix
pe_archs=$pe
homebrew_prefix=$brew
binary_archive=wine-runtime-26.3.0-macos-$target-binary.tar.xz
source_archive=wine-runtime-26.3.0-macos-$target-sources.tar.xz"
    [[ $config == "$expected" ]] || { printf 'FAIL %s configuration:\n%s\n' "$target" "$config"; exit 1; }
    printf 'PASS %s configuration\n%s\n' "$target" "$config"
done
[[ $(bash "$script" --print-config) == "$(bash "$script" --print-config --arch arm64)" ]]
[[ ! -e $tmp/wine-runtime-arm64-work && ! -e $tmp/wine-runtime-x86_64-work ]]
reject unknown-arch 'unsupported architecture' bash "$script" --print-config --arch i386
reject missing-arch 'requires a value' bash "$script" --arch --print-config
reject intel-pe-only 'requires --arch arm64' bash "$script" --arch x86_64 --pe-only

marker "$tmp/relative"
marker "$tmp/homedir"
mkdir "$tmp/homedir/child"
marker "$tmp/outside"
marker "$tmp/outside/sub"
ln -s "$tmp/outside" "$tmp/link"
mkdir "$tmp/empty"
reject empty-arg 'requires a value' bash "$script" --clean --build-dir ''
reject root 'protected build directory' bash "$script" --clean --build-dir /
reject system 'protected build directory' bash "$script" --clean --build-dir /usr/local
reject real-home 'protected build directory' bash "$script" --clean --build-dir "$HOME"
reject marked-home 'protected build directory' env HOME="$tmp/homedir" bash "$script" --clean --build-dir "$tmp/homedir"
reject marked-home-ancestor 'protected build directory' env HOME="$tmp/homedir/child" bash "$script" --clean --build-dir "$tmp/homedir"
reject relative 'absolute build directory' bash "$script" --clean --build-dir relative
reject root-link 'symlink in build directory' bash "$script" --clean --build-dir "$tmp/link/"
reject parent-link 'symlink in build directory' bash "$script" --clean --build-dir "$tmp/link/sub"
reject unmarked-clean 'build directory marker' bash "$script" --clean --build-dir "$tmp/empty"
reject missing-clean 'build directory does not exist' bash "$script" --clean --build-dir "$tmp/missing"
for name in relative homedir outside outside/sub; do assert_file "$tmp/$name/work/sentinel"; done

marker "$tmp/managed"
ln -s "$tmp/outside" "$tmp/managed/cache"
reject managed-link 'symlink as a managed directory' bash "$script" --clean --build-dir "$tmp/managed"
marker "$tmp/arm64-work"
reject wrong-architecture-marker 'build directory marker' bash "$script" --arch x86_64 --clean --build-dir "$tmp/arm64-work"
assert_file "$tmp/arm64-work/work/sentinel"
mkdir -p "$tmp/x86_64-work/work"
printf '%s\n' 'wine-cx-x86_64 build directory' > "$tmp/x86_64-work/.wine-cx-x86_64"
bash "$script" --arch x86_64 --clean --build-dir "$tmp/x86_64-work" > "$tmp/x86_64-clean.log"
[[ ! -e $tmp/x86_64-work/work && -f $tmp/x86_64-work/.wine-cx-x86_64 ]]
printf 'PASS x86_64 clean uses its own build directory marker\n'
marker "$tmp/clean"
ln -s "$tmp/outside" "$tmp/clean/work/jump"
mkdir -p "$tmp/clean/cache" "$tmp/clean/out"
touch "$tmp/clean/cache/archive.part" "$tmp/clean/out/package.part" "$tmp/clean/cache/keep"
touch "$tmp/clean/cache/archive.part.ABC123" "$tmp/clean/out/package.part.DEF456"
bash "$script" --clean --build-dir "$tmp/clean" > "$tmp/clean.log"
[[ ! -e $tmp/clean/work && ! -e $tmp/clean/cache/archive.part && ! -e $tmp/clean/out/package.part ]]
[[ ! -e $tmp/clean/cache/archive.part.ABC123 && ! -e $tmp/clean/out/package.part.DEF456 ]]
assert_file "$tmp/clean/cache/keep"
assert_file "$tmp/outside/.wine-cx-arm64"
assert_file "$tmp/outside/work/sentinel"
printf 'PASS clean removes managed entries and leaves nested symlink targets intact\n'

# Exercise the build's resume preflight on either test host without downloading.
case $(uname -s):$(uname -m) in
    Linux:*) mode=(--pe-only); native_marker=.wine-cx-arm64 ;;
    Darwin:arm64) mode=(--arch arm64); native_marker=.wine-cx-arm64 ;;
    Darwin:x86_64) mode=(--arch x86_64); native_marker=.wine-cx-x86_64 ;;
esac
build=(bash "$script" "${mode[@]}" --min-free-gib 999999)
reject existing-empty 'build directory marker' "${build[@]}" --build-dir "$tmp/empty"
reject new-root 'GiB free; need' "${build[@]}" --build-dir "$tmp/new"
assert_file "$tmp/new/$native_marker"
mkdir -p "$tmp/new/work/pe" "$tmp/new/work/macos" "$tmp/new/logs"
ln -s "$tmp/outside" "$tmp/new/work/tmp"
reject nested-dir 'unsafe symlink' "${build[@]}" --build-dir "$tmp/new"
rm "$tmp/new/work/tmp"
ln -s "$tmp/outside/.wine-cx-arm64" "$tmp/new/logs/configure.out"
reject nested-file 'unsafe symlink' "${build[@]}" --build-dir "$tmp/new"
assert_file "$tmp/outside/.wine-cx-arm64"

# Use the Linux PE entry point and stop at configure without building or downloading.
resume=$tmp/resume
src=$resume/work/cx-26.3.0/sources/wine
llvm=$resume/work/llvm-mingw-20260922-ubuntu-22.04-x86_64
archive=$resume/cache/llvm-mingw-20260922-ucrt-ubuntu-22.04-x86_64.tar.xz
marker "$resume"
mkdir -p "$src" "$llvm/bin" "$resume/work/pe" "$resume/cache"
touch "$tmp/source.tar.gz"
cat > "$tmp/bin/uname" <<'EOF_UNAME'
#!/usr/bin/env bash
case $1 in
    -s) echo Linux ;;
    -m) echo x86_64 ;;
    *) exit 2 ;;
esac
EOF_UNAME
cat > "$tmp/bin/curl" <<'EOF_CURL'
#!/usr/bin/env bash
while (($# > 1)) && [[ $1 != -o ]]; do shift; done
(($# > 1)) || exit 2
printf '%s\n' 'fixture download' > "$2"
EOF_CURL
cat > "$tmp/bin/shasum" <<'EOF_SHASUM'
#!/usr/bin/env bash
read -r digest archive
[[ -n $digest && -f $archive ]]
EOF_SHASUM
# The resume fixture provides a dummy configure, so represent the patch as already applied.
cat > "$tmp/bin/patch" <<'EOF_PATCH'
#!/usr/bin/env bash
[[ $* == '--dry-run -f -R -F0 -p1 -d '* ]]
EOF_PATCH
printf '#!/bin/sh\nexit 0\n' > "$llvm/bin/clang"
printf '#!/bin/sh\necho "fixture config snapshot" > config.log\necho "fixture configure reached"\nexit 1\n' > "$src/configure"
chmod +x "$tmp/bin/"{uname,curl,shasum,patch} "$llvm/bin/clang" "$src/configure"
printf '%s\n' 'outside sentinel' > "$tmp/expected-sentinel"
for name in configuration download configure-log config-log obj-config-log; do
    cp "$tmp/expected-sentinel" "$tmp/$name-sentinel"
done
ln "$tmp/configuration-sentinel" "$resume/work/pe/configuration.next"
ln "$tmp/download-sentinel" "$archive.part"
mkdir "$resume/logs"
ln "$tmp/configure-log-sentinel" "$resume/logs/configure.out"
ln "$tmp/config-log-sentinel" "$resume/logs/config.log"
ln "$tmp/obj-config-log-sentinel" "$resume/work/pe/config.log"
reject hard-link-resume 'fixture configure reached' bash "$script" --pe-only --min-free-gib 1 \
    --source-archive "$tmp/source.tar.gz" --build-dir "$resume"
[[ -z $(find "$resume/work/pe" -name 'configuration.next.??????' -print) ]]
grep -Fxq 'fixture configure reached' "$resume/logs/configure.out"
grep -Fxq 'fixture config snapshot' "$resume/logs/config.log"
for name in configuration download configure-log config-log obj-config-log; do
    if cmp -s "$tmp/expected-sentinel" "$tmp/$name-sentinel"; then
        printf 'PASS hard-link %s sentinel unchanged\n' "$name"
    else
        printf 'FAIL hard-link %s sentinel changed\n' "$name"
        failures=$((failures + 1))
    fi
done
((failures == 0))
