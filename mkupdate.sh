#!/bin/bash
# Publish a SplashOS system update: the full root image plus patches from
# the previous images, laid out the way the update server serves them.
#
#   sudo ./mkupdate.sh [--root DIR] [--repo DIR] [--version V] [--patches N]
#                      [--keep N] [--notes TEXT] [--comp zstd|xz]
#                      [--work DIR] [--upload sftp://USER@HOST[:PORT]/PATH]
#                      [--key FILE]
#
#   --root     the built SplashOS desktop root           (default /mnt/splashos)
#   --repo     local copy of the update tree            (default ./updates)
#   --version  IMAGE_VERSION of the new image           (default YYYYMMDD.N)
#   --patches  patches from this many previous images   (default 2)
#   --keep     images kept in --repo (and on the server) (default 3)
#   --notes    release notes shown in Settings
#   --comp     squashfs compression                     (default zstd)
#   --work     scratch directory                        (default /var/tmp/splashos-update)
#   --upload   publish --repo's distro tree there over SFTP (key auth, e.g.
#              sftp://deploy@iloot.it:221/var/www/splashos_syspkg/update)
#   --key      SSH private key for --upload (default: the caller's keys)
#
# The tree (in --repo and at https://syspkg.splashos.com/update):
#
#   <VERSION_ID>/latest.json                      manifest Settings reads
#   <VERSION_ID>/<IMAGE_VERSION>/splashos.sqfs    full image
#   <VERSION_ID>/<IMAGE_VERSION>/from-<OLD>.patch only what changed since OLD
#
# The new IMAGE_VERSION is written into --root's /etc/os-release first:
# build the ISO (mkiso.sh) after this, so installed systems know which
# image they run and get patches. A patch that is not smaller than the
# full image is left out. Needs: mksquashfs, unsquashfs, python3, sha256sum
# (sftp for --upload).
set -e

root=/mnt/splashos
repo=$PWD/updates
version=
patches=2
keep=3
notes=
comp=zstd
work=/var/tmp/splashos-update
upload=
key=
here=$(cd "$(dirname "$0")" && pwd)

while [ $# -gt 0 ]; do
    case "$1" in
        --root) root=$2; shift ;;
        --repo) repo=$2; shift ;;
        --version) version=$2; shift ;;
        --patches) patches=$2; shift ;;
        --keep) keep=$2; shift ;;
        --notes) notes=$2; shift ;;
        --comp) comp=$2; shift ;;
        --work) work=$2; shift ;;
        --upload) upload=$2; shift ;;
        --key) key=$2; shift ;;
        -h|--help) sed -n '2,/^set -e/p' "$0" | sed -n 's/^# \{0,1\}//p'; exit 0 ;;
        *) echo "unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
    shift
done

die() { echo "ERROR: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

# What the image leaves out (keep in step with mkiso.sh's root squashfs):
# mount points stay (empty); runtime and build leftovers go.
EXCLUDES=('proc/*' 'sys/*' 'dev/*' 'run/*' 'tmp/*' 'var/tmp/*'
          'lost+found' 'root/kernel-old' 'boot/initramfs-*.img.old'
          '.build_*')  # builder state, logs and the incremental-build record
# and the compilers: SplashBuilder/build-only.txt. Only the image is without
# them, --root is not touched, so run.sh update can go on building there.

[ "$(id -u)" = 0 ] || die "run as root (the image keeps file ownership)"
for t in mksquashfs unsquashfs python3 sha256sum; do
    command -v "$t" >/dev/null || die "$t not found (apt install squashfs-tools python3)"
done
[ -z "$upload" ] || command -v sftp >/dev/null || die "sftp not found (apt install openssh-client)"
[ -z "$key" ] || [ -r "$key" ] || die "--key $key: not readable"
case "$patches$keep" in *[!0-9]*) die "--patches and --keep take a number" ;; esac
[ "$keep" -gt "$patches" ] || die "--keep must be more than --patches (patches are made from kept images)"
osr=$root/etc/os-release
[ -r "$osr" ] || die "$root has no /etc/os-release"
distro=$(. "$osr"; echo "$VERSION_ID")
[ -n "$distro" ] || die "$osr has no VERSION_ID"
ls "$root"/boot/vmlinuz-* >/dev/null 2>&1 || die "no kernel in $root/boot"
ls "$root"/boot/initramfs-* >/dev/null 2>&1 || die "no initramfs in $root/boot"

dir=$repo/$distro
mkdir -p "$dir"
if [ -z "$version" ]; then
    n=1
    while [ -e "$dir/$(date -u +%Y%m%d).$n" ]; do n=$((n + 1)); done
    version=$(date -u +%Y%m%d).$n
fi
case "$version" in *[!A-Za-z0-9._-]*|'') die "--version may only use A-Z a-z 0-9 . _ -" ;; esac
[ ! -e "$dir/$version" ] || die "$dir/$version already exists"

# earlier images, oldest first (version order)
mapfile -t previous < <(cd "$dir" && for d in */; do d=${d%/}; [ -f "$d/splashos.sqfs" ] && echo "$d"; done | sort -V)
# the last --patches of them (${a[@]: -N} is empty when there are fewer)
start=$(( ${#previous[@]} > patches ? ${#previous[@]} - patches : 0 ))
from=("${previous[@]:$start}")

echo "SplashOS $distro, image $version"
echo "  root:    $root"
echo "  repo:    $dir"
echo "  patches: ${from[*]:-none}"

out=$dir/$version
rm -rf "$work"
mkdir -p "$work" "$out.tmp"
cleanup() { rm -rf "$work" "$out.tmp"; }
trap cleanup EXIT

# ---------------------------------------------------------------------------
step "Stamping IMAGE_VERSION=$version"
# ---------------------------------------------------------------------------
if grep -q '^IMAGE_VERSION=' "$osr"; then
    sed -i --follow-symlinks "s/^IMAGE_VERSION=.*/IMAGE_VERSION=\"$version\"/" "$osr"
else
    echo "IMAGE_VERSION=\"$version\"" >> "$(readlink -f "$osr")"
fi
name=$(. "$osr"; echo "${PRETTY_NAME:-SplashOS $distro}")

# ---------------------------------------------------------------------------
step "Full image -> $version/splashos.sqfs"
# ---------------------------------------------------------------------------
python3 -I "$here/SplashBuilder/utils/image_excludes.py" "$root" "$here/SplashBuilder/build-only.txt" \
    "$work/build-only" --wildcards "$work/build-only.wild"
# (-e takes all that follows: -ef must come first)
mksquashfs "$root" "$out.tmp/splashos.sqfs" \
    -comp "$comp" -b 1M -noappend -xattrs -no-progress -quiet \
    -wildcards -ef "$work/build-only.wild" -e "${EXCLUDES[@]}"
full_size=$(stat -c %s "$out.tmp/splashos.sqfs")

excl=(--exclude-from "$work/build-only")
for e in "${EXCLUDES[@]}"; do excl+=(--exclude "$e"); done
made=()
for old in "${from[@]}"; do
    # -------------------------------------------------------------------
    step "Patch from $old"
    # -------------------------------------------------------------------
    unsquashfs -q -n -d "$work/old" "$dir/$old/splashos.sqfs" >/dev/null
    python3 -I "$here/SplashBuilder/utils/splash_delta.py" "$work/old" "$root" "$work/delta" "${excl[@]}"
    printf 'from=%s\nto=%s\nname=%s\n' "$old" "$version" "$name" > "$work/delta/.splash-delta/info"
    mksquashfs "$work/delta" "$out.tmp/from-$old.patch" \
        -comp "$comp" -b 1M -noappend -xattrs -no-progress -quiet
    rm -rf "$work/old" "$work/delta"
    size=$(stat -c %s "$out.tmp/from-$old.patch")
    if [ "$size" -ge "$full_size" ]; then
        echo "  not smaller than the full image: left out"
        rm "$out.tmp/from-$old.patch"
    else
        echo "  $((size / 1048576)) MiB (full image $((full_size / 1048576)) MiB)"
        made+=("$old")
    fi
done
mv "$out.tmp" "$out"

# ---------------------------------------------------------------------------
step "Manifest -> latest.json"
# ---------------------------------------------------------------------------
python3 -I - "$dir" "$version" "$name" "$notes" "${made[@]}" <<'EOF'
import hashlib, json, os, sys
d, version, name, notes, olds = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5:]
def entry(rel):
    h = hashlib.sha256()
    with open(os.path.join(d, rel), "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return {"url": rel, "sha256": h.hexdigest(), "size": os.path.getsize(os.path.join(d, rel))}
m = {"version": version, "name": f"{name} ({version})", **entry(f"{version}/splashos.sqfs"), "notes": notes,
     "patches": [{"from": o, **entry(f"{version}/from-{o}.patch")} for o in olds]}
with open(os.path.join(d, "latest.json.new"), "w") as f:
    json.dump(m, f, indent=2)
    f.write("\n")
os.replace(os.path.join(d, "latest.json.new"), os.path.join(d, "latest.json"))
EOF
cat "$dir/latest.json"

# ---------------------------------------------------------------------------
step "Keeping the last $keep images"
# ---------------------------------------------------------------------------
mapfile -t all < <(cd "$dir" && for d in */; do d=${d%/}; [ -f "$d/splashos.sqfs" ] && echo "$d"; done | sort -V)
stale=("${all[@]:0:$(( ${#all[@]} > keep ? ${#all[@]} - keep : 0 ))}")
for s in "${stale[@]}"; do
    echo "  removing $s"
    rm -rf "${dir:?}/$s"
done

if [ -n "$upload" ]; then
    # -------------------------------------------------------------------
    step "Upload -> $upload/$distro"
    # -------------------------------------------------------------------
    rest=${upload#sftp://}
    [ "$rest" != "$upload" ] || die "--upload takes sftp://USER@HOST[:PORT]/PATH"
    hostport=${rest%%/*}
    path=/${rest#*/}
    host=${hostport%:*}
    port=22
    [ "$host" = "$hostport" ] || port=${hostport##*:}
    {
        echo "-mkdir $path"
        echo "-mkdir $path/$distro"
        echo "-mkdir $path/$distro/$version"
        for f in "$out"/*; do echo "put \"$f\" \"$path/$distro/$version/$(basename "$f")\""; done
        # the manifest last: clients never see it before the files it names
        echo "put \"$dir/latest.json\" \"$path/$distro/latest.json.new\""
        echo "-rm \"$path/$distro/latest.json\""
        echo "rename \"$path/$distro/latest.json.new\" \"$path/$distro/latest.json\""
        for s in "${stale[@]}"; do
            echo "-rm \"$path/$distro/$s/*\""
            echo "-rmdir \"$path/$distro/$s\""
        done
    } > "$work/sftp.batch"
    # as the user who called sudo: their SSH keys and known_hosts
    as=()
    [ -z "$SUDO_USER" ] || as=(sudo -u "$SUDO_USER")
    chmod a+r "$work/sftp.batch"
    ssh_opts=(-o BatchMode=yes)
    [ -z "$key" ] || ssh_opts+=(-o IdentitiesOnly=yes -i "$key")
    "${as[@]}" sftp "${ssh_opts[@]}" -b "$work/sftp.batch" -P "$port" "$host" \
        || die "upload to $hostport failed (the update is kept in $dir; rerun with --upload to retry)"
fi

echo
echo "Published SplashOS $distro image $version${made[*]:+ with patches from ${made[*]}}"
