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
# mounted vfat file system; else the first that holds an EFI/ directory.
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
    for _fe in /efi /boot /boot/efi; do
        if [ -d "$_fe/EFI" ]; then
            printf '%s\n' "$_fe"
            return 0
        fi
    done
    return 1
}

# The kernel version the next start boots. maze-sb-sign writes it to
# $ESP/EFI/maze/default-kernel (maze-secureboot >= 3.0, boot menu); a machine
# still on the pre-3.0 chain has it next to its boot image instead.
maze_boot_kver() { # esp
    _bk=""
    [ -r "$1/EFI/maze/default-kernel" ] && _bk="$(tr -d '[:space:]' < "$1/EFI/maze/default-kernel" 2>/dev/null)"
    [ -n "$_bk" ] || { [ -r "$1/EFI/BOOT/grubx64.efi.maze-kver" ] \
        && _bk="$(tr -d '[:space:]' < "$1/EFI/BOOT/grubx64.efi.maze-kver" 2>/dev/null)"; }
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
    _bl="$(tr -d '[:space:]' < /var/lib/maze-secureboot/layout 2>/dev/null)"
    case "$_bl" in maze|legacy) printf '%s\n' "$_bl" ;; *) printf 'legacy\n' ;; esac
}
