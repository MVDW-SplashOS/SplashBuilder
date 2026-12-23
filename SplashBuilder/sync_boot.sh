#!/bin/bash
# Give the Splash Boot Manager the kernel and initramfs of the finished build.
#
# The boot manager does not start /boot of the SplashOS root: it kexecs its own
# copy, named by the BLS entry (loader/entries/*.conf) on its partition. When
# only the root was rebuilt, the old kernel kept starting with the new root's
# modules (seen as: no sound card, its modules did not fit the old kernel).
#
# sync_boot ROOT BM_DEVICE [ROOT_UUID]
#   Every entry that starts the root file system ROOT is on gets ROOT's kernel
#   and initramfs. The pair it had is kept in <dir>-previous, with an entry
#   "(previous kernel)". Nothing to do: no such partition, no such entry, or
#   the files are the same. Can also be run by itself, as root:
#   SplashBuilder/sync_boot.sh ROOT BM_DEVICE [ROOT_UUID]

sync_boot() (
	set -e
	root=$1 device=$2 uuid=${3:-}
	if [ ! -b "$device" ]; then
		echo "Boot manager: no partition $device, kernel not copied."
		exit 0
	fi
	[ -n "$uuid" ] || uuid=$(lsblk -no UUID "$(findmnt -nro SOURCE --target "$root")")
	[ -n "$uuid" ] || { echo "Boot manager: no UUID for $root" >&2; exit 1; }
	kernels=("$root"/boot/vmlinuz-*)
	initrds=("$root"/boot/initramfs-*.img)
	if [ ${#kernels[@]} != 1 ] || [ ${#initrds[@]} != 1 ] || [ ! -s "${kernels[0]}" ] || [ ! -s "${initrds[0]}" ]; then
		echo "Boot manager: expected one kernel and one initramfs in $root/boot" >&2
		exit 1
	fi

	# it can be mounted already (fstab of the build machine)
	# (|| true: findmnt fails when it is not, and run.sh has pipefail on)
	bm=$(findmnt -nro TARGET --source "$(readlink -f "$device")" | head -n1 || true)
	if [ -z "$bm" ]; then
		bm=$(mktemp -d)
		mount "$device" "$bm"
		trap 'umount "$bm" && rmdir "$bm"' EXIT
	fi

	sync_boot_entries "$bm" "$uuid" "${kernels[0]}" "${initrds[0]}"
	sync -f "$bm"
)

sync_boot_entries() {
	local bm=$1 uuid=$2 kernel=$3 initrd=$4 entry linux img dir previous found=0
	for entry in "$bm"/loader/entries/*.conf; do
		[ -f "$entry" ] || continue
		case "$entry" in *-previous.conf) continue ;; esac
		grep -qE "^options[[:space:]].*root=UUID=$uuid([[:space:]]|\$)" "$entry" || continue
		linux=$(awk '$1 == "linux" {print $2; exit}' "$entry")
		img=$(awk '$1 == "initrd" {print $2; exit}' "$entry")
		dir=$(dirname "$linux")
		# only the copies made for SplashOS (/splashos/<version>/)
		case "$dir" in /splashos/*-previous) continue ;; /splashos/?*) ;; *) continue ;; esac
		[ "$(dirname "$img")" = "$dir" ] || continue
		found=1
		if cmp -s "$kernel" "$bm$linux" && cmp -s "$initrd" "$bm$img"; then
			echo "Boot manager: $(basename "$entry") has this kernel already."
			continue
		fi
		previous=$dir-previous
		if [ -s "$bm$linux" ] && [ -s "$bm$img" ]; then
			rm -rf "$bm$previous.new"
			cp -a "$bm$dir" "$bm$previous.new"
			rm -rf "$bm$previous"
			mv "$bm$previous.new" "$bm$previous"
			# "z-": sorts last, and is not matched by the default in loader.conf
			sed -E -e "s#^title([[:space:]]+)(.*)#title\1\2 (previous kernel)#" \
				-e "s#$dir/#$previous/#" "$entry" \
				> "$bm/loader/entries/z-$(basename "$entry" .conf)-previous.conf"
		fi
		mkdir -p "$bm$dir"
		cp "$kernel" "$bm$linux.new"
		cp "$initrd" "$bm$img.new"
		sync -f "$bm"
		cmp "$kernel" "$bm$linux.new"
		cmp "$initrd" "$bm$img.new"
		mv -f "$bm$linux.new" "$bm$linux"
		mv -f "$bm$img.new" "$bm$img"
		echo "Boot manager: $(basename "$entry") starts the new kernel; the old one is kept as (previous kernel)."
	done
	[ "$found" = 1 ] || echo "Boot manager: no entry starts root UUID $uuid, kernel not copied."
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	[ $# -ge 2 ] || { echo "usage: $0 ROOT BM_DEVICE [ROOT_UUID]" >&2; exit 2; }
	sync_boot "$@"
fi
