#!/bin/bash
# mkupdate.sh round trip: three image generations of a small root; every
# patch, applied the way the Splash Boot Manager does (copy of the old
# image, removed paths deleted, patch unpacked over it), must give exactly
# the full image: content, modes, owners, symlinks, xattrs.
#
#   sudo tests/mkupdate-test.sh [SCRATCH_DIR]
set -e
here=$(cd "$(dirname "$0")/.." && pwd)
t=${1:-$(mktemp -d)}
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
rm -rf "$t/root" "$t/repo" "$t/work" "$t/check"
mkdir -p "$t"
fail() { echo "FAIL: $*" >&2; exit 1; }
root=$t/root
r() { mkdir -p "$(dirname "$root/$1")"; printf '%s' "$2" > "$root/$1"; }

publish() {
    "$here/mkupdate.sh" --root "$root" --repo "$t/repo" --work "$t/work" --version "$1" --keep 3 --patches 2 --notes "gen $1" > "$t/log-$1" 2>&1 \
        || { cat "$t/log-$1"; fail "mkupdate $1"; }
}

# generation 1
r etc/os-release $'NAME="SplashOS"\nVERSION_ID="dev-0.0.1"\nPRETTY_NAME="SplashOS DEV"\n'
r boot/vmlinuz-7.1.8 kernel1
r boot/initramfs-7.1.8.img initrd1
r usr/bin/a "aaa"
r usr/bin/mode "m"
r usr/bin/owner "o"
r usr/bin/turns-into-dir "file"
r usr/lib/gone/z "z"
r usr/share/same "same"
r proc/1/status "excluded"
# a compiler, in the first image still because that build has no file lists
r usr/bin/gcc "compiler"; r usr/libexec/gcc/cc1 "compiler"; r usr/include/a.h "header"
ln -s gcc "$root/usr/bin/cc"
r 'usr/share/odd [x]*/gcc' "compiler"; r 'usr/share/odd [x]*/other' "stays"; r 'usr/share/odd x/gcc' "stays"
head -c 2000000 /dev/urandom > "$root/usr/share/big"
ln -s a "$root/usr/bin/link"
ln -s a "$root/usr/bin/retarget"
mkdir -p "$root/lost+found"
setx() { python3 -I -c 'import os,sys; os.setxattr(sys.argv[1], "user.splash", sys.argv[2].encode())' "$1" "$2"; }
setx "$root/usr/bin/a" one 2>/dev/null && xattr=1 || xattr=0
publish 1

# generation 2
r boot/vmlinuz-7.2.0 kernel2; rm "$root/boot/vmlinuz-7.1.8"
r usr/bin/a "aaaa"
chmod 755 "$root/usr/bin/mode"
chown 1000:1000 "$root/usr/bin/owner"
rm "$root/usr/bin/turns-into-dir"; r usr/bin/turns-into-dir/inner "dir now"
rm -r "$root/usr/lib/gone"
r usr/lib/new/deep/file "new"
ln -sfn mode "$root/usr/bin/retarget"
touch -d '2001-01-01' "$root/usr/share/same"   # only the mtime: no change
[ $xattr = 0 ] || { setx "$root/usr/bin/a" two; setx "$root/usr/share/same" only-xattr; }
# from here on it is left out
mkdir -p "$root/.build_db/files"
printf '%s\n' /usr/bin /usr/bin/gcc /usr/bin/cc /usr/libexec/gcc/cc1 '/usr/share/odd [x]*/gcc' > "$root/.build_db/files/gcc.1.0"
printf '%s\n' /usr/bin /usr/bin/a > "$root/.build_db/files/other.1.0"
publish 2
[ -f "$root/usr/bin/gcc" ] && [ -f "$root/usr/include/a.h" ] || fail "the build root lost its compiler"

# generation 3
r usr/bin/a "a3"
rm -r "$root/usr/bin/turns-into-dir"; r usr/bin/turns-into-dir "file again"
r usr/lib/new/deep/file2 "more"
publish 3

d=$t/repo/dev-0.0.1
grep -q '^IMAGE_VERSION="3"$' "$root/etc/os-release" || fail "root not stamped"
[ -f "$d/3/splashos.sqfs" ] && [ -f "$d/3/from-1.patch" ] && [ -f "$d/3/from-2.patch" ] || fail "missing files: $(ls -R "$d")"
[ ! -e "$d/3/from-0.patch" ] || fail "patch from nothing"
python3 -I - "$d" <<'EOF' || fail "manifest"
import json, sys, hashlib, os
d = sys.argv[1]
m = json.load(open(f"{d}/latest.json"))
assert m["version"] == "3" and m["name"] == "SplashOS DEV (3)" and m["notes"] == "gen 3", m
assert m["url"] == "3/splashos.sqfs", m
assert [p["from"] for p in m["patches"]] == ["1", "2"], m
for e in [m] + m["patches"]:
    data = open(f"{d}/{e['url']}", "rb").read()
    assert hashlib.sha256(data).hexdigest() == e["sha256"] and len(data) == e["size"], e["url"]
    assert e["size"] < m["size"] or e is m, "patch not smaller"
EOF

# apply each patch like the boot manager and compare with the full image
c=$t/check
mkdir -p "$c"
unsquashfs -q -n -d "$c/full" "$d/3/splashos.sqfs" >/dev/null
[ ! -e "$c/full/proc/1" ] && [ -d "$c/full/proc" ] || fail "excludes"
for p in usr/bin/gcc usr/bin/cc usr/libexec usr/include 'usr/share/odd [x]*/gcc' .build_db; do
    [ ! -e "$c/full/$p" ] && [ ! -L "$c/full/$p" ] || fail "$p is in the image"
done
[ -f "$c/full/usr/share/odd [x]*/other" ] && [ -f "$c/full/usr/share/odd x/gcc" ] || fail "too much left out"
for old in 1 2; do
    unsquashfs -q -n -d "$c/old$old" "$d/$old/splashos.sqfs" >/dev/null
    mkdir "$c/new$old"
    for e in "$c/old$old"/* "$c/old$old"/.[!.]*; do [ -e "$e" ] || [ -L "$e" ] && cp -a --reflink=auto "$e" "$c/new$old/"; done
    unsquashfs -cat "$d/3/from-$old.patch" .splash-delta/removed | while IFS= read -r -d '' p; do rm -rf "${c:?}/new$old/$p"; done
    unsquashfs -q -n -f -d "$c/new$old" "$d/3/from-$old.patch" >/dev/null
    rm -rf "$c/new$old/.splash-delta"
    [ "$old" != 1 ] || [ -f "$c/old1/usr/bin/gcc" ] || fail "the first image has no compiler to remove"
    # the comparison sees differences (the old image is not the new one)
    [ -n "$(rsync -n -i -rlpgoDcX --delete "$c/full/" "$c/old$old/" | grep -v '^\.d')" ] || fail "compare is blind"
    out=$(rsync -n -i -rlpgoDcX --delete "$c/full/" "$c/new$old/" | grep -v '^\.d' || true)
    [ -z "$out" ] || fail "patch from $old differs from the full image:
$out"
    [ "$(stat -c %U "$c/new$old/usr/bin/owner")" != root ] || fail "owner"
    echo "patch from $old: $(stat -c %s "$d/3/from-$old.patch") bytes, full image $(stat -c %s "$d/3/splashos.sqfs"); applies exactly"
done
unsquashfs -cat "$d/3/from-1.patch" .splash-delta/info | grep -qx 'from=1' || fail "info"
unsquashfs -l "$d/3/from-2.patch" | grep -q usr/share/same && fail "an mtime-only change is in the patch"
[ $xattr = 0 ] || unsquashfs -l "$d/2/from-1.patch" | grep -q usr/share/same || fail "an xattr-only change is not in the patch"
unsquashfs -l "$d/3/from-2.patch" | grep -q usr/share/big && fail "unchanged big file in the patch"

# --keep: a fourth image drops the first
publish 4
[ ! -e "$d/1" ] && [ -f "$d/4/from-2.patch" ] && [ -f "$d/4/from-3.patch" ] || fail "keep: $(ls "$d")"
# refusals
"$here/mkupdate.sh" --root "$root" --repo "$t/repo" --work "$t/work" --version 4 >/dev/null 2>&1 && fail "same version twice"
"$here/mkupdate.sh" --root "$root" --repo "$t/repo" --work "$t/work" --version 'a/b' >/dev/null 2>&1 && fail "bad version"
"$here/mkupdate.sh" --root "$t/nothing" --repo "$t/repo" >/dev/null 2>&1 && fail "no root"
echo "mkupdate: all checks passed (xattrs checked: $xattr)"
