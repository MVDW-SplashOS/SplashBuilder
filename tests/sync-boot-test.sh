#!/bin/bash
# sync_boot.sh on a loop image as the boot manager partition.
#   sudo tests/sync-boot-test.sh [SCRATCH_DIR]
set -e
here=$(cd "$(dirname "$0")/.." && pwd)
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
t=${1:-$(mktemp -d)}; mkdir -p "$t"
u=11111111-aaaa-bbbb-cccc-222222222222
fail() { echo "FAIL: $*" >&2; exit 1; }
loop=
cleanup() { umount "$t/bm" 2>/dev/null || true; [ -z "$loop" ] || losetup -d "$loop"; }
trap cleanup EXIT
truncate -s 64M "$t/bm.img"; mkfs.ext4 -q -F "$t/bm.img"
loop=$(losetup -f --show "$t/bm.img")
m() { mkdir -p "$t/bm"; mount "$loop" "$t/bm"; }
um() { umount "$t/bm"; }
# the way run.sh calls it: sourced, with errexit and pipefail on
run() { bash -c 'set -eo pipefail; source "$1"; sync_boot "$2" "$3" "$4"' - "$here/SplashBuilder/sync_boot.sh" "$t/root" "$loop" "$u"; }
is() { [ "$(cat "$t/bm/$1")" = "$2" ] || fail "$1 is not '$2'"; }

mkdir -p "$t/root/boot"
echo k2 > "$t/root/boot/vmlinuz-7.1.8-x"; echo i2 > "$t/root/boot/initramfs-7.1.8.img"
m
mkdir -p "$t"/bm/loader/entries "$t"/bm/splashos/7.1.8 "$t"/bm/debian/6
echo k1 > "$t/bm/splashos/7.1.8/linux"; echo i1 > "$t/bm/splashos/7.1.8/initrd"; echo deb > "$t/bm/debian/6/linux"
printf 'title   SplashOS\nlinux   /splashos/7.1.8/linux\ninitrd  /splashos/7.1.8/initrd\noptions root=UUID=%s ro quiet\n' $u > "$t/bm/loader/entries/splashos-0.0.1.conf"
sed 's/^title.*/title   SplashOS (debug)/' "$t/bm/loader/entries/splashos-0.0.1.conf" > "$t/bm/loader/entries/splashos-debug-0.0.1.conf"
printf 'title   Debian\nlinux   /debian/6/linux\ninitrd  /debian/6/linux\noptions root=UUID=%s ro\n' $u > "$t/bm/loader/entries/debian.conf"
um

run
m; is splashos/7.1.8/linux k2; is splashos/7.1.8/initrd i2
is splashos/7.1.8-previous/linux k1; is splashos/7.1.8-previous/initrd i1; is debian/6/linux deb
p=$t/bm/loader/entries/z-splashos-0.0.1-previous.conf
grep -qx 'title   SplashOS (previous kernel)' "$p" || fail "previous title"
grep -qx 'linux   /splashos/7.1.8-previous/linux' "$p" || fail "previous linux"
grep -qx 'initrd  /splashos/7.1.8-previous/initrd' "$p" || fail "previous initrd"
um

# the same build again must not push the good previous kernel out
run
m; is splashos/7.1.8-previous/linux k1; um
# the next kernel: previous moves up one
echo k3 > "$t/root/boot/vmlinuz-7.1.8-x"
run
m; is splashos/7.1.8/linux k3; is splashos/7.1.8-previous/linux k2; um
# another root, or no boot manager: untouched
echo k4 > "$t/root/boot/vmlinuz-7.1.8-x"
"$here/SplashBuilder/sync_boot.sh" "$t/root" "$loop" 99999999-0000-0000-0000-000000000000 | grep -q 'not copied' || fail "other root"
"$here/SplashBuilder/sync_boot.sh" "$t/root" "$t/nothing" "$u" | grep -q 'not copied' || fail "no partition"
m; is splashos/7.1.8/linux k3; um
echo "sync-boot-test: OK"
