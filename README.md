![SplashOS Logo](https://raw.githubusercontent.com/MVDW-Java/SplashOS/main/assets/logo.png)
# 🌊 SplashOS - The easy to use modern Linux Distro

SplashOS is a modern Linux Distro aims to be as easy as possible for non technical users.

## 🏗️ Building Splash from source 
Please note: these steps are for advanced users only.

Follow these steps to build the distro.

First let's get the repo and get into the build enviroment directory:
```sh
git clone https://github.com/MVDW-Java/SplashOS.git
```
```sh
cd SplashOS
```

Now we run the build script to fully build SplashOS automatically
```sh
./build.sh
```

🎉 You have now fully build SplashOS.

### 🔁 Rebuilding only what changed

After a finished build, an edition or BuildScripts change does not need a
full rebuild:
```sh
./run.sh help                    # all modes and options
sudo ./run.sh update --dry-run   # show what would be rebuilt / uninstalled
sudo ./run.sh update             # do it
sudo ./run.sh update --force gtk4.1.0   # also rebuild a package (key = <package>.<buildmode>.<n>)
sudo ./run.sh update --no-full-rebuild  # go on although the toolchain part or setup_chroot changed
```
Both `./run.sh` and `./run.sh update` take `--skip-package-check` (use the
cached source packages, only download missing ones; also `download_check:
false` in config.yml) and `--skip-libcheck` (no shared-library check).

It rebuilds the packages whose edition entry, version or source package
changed, uninstalls packages that were removed from the edition, re-runs the
custom tasks after the first change, and then rebuilds packages whose
binaries lost a shared library. A change to the cross toolchain part or to
`setup_chroot` still needs a full build; `--no-full-rebuild` keeps what the
last full build made of them and updates the rest (needed on every update
until the next full build). The first build made with this
builder version records what every task installed (`.build_db/` on the
build partition); builds from older versions need one full rebuild first.



## 💿 Building the installer ISO

After a desktop build (`/mnt/splashos`) and a boot manager build
(`/mnt/bootmanager`), `mkiso.sh` packs both into a UEFI live/installer ISO:

```sh
sudo apt install squashfs-tools xorriso mtools dosfstools grub-efi-amd64-bin   # Debian host
sudo ./mkiso.sh --output ~/splashos-x86_64.iso
sudo dd if=~/splashos-x86_64.iso of=/dev/sdX bs=4M oflag=direct status=progress
```

The ISO boots the SplashOS image live and runs the installer
([SplashInstaller](https://github.com/MVDW-SplashOS/SplashInstaller)), which
installs SplashOS + the Splash Boot Manager on a whole disk or next to an
existing system. UEFI only; turn Secure Boot off. `./mkiso.sh --help` lists
the options.

The image has no compilers, headers or static libraries: `mkiso.sh` and
`mkupdate.sh` leave out what `SplashBuilder/build-only.txt` lists. The build
partition keeps them, so `./run.sh update` works as before. To try what is
left out: `python3 SplashBuilder/utils/image_excludes.py /mnt/splashos
SplashBuilder/build-only.txt /tmp/left-out`.

## 🙏 Special thanks to
[LFS](https://www.linuxfromscratch.org/lfs/) - For all the great documentation

[Low Level Devel](https://www.youtube.com/channel/UCRWXAQsN5S3FPDHY4Ttq1Xg) - To help me understand more and provide the scripts needed to make this.

[jasperes](https://github.com/jasperes) - For the bash YAML parser.


## 🔄 Publishing system updates

`mkupdate.sh` turns a desktop build into an update that the Settings app
offers: the full root image, plus patches from the two previous images, so
an up-to-date system downloads only what changed.

```sh
sudo ./mkupdate.sh --notes "What is new" \
    --upload sftp://USER@iloot.it:221/var/www/splashos_syspkg/update
sudo ./mkiso.sh            # after mkupdate: the ISO carries the new IMAGE_VERSION
```

It stamps `IMAGE_VERSION` (default `YYYYMMDD.N`) into the root's
`/etc/os-release` and keeps a local copy of the tree in `./updates`
(`--repo`). Earlier images in that copy are where patches come from. It
publishes this layout, served as https://syspkg.splashos.com/update:

```text
<VERSION_ID>/latest.json                       manifest (written last)
<VERSION_ID>/<IMAGE_VERSION>/splashos.sqfs     full image
<VERSION_ID>/<IMAGE_VERSION>/from-<OLD>.patch  changed files + removed list
```

A patch is a squashfs of the changed files (content, mode, owner, xattrs,
symlinks; mtimes are ignored) plus `.splash-delta/info` and `removed`. At
the next start, the Splash Boot Manager applies it to a reflink copy of the
installed root. `--keep` (default 3) prunes older images locally and on
the server. The round-trip test is `sudo tests/mkupdate-test.sh`.

