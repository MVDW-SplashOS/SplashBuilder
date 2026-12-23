#!/bin/bash
#
# mkiso.sh - build the SplashOS live/installer ISO from a finished build
#
#   sudo ./mkiso.sh [--root DIR] [--bootmanager DIR] [--output FILE]
#                   [--work DIR] [--comp zstd|xz] [--label LABEL]
#
#   --root         the built SplashOS desktop root      (default /mnt/splashos)
#   --bootmanager  the built Splash Boot Manager root   (default /mnt/bootmanager)
#   --output       the ISO file      (default ./splashos-<version>-x86_64.iso)
#   --work         scratch directory (default /var/tmp/splashos-iso)
#   --comp         squashfs compression (default zstd; xz is ~10% smaller, slower)
#
# Host tools (Debian: apt install squashfs-tools xorriso mtools dosfstools
# grub-efi-amd64-bin): mksquashfs, xorriso, grub-mkstandalone, mkfs.vfat,
# mmd/mcopy. dracut runs inside --root (chroot).
#
# Result: a UEFI-bootable hybrid ISO (burn it, or `dd` it to a USB stick):
#
#   EFI El Torito image / GPT ESP   GRUB (standalone, menu embedded)
#   boot/vmlinuz, boot/initrd.img   the SplashOS kernel + a generic dracut
#                                   initramfs with dmsquash-live
#   LiveOS/squashfs.img             the SplashOS root, booted live (overlayfs)
#                                   and copied to disk by the installer
#   splashos/bootmanager.sqfs       the boot manager root for the installer
#
# The live boot (kernel option splashos.installer) runs splash-installer
# (SplashInstaller repo) instead of the login screen; it installs the two
# images with splashos-install. UEFI only - the boot manager is an EFI stub
# kernel. Secure Boot must be off (nothing is signed).

set -e

root=/mnt/splashos
bm=/mnt/bootmanager
output=
work=/var/tmp/splashos-iso
comp=zstd
label=SPLASHOS_LIVE

while [ $# -gt 0 ]; do
    case "$1" in
        --root) root=$2; shift ;;
        --bootmanager) bm=$2; shift ;;
        --output) output=$2; shift ;;
        --work) work=$2; shift ;;
        --comp) comp=$2; shift ;;
        --label) label=$2; shift ;;
        -h|--help) sed -n '2,/^set -e/p' "$0" | sed -n 's/^# \{0,1\}//p'; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

[ "$(id -u)" = 0 ] || die "run as root (sudo ./mkiso.sh)"
export PATH="$PATH:/usr/sbin:/sbin"
for t in python3 mksquashfs xorriso grub-mkstandalone mkfs.vfat mmd mcopy; do
    command -v "$t" >/dev/null || die "$t not found (apt install squashfs-tools xorriso mtools dosfstools grub-efi-amd64-bin)"
done
[ -d /usr/lib/grub/x86_64-efi ] || die "GRUB x86_64-efi modules missing (apt install grub-efi-amd64-bin)"
[ -x "$root/usr/bin/dracut" ] || [ -x "$root/usr/sbin/dracut" ] || die "$root does not look like a SplashOS root (no dracut)"
[ -x "$root/usr/bin/splash-installer" ] || die "$root has no splash-installer (build the splash_installer package)"
[ -d "$bm/loader" ] || [ -x "$bm/sbin/init" ] || die "$bm does not look like a boot manager root"

version=$(. "$root/etc/os-release" 2>/dev/null; echo "${VERSION_ID:-dev}")
[ -n "$output" ] || output="$PWD/splashos-$version-x86_64.iso"
kernel=$(ls "$root"/boot/vmlinuz-* 2>/dev/null | head -n1)
kver=$(basename "$(ls -d "$root"/lib/modules/* | head -n1)")
[ -r "$kernel" ] || die "no kernel in $root/boot"
[ -r "$(ls "$bm"/boot/vmlinuz-* 2>/dev/null | head -n1)" ] || die "no kernel in $bm/boot"

echo "SplashOS $version, kernel $kver"
echo "  root:         $root"
echo "  boot manager: $bm"
echo "  output:       $output"

rm -rf "$work"
mkdir -p "$work/iso/boot" "$work/iso/LiveOS" "$work/iso/splashos" "$work/iso/EFI/BOOT"

# ---------------------------------------------------------------------------
step "Live initramfs (dracut dmsquash-live, generic)"
# ---------------------------------------------------------------------------
cleanup_chroot() {
    for m in sys proc dev/pts dev; do
        mountpoint -q "$root/$m" && umount "$root/$m"
    done
    return 0
}
trap cleanup_chroot EXIT
for m in dev dev/pts proc sys; do
    mountpoint -q "$root/$m" || mount --bind "/$m" "$root/$m"
done
chroot "$root" /usr/bin/env -i PATH=/usr/bin:/usr/sbin HOME=/root \
    dracut --force --no-hostonly --add "dmsquash-live" \
           --kver "$kver" /tmp/splashos-live-initrd.img
mv "$root/tmp/splashos-live-initrd.img" "$work/iso/boot/initrd.img"
cleanup_chroot
trap - EXIT
cp "$kernel" "$work/iso/boot/vmlinuz"

# ---------------------------------------------------------------------------
step "SplashOS root -> LiveOS/squashfs.img"
# ---------------------------------------------------------------------------
# Mount points stay (empty); runtime/build leftovers go, and so do the
# compilers (SplashBuilder/build-only.txt; $root itself keeps them).
utils=$(cd "$(dirname "$0")" && pwd)/SplashBuilder
python3 -I "$utils/utils/image_excludes.py" "$root" "$utils/build-only.txt" "$work/build-only" --wildcards "$work/build-only.wild"
mksquashfs "$root" "$work/iso/LiveOS/squashfs.img" \
    -comp "$comp" -b 1M -noappend -xattrs -no-progress -quiet \
    -wildcards -ef "$work/build-only.wild" -e \
        'proc/*' 'sys/*' 'dev/*' 'run/*' 'tmp/*' 'var/tmp/*' \
        'lost+found' 'root/kernel-old' 'boot/initramfs-*.img.old' \
        '.build_*'

# ---------------------------------------------------------------------------
step "Boot manager root -> splashos/bootmanager.sqfs"
# ---------------------------------------------------------------------------
# Leave out the build machine's boot tree (the installer writes its own
# loader/ + kernel snapshots) and what the boot manager never uses at
# runtime: compilers, headers, static libraries, documentation.
mksquashfs "$bm" "$work/iso/splashos/bootmanager.sqfs" \
    -comp "$comp" -b 1M -noappend -xattrs -no-progress -quiet \
    -wildcards -e \
        'proc/*' 'sys/*' 'dev/*' 'run/*' 'tmp/*' 'var/tmp/*' 'lost+found' \
        'loader' 'splashos' 'debian' \
        'usr/libexec/gcc' 'usr/lib/gcc' 'usr/lib/rustlib' 'usr/include' \
        'usr/lib/*.a' 'usr/lib64/*.a' \
        'usr/share/doc' 'usr/share/man' 'usr/share/info' 'usr/share/gtk-doc'

# ---------------------------------------------------------------------------
step "GRUB (EFI) boot menu"
# ---------------------------------------------------------------------------
live="root=live:CDLABEL=$label rd.live.image rd.live.overlay.overlayfs=1 splashos.installer"
cat > "$work/grub.cfg" << EOF
# SplashOS live/installer ISO - embedded in BOOTX64.EFI
search --no-floppy --set=root --label $label
insmod all_video
set default=0
set timeout_style=hidden
set timeout=2
menuentry "Install SplashOS $version" {
    linux /boot/vmlinuz $live quiet loglevel=3 vt.global_cursor_default=0 splashos.bootlogo
    initrd /boot/initrd.img
}
menuentry "Install SplashOS $version (safe graphics)" {
    linux /boot/vmlinuz $live nomodeset quiet loglevel=3
    initrd /boot/initrd.img
}
menuentry "Install SplashOS $version (debug: boot messages, shell on tty9)" {
    linux /boot/vmlinuz $live systemd.show_status=1 systemd.debug-shell=1
    initrd /boot/initrd.img
}
menuentry "UEFI Firmware Settings" {
    fwsetup
}
EOF
grub-mkstandalone -O x86_64-efi -o "$work/iso/EFI/BOOT/BOOTX64.EFI" \
    --modules="part_gpt part_msdos fat iso9660 search search_label all_video efi_gop gfxterm linux normal echo test" \
    --locales= --fonts= --themes= \
    "boot/grub/grub.cfg=$work/grub.cfg"

# FAT image for El Torito / the appended GPT ESP (firmware reads FAT only)
efi_kb=$(( ($(stat -c %s "$work/iso/EFI/BOOT/BOOTX64.EFI") / 1024) + 2048 ))
mkfs.vfat -C -n SPLASHEFI "$work/efiboot.img" "$efi_kb" >/dev/null
mmd -i "$work/efiboot.img" ::/EFI ::/EFI/BOOT
mcopy -i "$work/efiboot.img" "$work/iso/EFI/BOOT/BOOTX64.EFI" ::/EFI/BOOT/

# ---------------------------------------------------------------------------
step "ISO image"
# ---------------------------------------------------------------------------
# Hybrid: the El Torito EFI image for optical drives, the same FAT image as
# a GPT ESP for USB sticks; -partition_offset 16 puts the ISO9660 file
# system in partition 1 so CDLABEL= also resolves on a USB stick.
rm -f "$output"
xorriso -as mkisofs \
    -iso-level 3 -full-iso9660-filenames -joliet -joliet-long -rational-rock \
    -volid "$label" -appid "SplashOS $version" -publisher "SplashOS" \
    -partition_offset 16 \
    -append_partition 2 C12A7328-F81F-11D2-BA4B-00A0C93EC93B "$work/efiboot.img" \
    -appended_part_as_gpt \
    -e --interval:appended_partition_2:all:: -no-emul-boot \
    -output "$output" "$work/iso"

(cd "$(dirname "$output")" && sha256sum "$(basename "$output")" > "$(basename "$output").sha256")
rm -rf "$work"
echo
echo "Done: $output ($(du -h "$output" | cut -f1))"
echo "Write it to a USB stick:  sudo dd if=$output of=/dev/sdX bs=4M oflag=direct status=progress"
