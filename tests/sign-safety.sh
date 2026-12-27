#!/bin/sh
# Tests for the parts of maze-sb-sign that can cost a machine its boot: signing
# on a full ESP, foreign kernels on a shared ESP, the boot menu's default entry.
# The functions are taken out of the real script and run on a small tmpfs in a
# private user + mount namespace; no root needed:  sh tests/sign-safety.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "${SS_INSIDE:-}" != 1 ]; then
    SS_INSIDE=1 exec unshare -rm sh "$HERE/sign-safety.sh"
fi
SBS="$HERE/../maze-secureboot/usr/bin/maze-sb-sign"
# shellcheck disable=SC1091  # path depends on where the test runs
. "$HERE/../maze-secureboot/usr/lib/maze-secureboot/sbcheck.sh"
T="$(mktemp -d)"; FAILED=0
trap 'umount "$T/esp" 2>/dev/null; rm -rf "$T"' EXIT
fn() { sed -n "/^$1() {/,/^}/p" "$SBS"; }
for f in sign_to sign_inplace signature_count strip_signatures loose_kernel_ours set_menu_default; do
    [ -n "$(fn $f)" ] || { echo "no function $f in maze-sb-sign" >&2; exit 2; }
    eval "$(fn $f)"
done
is_signed() { maze_signed_by "$1" "$CRT"; }
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: expected '$2', got '$3'"; FAILED=1; fi; }

KEY="$T/k"; CRT="$T/c"
openssl req -newkey rsa:2048 -nodes -keyout "$KEY" -new -x509 -subj /CN=t/ -out "$CRT" 2>/dev/null
IMG="$(ls /usr/lib/modules/*/vmlinuz | head -n 1)"
SZ=$(($(wc -c < "$IMG") / 1024))
mkdir "$T/esp"

mount -t tmpfs -o size=$((SZ + SZ / 2))k tmpfs "$T/esp" || exit 2
cp "$IMG" "$T/esp/a.efi"; A="$(sha256sum < "$T/esp/a.efi")"
status_ok=1; sign_inplace "$T/esp/a.efi" > "$T/out" 2>&1
check "full ESP: signing is reported as failed" 0 "$status_ok"
check "full ESP: the good image is untouched" "$A" "$(sha256sum < "$T/esp/a.efi")"
# shellcheck disable=SC2010
check "full ESP: no stump left" "" "$(ls "$T/esp" | grep maze-signed)"
check "full ESP: says why" 1 "$(grep -ci 'full\|space' "$T/out")"
umount "$T/esp"
mount -t tmpfs -o size=$((SZ * 4))k tmpfs "$T/esp" || exit 2
cp "$IMG" "$T/esp/a.efi"; status_ok=1; sign_inplace "$T/esp/a.efi" >/dev/null 2>&1
check "room enough: signed" "1 yes" "$status_ok $(is_signed "$T/esp/a.efi" && echo yes)"

own() { loose_kernel_ours "$1" && echo ours || echo foreign; }
cp "$IMG" "$T/esp/vmlinuz-linux"
check "loose kernel identical to an installed one" ours "$(own "$T/esp/vmlinuz-linux")"
: > "$T/esp/initramfs-linux.img"
check "same kernel with another system's initramfs" foreign "$(own "$T/esp/vmlinuz-linux")"
rm "$T/esp/initramfs-linux.img"; echo other > "$T/esp/vmlinuz-other"
check "unknown kernel" foreign "$(own "$T/esp/vmlinuz-other")"
cp "$T/esp/a.efi" "$T/esp/vmlinuz-signed"
check "kernel signed with our key" ours "$(own "$T/esp/vmlinuz-signed")"

if [ -d /sys/firmware/efi/efivars ]; then
    # Used by the function under test, which shellcheck cannot see.
    # shellcheck disable=SC2034
    LOADER_GUID=x
    # shellcheck disable=SC2329
    efivar_text() { :; }
    # shellcheck disable=SC2329
    efivar_write() { return 1; }
    # shellcheck disable=SC2329
    bootctl() { echo "$2" > "$T/pref"; }
    TARGET_KVER=7.3.1-arch1-1
    for n in "bbbb-$TARGET_KVER.efi" "bbbb-$TARGET_KVER+3.efi" "bbbb-$TARGET_KVER+2-1.efi"; do
        # shellcheck disable=SC2034
        UKI="/boot/EFI/Linux/$n"; set_menu_default >/dev/null 2>&1
        check "menu default for $n" "bbbb-$TARGET_KVER.efi" "$(cat "$T/pref")"
    done
fi
exit "$FAILED"
