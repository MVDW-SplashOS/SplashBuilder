#!/bin/bash
# Broken shared-library check for the built system.
#
# libcheck_scan OUT
#   Lists (into OUT, sorted) every ELF file under /usr in the target root
#   that has a NEEDED library the dynamic loader cannot find ("not found" in
#   ldd). Runs ldd inside the target root, so the system's own loader and
#   library paths are used.
#
# After an incremental update, files that are broken now but were not
# after the previous build point at packages that must be rebuilt (a
# library changed its soname or was uninstalled); run.sh rebuilds their
# owners (build_plan.py owners).

libcheck_scan() {
	local out=$1 root=$splash_partition_root mounted_dev=0 mounted_proc=0
	if ! mountpoint -q "$root/dev"; then
		mount --bind /dev "$root/dev" && mounted_dev=1
	fi
	if ! mountpoint -q "$root/proc"; then
		mount -t proc proc "$root/proc" && mounted_proc=1
	fi

	/usr/sbin/chroot "$root" /usr/bin/env -i PATH=/usr/bin:/usr/sbin LC_ALL=C /bin/bash -c '
		find /usr/bin /usr/sbin /usr/lib /usr/libexec -xdev \
			\( -path /usr/lib/firmware -o -path /usr/lib/modules \) -prune -o \
			-type f \( -perm /111 -o -name "*.so" -o -name "*.so.*" \) -print0 2>/dev/null |
		xargs -0 -r -n 64 ldd /dev/null 2>/dev/null |
		awk "/^\\/.*:\$/ { f = substr(\$0, 1, length(\$0) - 1); next }
		     /=> not found/ && f != \"\" { print f }"
	' | sort -u > "$out" || true

	[ "$mounted_proc" = 1 ] && umount "$root/proc"
	[ "$mounted_dev" = 1 ] && umount "$root/dev"
	return 0
}
