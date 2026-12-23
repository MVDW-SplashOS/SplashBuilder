#!/usr/bin/env python3
"""The paths of a build root that its image leaves out (build-only.txt).

    image_excludes.py ROOT RULES OUT [--wildcards FILE]

OUT gets one path per line, relative to ROOT; a directory stands for all
that is in it. With --wildcards the same list goes to FILE in the form
mksquashfs -wildcards -ef reads. Nothing in ROOT is changed.

Safe by construction, whatever the rules say:
  * a file that a package not in the list also wrote stays;
  * a shared library stays when a file that stays is linked to it (and so
    on, for the libraries of that library);
  * a link to something that is left out, or a script whose interpreter is,
    goes too: there is no command left that cannot start.

Without the file lists of the build (.build_db/files, builds of older
versions) nothing is left out: half a compiler is worse than a whole one.
"""

import fnmatch
import os
import stat
import struct
import sys

SKIP = {"proc", "sys", "dev", "run", "tmp", "lost+found"}


def rules(path):
    out = {"package": [], "path": [], "keep": []}
    for n, line in enumerate(open(path), 1):
        words = line.split("#")[0].split()
        if not words:
            continue
        if len(words) != 2 or words[0] not in out:
            sys.exit(f"{path}:{n}: expected package, path or keep and one value")
        out[words[0]].append(words[1])
    return out


def recorded(db, names):
    """Paths only the packages in names wrote, and names without a record."""
    ours, others, seen = set(), set(), set()
    for f in os.listdir(db):
        name = f.split(".")[0]
        into = others
        if name in names:
            into = ours
            seen.add(name)
        with open(os.path.join(db, f), errors="surrogateescape") as lines:
            into.update(x.rstrip("\n").lstrip("/") for x in lines)
    return ours - others, sorted(set(names) - seen)


def needed(path):
    """The libraries an ELF file is linked to, [] for anything else."""
    with open(path, "rb") as f:
        head = f.read(64)
        if head[:6] != b"\x7fELF\x02\x01" or len(head) < 64:
            return []
        phoff, = struct.unpack_from("<Q", head, 32)
        phsize, phnum = struct.unpack_from("<HH", head, 54)
        f.seek(phoff)
        table = f.read(phsize * phnum)
        loads, dynamic = [], None
        for i in range(phnum):
            kind, _, off, addr, _, size = struct.unpack_from("<IIQQQQ", table, i * phsize)
            if kind == 1:
                loads.append((addr, off, size))
            elif kind == 2:
                dynamic = off, size
        if not dynamic:
            return []
        f.seek(dynamic[0])
        data = f.read(dynamic[1])
        names, strings, length = [], None, 0
        for i in range(0, len(data) - 15, 16):
            tag, value = struct.unpack_from("<qQ", data, i)
            if tag == 0:
                break
            if tag == 1:
                names.append(value)
            elif tag == 5:
                strings = value
            elif tag == 10:
                length = value
        at = next((o + strings - a for a, o, s in loads if strings is not None and a <= strings < a + s), None)
        if at is None:
            return []
        f.seek(at)
        text = f.read(length)
        return [text[n:text.index(b"\0", n)].decode() for n in names]


def interpreter(path):
    with open(path, "rb") as f:
        line = f.read(200).split(b"\n")[0]
    if line[:2] != b"#!":
        return None
    words = line[2:].decode(errors="replace").split()
    if words and os.path.basename(words[0]) == "env":
        words = [w for w in words[1:] if not w.startswith("-") and "=" not in w]
    return words[0] if words else None


def excludes(root, rule, say=lambda *a: None):
    db = os.path.join(root, ".build_db/files")
    if not os.path.isdir(db):
        say("this build has no file lists: the image keeps the compilers")
        return []
    listed, unknown = recorded(db, rule["package"])
    if unknown:
        say("not in this build: " + ", ".join(unknown))

    files, dirs = {}, []
    for top, names, plain in os.walk(root):
        base = os.path.relpath(top, root)
        base = "" if base == "." else base + "/"
        if not base:
            names[:] = [n for n in names if n not in SKIP and not n.startswith(".build")]
        dirs.append(base)
        for n in [x for x in names if os.path.islink(os.path.join(top, x))] + plain:
            files[base + n] = os.lstat(os.path.join(root, base + n))

    def match(p, globs):
        return any(fnmatch.fnmatchcase(p, g) or fnmatch.fnmatchcase(p, g + "/*") for g in globs)

    out = {p for p in files if (p in listed or match(p, rule["path"])) and not match(p, rule["keep"])}

    def target(p):
        """Where a link leads, relative to root; every step of the way counts."""
        steps = []
        for _ in range(20):
            if p not in files or not stat.S_ISLNK(files[p].st_mode):
                break
            to = os.readlink(os.path.join(root, p))
            p = os.path.normpath(to.lstrip("/") if to.startswith("/") else os.path.join(os.path.dirname(p), to))
            # /lib, /bin, /lib64 are links themselves
            head, _, rest = p.partition("/")
            if head in files and stat.S_ISLNK(files[head].st_mode):
                p = os.path.normpath(os.path.join(os.readlink(os.path.join(root, head)).lstrip("/"), rest))
            steps.append(p)
        return steps

    # libraries that something in the image is linked to come back
    by_name = {}
    for p in out:
        if ".so" in os.path.basename(p):
            by_name.setdefault(os.path.basename(p), []).append(p)
    back = 0
    todo = [p for p in files if p not in out]
    while todo:
        more = []
        for p in todo:
            if not stat.S_ISREG(files[p].st_mode):
                continue
            try:
                names = needed(os.path.join(root, p))
            except (OSError, ValueError, struct.error):
                continue
            for n in names:
                for q in by_name.pop(n, ()):
                    for x in [q, *target(q)]:
                        if x in out:
                            out.discard(x)
                            more.append(x)
        back += len(more)
        todo = more

    # and what would not start any more goes
    commands = {p for p in out if os.path.dirname(p) in ("usr/bin", "usr/sbin")}
    for p, st in files.items():
        if p in out or match(p, rule["keep"]):
            continue
        if stat.S_ISLNK(st.st_mode):
            if any(x in out for x in target(p)):
                out.add(p)
        elif stat.S_ISREG(st.st_mode) and st.st_mode & 0o111 and p.startswith("usr/"):
            try:
                i = interpreter(os.path.join(root, p))
            except OSError:
                continue
            if i and any(d + os.path.basename(i) in commands for d in ("usr/bin/", "usr/sbin/")):
                out.add(p)

    # a directory with nothing left in it goes as a whole
    left, had = set(), set()
    for p in files:
        d = os.path.dirname(p)
        while d:
            had.add(d)
            if p not in out:
                left.add(d)
            d = os.path.dirname(d)
    # an empty directory may be a mount point: it stays, and so do those above
    for d in dirs:
        d = d.rstrip("/")
        if d and d not in had and not match(d, rule["path"]):
            while d:
                left.add(d)
                d = os.path.dirname(d)
    gone = had - left
    final = sorted(p for p in out | gone if os.path.dirname(p) not in gone)
    links = set()
    size = sum(files[p].st_size for p in out if not (files[p].st_ino in links or links.add(files[p].st_ino)))
    say(f"left out: {len(out)} files, {size / 1e6:.0f} MB; {back} libraries of build packages stay, the image uses them")
    return final


def main(argv):
    wild = None
    if len(argv) == 5 and argv[3] == "--wildcards":
        wild = argv[4]
        argv = argv[:3]
    if len(argv) != 3:
        print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        return 2
    paths = excludes(argv[0], rules(argv[1]), lambda *a: print("  ", *a, sep=""))
    with open(argv[2], "w", errors="surrogateescape") as f:
        f.writelines(p + "\n" for p in paths)
    if wild:
        with open(wild, "w", errors="surrogateescape") as f:
            f.writelines("".join("\\" + c if c in "\\*?[]" else c for c in p) + "\n" for p in paths)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
