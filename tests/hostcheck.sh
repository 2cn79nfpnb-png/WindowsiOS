#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
#
# Host syntax gate for the engine.
#
# The engine is Darwin/iOS code: it needs TargetConditionals.h, mach/mach.h and
# the ARM64 assembler. This script does not build it. It parses every engine C
# file on a Linux/macOS host with gcc -Wall -Wextra and the stubs in
# tests/shim, so a typo, a wrong field name or a new -Wunused warning shows up
# without a device. It proves nothing about ARM64 codegen or guest semantics.
#
# Usage: tests/hostcheck.sh [files...]   (default: core/*.c host/*.c devices/*.c)
#        tests/hostcheck.sh --quiet      (only failures)
set -e

cd "$(dirname "$0")/.."
CC=${CC:-gcc}
quiet=0
if [ "$1" = "--quiet" ]; then quiet=1; shift; fi

files=$*
if [ -z "$files" ]; then
    files="core/*.c host/*.c devices/*.c"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
n=0
for f in $files; do
    case "$f" in
        # Apple SDK only (CoreFoundation, ucontext, ARM thread state, AudioToolbox,
        # copyfile, mach_error, Metal/ObjC) or ARM64 assembly: no gcc gate possible.
        *fb_metal.m|*enter.S|*main_mac.m|*audio_mac.c|*winvm.c|*prof_ios.c|*share.c|*winvirt.c|*net_slirp.c)
            continue ;;
    esac
    n=$((n + 1))
    if ! $CC -std=c11 -D_GNU_SOURCE -Wall -Wextra -fsyntax-only \
            -Icore -Ihost -Idevices -Itests/shim -include tests/shim/darwin_compat.h \
            "$f" 2>"$tmp/err"; then
        echo "FAIL $f"
        sed 's/^/    /' "$tmp/err"
        fail=1
    elif [ -s "$tmp/err" ]; then
        echo "WARN $f"
        sed 's/^/    /' "$tmp/err"
        fail=1
    fi
done
if [ $fail -ne 0 ]; then
    echo "hostcheck: $n file(s) checked, FAILED"
    exit 1
fi
[ $quiet -eq 1 ] || echo "hostcheck: $n file(s) checked, clean (-Wall -Wextra, gcc $($CC -dumpversion 2>/dev/null || true))"
exit 0
