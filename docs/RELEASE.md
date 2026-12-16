Flashes the Xiaomi Pad 5 Pro (`elish`, Snapdragon 870) into **Fedora 45 Workstation (ext4 + GNOME)**, keeping Android dual-boot.

> ✅ Verified on-device (2026-12-15~16): GNOME desktop, touch / Wi-Fi / Bluetooth / camera / charging / suspend-resume / audio / ambient-light sensor / HDR all working. Auto-rotation (accelerometer) still to confirm.

## Highlights

- Boot chain: `ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(ext4)`
- Kernel: Linux 7.3.8 (elish-7.3.8 source + 7 device patches + ext4 built-in + bluetooth + EFI stub, btrfs kept built-in, f2fs removed)
- Root filesystem: ext4 (migrated from btrfs, first-boot auto-grow)
- Dual-boot: slot A = Android fallback, slot B = Linux; auto rollback on boot failure

## What's new in 20261215

- **Root filesystem btrfs → ext4.** btrfs small-write + fsync write amplification can hit
  20–32× on flash; ext4 stays ~4× on small writes / ~1× on large writes, which materially
  reduces NAND wear and extends flash lifetime. `fstrim`/discard is a first-class citizen.
- ext4 reserved blocks reduced 5% → 1% (`mkfs.ext4 -m 1`), reclaiming ~4% of the partition.
- esp cmdline now boots with `rootfstype=ext4` (matches the new filesystem).
- f2fs module removed as legacy cleanup; btrfs is **kept built-in (=y)** purely as a
  rollback safety net in case a future ext4 migration is ever needed.
- First-boot auto-grow via `x-systemd.growfs` (online `resize2fs`) — no initramfs hook needed.
- **Republished 20261215** — this release overwrites the earlier 1215 build with a full
  rebuild so every pending fix is baked in (kernel, rootfs, esp **and** u-boot all rebuilt):
  - U-Boot patch 0002 (systemd-boot-first): the independent path `\EFI\systemd\systemd-bootaa64.efi` is tried before the fallback file, so Windows bcdboot overwriting `\EFI\BOOT\BOOTAA64.EFI` won't break Linux boot (WOA three-boot ready).
  - U-Boot patches 0003–0005: landscape console rotation, volume-key fix (PMIC pull-up + release flag), neutral SMBIOS model.
  - Anti-brick: `elish-mark-boot` passes slot `_b` explicitly (no-arg `qbootctl` could fall back to the GPT active bit and mark Android's slot).
  - Landlock LSM enabled (`CONFIG_SECURITY_LANDLOCK=y`) for Flatpak sandbox hardening.
  - libgtop arm64 model-name fix (About page Processor field falls back to `lscpu`).
  - ESP dual-panel fallback: both panel DTBs + 4 loader entries ship in every image, with a build-time contract check (`root=PARTLABEL=linux` + `rootfstype=ext4` + panel DTB).
  - mpv HDR config moved to system-wide `/etc/mpv/mpv.conf`.
  - initramfs cleanup: leftover `/boot` initramfs (~88 MiB) removed from the image.

## Download

Native 7-Zip volume (single volume, under GitHub's 2 GiB single-file limit):

| Asset | Size | sha256 |
|-------|------|--------|
| `xiaomi-elish-fedora45-20261215.7z.001` | 1.88 GiB | `ee0d9a440b48d16c57ca1c72c33b0fd4f678591cded6bfff76f4946957ac97e6` |
| `xiaomi-elish-fedora45-20261215.7z.sha256` | — | volume checksum manifest |

```sh
sha256sum -c xiaomi-elish-fedora45-20261215.7z.sha256   # 1. verify volume
7z x xiaomi-elish-fedora45-20261215.7z.001              # 2. extract
cd xiaomi-elish-fedora45-20261215
sha256sum -c SHA256SUMS                                  # 3. verify all files
```

> Windows: right-click `xiaomi-elish-fedora45-20261215.7z.001` → 7-Zip → "Extract Here".

## Install

Three steps — **partition → flash → first boot** (full guide: `docs/Installation-Guide.md`):

1. **Partition** (manual): in Recovery, use `tools/parted` to carve `esp` (512 MiB) + `linux` (rest) out of `userdata`; Android partitions stay untouched.
2. **Flash** (one-click): on Windows, double-click `scripts/flash.bat` — erases `dtbo_b`, flashes `boot_b` / `esp` / `linux`, picks the esp image by panel.
3. **First boot**: `fastboot set_active b` → Linux; `fastboot set_active a` → Android.

## Source

Rebuildable on any Linux machine — see `README.md` and the `build-*.sh` scripts. License: **GPL-2.0**.

---

## 简体中文

把小米平板 5 Pro（elish，骁龙 870）刷成 **Fedora 45 Workstation（ext4 + GNOME）**，保留 Android 双启动。已于 2026-12-15~16 真机验证：GNOME 桌面、触摸 / Wi-Fi / 蓝牙 / 相机 / 充电 / 睡眠唤醒 / 音频 / 光线传感器 / HDR 均正常；自动旋转（加速度计）待确认。

**20261215 更新**：根文件系统由 btrfs 迁移为 ext4。btrfs 小写入 + fsync 的写放大在闪存上可达 20–32×，而 ext4 小写入约 4×、大写入约 1×，可明显降低 NAND 磨损、延长闪存寿命，且 `fstrim`/discard 支持完善。ext4 保留块由 5% 降为 1%（`mkfs.ext4 -m 1`），esp 引导参数改为 `rootfstype=ext4`。移除遗留的 f2fs 模块，btrfs 仍内置（=y）仅作回退保险。首次启动由 `x-systemd.growfs` 在线 `resize2fs` 自动扩容。本版为**重新发布（覆盖早前 1215 构建）**：内核、rootfs、esp、u-boot 全部重编，此前待生效的修复全部并入——U-Boot 补丁 0002（systemd-boot 优先：独立路径 `\EFI\systemd\systemd-bootaa64.efi` 优先 + 规范路径回退，兼容 WOA 三启动）与 0003–0005（横屏引导菜单、音量键修复、SMBIOS 型号中性化）、防砖 slot 显式标记 `_b`、Landlock LSM（`CONFIG_SECURITY_LANDLOCK=y`）、libgtop arm64 型号回退 lscpu、ESP 双面板容错 + 契约校验、mpv HDR 系统级配置、initramfs 残留清理。

- 启动链：`ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(ext4)`
- 内核：Linux 7.3.8（elish-7.3.8 源码 + 7 设备补丁 + ext4 内置 + 蓝牙 + EFI stub，btrfs 保留内置，f2fs 已移除）
- 双启动：slot A = Android 兜底，slot B = Linux，启动失败自动回退

压缩包为 7-Zip 单卷（1.88 GiB），解压 `.001` 即可。安装三步：分区（Recovery 里用 `tools/parted` 从 userdata 切出 esp + linux）→ 刷机（Windows 双击 `scripts/flash.bat`）→ 启动（`fastboot set_active b` 进 Linux）。完整教程见 `docs/安装指南.md`。许可证：**GPL-2.0**。
