#!/bin/sh
# The sandbox of maze-sb-resign.service must leave the boot partition writable,
# keep /usr and /etc read-only, and let the signing tools work. Runs in the
# systemd user manager with a throw-away key in the unit's private /tmp.
set -eu
cd "$(dirname "$0")/.."
U=maze-secureboot/usr/lib/systemd/system/maze-sb-resign.service
set --
while IFS= read -r l; do set -- "$@" -p "$l"; done <<X
$(sed -n '/^NoNewPrivileges=/,/^\[Install\]/p' "$U" | grep '^[A-Z][A-Za-z]*=')
X
FAILED=0
check() { if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: got '$3'"; FAILED=1; fi; }
# shellcheck disable=SC2016  # expanded inside the unit
check "/boot and modules writable, /usr and /etc read-only" "rw ro ro rw" \
    "$(systemd-run --user --quiet --pipe --wait "$@" \
        sh -c 'for p in /boot /usr /etc /usr/lib/modules; do findmnt -no VFS-OPTIONS -T $p | cut -c1-2; done' | paste -sd' ')"
check "sbsign, sbverify, openssl and flock work" "Signature verification OK" \
    "$(systemd-run --user --quiet --pipe --wait "$@" sh -c 'cd /tmp &&
        openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=t/ -keyout k -out c 2>/dev/null &&
        flock l sbsign --key k --cert c --output o /usr/lib/systemd/boot/efi/systemd-bootx64.efi >/dev/null 2>&1
        sbverify --cert c o 2>&1' | tail -1)"
exit "$FAILED"
