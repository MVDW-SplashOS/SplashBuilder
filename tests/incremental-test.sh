#!/bin/bash
# Incremental builds, end to end: core_build.sh fresh, then update with a
# changed, a removed and an added package, then "up to date", then a
# toolchain change that must ask for a full rebuild.
#
# The target root is an overlayfs over the host's / (so the chroot has bash,
# yq, find, ...); packages are tiny fake source tarballs in the repacked
# layout (<pkg>-<ver>/ + manifest.yml + build/).
#
#   sudo tests/incremental-test.sh [SCRATCH_DIR]
set -e
here=$(cd "$(dirname "$0")/.." && pwd)
t=${1:-$(mktemp -d)}
[ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok: $*"; }

root=$t/root b=$t/builder
cleanup() {
    for m in dev/shm dev/pts dev proc sys run; do
        mountpoint -q "$root/$m" && umount "$root/$m"
    done
    mountpoint -q "$root" && umount "$root"
    return 0
}
trap cleanup EXIT
cleanup
rm -rf "$t/upper" "$t/work" "$root" "$b"
mkdir -p "$t/upper" "$t/work" "$root" "$b/sources"
mount -t overlay overlay -o "lowerdir=/,upperdir=$t/upper,workdir=$t/work" "$root"
ln -s "$here/SplashBuilder" "$b/SplashBuilder"
: > "$b/config.yml"

# make_pkg NAME VERSION SCRIPT_BODY
make_pkg() {
    local d=$t/pkg/$1-$2
    rm -rf "$t/pkg"
    mkdir -p "$d/$1-$2" "$d/build"
    printf 'package: "%s"\nversion: "%s"\nbuild:\n  1:\n    script: "%s.sh"\n    patch: false\n' "$1" "$2" "$1" > "$d/manifest.yml"
    printf '%s\n' "$3" > "$d/build/$1.sh"
    tar -C "$d" -cJf "$b/sources/$1-$2.tar.xz" "$1-$2" manifest.yml build
}

# edition PKG:VER ... (the chroot section compiles them in this order)
edition() {
    local toolchain=$1; shift
    {
        echo "packages:"
        for pv in "$@"; do echo "  - package: \"${pv%%:*}\""; echo "    version: \"${pv#*:}\""; done
        echo "build:"
        echo "  - task: custom"
        echo "    commands:"
        echo "      - echo toolchain $toolchain >> \"\$splash_partition_root/opt/inc-tool.count\""
        echo "  - task: change_enviroment"
        echo "    enviroment: chroot"
        echo "    build:"
        for pv in "$@"; do
            echo "      - task: compile"
            echo "        package: ${pv%%:*}"
            echo "        buildmode: 1"
        done
        echo "      - task: custom"
        echo "        commands:"
        echo "          - |"
        echo "            ls /opt/inc > /opt/inc-index"
        echo "            echo x >> /opt/inc-custom.count"
        echo "  - task: custom"
        echo "    commands:"
        echo "      - echo host >> \"\$splash_partition_root/opt/inc-host.count\""
    } > "$b/edition-sources.yml"
}

count() { [ -f "$root/opt/$1.count" ] && wc -l < "$root/opt/$1.count" || echo 0; }

run_builder() {
    (cd "$b" && splash_partition_root=$root SPLASHOS_TGT=x86_64-splash-linux-gnu \
        bash ./SplashBuilder/core_build.sh "$@") > "$t/log" 2>&1 || { tail -40 "$t/log"; return 1; }
}

# ---- generation 1 ------------------------------------------------------------
make_pkg alpha 1 'mkdir -p /opt/inc; echo a > /opt/inc/alpha; echo shared-a > /opt/inc/shared; echo x >> /opt/alpha.count'
make_pkg beta 1 'mkdir -p /opt/inc/beta.d; echo b1 > /opt/inc/beta.d/one; echo x >> /opt/beta.count'
make_pkg gamma 1 'mkdir -p /opt/inc/gamma.d/sub; echo g > /opt/inc/gamma.d/sub/file; echo g > /opt/inc/gamma; echo shared-g > /opt/inc/shared; echo x >> /opt/gamma.count'
edition 1 alpha:1 beta:1 gamma:1
run_builder fresh || fail "fresh build"
db=$root/.build_db
[ -f "$db/fp/alpha.1.0" ] && [ -f "$db/fp/gamma.1.0" ] || fail "fingerprints recorded"
grep -qx /opt/inc/gamma.d/sub/file "$db/files/gamma.1.0" || fail "gamma file list"
grep -qx /opt/inc/shared "$db/files/alpha.1.0" || fail "alpha owns shared"
grep -q '^/sources' "$db/files/alpha.1.0" && fail "sources left out of the file list"
[ "$(count alpha)$(count beta)$(count gamma)$(count inc-custom)$(count inc-host)" = 11111 ] || fail "every task ran once"
ok "fresh build records fingerprints and file lists"

# ---- generation 2: beta changes, gamma goes, delta comes ----------------------
make_pkg beta 2 'mkdir -p /opt/inc/beta.d; echo b2 > /opt/inc/beta.d/two; echo x >> /opt/beta.count'
make_pkg delta 1 'mkdir -p /opt/inc; echo d > /opt/inc/delta; echo x >> /opt/delta.count'
edition 1 alpha:1 beta:2 delta:1
(cd "$b" && SPLASH_UPDATE_DRY_RUN=1 splash_partition_root=$root bash -c 'source ./SplashBuilder/core_build.sh update; echo "result=$update_result"') > "$t/dry" 2>&1 || { cat "$t/dry"; fail "dry run"; }
grep -q 'rebuild    beta (mode 1) \[changed\]' "$t/dry" || { cat "$t/dry"; fail "dry run lists beta"; }
grep -q 'rebuild    delta (mode 1) \[new\]' "$t/dry" || fail "dry run lists delta"
grep -q 'uninstall  gamma (mode 1)' "$t/dry" || fail "dry run lists gamma"
grep -q 'result=dry_run' "$t/dry" || fail "dry run result"
grep -q 're-run     2 custom tasks' "$t/dry" || fail "dry run: the two custom tasks after the change"
[ -e "$root/opt/inc/gamma" ] && [ ! -e "$root/.build_plan.next" ] || fail "dry run changed nothing"
ok "dry run prints the plan and changes nothing"

(cd "$b" && splash_partition_root=$root bash -c 'source ./SplashBuilder/core_build.sh update; echo "result=$update_result"') > "$t/log" 2>&1 || { tail -40 "$t/log"; fail "update"; }
[ "$(count alpha)" = 1 ] || fail "alpha was not rebuilt"
[ "$(count inc-tool)" = 1 ] || fail "the toolchain part never re-runs in an update"
[ "$(count beta)" = 2 ] || fail "beta was rebuilt"
[ "$(count delta)" = 1 ] || fail "delta was built"
[ "$(count inc-custom)" = 2 ] && [ "$(count inc-host)" = 2 ] || fail "custom tasks after the change re-ran"
[ ! -e "$root/opt/inc/gamma" ] && [ ! -e "$root/opt/inc/gamma.d" ] || fail "gamma uninstalled (files and empty dirs)"
[ "$(cat "$root/opt/inc/shared")" = shared-g ] || fail "a file alpha also wrote stays"
[ -e "$root/opt/inc/beta.d/two" ] && [ -e "$root/opt/inc/alpha" ] || fail "kept and new files"
[ ! -e "$db/fp/gamma.1.0" ] && [ ! -e "$db/files/gamma.1.0" ] || fail "gamma's record dropped"
grep -q delta "$root/opt/inc-index" || fail "custom saw the new package"
grep -qx /opt/inc/beta.d/one "$db/files/beta.1.0" || fail "rebuild keeps the earlier file list"
ok "update rebuilds beta, builds delta, uninstalls gamma, skips alpha"

# ---- nothing changed ------------------------------------------------------------
(cd "$b" && splash_partition_root=$root bash -c 'source ./SplashBuilder/core_build.sh update; echo "result=$update_result"') > "$t/log" 2>&1 || { tail -20 "$t/log"; fail "no-op update"; }
grep -q 'result=up_to_date' "$t/log" || { tail -20 "$t/log"; fail "up to date"; }
[ "$(count beta)$(count inc-custom)" = 22 ] || fail "nothing ran"
ok "an unchanged edition is up to date"

# ---- forced rebuild -------------------------------------------------------------
(cd "$b" && SPLASH_UPDATE_FORCE="alpha.1.0" splash_partition_root=$root bash -c 'source ./SplashBuilder/core_build.sh update') > "$t/log" 2>&1 || { tail -20 "$t/log"; fail "forced update"; }
[ "$(count alpha)$(count beta)$(count inc-custom)" = 223 ] || fail "only alpha (+ customs) rebuilt"
ok "a forced key is rebuilt"

# ---- toolchain change -----------------------------------------------------------
edition 2 alpha:1 beta:2 delta:1
if (cd "$b" && splash_partition_root=$root bash ./SplashBuilder/core_build.sh update) > "$t/log" 2>&1; then
    fail "a toolchain change must refuse to update"
fi
grep -q 'full rebuild is needed' "$t/log" || { cat "$t/log"; fail "full rebuild message"; }
ok "a toolchain change asks for a full rebuild"

echo "all incremental-build tests passed"
