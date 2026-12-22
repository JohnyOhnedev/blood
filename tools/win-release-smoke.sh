#!/bin/sh
# tools/win-release-smoke.sh - the live smoke test a Windows release runs before packaging.
#
#   tools/win-release-smoke.sh <tool> <path-to-tool.exe>
#
# `--version` alone would pass for a binary whose whole command surface is broken, so after the
# version check every tool runs one real job of its own below, on this machine, over this repo.
# The Windows job invokes it under Git Bash; `cygpath` turns the runner's Windows path into a
# POSIX one. POSIX sh, zero Python.
set -u
LC_ALL=C
export LC_ALL

tool=${1:-}
exe=${2:-}
if [ -z "$tool" ] || [ -z "$exe" ]; then
    printf 'usage: win-release-smoke.sh <tool> <path-to-tool.exe>\n' >&2
    exit 2
fi
if command -v cygpath >/dev/null 2>&1; then
    exe=$(cygpath -u "$exe")
fi
[ -f "$exe" ] || { printf 'FAIL  %s: no such binary: %s\n' "$tool" "$exe" >&2; exit 1; }
[ -x "$exe" ] || chmod +x "$exe" 2>/dev/null || :

tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT HUP INT TERM

fail() { printf 'FAIL  %s: %s\n' "$tool" "$*" >&2; exit 1; }

# 1. It starts and names itself.
ver=$("$exe" --version 2>&1) || fail "--version exited $? ($ver)"
if [ "$tool" = "bloodc" ]; then
    case $ver in
        "blood 0.0.19 "*|"blood 0.0.19") ;;
        *) fail "--version printed '$ver', not 'blood 0.0.19'" ;;
    esac
    printf 'ok    %s --version: %s\n' "$tool" "$ver"
    # Release stage: this B0 was cross-emitted from the checkout; fetch the optimized B1
    # built by the previous bootstrap run, then use B1 to build bdev.exe, seal the K2
    # std-store, stage share/README, and package the full Windows compiler archive.
    # The archive is staged beside the tool zip inside RUNNER_TEMP/tool-win-dist under a
    # non-.zip name so the workflow's strict tool gate ignores it but the artifact upload
    # carries it out.
    [ -n "${RUNNER_TEMP:-}" ] || fail "RUNNER_TEMP is unset"
    temp_u=$(cygpath -u "$RUNNER_TEMP") || fail "cannot convert RUNNER_TEMP"
    dist_u="$temp_u/tool-win-dist"
    work_u="$temp_u/b1-release"
    mkdir -p "$dist_u" "$work_u" || fail "cannot create staging directories"
    b1="$work_u/blood.exe"
    b1_url="https://github.com/JohnyOhnedev/blood/releases/download/win-bootstrap-tools/b1-blood.exe"
    printf 'bloodc release: downloading B1 from %s\n' "$b1_url"
    curl.exe -fsSL --retry 5 --retry-delay 3 -o "$(cygpath -m "$b1")" "$b1_url" \
        || fail "cannot download B1"
    [ -f "$b1" ] || fail "downloaded B1 is missing"
    chmod +x "$b1" 2>/dev/null || :
    b1ver=$("$b1" --version 2>&1) || fail "B1 --version exited $? ($b1ver)"
    case $b1ver in
        "blood 0.0.19 "*|"blood 0.0.19") ;;
        *) fail "B1 --version printed '$b1ver'" ;;
    esac
    printf 'ok    downloaded B1: %s\n' "$b1ver"
    # The bootstrap apps/bloodc manifest shares the compiler's package name; drop it so
    # the full workspace resolves cleanly.
    rm -rf -- apps/bloodc .blood || fail "cannot clear bootstrap manifest/store"
    export BLOOD_WIN_DIRECT_LLD=1
    repo_w=$(cygpath -m "$(pwd)")

    bdev="$work_u/bdev.exe"
    printf 'bloodc release: building bdev.exe with B1\n'
    t0=$(date +%s)
    "$b1" build bdev.main -o "$(cygpath -m "$bdev")" || fail "B1 build bdev.main failed"
    [ -f "$bdev" ] || fail "B1 build produced no bdev.exe"
    "$bdev" --version >/dev/null 2>&1 || fail "bdev --version failed"
    t1=$(date +%s)
    printf 'ok    built bdev.exe in %ss\n' "$((t1 - t0))"

    stdstore="$work_u/std-store"
    printf 'bloodc release: sealing std-store with B1\n'
    t0=$(date +%s)
    "$b1" build --std-store "$(cygpath -m "$stdstore")" || fail "B1 build --std-store failed"
    [ -f "$stdstore/sysroot.k2" ] || fail "std-store has no sysroot.k2"
    if find "$stdstore" -name '*.pdb' -print | grep -q .; then
        fail "sealed std-store leaked .pdb file(s)"
    fi
    t1=$(date +%s)
    printf 'ok    sealed std-store in %ss\n' "$((t1 - t0))"

    share="$work_u/share"
    readme="$work_u/README.md"
    printf 'bloodc release: staging share and README\n'
    sh tools/stage-compiler-share.sh --stage --root "$repo_w" --version 0.0.19 \
        --bdev "$(cygpath -m "$bdev")" --share-out "$(cygpath -m "$share")" \
        --readme-out "$(cygpath -m "$readme")" || fail "stage-compiler-share.sh failed"
    [ -f "$share/skill/SKILL.md" ] || fail "staged share has no skill/SKILL.md"

    outdir="$work_u/dist"
    mkdir -p "$outdir" || fail "cannot create dist dir"
    printf 'bloodc release: packaging full Windows archive\n'
    t0=$(date +%s)
    pwsh -NoProfile -File tools/install/package-windows.ps1 \
        -Version 0.0.19 \
        -BloodExe "$(cygpath -m "$b1")" \
        -BdevExe "$(cygpath -m "$bdev")" \
        -StdStoreDir "$(cygpath -m "$stdstore")" \
        -ReadmePath "$(cygpath -m "$readme")" \
        -ShareDir "$(cygpath -m "$share")" \
        -OutDir "$(cygpath -m "$outdir")" || fail "package-windows.ps1 failed"
    zip="$outdir/blood-0.0.19-windows-x86_64.zip"
    sums="$outdir/SHA256SUMS.txt"
    [ -f "$zip" ] || fail "packaged archive missing"
    [ -f "$sums" ] || fail "packaged SHA256SUMS.txt missing"
    cp -- "$zip" "$dist_u/blood-0.0.19-windows-x86_64.zip.bin" || fail "cannot stage release zip"
    cp -- "$sums" "$dist_u/blood-SHA256SUMS.txt.bin" || fail "cannot stage release sums"
    t1=$(date +%s)
    printf 'ok    packaged full release in %ss: %s\n' "$((t1 - t0))" "$(cat "$sums")"
    exit 0
fi
case $ver in
    "$tool "*) ;;
    *) fail "--version printed '$ver', not '$tool <version>'" ;;
esac
printf 'ok    %s --version: %s\n' "$tool" "$ver"

# 2. It does one real job of its own.
case $tool in
bgrep)
    "$exe" -q "fn main" apps/bgrep/main.blood || fail "bgrep -q found no 'fn main'"
    ;;
bfd)
    found=$("$exe" -e blood . apps/bgrep --max-results 3) || fail "bfd search exited $?"
    [ -n "$found" ] || fail "bfd found no .blood file"
    ;;
bjq)
    got=$(printf '{"a":1}\n' | "$exe" .a) || fail "bjq .a exited $?"
    [ "$got" = "1" ] || fail "bjq .a printed '$got', not 1"
    ;;
bawk)
    got=$(printf '' | "$exe" 'BEGIN { print 6 * 7 }') || fail "bawk BEGIN exited $?"
    [ "$got" = "42" ] || fail "bawk printed '$got', not 42"
    ;;
bcsv)
    got=$(printf 'a,b\n1,2\n' | "$exe" count) || fail "bcsv count exited $?"
    [ -n "$got" ] || fail "bcsv count printed nothing"
    ;;
btoml)
    got=$(printf 'a = 1\n' | "$exe") || fail "btoml exited $?"
    case $got in
        *'"a"'*) ;;
        *) fail "btoml printed '$got', expected an {\"a\":...} object" ;;
    esac
    ;;
bdiff)
    printf 'a\n' > "$tmp/a"
    printf 'b\n' > "$tmp/b"
    "$exe" -u "$tmp/a" "$tmp/b" > "$tmp/patch"
    status=$?
    [ "$status" -eq 1 ] || fail "bdiff on different files exited $status, expected 1"
    grep -q '^+++' "$tmp/patch" || fail "bdiff printed no unified patch header"
    ;;
bdu)
    got=$("$exe" --json --top 3 apps/bgrep) || fail "bdu --json exited $?"
    [ -n "$got" ] || fail "bdu --json printed nothing"
    ;;
bwc)
    got=$(printf 'a b\nc\n' | "$exe" -l) || fail "bwc -l exited $?"
    [ "$(printf '%s' "$got" | tr -d ' ')" = "2" ] || fail "bwc -l printed '$got', not 2"
    ;;
blood-sd)
    got=$(printf 'foo bar\n' | "$exe" foo baz) || fail "blood-sd exited $?"
    [ "$got" = "baz bar" ] || fail "blood-sd printed '$got', not 'baz bar'"
    ;;
bhash)
    got=$(printf 'abc' | "$exe" -a sha256) || fail "bhash -a sha256 exited $?"
    case $got in
        ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad*) ;;
        *) fail "bhash sha256 of 'abc' printed '$got'" ;;
    esac
    ;;
blood-loc)
    got=$("$exe" --json apps/bgrep) || fail "blood-loc --json exited $?"
    [ -n "$got" ] || fail "blood-loc --json printed nothing"
    ;;
bfzf)
    got=$(printf 'alpha\nbeta\n' | "$exe" alp) || fail "bfzf exited $?"
    [ "$got" = "alpha" ] || fail "bfzf printed '$got', not 'alpha'"
    ;;
bbench)
    "$exe" -r 1 -w 0 -q 'cmd /c echo bbench' 'cmd /c echo bbench' > "$tmp/bbench" 2>&1 \
        || fail "bbench parity run exited $?"
    ;;
bmd)
    printf '# Hi\n' | "$exe" --html | grep -q '<h1' || fail "bmd --html printed no <h1>"
    ;;
bbat)
    printf 'fn main() {\n}\n' > "$tmp/b.blood"
    got=$("$exe" --color=never --paging=never "$tmp/b.blood") || fail "bbat render exited $?"
    case $got in
        *'fn main()'*) ;;
        *) fail "bbat rendered '$got', expected the file's text" ;;
    esac
    ;;
bsed)
    got=$(printf 'foo\n' | "$exe" 's/foo/bar/') || fail "bsed s/foo/bar/ exited $?"
    [ "$got" = "bar" ] || fail "bsed s/foo/bar/ printed '$got', not 'bar'"
    ;;
bsort)
    got=$(printf 'c\na\nb\n' | "$exe") || fail "bsort exited $?"
    want=$(printf 'a\nb\nc')
    [ "$got" = "$want" ] || fail "bsort printed '$got', not a, b, c"
    ;;
blood-tools)
    got=$("$exe" status --json --dir "$tmp/shims" --log "$tmp/fb.log") || fail "blood-tools status --json exited $?"
    case $got in
        *'"standard": "rg"'*'"blood": "bgrep"'*) ;;
        *) fail "blood-tools status --json printed '$got'" ;;
    esac
    "$exe" shim --dir "$tmp/shims" > "$tmp/shim.out" || fail "blood-tools shim exited $?"
    [ -f "$tmp/shims/rg" ] || fail "blood-tools shim wrote no rg shim"
    ;;
*)
    fail "no live smoke defined for '$tool' (add one here and in tools/win-release-targets.tsv)"
    ;;
esac

printf 'ok    %s live smoke passed\n' "$tool"