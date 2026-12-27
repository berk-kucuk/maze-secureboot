# Managed by Maze Linux (maze-secureboot). Sourced, not run.
#
# maze_find_esp — print the EFI system partition's mount point, or nothing.
#
# The one rule every maze-secureboot tool uses. They used to carry their own
# copies, which disagreed: the signer also tried /boot/efi and insisted on a
# mounted vfat file system, maze-boot-check took the first of /efi and /boot
# that merely had an EFI/ directory. With bootctl unable to answer (an
# automount not triggered yet) and a leftover /efi/EFI on the root file system,
# the checker inspected that stale tree while the signer wrote the real ESP.
#
# Order: bootctl's answer; else the first of /efi, /boot, /boot/efi that is a
# mounted vfat file system. A plain directory never counts, even with an EFI/
# in it: with /boot not mounted that is the root disk, and signing or checking
# the files left there says nothing about what the firmware starts.
maze_find_esp() {
    _fe="$(bootctl --print-esp-path 2>/dev/null || true)"
    if [ -n "$_fe" ] && [ -d "$_fe" ]; then
        printf '%s\n' "$_fe"
        return 0
    fi
    for _fe in /efi /boot /boot/efi; do
        [ -d "$_fe" ] || continue
        if [ "$(findmnt -no FSTYPE --mountpoint "$_fe" 2>/dev/null || true)" = vfat ]; then
            printf '%s\n' "$_fe"
            return 0
        fi
    done
    return 1
}

# Text read from the ESP (anyone with the disk in hand can write it) reduced to
# what a kernel version can contain. These strings end up in root's terminal,
# in a desktop notification and in the shutdown dialog: no escape sequences.
maze_clean_word() { LC_ALL=C tr -cd 'A-Za-z0-9._+~-' | head -c 128; }

# One section of a PE image, on stdout: maze_pe_section FILE .uname
#
# Through a temporary file, never `objcopy ... /dev/stdout`: on an image it
# cannot parse (empty, half written) objcopy DELETES its output path as root,
# and /dev/stdout is a link in /dev. Every later read in the same run then
# landed in a plain file of that name and came back empty, so one empty .efi
# on the ESP made every healthy image look unknown.
maze_pe_section() { # file section
    [ -s "$1" ] && command -v objcopy >/dev/null 2>&1 || return 1
    _ps_t="$(mktemp /run/maze-pe.XXXXXX 2>/dev/null || mktemp 2>/dev/null)" || return 1
    if objcopy -O binary --only-section="$2" "$1" "$_ps_t" 2>/dev/null; then
        cat "$_ps_t" 2>/dev/null
        _ps_rc=0
    else
        _ps_rc=1
    fi
    rm -f "$_ps_t"
    return "$_ps_rc"
}

# The kernel version a UKI carries (.uname); empty when it cannot be read.
maze_uki_uname() { maze_pe_section "$1" .uname | tr -d '\0' | maze_clean_word; }

# The signer's lock on file descriptor 9. The file is 0600: anyone who can open
# it, read-only included, can hold it, and an ordinary user could then stop
# every kernel update. The wait is limited for the same reason.
maze_lock() { # [quiet]
    mkdir -p /run/lock
    ( umask 077; : >> /run/lock/maze-sb-sign.lock )
    chmod 600 /run/lock/maze-sb-sign.lock 2>/dev/null || true
    exec 9>>/run/lock/maze-sb-sign.lock
    flock -n 9 && return 0
    [ "${1:-}" = quiet ] || echo "${0##*/}: another instance is running, waiting..." >&2
    flock -w "${MAZE_SB_LOCK_WAIT:-900}" 9 && return 0
    echo "${0##*/}: ERROR - /run/lock/maze-sb-sign.lock has been held by another process for too long (see: sudo fuser -v /run/lock/maze-sb-sign.lock)" >&2
    return 1
}

# Does kernel-install build UKIs here? kernel-install's own answer first: it
# knows the drop-ins (install.conf.d) as well.
maze_layout_is_uki() {
    _lu="$(kernel-install inspect 2>/dev/null | sed -n 's/^[[:space:]]*Layout:[[:space:]]*//p' | head -n 1)"
    [ -n "$_lu" ] && { [ "$_lu" = uki ]; return; }
    grep -qsE '^[[:space:]]*layout[[:space:]]*=[[:space:]]*uki' /etc/kernel/install.conf
}

# The kept previous version of a kernel (keep-kernel) shows up as
# /usr/lib/modules/<kver> while it runs. It is a way back, never the version
# that "linux" or "linux-lts" means.
maze_is_kept_mount() { # /usr/lib/modules/<kver>, no trailing slash
    mountpoint -q "$1" 2>/dev/null || return 1
    [ "$1" -ef "/usr/lib/modules/.maze-kept/${1##*/}" ]
}

# Version of the installed kernel package $1 (linux, linux-lts...): the newest
# one, kept versions left out. The signer and every tool that offers or pins a
# kernel must agree on this, or the menu starts another one than was chosen.
maze_kver_for_pkgbase() {
    _kp="$(for _p in /usr/lib/modules/*/pkgbase; do
               [ -r "$_p" ] || continue
               [ "$(cat "$_p")" = "$1" ] || continue
               _d="${_p%/pkgbase}"
               [ -f "$_d/vmlinuz" ] || continue
               maze_is_kept_mount "$_d" && continue
               printf '%s\n' "${_d##*/}"
           done | sort -V | tail -1)"
    [ -n "$_kp" ] || return 1
    printf '%s\n' "$_kp"
}

# Files a type #1 boot menu entry names under keys $2 (an ERE), one per line,
# as paths on ESP $1's file system.
maze_entry_files() { # esp conf keys
    tr '\r' '\n' < "$2" 2>/dev/null \
        | sed -nE "s/^[[:space:]]*($3)[[:space:]]+([^[:space:]].*)\$/\2/p" \
        | tr '\\' '/' | sed -e 's/[[:space:]]*$//' -e "s|^/*|$1/|"
}

# Menu entries (loader/entries/*.conf) that start one of OUR signed images and
# load further files beside it. The firmware and shim check the image, nobody
# checks those extra files, so such an entry runs foreign code under Maze's
# signature. Maze itself never writes entry files. One path per line.
maze_risky_entries() { # esp cert
    for _re in "$1"/loader/entries/*.conf; do
        [ -f "$_re" ] || continue
        [ -n "$(maze_entry_files "$1" "$_re" 'initrd|devicetree|devicetree-overlay|extra')" ] || continue
        maze_entry_files "$1" "$_re" 'linux|efi|uki' | while IFS= read -r _rf; do
            if maze_signed_by "$_rf" "$2"; then printf '%s\n' "$_re"; break; fi
        done
    done
}

# The kernel version the next start boots. maze-sb-sign writes it to
# $ESP/EFI/maze/default-kernel (maze-secureboot >= 3.0, boot menu); a machine
# still on the pre-3.0 chain has it next to its boot image instead.
maze_boot_kver() { # esp
    _bk=""
    [ -r "$1/EFI/maze/default-kernel" ] && _bk="$(maze_clean_word < "$1/EFI/maze/default-kernel" 2>/dev/null)"
    [ -n "$_bk" ] || { [ -r "$1/EFI/BOOT/grubx64.efi.maze-kver" ] \
        && _bk="$(maze_clean_word < "$1/EFI/BOOT/grubx64.efi.maze-kver" 2>/dev/null)"; }
    [ -n "$_bk" ] || return 1
    printf '%s\n' "$_bk"
}

# The UKI of kernel version $2 on ESP $1, whatever boot-counting suffix its
# name carries right now (<token>-<kver>.efi, <token>-<kver>+3.efi,
# <token>-<kver>+1-2.efi). Prints nothing when there is none.
maze_boot_uki() { # esp kver
    for _bu in "$1"/EFI/Linux/*-"$2".efi "$1"/EFI/Linux/*-"$2"+*.efi; do
        [ -f "$_bu" ] || continue
        printf '%s\n' "$_bu"
        return 0
    done
    return 1
}

# "maze" (shim -> systemd-boot menu in \EFI\maze) or "legacy" (shim -> one UKI
# as EFI/BOOT/grubx64.efi, before maze-secureboot 3.0). Root only.
maze_boot_layout() {
    _bl="$(tr -d '[:space:]' 2>/dev/null < /var/lib/maze-secureboot/layout)"
    case "$_bl" in maze|legacy) printf '%s\n' "$_bl" ;; *) printf 'legacy\n' ;; esac
}
