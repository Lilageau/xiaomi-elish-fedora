Flashes the Xiaomi Pad 5 Pro (`elish`, Snapdragon 870) into **Fedora 45 Workstation (btrfs + GNOME)**, keeping Android dual-boot.

> ⚠️ First on-device release: the boot chain passes static checks, but touch / bluetooth / Wi-Fi / sensors / audio still need real-device verification.

## Highlights

- Boot chain: `ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(btrfs)`
- Kernel: Linux 7.2.0 (pmOS source + 7 device patches + btrfs built-in + bluetooth + EFI stub)
- Root filesystem: btrfs (flattened, transparent compression off, first-boot auto-grow)
- Dual-boot: slot A = Android fallback, slot B = Linux; auto rollback on boot failure

## What's new in 20261214

- **Boot-path decoupling (triple-boot groundwork):** systemd-boot now also lives at
  `\EFI\systemd\systemd-bootaa64.efi`, and U-Boot tries that dedicated path before the
  UEFI fallback `\EFI\BOOT\BOOTAA64.EFI`. This keeps Linux bootable after a future
  Windows-on-ARM install (bcdboot) overwrites the fallback file.
- U-Boot: new patch `0002-efi-bootmgr-systemd-boot-first.patch` on v2026.10.
- esp images: rebuilt with the dual path; `u-boot.img` rebuilt with the new patch.
- `rootfs.img` is unchanged from 20261213.

## Download

Native 7-Zip volumes (GitHub's 2 GiB single-file limit). Put both volumes in the same folder and extract `.001` — it auto-continues, no manual merge:

| Asset | Size | sha256 |
|-------|------|--------|
| `xiaomi-elish-fedora45-20261214.7z.001` | 1.95 GiB | `849c70cd206b362dc0b7cfd8d0b9a4826b629cfcc2e0e97f18d88d62f6f505f6` |
| `xiaomi-elish-fedora45-20261214.7z.002` | 31 MiB | `308eab8c5ca73e4c7bf91763ac3fc8ec6cc68678e54d6ab0224d174214d42ebb` |
| `xiaomi-elish-fedora45-20261214.7z.sha256` | — | volume checksum manifest |

```sh
sha256sum -c xiaomi-elish-fedora45-20261214.7z.sha256   # 1. verify volumes
7z x xiaomi-elish-fedora45-20261214.7z.001              # 2. extract (auto-reads .001/.002)
cd xiaomi-elish-fedora45-20261214
sha256sum -c SHA256SUMS                                  # 3. verify all files
```

> Windows: right-click `xiaomi-elish-fedora45-20261214.7z.001` → 7-Zip → "Extract Here".

## Install

Three steps — **partition → flash → first boot** (full guide: `docs/Installation-Guide.md`):

1. **Partition** (manual): in Recovery, use `tools/parted` to carve `esp` (512 MiB) + `linux` (rest) out of `userdata`; Android partitions stay untouched.
2. **Flash** (one-click): on Windows, double-click `scripts/flash.bat` — erases `dtbo_b`, flashes `boot_b` / `esp` / `linux`, picks the esp image by panel.
3. **First boot**: `fastboot set_active b` → Linux; `fastboot set_active a` → Android.

## Source

Rebuildable on any Linux machine — see `README.md` and the `build-*.sh` scripts. License: **GPL-2.0**.

---

## 简体中文

把小米平板 5 Pro（elish，骁龙 870）刷成 **Fedora 45 Workstation（btrfs + GNOME）**，保留 Android 双启动。首次真机刷写版本：触摸 / 蓝牙 / Wi-Fi / 传感器 / 音频等设备能力需真机逐项实测。

**20261214 更新**：引导链加固（三系统准备）——systemd-boot 现同时放在独立路径 `\EFI\systemd\systemd-bootaa64.efi`，U-Boot 优先从该路径加载，找不到再回退标准路径 `\EFI\BOOT\BOOTAA64.EFI`。这样将来装 Windows-on-ARM（bcdboot 会覆盖标准路径）后，Linux 仍可正常启动。U-Boot 新增补丁 `0002-efi-bootmgr-systemd-boot-first.patch`，esp 镜像与 `u-boot.img` 已重编，`rootfs.img` 与 20261213 版一致。

- 启动链：`ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(btrfs)`
- 内核：Linux 7.2.0（pmOS 源码 + 7 设备补丁 + btrfs 内置 + 蓝牙 + EFI stub）
- 双启动：slot A = Android 兜底，slot B = Linux，启动失败自动回退

压缩包为 7-Zip 原生分卷，两卷放同目录、解压 `.001` 自动连续解压。安装三步：分区（Recovery 里用 `tools/parted` 从 userdata 切出 esp + linux）→ 刷机（Windows 双击 `scripts/flash.bat`）→ 启动（`fastboot set_active b` 进 Linux）。完整教程见 `docs/安装指南.md`。许可证：**GPL-2.0**。
