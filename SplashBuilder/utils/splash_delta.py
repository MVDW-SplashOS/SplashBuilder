#!/usr/bin/env python3
"""Make the tree of an update patch (mkupdate.sh): what changed from OLD to NEW.

    splash_delta.py OLD NEW STAGING [--exclude PATTERN]... [--exclude-from FILE]

OLD is an unpacked earlier image, NEW the build root, both read as root
(ownership matters). STAGING gets:

  * every path of NEW that is new or different in OLD: other type, mode,
    owner, extended attributes, symlink target or file content (mtimes are
    ignored: a rebuilt but identical file is no change), plus the
    directories leading to them;
  * .splash-delta/removed: NUL-separated paths to delete before the patch
    is unpacked: gone from NEW, or of another type there (only the topmost
    path of a removed tree).

Excludes are mksquashfs -wildcards patterns relative to the root (the
same list mkiso.sh/mkupdate.sh pack the image with): 'proc/*' leaves out
what is in proc, 'lost+found' only the top-level one. --exclude-from is a
list of exact paths, one per line (image_excludes.py). They are about NEW:
what OLD has of them (an image from before they were left out) is removed,
so that the patched system is the full image.

The Splash Boot Manager applies the result (SplashBootManager src/update.rs).
Prints "changed N, removed N, bytes N".
"""

import fnmatch
import os
import shutil
import stat
import sys


class Excludes:
    def __init__(self, patterns, paths=()):
        self.patterns, self.paths = patterns, frozenset(paths)

    def __contains__(self, rel):
        return rel in self.paths or excluded(rel, self.patterns)


def excluded(rel, patterns):
    parts = rel.split("/")
    for p in patterns:
        pp = p.split("/")
        if len(pp) <= len(parts) and all(fnmatch.fnmatchcase(a, b) for a, b in zip(parts, pp)):
            return True
    return False


def xattrs(path):
    try:
        names = os.listxattr(path, follow_symlinks=False)
    except OSError:
        return {}
    out = {}
    for n in names:
        try:
            out[n] = os.getxattr(path, n, follow_symlinks=False)
        except OSError:
            pass
    return out


def same_content(a, b, size):
    if size == 0:
        return True
    with open(a, "rb") as fa, open(b, "rb") as fb:
        while True:
            x, y = fa.read(1 << 20), fb.read(1 << 20)
            if x != y:
                return False
            if not x:
                return True


def differs(old, new, so, sn):
    if stat.S_IFMT(so.st_mode) != stat.S_IFMT(sn.st_mode):
        return True
    if (so.st_mode, so.st_uid, so.st_gid) != (sn.st_mode, sn.st_uid, sn.st_gid):
        return True
    if xattrs(old) != xattrs(new):
        return True
    if stat.S_ISLNK(sn.st_mode):
        return os.readlink(old) != os.readlink(new)
    if stat.S_ISREG(sn.st_mode):
        return so.st_size != sn.st_size or not same_content(old, new, sn.st_size)
    if stat.S_ISCHR(sn.st_mode) or stat.S_ISBLK(sn.st_mode):
        return so.st_rdev != sn.st_rdev
    return False


def lstat(path):
    try:
        return os.lstat(path)
    except (FileNotFoundError, NotADirectoryError):
        return None


def copy_meta(src, dst, st):
    os.chown(dst, st.st_uid, st.st_gid, follow_symlinks=False)
    if not stat.S_ISLNK(st.st_mode):
        os.chmod(dst, stat.S_IMODE(st.st_mode))
    for k, v in xattrs(src).items():
        try:
            os.setxattr(dst, k, v, follow_symlinks=False)
        except OSError:
            pass
    os.utime(dst, ns=(st.st_atime_ns, st.st_mtime_ns), follow_symlinks=False)


def place(new, staging, rel, st, made):
    """Copy NEW/rel (not its contents, for a directory) into STAGING."""
    parent = os.path.dirname(rel)
    if parent and parent not in made:
        place(new, staging, parent, os.lstat(os.path.join(new, parent)), made)
    src, dst = os.path.join(new, rel), os.path.join(staging, rel)
    if stat.S_ISDIR(st.st_mode):
        os.mkdir(dst)
        made.add(rel)
    elif stat.S_ISLNK(st.st_mode):
        os.symlink(os.readlink(src), dst)
    elif stat.S_ISREG(st.st_mode):
        shutil.copyfile(src, dst, follow_symlinks=False)
    else:
        os.mknod(dst, st.st_mode, st.st_rdev)
    copy_meta(src, dst, st)


def walk(root, out):
    """Relative paths under root, parents before children, excluded left out."""
    for dirpath, dirnames, filenames in os.walk(root):
        base = os.path.relpath(dirpath, root)
        base = "" if base == "." else base
        keep = []
        for d in sorted(dirnames):
            rel = os.path.join(base, d)
            if rel not in out:
                keep.append(d)
                yield rel
        dirnames[:] = keep
        for f in sorted(filenames):
            rel = os.path.join(base, f)
            if rel not in out:
                yield rel


def delta(old, new, staging, out):
    os.makedirs(staging)
    made = set()
    changed = size = 0
    # the topmost new directory is enough to bring its whole tree along,
    # but each entry is copied on its own so excludes still apply
    for rel in walk(new, out):
        sn = os.lstat(os.path.join(new, rel))
        so = lstat(os.path.join(old, rel))
        if so is not None and not differs(os.path.join(old, rel), os.path.join(new, rel), so, sn):
            continue
        if rel in made:
            continue
        place(new, staging, rel, sn, made)
        changed += 1
        if stat.S_ISREG(sn.st_mode):
            size += sn.st_size

    removed = []
    skip = None
    for rel in walk(old, ()):
        if skip and rel.startswith(skip):
            continue
        so = os.lstat(os.path.join(old, rel))
        sn = None if rel in out else lstat(os.path.join(new, rel))
        if sn is None or stat.S_IFMT(so.st_mode) != stat.S_IFMT(sn.st_mode):
            removed.append(rel)
            # a removed directory goes as a whole
            skip = rel + "/" if stat.S_ISDIR(so.st_mode) else None

    meta = os.path.join(staging, ".splash-delta")
    os.mkdir(meta)
    with open(os.path.join(meta, "removed"), "wb") as f:
        for rel in removed:
            f.write(rel.encode("utf-8", "surrogateescape") + b"\0")
    # the root directory's own attributes
    copy_meta(new, staging, os.lstat(new))
    return changed, len(removed), size


def main(argv):
    args, patterns, paths = [], [], []
    it = iter(argv)
    for a in it:
        if a == "--exclude":
            patterns.append(next(it))
        elif a == "--exclude-from":
            with open(next(it), errors="surrogateescape") as f:
                paths += [x.rstrip("\n") for x in f]
        else:
            args.append(a)
    if len(args) != 3:
        print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        return 2
    old, new, staging = args
    for d in (old, new):
        if not os.path.isdir(d):
            print(f"splash_delta: {d}: not a directory", file=sys.stderr)
            return 1
    if os.path.lexists(staging):
        print(f"splash_delta: {staging} already exists", file=sys.stderr)
        return 1
    c, r, s = delta(old, new, staging, Excludes(patterns, paths))
    print(f"changed {c}, removed {r}, bytes {s}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
