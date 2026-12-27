#!/bin/sh
# Tests for keep-kernel. Runs the real script against a made-up
# /usr/lib/modules (a tmpfs in a private user + mount namespace), so nothing on
# the machine is touched and no root is needed:  sh tests/keep-kernel.sh
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ "${KK_INSIDE:-}" != 1 ]; then
    KK_INSIDE=1 exec unshare -rm sh "$HERE/keep-kernel.sh"
fi
KK="$HERE/../maze-secureboot/usr/lib/maze-secureboot/keep-kernel"
M=/usr/lib/modules
T="$(mktemp -d)"
FAILED=0
trap 'rm -rf "$T"' EXIT
# The namespace has its own mounts; without this check a failed mount would
# leave the tests working on the real modules.
mount -t tmpfs tmpfs "$M" && [ -z "$(ls -A "$M")" ] || { echo "no private $M" >&2; exit 2; }

mkdir "$T/bin"
printf '#!/bin/sh\ncat "%s/run"\n' "$T" > "$T/bin/uname"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/pacman"      # owns nothing here
printf '#!/bin/sh\nexit 0\n' > "$T/bin/modprobe"    # never the real one
chmod +x "$T"/bin/*
PATH="$T/bin:$PATH"

inst() { # pkgbase kver
    mkdir -p "$M/$2/kernel"
    echo "$1" > "$M/$2/pkgbase"; echo x > "$M/$2/vmlinuz"; echo "$2" > "$M/$2/modules.dep"
}
running() { echo "$1" > "$T/run"; }
upgrade() { # pkgbase old new
    echo "$1" | sh "$KK" save
    rm -rf "${M:?}/$2"
    [ -z "${3:-}" ] || inst "$1" "$3"
    sh "$KK" settle > "$T/out"
}
reset() { umount "$M"/[0-9]* 2>/dev/null; rm -rf "${M:?}"/* "${M:?}"/.maze-*; }
# shellcheck disable=SC2012  # kernel versions are plain names
kept() { ls "$M/.maze-kept" 2>/dev/null | sort -V | tr '\n' ' ' | sed 's/ $//'; }
check() { # what, expected, got
    if [ "$2" = "$3" ]; then echo "ok    $1"
    else echo "FAIL  $1: expected '$2', got '$3'"; FAILED=1; fi
}

inst linux 7.3.9-arch1-1; running 7.3.9-arch1-1
upgrade linux 7.3.9-arch1-1 7.3.10-arch1-1
check "one update: the replaced version is kept" "7.3.9-arch1-1" "$(kept)"
upgrade linux 7.3.10-arch1-1 7.3.11-arch1-2
check "two updates, no restart: the running version stays too" "7.3.9-arch1-1 7.3.10-arch1-1" "$(kept)"
check "  its modules are whole" "7.3.9-arch1-1" "$(cat "$M/.maze-kept/7.3.9-arch1-1/modules.dep")"
check "  and it says so" 1 "$(grep -c '7.3.9-arch1-1 as well' "$T/out")"
upgrade linux 7.3.11-arch1-2 7.3.12-arch1-1
check "three updates: never more than two" "7.3.9-arch1-1 7.3.11-arch1-2" "$(kept)"
running 7.3.12-arch1-1
upgrade linux 7.3.12-arch1-1 7.3.13-arch1-1
check "first update after a restart: back to one" "7.3.12-arch1-1" "$(kept)"

reset; inst linux 7.3.9-arch1-1; inst linux-lts 6.18.70-1-lts; running 7.3.9-arch1-1
upgrade linux-lts 6.18.70-1-lts 6.18.71-1-lts
upgrade linux-lts 6.18.71-1-lts 6.18.71-2-lts
check "a kernel that is not running keeps one" "6.18.71-1-lts" "$(kept)"
upgrade linux 7.3.9-arch1-1 7.3.10-arch1-1
upgrade linux 7.3.10-arch1-1 7.3.11-arch1-2
check "each package counts on its own" "6.18.71-1-lts 7.3.9-arch1-1 7.3.10-arch1-1" "$(kept)"

reset; inst linux 7.3.9-arch1-1; running 7.3.9-arch1-1
upgrade linux 7.3.9-arch1-1 7.3.10-arch1-1
sh "$KK" mount >/dev/null
check "a kept version mounts when it is started" "7.3.9-arch1-1" "$(cat "$M/7.3.9-arch1-1/modules.dep")"
upgrade linux 7.3.10-arch1-1 7.3.11-arch1-2
check "running from the kept copy: untouched by an update" "7.3.9-arch1-1 7.3.10-arch1-1" "$(kept)"
check "  still mounted" "7.3.9-arch1-1" "$(cat "$M/7.3.9-arch1-1/modules.dep" 2>&1)"
sh "$KK" umount

reset; inst linux 7.3.9-arch1-1; running 7.3.9-arch1-1
upgrade linux 7.3.9-arch1-1 7.3.9-arch1-1
check "the same version again: nothing kept" "" "$(kept)"
upgrade linux 7.3.9-arch1-1 7.3.10-arch1-1
upgrade linux 7.3.10-arch1-1 7.3.9-arch1-1
check "back to the running version: no copy of an installed one" "7.3.10-arch1-1" "$(kept)"
upgrade linux 7.3.9-arch1-1 ""
check "kernel package removed: nothing left behind" "" "$(kept)"

# An update cut off after the old files were deleted: depmod's modules.dep is
# left, no package owns it. Then an update of ANOTHER kernel runs.
reset; inst linux 7.3.10-arch1-1; inst linux-lts 6.18.71-2-lts; running 7.3.10-arch1-1
echo linux | sh "$KK" save
rm -f "$M/7.3.10-arch1-1/vmlinuz" "$M/7.3.10-arch1-1/pkgbase"
# shellcheck disable=SC2016  # expanded by the script it writes
printf '#!/bin/sh\n[ "$1" = -Qq ]\n' > "$T/bin/pacman"      # every package still listed
upgrade linux-lts 6.18.71-2-lts 6.18.72-1-lts
check "cut-off update: the only modules survive another kernel's update" "x" "$(cat "$M/.maze-keep/7.3.10-arch1-1/vmlinuz" 2>&1)"
sh "$KK" mount >/dev/null
check "  and are mounted although modules.dep is there" "x" "$(cat "$M/7.3.10-arch1-1/vmlinuz" 2>&1)"
umount "$M/7.3.10-arch1-1"; sh "$KK" umount
mkdir "$M/7.3.8-arch1-1"; sh "$KK" umount 7.3.8-arch1-1
check "a mount point left at shutdown is removed" "gone" "$([ -d "$M/7.3.8-arch1-1" ] && echo there || echo gone)"
printf '#!/bin/sh\nexit 1\n' > "$T/bin/pacman"

[ "$FAILED" = 0 ] && echo "all passed"
exit "$FAILED"
