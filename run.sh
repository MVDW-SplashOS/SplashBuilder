#!/bin/bash

# 
# SplashOS Builder
#
# ----------------
#
# This tool is made to create a full SplashOS install.
#  

# Everything below uses paths relative to the builder checkout; remember it,
# because the sourced core_build.sh cd's into sources/ and stays there.
builder_dir=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
cd "$builder_dir"

usage() {
	cat <<'EOT'
Usage: sudo ./run.sh [MODE] [OPTIONS]

Modes:
  (none)     full build; offers to recover when a previous build is found
  recover    continue an interrupted build from its last finished task
  update     rebuild only what changed since the last finished build
  help       show this help (also -h, --help)

Options for every mode:
  --skip-package-check   use cached source packages, only download missing ones
  --skip-libcheck        no shared-library check after the build

Options for update:
  --dry-run              only show what would be rebuilt and uninstalled
  --no-full-rebuild      go on when the toolchain part or setup_chroot changed,
                         keeping what the last full build made of them
  --force KEY ...        also rebuild these packages
                         (KEY = <package>.<buildmode>.<n>, e.g. gtk4.1.0)

The build location is path_build in config.yml. Task logs are in .build_logs
there.
EOT
}
[ "$1" = help ] && { usage; exit 0; }

# Options that work with every mode (fresh, recover, update):
#   --skip-package-check  use cached source packages, only fetch missing ones
#   --skip-libcheck       no shared-library check after the build/update
args=()
for arg in "$@"; do
	case "$arg" in
		-h|--help) usage; exit 0 ;;
		--skip-package-check) export SPLASH_SKIP_PACKAGE_CHECK=1 ;;
		--skip-libcheck) export SPLASH_SKIP_LIBCHECK=1 ;;
		*) args+=("$arg") ;;
	esac
done
set -- "${args[@]}"

# Include dependency's
source ./SplashBuilder/utils/color.sh
source ./SplashBuilder/utils/echo.sh

set -e

# check if root perms.
if [ "$EUID" -ne 0 ]
then
	printf $BRed
	printf "ERROR: "
	printf $IRed
	printf "Please run this as root or with sudo\n"
	exit 2
fi

# Print SplashOS builder info
source ./SplashBuilder/utils/print_logo.sh
printf "\n\n"

# Notify user its safer to run in vm
printf $BIYellow
printf "WARNING: "
printf $Yellow
printf "This script will reconfigure your system and install packages to build SplashOS.\n"
printf "This script might break your system so use at your own risk, use a virtual machine to be safe.\n\n"


f_prompt() {
	printf $UBlue
	printf "Do you want to continue (y/n)?"
	printf $White 
	printf " "
	read choice

	case "$choice" in 
		y|Y )
			printf "Continueing operation...\n\n";;
			
		n|N )
			printf "Quitting...\n\n"
			
			exit 1;;
		* )
			printf "invalid awnser\n\n" 
			f_prompt;;
	esac
}

f_prompt

export LC_ALL=C
export builder_currentstep=0
export builder_currentstep_env=0

# Include and parse yaml script
export yaml_file=./config.yml
export yaml_prefix="config_"
source ./SplashBuilder/utils/parse_yaml.sh
create_variables

# Build environment
# These are normally set in ~/.bashrc (see prepare/modify_enviroment.sh), but
# that file is only sourced by *interactive* shells, so 'sudo ./run.sh' does
# not have them. Define them here so they are always present.
#
# The build target location comes from the PATH SECTION of config.yml:
#   path_type: directory  -> build in a plain directory (path_build)
#   path_type: partition  -> mount path_device on path_build, build there
# (partitions.sh performs the mount; everything downstream uses
# $splash_partition_root).
case "${config_path_build:-}" in
	"")
		printf $BRed
		printf "ERROR: "
		printf $IRed
		printf "config.yml has no path_build set.\n"
		exit 2
		;;
	*) ;;
esac
export splash_partition_root="$config_path_build"
export SPLASHOS_TGT="$(uname -m)-splash-linux-gnu"
export CONFIG_SITE="$splash_partition_root/usr/share/config.site"

# Unmount virtual kernel filesystems left over from a previous (interrupted)
# session BEFORE the prepare phase — core_prepare does a recursive chmod over
# the build tree, which fails on mounted proc/sys (Operation not permitted)
# and aborts the build.
if mountpoint -q $splash_partition_root/dev/shm; then
	umount $splash_partition_root/dev/shm
fi

if mountpoint -q $splash_partition_root/dev/pts; then
	umount $splash_partition_root/dev/pts
fi

if mountpoint -q $splash_partition_root/dev; then
	umount $splash_partition_root/dev
fi

if mountpoint -q $splash_partition_root/proc; then
	umount $splash_partition_root/proc
fi

if mountpoint -q $splash_partition_root/sys; then
	umount $splash_partition_root/sys
fi

if mountpoint -q $splash_partition_root/run; then
	umount $splash_partition_root/run
fi

source ./SplashBuilder/core_prepare.sh










source ./SplashBuilder/utils/libcheck.sh

# ---- incremental update: ./run.sh update [--dry-run] [--no-full-rebuild] [--force KEY ...] ----
# Rebuilds only the packages whose edition entry or source package changed,
# uninstalls packages that were dropped, re-runs the custom tasks after the
# first change, then checks that no binary lost a shared library; owners of
# newly broken files are rebuilt (at most two extra rounds). Needs a previous
# build made by this builder version (it records what every task installed).
# --no-full-rebuild goes on when the toolchain part or setup_chroot changed,
# with what the last full build made of them.
if [ "$1" = "update" ]; then
	shift
	export SPLASH_UPDATE_DRY_RUN=0 SPLASH_UPDATE_FORCE="" SPLASH_NO_FULL_REBUILD=0
	while [ $# -gt 0 ]; do
		case "$1" in
			--dry-run) SPLASH_UPDATE_DRY_RUN=1 ;;
			--no-full-rebuild) SPLASH_NO_FULL_REBUILD=1 ;;
			--force) shift
			         while [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; do
			             SPLASH_UPDATE_FORCE="$SPLASH_UPDATE_FORCE $1"; shift
			         done
			         continue ;;
			*) echo "Unknown update option: $1"; exit 2 ;;
		esac
		shift
	done

	baseline="$splash_partition_root/.build_db/broken-libs.txt"
	round=0
	while true; do
		cd "$builder_dir"
		update_result=""
		source ./SplashBuilder/core_build.sh update
		cd "$builder_dir"
		case "$update_result" in
			dry_run) exit 0 ;;
			up_to_date) separator; echo "SplashOS is up to date, nothing was rebuilt."; exit 0 ;;
		esac

		if [ "${SPLASH_SKIP_LIBCHECK:-0}" = 1 ]; then
			echo "Shared-library check skipped (--skip-libcheck)."
			break
		fi
		echo "Checking shared libraries..."
		if [ ! -f "$baseline" ]; then
			# The last build skipped the check: nothing to compare with.
			libcheck_scan "$baseline"
			echo "No shared-library baseline from the last build; recorded one now."
			break
		fi
		libcheck_scan "$baseline.new"
		newly_broken=$(comm -13 "$baseline" "$baseline.new")
		if [ -z "$newly_broken" ]; then
			mv "$baseline.new" "$baseline"
			break
		fi
		printf '%s
' "$newly_broken" > "$baseline.newly"
		echo "These files lost a shared library in this update:"
		sed 's/^/  /' "$baseline.newly"
		round=$((round + 1))
		owners=$(python3 -I ./SplashBuilder/utils/build_plan.py owners --db "$splash_partition_root/.build_db" --files "$baseline.newly" | tr '\n' ' ')
		if [ "$round" -gt 2 ] || [ -z "${owners// /}" ]; then
			echo "Rebuilding their packages did not fix them (or no package owns them)."
			echo "Fix the dependency in the edition config, or run a fresh build."
			exit 1
		fi
		echo "Rebuilding their packages: $owners"
		SPLASH_UPDATE_FORCE="$owners"
	done

	separator
	echo "SplashOS has been updated!"
	cd "$builder_dir"
	# Give the boot manager on this machine the new kernel (config.yml boot_manager_device)
	source ./SplashBuilder/sync_boot.sh
	if [ -n "${config_boot_manager_device:-}" ] && [ "${config_build_edition:-}" != bootloader ]; then
		sync_boot "$splash_partition_root" "$config_boot_manager_device"
	fi
	source ./SplashBuilder/publish_update.sh
	publish_update
	exit 0
fi

# Ask whether to recover the previous build (if a snapshot exists)
recover_build=false
case "$1" in
	recover) recover_build=true ;;
esac

if [ "$recover_build" = false ] && [ -f "$splash_partition_root/.build_state" ]; then
	printf $BIYellow
	printf "A previous build snapshot was found in $splash_partition_root\n"
	printf "Recover the build from it instead of starting over? (y/N) "
	printf $White
	printf " "
	read recover_choice
	case "$recover_choice" in
		y|Y) recover_build=true ;;
	esac
fi

if [ "$recover_build" = true ]; then
	echo "Recovering previous build..."
else
	source ./SplashBuilder/utils/reset_enviroment.sh
	source ./SplashBuilder/core_build.sh fresh
fi

if [ "$recover_build" = true ]; then
	source ./SplashBuilder/core_build.sh recover
fi


# Libraries that are already unresolved after a full build (plugins that
# only resolve through their host program, ...) are the baseline an update
# compares against.
cd "$builder_dir"
if [ "${SPLASH_SKIP_LIBCHECK:-0}" = 1 ]; then
	# No baseline: the next update compares against an empty list and
	# would treat every already-unresolved file as new breakage.
	rm -f "$splash_partition_root/.build_db/broken-libs.txt"
	echo "Shared-library baseline skipped (--skip-libcheck)."
else
	echo "Recording the shared-library baseline..."
	libcheck_scan "$splash_partition_root/.build_db/broken-libs.txt"
fi

separator
echo "SplashOS has been fully build!"

cd "$builder_dir"
# Give the boot manager on this machine the new kernel (config.yml boot_manager_device)
source ./SplashBuilder/sync_boot.sh
if [ -n "${config_boot_manager_device:-}" ] && [ "${config_build_edition:-}" != bootloader ]; then
	sync_boot "$splash_partition_root" "$config_boot_manager_device"
fi

# config.yml UPDATE SECTION: image + patches for the Settings updater,
# pushed to the update server when update_push is set
source ./SplashBuilder/publish_update.sh
publish_update

