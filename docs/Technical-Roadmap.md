# xiaomi-elish Fedora 45 Port — Technical Roadmap

**English** | [简体中文](技术路线.md)

> Goal: build **Fedora 45 Workstation + GNOME** on the Xiaomi Pad 5 Pro (elish / SM8250),
> follow the upstream project `Magma-71453/xiaomi-mipad5pro-archlinuxarm`'s **U-Boot/ESP boot chain**,
> and bring up touch, bluetooth, Wi-Fi, audio, sensors, etc.
>
> This document answers "how, in what order, and what each step produces" — it is the execution blueprint.

---

## 1. Project goals

| Dimension | Goal |
|-----------|------|
| System | Fedora 45 Workstation (aarch64), GNOME, Chinese locale, Asia/Shanghai timezone, no pre-created user |
| Root filesystem | ext4, first-boot grow via x-systemd.growfs |
| Kernel | elish-7.3.8 (LLVM build) + 9 device patches + bluetooth + ext4 built-in + EFI stub (btrfs kept built-in) |
| Boot chain | U-Boot/ESP chain (see §2); kernels updated by `dnf` take effect directly |
| Device capabilities | touch, bluetooth, Wi-Fi, speakers/mic, sensors/auto-rotate, camera, HDR, fast charging all working |

---

## 2. Architecture (U-Boot/ESP boot chain)

```
ABL (Android bootloader)
   │  boots boot_b via slot b
   ▼
boot_b partition  ── U-Boot v2026.10 (preboot: scsi scan → bootefi bootmgr)
   ▼
esp partition  (FAT32, 4096-byte sectors)
   ├─ EFI/BOOT/BOOTAA64.EFI      ← systemd-boot
   ├─ loader/loader.conf + entries  ← boot menu selecting DTB by panel
   ├─ vmlinuz                    ← kernel with EFI stub
   ├─ initramfs.img              ← dracut output (with early GPU firmware)
   └─ dtbs/qcom/sm8250-xiaomi-elish-{csot,boe}.dtb
   ▼
linux partition  ── ext4 Fedora root (PARTLABEL=linux)
```

**Design**: only U-Boot lives in `boot_b`; the real kernel/initramfs/DTB live on the esp
partition and are booted by U-Boot via EFI.
**Benefit**: changing kernel/initramfs only rewrites the esp partition and never touches `boot_b`,
so kernels updated by `dnf` actually take effect.

**Per-panel**: `esp-csot.img` / `esp-boe.img` are independent (each carries its panel's DTB + entry);
flash the one matching your panel — no boot-menu switching needed.

---

## 3. Build stages (dependency order)

```
Stage 1 boot chain        ✅ U-Boot build (u-boot.img → boot_b)
Stage 2 kernel            ✅ build (9 patches + ext4 + bluetooth + EFI stub)
Stage 3 initramfs         ✅ dracut (GPU firmware + panel module + omit_drivers + gzip)
Stage 4 ESP image         ✅ esp-csot.img / esp-boe.img per panel (384 MiB each)
Stage 5 rootfs            ✅ LibreOffice removed + qbootctl compiled + ext4 rootfs
Stage 6 firmware tree     ✅ novatek/sm8250/cirrus/hexagonfs injected into rootfs
Stage 7 userspace services✅ elish-* scripts/services + sensor local packages injected into rootfs
Stage 8 flash + verify    ✅ done (GNOME; touch / Wi-Fi / Bluetooth / camera / charging / suspend / audio / light sensor / HDR verified; auto-rotation pending)
```

Dependencies: stages 2,3 → stage 4; stage 5 → stages 6,7; stages 1,4,7 → stage 8.

---

## 4. Per-stage technical approach

### Stage 1: U-Boot

- Source: mainline U-Boot v2026.10 (qcom_defconfig + vendor/uboot/elish.config + patches)
- Build: GNU cross toolchain (gcc-aarch64-linux-gnu + GNU ld.bfd, ld.lld must not be used)
- Output: u-boot.img (664 KiB / 679,936 bytes, ARM64 Image header verified) → flashed to boot_b

### Stage 2: Kernel

Reuses the elish-7.3.8 kernel source (mainline v7.3.8 + SM8250 delta) + 9 patches + base config, swapping in the fragments:

| Input | Notes |
|-------|-------|
| Source | linux-elish-7.3.8 (sha512 pinned) |
| 9 patches | vendor/kernel/patches/: TDM speaker, mic ADC, rear camera, depth-sensor detach, HDR capability publish, PQ tone-map (B-197/B-200/B-201 fixes), panel clock, camera rotation (rear 0°/front 180°), hide HFLIP/VFLIP |
| fragment 50-btrfs-builtin | CONFIG_BTRFS_FS=y kept built-in (fallback); root is ext4 (base config =y); f2fs removed |
| fragment 60-bluetooth-full | adds RFCOMM/BNEP/HIDP/MSFTEXT/AOSPEXT |
| fragment 70-thp-madvise | desktop interaction latency tuning |
| fragment 80-landlock | CONFIG_SECURITY_LANDLOCK=y (Flatpak sandbox hardening) |
| fragment 90-devfreq-thermal | CONFIG_DEVFREQ_THERMAL=y (GPU registers as devfreq cooling device; 85 °C passive trips can downclock) |
| EFI stub | base config already has CONFIG_EFI_STUB=y |

- Build: LLVM (clang + ld.lld), `make Image.gz dtbs modules`
- Output (output/kernel/): Image, Image.gz, dtbs/qcom/sm8250-xiaomi-elish-{csot,boe}.dtb, modules.tar.zst, config-fedora

### Stage 3: initramfs (dracut)

The new chain's initramfs uses dracut (Fedora-native), embedded in scripts/build-rootfs.sh, solving two problems:

1. **Early GPU firmware**: a650_gmu.bin / a650_sqe.fw / a650_zap.mbn are packed into the initramfs via install_items.
2. **Module load ordering**: touch `nt36523_ts` and remoteproc `qcom_q6v5_pas` must not probe before
   firmware is ready, otherwise request_firmware returns -2 with no retry → the device fails permanently.
   dracut uses add_drivers to load the panel early and omit_drivers to defer touch/remoteproc until after root mount.

The resulting dracut config (/etc/dracut.conf.d/elish.conf):

```ini
add_drivers+=" panel-novatek-nt36523 "
omit_drivers+=" nt36523_ts qcom_q6v5_pas "
install_items+=" /usr/lib/firmware/qcom/a650_gmu.bin /usr/lib/firmware/qcom/a650_sqe.fw /usr/lib/firmware/qcom/sm8250/xiaomi/elish/a650_zap.mbn "
compress="gzip"
early_microcode="no"
```

- compress="gzip" aligns with the kernel's CONFIG_RD_GZIP=y.
- early_microcode="no": inside chroot, /proc/cpuinfo reports the host x86 CPU, so dracut would
  wrongly generate AuthenticAMD.bin; disabling it yields a pure gzip initramfs with a cleaner structure.
- Missing-file guard: after exporting, scripts/build-rootfs.sh unpacks the initramfs and checks, against a
  cpio filename list, that the panel module + 3 GPU firmware files exist and that
  nt36523_ts/qcom_q6v5_pas do not.

Output: output/initramfs/initramfs-7.3.8.img (87 MB gzip).

### Stage 4: ESP image

- Script: scripts/build-esp.sh, 384 MiB, 4096-byte-sector FAT32 (UFS logical block requirement)
- Embedded cmdline: quiet rootwait root=PARTLABEL=linux rootfstype=ext4 console=tty0
  loglevel=4 systemd.gpt_auto=no cma=256M
- Output: esp-csot.img and esp-boe.img per panel (--panel csot|boe|both),
  passing BPB check + fsck.fat + mdir triple verification
- BOOTAA64.EFI: Fedora systemd-262 (141 KB)
- Kernel: output/kernel/Image (48 MB, MZ header = EFI stub present)

### Stage 5: rootfs

- Script: scripts/build-rootfs.sh, Fedora raw → ext4 rootfs.img (PARTLABEL=linux)
- Customization: ext4 rootfs, LibreOffice removed, qbootctl compiled & installed,
  Fedora stock kernel removed, fstab keeps only PARTLABEL=linux /, Asia/Shanghai timezone,
  zh_CN.UTF-8 locale, hostname elish, GDM enabled, device services enabled, modules.dep completed
- Output: output/rootfs/rootfs.img (9.27 GB)

Additional packages Fedora needs beyond upstream:

| Package | Reason |
|---------|--------|
| `rtkit` | real-time scheduling for Mutter KMS threads; otherwise the desktop stutters |
| `wireless-regdb` | without it the kernel fails to load `regulatory.db` and Wi-Fi falls back to the world domain |
| `bluez` / `bluez-utils` | bluetooth stack |
| `libssc` / `hexagonrpcd` | upstream local packages with no Fedora equivalent; must be compiled & installed |
| `iio-sensor-proxy` | exists in Fedora, but needs the claim-race patch |

> Upstream's `80-landlock-sandbox.config` is Arch pacman-sandbox specific; Fedora uses dnf, so that fragment is not needed.

### Stage 6: Firmware tree

Inject lujianhua/xiaomi-elish-firmware into rootfs (scripts/build-rootfs.sh section 4c, downloaded and sha256-verified):

| Firmware | Destination | Solves |
|----------|-------------|--------|
| novatek touch | /usr/lib/firmware/novatek/ | touch |
| remoteproc | /usr/lib/firmware/qcom/sm8250/xiaomi/elish/*.mbn | audio/sensor/video DSP |
| cirrus audio | /usr/lib/firmware/cirrus/ | speaker DSP |
| hexagonfs | /usr/share/qcom/sm8250/Xiaomi/elish/ (28MB/289 files) | accelerometer/ambient light/auto-rotate |

### Stage 7: Userspace services

Port upstream configs/rootfs's elish-* scripts and services to Fedora (static assets vendored into vendor/rootfs/):

| Function | Components |
|----------|------------|
| Wi-Fi MAC | wlp-mac.service + elish-wlan-mac + 10-mac-random.conf |
| Bluetooth address | elish-bt-mac.service + elish-mac-address |
| Bluetooth HID | modules-load.d/elish-bluetooth-hid.conf |
| Sensors/rotation | hexagonrpcd + elish-qcom-rootfs + libssc + iio-sensor-proxy + GNOME extension |
| Audio | UCM + modprobe.d/50-snd-soc-sm8250.conf + wireplumber mic format |
| Camera/HDR | elish-cam-raw + elish-hdr + dmaheap tmpfiles |
| Fast charge/power | kernel sc8551-cp-manager + elish-charge-control + elish-powerprofiles (elish-fastcharge retired 2026-12-29) |
| Logs/memory | log2ram + zram-generator |
| Desktop details | dconf + gschema override |

Local packages Fedora must compile itself: libssc, hexagonrpcd, iio-sensor-proxy (with the claim-race
patch), and qbootctl — all compiled and installed under qemu arm64 emulation in scripts/build-rootfs.sh's GUEST section.

---

## 5. qbootctl (slot management + anti-brick)

| Item | Value |
|------|-------|
| Source | linux-msm/qbootctl @ 39a6e6da (sha256 pinned) |
| Build | scripts/build-rootfs.sh GUEST section (meson+ninja+gcc inside chroot) |
| Install | /usr/local/bin/qbootctl |
| Use | manual A/B slot switch: sudo qbootctl -s a (same as -s 0, Android) / -s b (same as -s 1, Linux) |

> ⚠️ Anti-brick mechanism: after switching to the U-Boot chain, ABL's slot retry counter still
> decrements and, on reaching zero, falls back to slot A (Android). The anti-brick service
> elish-mark-boot.service (oneshot, runs qbootctl -m on boot to reset the counter) is wired to
> multi-user.target and only runs after a successful boot; when troubleshooting you can disable it
> anytime with systemctl disable/mask elish-mark-boot.service.

---

*Build flow: README.md; flashing steps: docs/Installation-Guide.md.*
