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

