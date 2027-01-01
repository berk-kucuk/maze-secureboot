#!/bin/sh
# shellcheck disable=SC2016  # stand-in scripts and patterns are expanded later
# maze-boot-check must not call a rollback, or the undo of one, that waits for
# its restart a machine that will not start. Runs the check's own code for that
# with stand-ins for btrfs and findmnt.
set -eu
cd "$(dirname "$0")/.."
W="$(mktemp -d)"; export W
trap 'rm -r -- "$W"' EXIT
mkdir -p "$W/bin" "$W/snap/5/snapshot/usr/lib/systemd"
printf '#!/bin/sh\ncase "$*" in *FSTYPE*) echo btrfs ;; *) echo "rw,subvolid=$(cat "$W/cur"),subvol=/x" ;; esac\n' > "$W/bin/findmnt"
cat > "$W/bin/btrfs" <<'F'
#!/bin/sh
case "$2" in
    get-default) echo "ID $(cat "$W/def") gen 1" ;;
    subvolid-resolve) case "$3" in 256) echo @ ;; 266) echo "@/.snapshots/5/snapshot" ;; *) exit 1 ;; esac ;;
esac
F
chmod +x "$W/bin/findmnt" "$W/bin/btrfs"
: > "$W/snap/5/snapshot/usr/lib/systemd/systemd"; chmod +x "$W/snap/5/snapshot/usr/lib/systemd/systemd"
{ echo 'set -u; ESP=x; maze_boot_kver() { echo 7.2.0; }'
  sed -n '/^staged_rollback_root()/,/^STAGED=""/p' maze-secureboot/usr/bin/maze-boot-check
  sed -n '/^STAGED=""/,/^fi$/p' maze-secureboot/usr/bin/maze-boot-check | tail -n +2
  sed -n '/^if \[ -n "$_cur_id" \]/,/^fi$/p' maze-secureboot/usr/bin/maze-boot-check
  echo 'echo "${STAGED:-none}"'; } | sed "s|/\.snapshots/\([.\$]\)|$W/snap/\1|g" > "$W/t"
FAILED=0
t() { # name running default expected
    echo "$2" > "$W/cur"; echo "$3" > "$W/def"
    _g="$(PATH="$W/bin:$PATH" sh "$W/t")"
    if [ "$_g" = "$4" ]; then echo "ok    $1"; else echo "FAIL  $1: got '$_g'"; FAILED=1; fi
}
P="$W/snap/.maze-rollback-previous-default"; U="$W/snap/.maze-rollback-undo"
t "nothing waits" 256 256 none
t "a changed default without a record" 256 266 none
echo 256 > "$P"
t "a rollback waits" 256 266 rollback
t "a record cannot excuse the top level" 256 5 none
rm "$P"
t "an undo without a record" 266 256 none
echo "266 256 7.2.0" > "$U"
t "an undo waits" 266 256 undo
t "after the restart nothing waits" 256 256 none
t "the record is about another root" 256 266 none
echo "266 256 7.1.0" > "$U"
t "another kernel became the default since" 266 256 none
echo "266 999 7.2.0" > "$U"
t "the root to return to is gone" 266 999 none
exit "$FAILED"
