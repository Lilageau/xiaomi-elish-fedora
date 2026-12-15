Flashes the Xiaomi Pad 5 Pro (`elish`, Snapdragon 870) into **Fedora 45 Workstation (ext4 + GNOME)**, keeping Android dual-boot.

> ⚠️ First on-device release: the boot chain passes static checks, but touch / bluetooth / Wi-Fi / sensors / audio still need real-device verification.

## Highlights

- Boot chain: `ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(ext4)`
- Kernel: Linux 7.2.0 (pmOS source + 7 device patches + ext4 built-in + bluetooth + EFI stub, btrfs kept built-in, f2fs removed)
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
- kernel + rootfs + esp all rebuilt; `u-boot.img` is unchanged from 20261214.

## Download

Native 7-Zip volume (single volume, under GitHub's 2 GiB single-file limit):

| Asset | Size | sha256 |
|-------|------|--------|
| `xiaomi-elish-fedora45-20261215.7z.001` | 1.94 GiB | `a6b2847da00c271675e660005a0cebe4f32d46c1fffebff9f189b377f7d72115` |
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

把小米平板 5 Pro（elish，骁龙 870）刷成 **Fedora 45 Workstation（ext4 + GNOME）**，保留 Android 双启动。首次真机刷写版本：触摸 / 蓝牙 / Wi-Fi / 传感器 / 音频等设备能力需真机逐项实测。

**20261215 更新**：根文件系统由 btrfs 迁移为 ext4。btrfs 小写入 + fsync 的写放大在闪存上可达 20–32×，而 ext4 小写入约 4×、大写入约 1×，可明显降低 NAND 磨损、延长闪存寿命，且 `fstrim`/discard 支持完善。ext4 保留块由 5% 降为 1%（`mkfs.ext4 -m 1`），esp 引导参数改为 `rootfstype=ext4`。移除遗留的 f2fs 模块，btrfs 仍内置（=y）仅作回退保险。首次启动由 `x-systemd.growfs` 在线 `resize2fs` 自动扩容。内核、rootfs、esp 均已重编，`u-boot.img` 与 20261214 版一致。

- 启动链：`ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(ext4)`
- 内核：Linux 7.2.0（pmOS 源码 + 7 设备补丁 + ext4 内置 + 蓝牙 + EFI stub，btrfs 保留内置，f2fs 已移除）
- 双启动：slot A = Android 兜底，slot B = Linux，启动失败自动回退

压缩包为 7-Zip 单卷（1.94 GiB），解压 `.001` 即可。安装三步：分区（Recovery 里用 `tools/parted` 从 userdata 切出 esp + linux）→ 刷机（Windows 双击 `scripts/flash.bat`）→ 启动（`fastboot set_active b` 进 Linux）。完整教程见 `docs/安装指南.md`。许可证：**GPL-2.0**。
