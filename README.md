# xiaomi-elish Fedora 45 Port

**English** | [简体中文](README.zh-CN.md)

Ports the Xiaomi Pad 5 Pro (codename `elish`, Qualcomm SM8250) from the Arch Linux ARM setup
of the upstream project [Magma-71453/xiaomi-mipad5pro-archlinuxarm](https://github.com/Magma-71453/xiaomi-mipad5pro-archlinuxarm)
to **Fedora 45 Workstation + ext4 + GNOME**.

Boot chain (same U-Boot/ESP approach as the latest upstream):

```
ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(ext4 Fedora root)
```

---

## 1. Repository layout

```
fedora-elish/
├── scripts/                # build & flashing scripts
│   ├── build-uboot.sh      #   ⓪ U-Boot build (can reuse the upstream artifact, see below)
│   ├── build-kernel.sh     #   ① kernel build (Image / dtbs / modules)
│   ├── build-rootfs.sh     #   ② rootfs build (firmware tree / services / local packages + initramfs)
│   ├── build-esp.sh        #   ③ ESP image build (systemd-boot + kernel + initramfs + DTB)
│   ├── build-update.sh     #   ④ incremental update package assembly (deterministic tar.gz, see §4)
│   ├── update.sh           #   on-device incremental update script (shipped in the update package)
│   ├── update-package-README.md.in # README template inside the update package
│   └── flash.bat           #   Windows one-click flash (erase dtbo_b + flash boot_b/esp/linux)
├── vendor/                 # vendored static assets (self-contained, no upstream dependency)
│   ├── kernel/             #   pmOS kernel base config + 34 device patches + config fragments
│   │   ├── config-postmarketos-qcom-sm8250.aarch64
│   │   ├── fragments/      #   Fedora kernel config fragments (ext4/btrfs-kept/landlock/bluetooth/THP/thermal/camera/debug/charge/fingerprint/ThinLTO/GPS/no-BTF)
│   │   └── patches/        #   device patches 0001–0034
│   ├── patches/            #   qsee-supplicant RPMB/Gatekeeper patch (used by build-rootfs stage 4e)
│   ├── rootfs/             #   elish-* device services/scripts/UCM/dconf (incl. anti-brick service elish-mark-boot.service)
│   ├── packages/patches/   #   local package patches for libssc / iio-sensor-proxy / libgtop
│   ├── rpm/                #   elish-libcamera-tuning (libcamera SoftISP tuning, %config(noreplace))
│   └── uboot/              #   U-Boot config fragment + patches + make-bootimg.py
├── docs/                   # documentation
│   ├── Technical-Roadmap.md    #   overall technical blueprint (how, in what order)
│   ├── Installation-Guide.md   #   zero to boot (partition + flash + dual-boot, end-user facing)
│   ├── RELEASE.md              #   release notes & changelog
│   ├── 设计决策记录.md         #   implemented design decisions archive (three-system boot integration + btrfs→ext4)
│   ├── 改造补丁清单.md         #   all patches & system-level changes inventory (source / date / status / implementation)
│   ├── gpu-turnip.md           #   mesa-turnip (Turnip Vulkan) opt-in guide
│   ├── hdr.md                  #   HDR capability publish & PQ tone-map
│   ├── audio.md                #   audio (TDM speaker / microphone)
│   ├── power-charging.md       #   power & fast charging
│   ├── network-mac.md          #   networking & MAC
│   ├── log2ram.md              #   log-to-RAM scheme
│   ├── sensors-camera-plan.md  #   sensors & camera plan
│   ├── 技术路线.md              #   Technical-Roadmap (Chinese)
│   └── 安装指南.md              #   Installation-Guide (Chinese)
├── tools/                  # tools shipped with the release package (git-ignored, not in repo)
│   ├── parted              #   aarch64 static partitioning tool (pushed to the tablet for manual partitioning)
│   └── windows/            #   fastboot.exe / adb.exe + runtime libraries
├── output/                 # build artifacts (for flashing, do not edit; git-ignored)
└── .build/                 # build cache & intermediates (git-ignored, safe to delete and rebuild)
```

---

## 2. Prerequisites

### tools/ (release binaries, git-ignored)

`tools/` ships inside the release package and is intentionally **not** in git. You only need it to (a) repackage a release, or (b) flash from Windows — building the images alone does not require it.

| File | How to obtain |
|------|---------------|
| `tools/windows/` (`adb.exe`, `fastboot.exe`, `AdbWinApi.dll`, `AdbWinUsbApi.dll`, `NOTICE.txt`, `source.properties`) | Google Android SDK platform-tools for Windows — download `platform-tools-latest-windows.zip` from [developer.android.com/tools/releases/platform-tools](https://developer.android.com/tools/releases/platform-tools), extract, and copy those files into `tools/windows/` |
| `tools/parted` (aarch64 **static** parted 3.5, pushed to the tablet for manual partitioning) | no stable public download. Easiest: reuse `tools/parted` from the latest GitHub release package. Otherwise cross-compile GNU parted 3.5 statically for aarch64, or extract from renegade-project's `tools/parted.7z` ([link](https://renegade-project.tech/tools/parted.7z), may be geo/UA-blocked) |

### Common (all scripts)
- Linux (x86_64 or aarch64), **root privileges** (loop devices / chroot / mounts)
- `bash` `curl` `git` `rsync` `python3` `sha256sum` `tar` `gzip` `xz`

### scripts/build-kernel.sh (cross-compilation, clang/LLVM)
- `clang` `ld.lld` `llvm-ar` `llvm-nm` `llvm-objcopy` `pahole` `flex` `bison` `bc` `make` `perl` `dtc`

### scripts/build-rootfs.sh (chroot + qemu user mode)
- `qemu-aarch64-static` (with binfmt_misc registered)
- `losetup` `kpartx` `mount` `btrfs` `mkfs.ext4` `depmod` (kmod package) `xz`
- kernel module injection uses `tar --zstd` (zstd support)

### scripts/build-esp.sh
- `mkfs.fat` `fsck.fat` (dosfstools) `mcopy` `mdir` `mmd` (mtools)
- `bsdtar` (libarchive-tools) or `rpm2cpio` (rpm) + `cpio` (for auto-extracting systemd-boot)

### scripts/build-uboot.sh (optional)
- `aarch64-linux-gnu-gcc` + `aarch64-linux-gnu-ld.bfd` (GNU cross toolchain, **ld.lld must NOT be used**)

> On Debian/Ubuntu: `apt install qemu-user-static binfmt-support kmod btrfs-progs dosfstools mtools xz-utils clang lld llvm pahole flex bison bc libelf-dev gcc-aarch64-linux-gnu`

---

## 3. Build

Run in dependency order; artifacts are written to `output/`:

```sh
# ⓪ (optional) U-Boot → output/uboot/u-boot.img
#    You can also reuse the upstream's verified artifact (sha256 in docs/Installation-Guide.md).
bash scripts/build-uboot.sh

# ① kernel → output/kernel/{Image, Image.gz, dtbs/, modules.tar.zst, config-fedora}
bash scripts/build-kernel.sh

# ② rootfs → output/rootfs/rootfs.img + output/initramfs/initramfs-*.img
#    Longest step (downloads a 3.2G Fedora raw image + compiles 5 local packages under qemu), ~40-60 min.
bash scripts/build-rootfs.sh            # add --skip-download if the image is already downloaded

# ③ ESP → output/esp/esp-csot.img
#    --efi is optional: it auto-downloads systemd-boot and extracts it to output/efi/BOOTAA64.EFI
#    --dtb-*-fpc are optional: the FPC fingerprint-sensor variants (omit them and the
#    image only carries the 2 Goodix-variant DTBs)
bash scripts/build-esp.sh \
  --kernel  output/kernel/Image \
  --initrd  output/initramfs/initramfs-7.3.8.img \
  --dtb-csot output/kernel/dtbs/qcom/sm8250-xiaomi-elish-csot.dtb \
  --dtb-boe  output/kernel/dtbs/qcom/sm8250-xiaomi-elish-boe.dtb \
  --dtb-csot-fpc output/kernel/dtbs/qcom/sm8250-xiaomi-elish-csot-fpc.dtb \
  --dtb-boe-fpc  output/kernel/dtbs/qcom/sm8250-xiaomi-elish-boe-fpc.dtb \
  --out-dir output/esp \
  --panel   csot
```

The three flashing artifacts come together as:

| Artifact | Target partition | Purpose |
|----------|------------------|---------|
| `output/uboot/u-boot.img` | `boot_b` | U-Boot (first stage of the A/B boot chain) |
| `output/esp/esp-csot.img` / `esp-boe.img` | `esp` | systemd-boot + kernel + initramfs + 4 DTBs (all panel × fingerprint-chip variants shipped; pick one in the boot menu) |
| `output/rootfs/rootfs.img` | `linux` | Fedora ext4 root partition |

Flashing and on-device verification: see `docs/Installation-Guide.md` (manual partitioning + Windows one-click flash).

---

## 4. Reproducibility

This project is **self-contained** and can be rebuilt on any Linux machine:

- **Static assets are vendored**: kernel base config, 9 patches, elish-* device services, UCM,
  dconf, local package patches, U-Boot config/patch/make-bootimg.py are all under `vendor/`;
  the upstream repo is no longer read.
- **Large files are downloaded over the network** (URL + sha256 pinned in the scripts, verified before use):
  - Fedora 45 raw image (3.2G)
  - elish-7.3.8 kernel source tarball (~258 MiB, GitHub Magma-71453 release)
  - device firmware archive elish-firmware (~27M, GitHub)
  - libssc / iio-sensor-proxy / hexagonrpc / qbootctl / libgtop sources
  - (optional) mesa-turnip source (only downloaded with `--with-turnip`)
  - GPU firmware a650_gmu.bin / a650_sqe.fw / a650_zap.mbn
  - U-Boot v2026.10 source (~47M)
- **Optional cache reuse**: set `SRC_REPO` / `REPO_DIR` to an upstream clone to reuse its
  pre-warmed download cache (kernel source, firmware archive) and skip re-downloading.
  Without it, everything downloads independently — functionally equivalent.
- **The incremental update package is reproducible too**: `scripts/build-update.sh` assembles
  it from git (`update.sh`) and build artifacts (kernel files/modules/USTC repo configs),
  generates the in-package `SHA256SUMS`, and packs a **deterministic tar.gz** (fixed
  sort order/mtime/owner) — byte-identical output for identical inputs. See the script
  header for usage.

```sh
# Optional: reuse the upstream cache to speed things up (acceleration only, not required)
SRC_REPO=/path/to/xiaomi-mipad5pro-archlinuxarm bash scripts/build-rootfs.sh
```

### Key differences from upstream

| Dimension | Upstream (Arch) | This project (Fedora) |
|-----------|-----------------|-----------------------|
| Root filesystem | f2fs | ext4 (discard on) |
| initramfs | mkinitcpio | dracut (module load ordering + early GPU firmware) |
| Kernel | elish-7.3.8 source + patches | same source + patches, with ext4/landlock/bluetooth/THP fragments (btrfs kept built-in, f2fs removed) |
| Package manager | pacman | dnf (LibreOffice and the stock kernel removed) |
| A/B anti-brick | qbootctl | qbootctl (compiled & installed inside chroot) |
| Sensor stack | libssc + iio-sensor-proxy + hexagonrpcd | same sources, built locally after installing deps via dnf |

---

## 5. Current status (2026-12-26)

- ✅ Boot chain (U-Boot / ESP / rootfs) — all three artifacts build and are checksum-verified
- ✅ Kernel (34 patches + ext4 built-in + bluetooth + THP + charge/fingerprint/GPS/ThinLTO; btrfs kept built-in, f2fs removed) local rebuild verified (2026-12-26 full upstream sync) — 34/34 patches, 12 fragments, 4 DTBs, 7 SHA256 checks all pass; BTF temporarily disabled for constrained build memory (fragment 97, removable on ≥16 GiB builders)
- ✅ Root filesystem migrated btrfs → ext4 (label `linux`, 1% reserved blocks, e2fsck clean)
- ✅ rootfs customization: LibreOffice removed, qbootctl compiled (aarch64 ELF), ext4 rootfs,
  firmware tree injected, elish-* services injected, sensor local packages (libssc /
  iio-sensor-proxy / hexagonrpcd) compiled & installed; Arch-only files excluded on rsync
- ✅ ESP: `rootfstype=ext4` in the loader entry; systemd-boot written to both the fallback path (`\EFI\BOOT\BOOTAA64.EFI`) and an independent path (`\EFI\systemd\systemd-bootaa64.efi`)
- ✅ initramfs: panel module + early GPU firmware included, touch/remoteproc excluded
- ✅ Versioning by build date: **v20261215** (first public release, Linux 7.2.0: ext4 migration + full-rebuild fix set) and **v20261216** (Linux 7.3.8: kernel sync + four follow-ups + USTC mirror, current) are separate releases; 7z + sha256 manifests generated per release, flash.bat checksums synced
- ✅ Landlock LSM enabled in this build (CONFIG_SECURITY_LANDLOCK=y; Flatpak sandbox hardening)
- ✅ schedplace evaluated and deliberately skipped: pure UX tuning (thread placement); the kernel's EAS (ENERGY_MODEL/schedutil) already covers placement, non-essential
- ✅ Anti-brick slot marking fixed: `elish-mark-boot` now passes slot _b explicitly (a no-arg `qbootctl` falls back to the GPT active bit and could mark Android's slot)
- ✅ U-Boot patch 0002 (systemd-boot-first): the independent path `\EFI\systemd\systemd-bootaa64.efi` is tried before the fallback file, so Windows bcdboot overwriting `\EFI\BOOT\BOOTAA64.EFI` no longer breaks Linux boot — WOA (Windows on ARM) three-boot **ready on the boot-chain side** (the Windows system itself is still to be introduced; see `docs/设计决策记录.md`)
- ✅ U-Boot patches 0003–0005 ported from upstream: console rotation (landscape boot menu), volume-key fix (PMIC pull-up + release flag), neutral SMBIOS model
- ✅ ESP: ships **4 DTBs + 8 loader entries** (panel csot/boe × fingerprint chip Goodix/FPC × normal/debug), so a wrong panel or fingerprint-chip variant can still boot via the menu. The fingerprint chip is one-of-two per production batch: the base DTB enables Goodix GF3626, the `*-fpc` DTB enables FPC (`xiaomi,elish-fpc-qsee`); the two nodes are mutually exclusive
- ✅ libgtop arm64 model-name fix active (About page Processor field falls back to lscpu)
- ✅ initramfs cleanup: dracut output's leftover `/boot` initramfs (~88 MiB) removed from the image
- ✅ ESP contract check: default entry present + every entry carries `root=PARTLABEL=linux` + `rootfstype=ext4` + matching variant DTB (panel × fingerprint chip)
- ✅ mpv HDR config moved to system-wide `/etc/mpv/mpv.conf` (no longer dropped by the `home/` rsync exclude)
- ✅ Four follow-ups landed (shipped in v20261216, synced from Arch upstream 2026-12-15): HDR tone-map fix (patch 0006, B-197/B-200/B-201 — PCC/GC now actually programmed to hardware, runtime knob `msm.hdr_curve`), camera orientation fix (new patches 0008/0009: rear rotation=0 / front 180, HFLIP/VFLIP hidden), GPU thermal throttling enabled (`CONFIG_DEVFREQ_THERMAL=y`, 85 °C passive trips can now downclock), mesa-turnip opt-in (`--with-turnip`, not in default image)
- ✅ On-device verified (2026-12-15~16): GNOME desktop, touch / Wi-Fi / Bluetooth / camera / charging / suspend+resume / audio / ambient-light sensor / HDR all working — auto-rotation (accelerometer) still to confirm
- ✅ dnf default repos pinned to USTC mirror (effective with v20261216; Fedora 45 uses dnf5; repo files live in `/usr/share/dnf5/repos.d/`, metalink auto-picks a throttled mirror like qlu → HTTP 429 stalls GNOME Software) — effective in the rebuilt rootfs
- ✅ P0–P3 upstream fix ports landed and rebuild-verified (2026-12-18, no device flashing): 0012 fastrpc CMA (B-205/B-208, P0), 0010/0011 camera (B-202/B-203, P1), Debug Mode trio + dual-panel×normal/debug loader entries (P2), `elish-libcamera-tuning` SoftISP tuning rpm (P3) — see `docs/改造补丁清单.md`

---

## 6. Updating from v20261215 (7.2.0)

**Recommended: the incremental update package**
(`xiaomi-elish-fedora45-20261215-to-20261216-update.tar.gz`, ~112.6 MiB, a standalone
Release asset — not inside the 7z image package). No rootfs reflash — **/home and all
installed packages are kept**:

```bash
# 1. push to the device
adb push xiaomi-elish-fedora45-20261215-to-20261216-update.tar.gz /data/local/tmp/

# 2. extract and run as root
adb shell su -c 'cd /data/local/tmp && tar xf *update.tar.gz && \
  ./xiaomi-elish-fedora45-20261215-to-20261216-update/update.sh'

# 3. reboot to apply (uname -r should show 7.3.8)
reboot
```

`update.sh` does three things, with checksum verification and backups throughout:

| Step | What | Rollback |
|---|---|---|
| ① modules | installs kernel modules 7.3.8 into `/lib/modules/` | old 7.2.0 modules kept, nothing to roll back |
| ② kernel files | mounts the esp partition and replaces `/vmlinuz` `/initramfs.img` `/dtbs` (loader entries unchanged) | auto-backed-up to `/var/lib/elish-update/backup-*/boot/` |
| ③ dnf repos | pins dnf to the USTC mirror (idempotent, skipped if already applied) | copy the backed-up `*.repo.orig` back |

Fallback (the script prints this if the esp mount fails): on the PC run
`adb reboot bootloader` → `fastboot flash esp esp-<panel>.img` (panel choice in the
Installation Guide) → then `./update.sh --no-kernel` on the device for modules + repos.
U-Boot is unchanged, `boot_b` stays untouched.

A full `flash.bat` reflash is only for resetting the system from scratch — it wipes
/home, so back up first.

---

## 7. License

This project is derived from [Magma-71453/xiaomi-mipad5pro-archlinuxarm](https://github.com/Magma-71453/xiaomi-mipad5pro-archlinuxarm)
(GPL-2.0) and keeps the **GPL-2.0** license — see [LICENSE](./LICENSE).

---

*Technical blueprint: `docs/Technical-Roadmap.md`. Flashing steps: `docs/Installation-Guide.md`.*
