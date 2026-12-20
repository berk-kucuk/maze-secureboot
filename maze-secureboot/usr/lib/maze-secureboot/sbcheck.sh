# Managed by Maze Linux (maze-secureboot). Sourced, not run.
#
# maze_signed_by IMAGE CERT
#   True only when IMAGE carries exactly ONE Authenticode signature, made with
#   the private key of CERT, over IMAGE's current bytes.
#
# WHY NOT `sbverify --cert CERT IMAGE` ALONE
# ------------------------------------------
# sbverify accepts a signature whose chain it cannot complete. An image signed
# by ANY key whose certificate comes with an intermediate CA (leaf + CA in the
# signature, root left out) verifies "OK" against an unrelated --cert — tested
# with sbsigntools 0.9.5 / OpenSSL 4.1: a throw-away "evil root -> evil
# intermediate -> evil leaf" signature passes `sbverify --cert MOK.crt`, and so
# does every Microsoft-signed shim.
#
# maze-sb-sign used that answer as "this image is ours": a UKI planted on the
# (unencrypted) ESP and signed that way was accepted without a trust record and
# then re-signed with the machine key as grubx64.efi — exactly the bypass the
# trust list exists to stop. So three facts are checked, and all must hold:
#   1. sbverify: the signature's image digest matches IMAGE's bytes;
#   2. exactly one signature, so 1. and 3. are about the same signature;
#   3. OpenSSL, told to use CERT and nothing the signature carries
#      (-nointern), finds CERT as the signer and verifies the signature with
#      its public key. Without CERT's private key this cannot be forged.
maze_signed_by() {
    [ -f "$1" ] && [ -r "$2" ] || return 1
    command -v sbverify >/dev/null 2>&1 && command -v sbattach >/dev/null 2>&1 \
        && command -v openssl >/dev/null 2>&1 || return 1
    # Subshells: sbverify can crash on a truncated image, and the shell's own
    # "Segmentation fault" notice would otherwise leak past the redirect.
    (sbverify --cert "$2" "$1") >/dev/null 2>&1 || return 1
    [ "$( (sbverify --list "$1") 2>/dev/null | grep -c '^signature [0-9]')" = 1 ] || return 1
    _msb_d="$(mktemp -d 2>/dev/null)" || return 1
    if (sbattach --detach "$_msb_d/sig" "$1") >/dev/null 2>&1 \
       && openssl smime -verify -inform DER -in "$_msb_d/sig" -nointern \
              -certfile "$2" -noverify -out /dev/null >/dev/null 2>&1; then
        rm -rf "$_msb_d"
        return 0
    fi
    rm -rf "$_msb_d"
    return 1
}

# maze_uki_ours IMAGE CERT [TRUST_DB]
#   True when IMAGE in EFI/Linux is one of THIS Maze install's boot images:
#   signed with CERT's key, or a build kernel-install made here (its sha256 is
#   in the trust list) that is not signed yet.
#
#   EFI/Linux is shared by every system on the ESP (Boot Loader Spec): another
#   Linux puts its UKIs there too. Those are neither pruned, nor dropped, nor
#   reported as broken Maze images — the file name cannot tell them apart (the
#   entry token can be a machine id, an image id or the distribution's ID), the
#   signature and the build record can.
maze_uki_ours() {
    [ -f "$1" ] || return 1
    _mo_db="${3:-/var/lib/maze-secureboot/trusted-ukis}"
    if [ -s "$_mo_db" ]; then
        _mo_s="$(sha256sum "$1" 2>/dev/null | cut -d' ' -f1)"
        if [ -n "$_mo_s" ] && awk -v s="$_mo_s" '$1 == s { f = 1 } END { exit !f }' "$_mo_db" 2>/dev/null; then
            return 0
        fi
    fi
    maze_signed_by "$1" "$2"
}

