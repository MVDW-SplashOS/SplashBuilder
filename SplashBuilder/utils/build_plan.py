#!/usr/bin/env python3
"""Incremental build planning for SplashBuilder.

A build is a flat task list (edition-sources.yml after parentconfig
resolution): host tasks that make the cross toolchain and temporary tools,
then chroot sections whose tasks build the real system into the target
root, plus host custom tasks between and after them.

Every task gets a stable key and a fingerprint. core_build.sh records, per
key, the fingerprint it ran with (.build_db/fp/<key>) and, for chroot tasks,
every path the task created or changed (.build_db/files/<key>, found by
ctime after the task). With that record an update only has to:

  * rebuild compile tasks whose fingerprint changed (edition entry, package
    version, or the repacked source tarball, which carries the BuildScripts
    manifest + build scripts),
  * rebuild compile tasks whose modules are only there for an older Python:
    3.15 does not look in /usr/lib/python3.14,
  * uninstall packages that are no longer in the edition (their files that
    no remaining task also wrote),
  * re-run the custom tasks after the first change (caches, users, configs:
    they are idempotent, recovery re-runs them too).

A change to the toolchain part or to setup_chroot needs a full rebuild,
unless --no-full-rebuild says to keep what is there. An empty record of one
of them (a power cut emptied it) is not a change.

Subcommands (all paths are host paths):
  plan      --mode fresh|update --edition E --sources DIR --db DIR --out PLAN
            [--force KEY ...] [--no-full-rebuild]  -> writes PLAN (+ PLAN.uninstall), prints it
            exit 0 = work to do, 3 = full rebuild needed, 4 = up to date
  uninstall --root R --db DIR --keys FILE
  owners    --db DIR --files FILE   -> compile keys owning these paths
"""

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys

EXIT_FULL = 3
EXIT_UP_TO_DATE = 4

# Never deleted by an uninstall, whoever wrote them last.
PROTECTED = {
    "/", "/etc/passwd", "/etc/group", "/etc/shadow", "/etc/gshadow",
    "/etc/subuid", "/etc/subgid", "/etc/ld.so.cache", "/etc/ld.so.conf",
    "/etc/fstab", "/etc/hosts", "/etc/os-release", "/etc/machine-id",
    "/etc/shells",
}

# Modules that only one version of Python (major + minor) loads. Not .pyc: any
# task that uses a module can write those.
PYTHON_MODULE = re.compile(
    r"/lib/python(\d+)\.(\d+)/.*\.(?:py|so)$|\.cpython-(\d)(\d+)[^/]*\.so$")


def md5(data):
    return hashlib.md5(data.encode() if isinstance(data, str) else data).hexdigest()


def file_md5(path):
    h = hashlib.md5()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# These compile a kernel module: another kernel means building them again,
# or it starts without the module.
KERNEL_MODULES = {"bcachefs_tools"}


def canon(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"))


def safe(s):
    return re.sub(r"[^A-Za-z0-9_.+-]", "_", str(s))


def load_edition(path):
    out = subprocess.run(["yq", "-o=json", "eval", ".", path],
                         stdout=subprocess.PIPE, check=True, text=True).stdout
    return json.loads(out)


class Task:
    def __init__(self, top, sub, data, region):
        self.top, self.sub, self.data, self.region = top, sub, data, region
        self.kind = data.get("task")
        self.key = self.fp = None
        self.track = region == "chroot"
        self.action = "run"

    @property
    def label(self):
        if self.kind == "compile":
            return f"{self.data.get('package')} (mode {self.data.get('buildmode')})"
        return self.kind


def tasks_of(edition, sources):
    """Flatten the edition into Tasks with keys and fingerprints."""
    versions = {}
    for p in edition.get("packages") or []:
        versions[p["package"]] = str(p["version"])
    tarball_md5 = {}

    def compile_fp(data):
        pkg = data["package"]
        ver = versions.get(pkg)
        if ver is None:
            raise SystemExit(f"build_plan: package {pkg} has no version in the edition")
        tar = os.path.join(sources, f"{pkg}-{ver}.tar.xz")
        if tar not in tarball_md5:
            tarball_md5[tar] = file_md5(tar) if os.path.exists(tar) else "missing"
        what = canon(data) + "|" + ver + "|" + tarball_md5[tar]
        if pkg in KERNEL_MODULES:
            what += "|linux-" + versions.get("linux", "")
        return md5(what)

    tasks, occ = [], {}
    seen_chroot = False

    def add(top, sub, data, region):
        t = Task(top, sub, data, region)
        kind = t.kind
        if region == "toolchain":
            base = f"toolchain.{top}"
        elif kind == "compile":
            base = f"{safe(data['package'])}.{safe(data.get('buildmode'))}"
        elif kind == "custom":
            base = f"custom.{md5(canon(data))[:12]}"
        else:
            base = safe(kind)
        n = occ.get(base, 0)
        occ[base] = n + 1
        t.key = f"{base}.{n}"
        t.fp = compile_fp(data) if kind == "compile" else md5(canon(data))
        tasks.append(t)
        return t

    for top, data in enumerate(edition.get("build") or []):
        if data.get("task") == "change_enviroment":
            seen_chroot = True
            section = Task(top, "-", {k: v for k, v in data.items() if k != "build"}, "section")
            section.key, section.fp, section.track = None, None, False
            tasks.append(section)
            for sub, sdata in enumerate(data.get("build") or []):
                add(top, sub, sdata, "chroot")
        else:
            add(top, "-", data, "host" if seen_chroot else "toolchain")
    return tasks


def read_db(db):
    fps = {}
    d = os.path.join(db, "fp")
    if os.path.isdir(d):
        for k in os.listdir(d):
            with open(os.path.join(d, k)) as f:
                fps[k] = f.read().strip()
    return fps


def for_old_python(python, files):
    """Whether a task installed Python modules, but none for this version."""
    found = {tuple(g for g in m.groups() if g)
             for m in map(PYTHON_MODULE.search, read_list(files)) if m}
    return bool(found) and tuple(python.split(".")[:2]) not in found


def plan(args):
    edition = load_edition(args.edition)
    tasks = tasks_of(edition, args.sources)
    real = [t for t in tasks if t.region != "section"]
    old = read_db(args.db) if args.mode == "update" else {}
    removed, stale_custom, old_python = [], [], set()

    if args.mode == "update":
        if not old:
            print("No record of the previous build (it was made before incremental builds,")
            print("or it never finished): a full rebuild is needed.")
            return EXIT_FULL
        new_keys = {t.key for t in real}
        tool_old = {k: v for k, v in old.items() if k.startswith("toolchain.")}
        tool_new = {t.key: t.fp for t in real if t.region == "toolchain"}
        setup_new = {t.key: t.fp for t in real if t.kind == "setup_chroot"}
        # The record is written after the task, so an empty one means that it
        # ran and that a power cut emptied the file. core_build.sh writes it
        # again when it skips the task.
        for k, fp in {**tool_new, **setup_new}.items():
            if old.get(k) == "":
                print(f"The record of {k} is empty (the build machine stopped before it was on the disk): "
                      "taken as unchanged.")
                old[k] = fp
                if k in tool_old:
                    tool_old[k] = fp
        changed = []
        if tool_old != tool_new:
            changed.append("The cross toolchain / temporary tools part")
        if any(old.get(k) != fp for k, fp in setup_new.items()):
            changed.append("setup_chroot")
        for what in changed:
            if args.no_full_rebuild:
                print(f"WARNING: {what} changed; keeping the one from the last full build (--no-full-rebuild).")
            else:
                print(f"{what} changed: a full rebuild is needed.")
        if changed and not args.no_full_rebuild:
            print("To keep the old one and go on: sudo ./run.sh update --no-full-rebuild")
            return EXIT_FULL
        force = set(args.force or [])
        files_dir = os.path.join(args.db, "files")
        python = next((str(p["version"]) for p in edition.get("packages") or []
                       if p["package"] == "python"), None)
        removed = sorted(k for k in old
                         if k not in new_keys and not k.startswith(("toolchain.", "custom."))
                         and os.path.exists(os.path.join(files_dir, k)))
        stale_custom = sorted(k for k in old if k not in new_keys and k.startswith("custom."))

        first_change = None
        for i, t in enumerate(real):
            if t.region == "toolchain" or t.kind == "setup_chroot":
                t.action = "skip"
            elif t.kind == "compile":
                t.action = "run" if (t.key in force or old.get(t.key) != t.fp) else "skip"
                if t.action == "skip" and python and for_old_python(python, os.path.join(files_dir, t.key)):
                    old_python.add(t.key)
                    t.action = "run"
                if t.action == "run" and first_change is None:
                    first_change = i
        for i, t in enumerate(real):
            if t.kind == "custom" and t.region != "toolchain":
                changed = old.get(t.key) != t.fp
                after = first_change is not None and i > first_change
                t.action = "run" if (changed or after or removed) else "skip"

    # A chroot section is entered only when one of its tasks runs.
    for t in tasks:
        if t.region == "section":
            t.action = "run" if any(c.top == t.top and c.action == "run"
                                    for c in real if c.region == "chroot") else "skip"

    with open(args.out, "w") as f:
        for t in tasks:
            f.write("\t".join([str(t.top), str(t.sub), t.action,
                               "yes" if t.track else "no", t.key or "-", t.fp or "-"]) + "\n")
    # Removed packages are uninstalled; records of custom tasks that no
    # longer exist (their replacement is a new key and runs) are dropped.
    with open(args.out + ".uninstall", "w") as f:
        f.write("".join(k + "\n" for k in removed))
    with open(args.out + ".forget", "w") as f:
        f.write("".join(k + "\n" for k in stale_custom))

    runs = [t for t in real if t.action == "run"]
    if args.mode == "fresh":
        print(f"Build plan: fresh build, {len(runs)} tasks.")
        return 0
    rebuild = [t for t in runs if t.kind == "compile"]
    customs = [t for t in runs if t.kind != "compile"]
    print(f"Build plan (update): {len(rebuild)} package builds, {len(customs)} custom tasks, "
          f"{len(removed)} packages to uninstall, {len(real) - len(runs)} tasks unchanged.")
    for t in rebuild:
        why = "forced" if t.key in set(args.force or []) else ("new" if t.key not in old else "changed")
        if t.key in old_python:
            why = "for the new python"
        print(f"  rebuild    {t.label} [{why}]")
    for k in removed:
        print(f"  uninstall  {k.rsplit('.', 2)[0]} (mode {k.rsplit('.', 2)[1]})")
    if customs:
        print(f"  re-run     {len(customs)} custom tasks after the first change")
    if not runs and not removed:
        print("Everything is up to date.")
        return EXIT_UP_TO_DATE
    return 0


def read_list(path):
    try:
        with open(path) as f:
            return [line.rstrip("\n") for line in f if line.strip()]
    except FileNotFoundError:
        return []


def drop_records(db, keys):
    for k in keys:
        for sub in ("fp", "files"):
            p = os.path.join(db, sub, k)
            if os.path.exists(p):
                os.remove(p)


def uninstall(args):
    files_dir = os.path.join(args.db, "files")
    drop_records(args.db, read_list(args.forget) if args.forget else [])
    keys = read_list(args.keys)
    if not keys:
        return 0
    remove = set(keys)
    owned = set()
    for k in os.listdir(files_dir):
        if k not in remove:
            owned.update(read_list(os.path.join(files_dir, k)))
    root = os.path.abspath(args.root)
    dirs = set()
    removed_files = 0
    for k in keys:
        for path in read_list(os.path.join(files_dir, k)):
            if path in owned or path in PROTECTED or not path.startswith("/"):
                continue
            host = root + path
            if os.path.isdir(host) and not os.path.islink(host):
                dirs.add(path)
            elif os.path.lexists(host):
                os.unlink(host)
                removed_files += 1
    removed_dirs = 0
    for path in sorted(dirs, key=lambda p: p.count("/"), reverse=True):
        try:
            os.rmdir(root + path)
            removed_dirs += 1
        except OSError:
            pass  # not empty: something else lives there
    drop_records(args.db, keys)
    for k in keys:
        print(f"  uninstalled {k}")
    print(f"Uninstall: removed {removed_files} files and {removed_dirs} directories.")
    return 0


def owners(args):
    files_dir = os.path.join(args.db, "files")
    wanted = set(read_list(args.files))
    found = set()
    for k in sorted(os.listdir(files_dir)):
        if k.startswith(("custom.", "setup_chroot.", "toolchain.")):
            continue
        if wanted & set(read_list(os.path.join(files_dir, k))):
            found.add(k)
    for k in sorted(found):
        print(k)
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--mode", choices=["fresh", "update"], required=True)
    p.add_argument("--edition", required=True)
    p.add_argument("--sources", required=True)
    p.add_argument("--db", required=True)
    p.add_argument("--out", required=True)
    p.add_argument("--force", nargs="*")
    p.add_argument("--no-full-rebuild", action="store_true")
    u = sub.add_parser("uninstall")
    u.add_argument("--root", required=True)
    u.add_argument("--db", required=True)
    u.add_argument("--keys", required=True)
    u.add_argument("--forget")
    o = sub.add_parser("owners")
    o.add_argument("--db", required=True)
    o.add_argument("--files", required=True)
    args = ap.parse_args()
    return {"plan": plan, "uninstall": uninstall, "owners": owners}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
