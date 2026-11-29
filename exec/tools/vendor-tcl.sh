#!/usr/bin/env bash
# Regenerates exec/vendor/tcl/: the libtcl 8.6.16 sources that LayoutRack compiles, the
# script library files it embeds, and targets.zig, the per-target compile flags taken from
# Tcl's own configure (run once per target with `zig cc`, then `make -n`), so that
# exec/build.zig compiles plain C with no configure or make at build time.
# Runs in the repo's dev shell (zig 0.18.0-dev.1151, python3, make). Idempotent.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$here/../.."
if [ -z "${LR_IN_SHELL:-}" ]; then
    exec nix develop "$repo" -c env LR_IN_SHELL=1 bash "$0" "$@"
fi
out="$here/../vendor/tcl"
version=8.6.16
sha256=91cb8fa61771c63c262efb553059b7c7ad6757afa5857af6265e4b0bdc2a14a5
# zig target, autoconf host, configure directory
targets=(
    "x86_64-linux-gnu.2.28 x86_64-linux-gnu unix"
    "aarch64-linux-gnu.2.28 aarch64-linux-gnu unix"
    "x86_64-macos x86_64-apple-darwin unix"
    "aarch64-macos aarch64-apple-darwin unix"
    "x86_64-windows-gnu x86_64-w64-mingw32 win"
)

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
curl -fsSL -o "$work/tcl.tar.gz" \
    "https://downloads.sourceforge.net/project/tcl/Tcl/$version/tcl$version-src.tar.gz"
echo "$sha256  $work/tcl.tar.gz" | sha256sum -c --quiet
tar xzf "$work/tcl.tar.gz" -C "$work"
src="$work/tcl$version"

for t in "${targets[@]}"; do
    set -- $t
    b="$work/build-$1"
    mkdir -p "$b"
    # --disable-threads: no mutexes, so the memory cap's panic escape cannot leave one held;
    # --disable-load: no shared-library loading at all.
    (cd "$b" && CC="zig cc -target $1" AR="zig ar" RANLIB="zig ranlib" RC="zig rc" \
        "$src/$3/configure" --host="$2" --prefix=/nonexistent/layoutrack \
        --disable-shared --disable-load --disable-threads --disable-corefoundation \
        > configure.log 2>&1 && make -n binaries > make-n.log 2>&1) \
        || { echo "vendor-tcl: configure failed for $1" >&2; tail -20 "$b/configure.log"; exit 1; }
done

rm -rf "$out"
mkdir -p "$out"
python3 -I "$here/vendor-tcl.py" "$src" "$work" "$out" "${targets[@]}"
du -sh "$out"
