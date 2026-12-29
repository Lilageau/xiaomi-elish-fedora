Flashes the Xiaomi Pad 5 Pro (`elish`, Snapdragon 870) into **Fedora 45 Workstation (ext4 + GNOME)**, keeping Android dual-boot.

> ✅ Verified on-device (2026-12-15~16): GNOME desktop, touch / Wi-Fi / Bluetooth / camera / charging / suspend-resume / audio / ambient-light sensor / HDR all working. Auto-rotation (accelerometer) still to confirm.
>
> ⚠️ **v20261218 / v20261226 / v20261227**: rebuilt and checksum-verified **without on-device testing** — the P0–P3 fixes (camera flash / fastrpc CMA / Debug Mode) and the 20261226 upstream sync (charging / fingerprint / GNSS / HDR / userland) still need real-hardware confirmation. See `docs/改造补丁清单.md` (appendix: on-device verification to-do).

## Highlights

- Boot chain: `ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(ext4)`
- Kernel: Linux 7.3.8 (elish-7.3.8 source + 34 device patches + ext4 built-in + bluetooth + EFI stub, btrfs kept built-in, f2fs removed)
- Root filesystem: ext4 (migrated from btrfs, first-boot auto-grow)
- Dual-boot: slot A = Android fallback, slot B = Linux; auto rollback on boot failure

## What's new in 20261227 (Linux 7.3.8, hotfix rebuild — current)

- **LADSPA speaker plugins fixed**: the 20261226 build accidentally shipped `elish-speaker-dsp.so` / `elish-speaker-compressor.so` compiled for **x86-64** (host-compiler slip), so wireplumber on the aarch64 device could never load them. Both are now cross-compiled for aarch64, and `build-update.sh` asserts `e_machine == EM_AARCH64` for every ELF file entering the package so this cannot recur.
- **`elish-bt-le-latency.service` fixed**: `ExecStart` pointed at `/usr/lib/elish/` while the binary installs to `/usr/local/bin/`, so the unit always failed with 203/EXEC after the 20261226 incremental update.
- **`rootfs.img` purged of build residue** (~27 MiB: `/root/build`, `/root/stage-hexagonrpcd`, `/root/rpmbuild` no longer leak into the image); the update script now reminds you to reload wireplumber (or reboot) so the speaker DSP actually picks up.
- **Incremental update** (`xiaomi-elish-fedora45-20261218-to-20261227-update.tar.gz`, 110 MiB): same scope as the 20261226 package (kernel files + modules + dnf repos + full userland parity incl. compiled artifacts + all 8 ESP loader entries), with the fixes above. Brings a v20261218 device to full v20261227 parity without a rootfs reflash. **Supersedes** the 20261218-to-20261226 package (which contained the x86-64 LADSPA bug).
- **2026-12-29 revision (service cleanup, repackaged incremental)**: retired the obsolete `elish-fastcharge` supervisor (bq2597x-era; the SC8551 kernel driver no longer exposes the `registers` debug file it needed, so it spun in a 5 s restart loop) and masked `tuned-ppd` (it contested the `net.hadess.PowerProfiles` D-Bus name owned by our `elish-powerprofiles`, stalling boot ~45 s). The update package now ships a `rootfs-delta/REMOVED` list that purges these from upgraded devices (backed up first), and `update.sh` applies it after deployment. Power-profile switching keeps working via `elish-powerprofiles`.
- **2026-12-29 revision 2 (stock display color calibration restored)**: the 15 factory color assets from upstream `elish-display-color` were missing — 10 ICC profiles (`elish-{boe,csot}-{original-srgb,vivid,p3,warm,cold}.icc`) and 5 `.cube` LUTs (`eyecare-{low,medium,high}`, `paper-{color,bw}`) never got generated into `/usr/share/color/icc/elish/`, so `elish-display-color mode/eyecare/paper` and the first-session apply service all failed with "profile not found". They are now pre-generated in `vendor/rootfs/` (deterministic output of `generate-icc.py --with-luts --verify`) and regenerated with verification during `build-rootfs.sh`. The generator also moved to its upstream path `/usr/local/lib/elish-display-color/generate-icc.py` (with a compat symlink at `/usr/local/bin/elish-generate-icc`), so `elish-display-color generate` works on-device for self-repair. Kernel-side HDR/CTM patches were already in place; only these userspace configs were missing.

## What's new in 20261226 (Linux 7.3.8, full upstream sync)

- **Kernel patches 12 → 34**, fragments 7 → 12: charging safety/control (0013–0016/0034), CS35L41 audio (0017–0021), fingerprint stack (0022–0025), Airoha GNSS (0026/0027), display HDR/CTM/60Hz (0028–0030/0033), camera VCM (0031/0032); 0001/0005/0007 refreshed (right_slot 2→1).
- **4 DTBs + 8 loader entries**: panel (csot/boe) × fingerprint chip (Goodix GF3626 / FPC) × mode (normal/debug). The fingerprint chip is **one-of-two per production unit** (mutually exclusive): the base DTB enables Goodix, the `*-fpc` DTB enables FPC (`xiaomi,elish-fpc-qsee`) and disables Goodix — the file naming "fpc" does *not* mean "with/without fingerprint".
- **elish-* userland** (file-injection, 8 packages): charge-control, display-color, speaker-dsp/compressor (LADSPA), airoha-gnss, camera + camera-bridge, system-tweaks; qsee-supplicant 0.1.1 (RPMB/Gatekeeper patch) for the FPC QSEE TA loader.
- Full three-artifact rebuild + contract verification passed on 2026-12-26/27; **no on-device test yet**. BTF disabled on constrained builders (fragment 97; removable on ≥16 GiB).
- **Incremental update** (`xiaomi-elish-fedora45-20261218-to-20261226-update.tar.gz`, 111 MiB): kernel files + modules + dnf repos **plus** full userland parity (incl. compiled artifacts) and all 8 ESP loader entries. Same-kernel update (7.3.8→7.3.8), gated by `/etc/elish-version`. Brings a v20261218 device to full v20261226 parity without a rootfs reflash.

## What's new in 20261218 (Linux 7.3.8, P0–P3 upstream fixes)

- **P0 — fastrpc CMA fix** (patch 0012, B-208 hard lockup / B-205 hot-reboot hang): fastrpc allocates reusable pages from CMA before SCM assign, returns them via reboot notifier.
- **P1 — camera** (patches 0010/0011, B-202/B-203): rear camera bound to PM8150L flash LED (`flash-leds`); sensor drivers implement `get_selection` (true pixel array / crop bounds). New fragment `91-camera-support.config` (`V4L2_FLASH_LED_CLASS=y`, `VIDEO_DW9714=m`).
- **P2 — Debug Mode + observability**: `elish-debug.service` trio (cmdline `elish.debug=1` gated), fragment `92-debug-observability.config` (`SOFTLOCKUP/HARDLOCKUP_DETECTOR`, `DETECT_HUNG_TASK`, `ARM64_PSEUDO_NMI`); ESP now ships **4 loader entries** (csot/boe × normal/debug) with debug cmdline aligned upstream. Fallback initramfs entries not shipped (upstream's are same-image copies).
- **P3 — `elish-libcamera-tuning` rpm** (B-202 front-camera tint): SoftISP tuning YAML for ov13b10/ov8856, installed via local noarch rpm with `%config(noreplace)`.
- **Kernel patches 9 → 12**, fragments 7. Full three-artifact rebuild (kernel / rootfs / esp) + contract verification passed on 2026-12-18; **no on-device test yet**.
- **Incremental update** (`xiaomi-elish-fedora45-20261216-to-20261218-update.tar.gz`, 112.7 MiB): kernel files + modules + dnf repos **plus** the P2 Debug Mode service trio, P3 camera-tuning YAML and all 4 ESP loader entries (all overwritten files auto-backed-up). Same-kernel update (7.3.8→7.3.8) is gated by `/etc/elish-version`, not by `uname -r` — no `--force` needed. This brings a v20261216 device to full v20261218 feature parity without a rootfs reflash.

## What's new in 20261216 (Linux 7.3.8)

- **Kernel synced to Linux 7.3.8** (elish-7.3.8 source + 9 device patches; 20261215
  shipped Linux 7.2.0 + 7 patches). Patch 0006 replaced with the fixed HDR tone-map
  revision; new patches 0008/0009 for camera orientation.
- **HDR tone-map actually works now** (patch 0006 fixed, B-197/B-200/B-201): the 20261215
  revision never programmed PCC/GC on the device (`crtc_state->state` is NULL after
  `swap_state()`). The fix passes the commit state explicitly, adds per-CRTC LUT caching
  and DSPP reservation at modeset. Runtime knob: `msm.hdr_curve` (0 off / 1 100-nit /
  2 203-nit / 3 inverted).
- **Camera orientation fixed** (new patches 0008/0009, B-204): rear OV13B10
  `rotation = <0>`, front OV8856 `rotation = <180>` (was 270 — Snapshot rendered
  sideways portrait previews), and `HFLIP`/`VFLIP` controls hidden from libcamera
  (OV8856 vflip breaks ≥1080p streaming).
- **GPU thermal throttling enabled** (`CONFIG_DEVFREQ_THERMAL=y`, B-196): the GPU now
  registers as a devfreq cooling device, so the 85 °C passive trips in the DTS can
  actually lower GPU frequency. Verified via `emul_temp` on Arch (670 → 587 MHz).
- **mesa-turnip opt-in** (`scripts/build-rootfs.sh --with-turnip`): builds a pinned Mesa main
  Turnip (freedreno Vulkan) ICD for Adreno 650 testing without touching the GL/EGL
  stack; default images do not include it. See `docs/gpu-turnip.md`.
- **dnf default repos pinned to the USTC mirror** (Fedora 45 uses dnf5; repo files live
  in `/usr/share/dnf5/repos.d/`, metalink auto-picks a throttled mirror like qlu →
  HTTP 429 stalls GNOME Software). Verified in the rebuilt rootfs.img.

## What's new in 20261215 (first public release, Linux 7.2.0)

- **Root filesystem btrfs → ext4.** btrfs small-write + fsync write amplification can hit
  20–32× on flash; ext4 stays ~4× on small writes / ~1× on large writes, which materially
  reduces NAND wear and extends flash lifetime. `fstrim`/discard is a first-class citizen.
- ext4 reserved blocks reduced 5% → 1% (`mkfs.ext4 -m 1`), reclaiming ~4% of the partition.
- esp cmdline now boots with `rootfstype=ext4` (matches the new filesystem).
- f2fs module removed as legacy cleanup; btrfs is **kept built-in (=y)** purely as a
  rollback safety net in case a future ext4 migration is ever needed.
- First-boot auto-grow via `x-systemd.growfs` (online `resize2fs`) — no initramfs hook needed.
- **Full rebuild (single build)** — kernel, rootfs, esp **and** u-boot all
  rebuilt so every pending fix is baked in:
  - U-Boot patch 0002 (systemd-boot-first): the independent path `\EFI\systemd\systemd-bootaa64.efi` is tried before the fallback file, so Windows bcdboot overwriting `\EFI\BOOT\BOOTAA64.EFI` won't break Linux boot (WOA three-boot ready on the boot-chain side; the Windows system itself is still to be introduced — see `docs/设计决策记录.md`).
  - U-Boot patches 0003–0005: landscape console rotation, volume-key fix (PMIC pull-up + release flag), neutral SMBIOS model.
  - Anti-brick: `elish-mark-boot` passes slot `_b` explicitly (no-arg `qbootctl` could fall back to the GPT active bit and mark Android's slot).
  - Landlock LSM enabled (`CONFIG_SECURITY_LANDLOCK=y`) for Flatpak sandbox hardening.
  - libgtop arm64 model-name fix (About page Processor field falls back to `lscpu`).
  - ESP dual-panel recovery: both panel DTBs + per-panel loader entries ship in every image, with a build-time contract check (`root=PARTLABEL=linux` + `rootfstype=ext4` + panel DTB).
  - mpv HDR config moved to system-wide `/etc/mpv/mpv.conf`.
  - initramfs cleanup: leftover `/boot` initramfs (~88 MiB) removed from the image.

> Version scheme: one release per build date. **v20261215 is the first public release**
> (Linux 7.2.0 era); v20261216 = Linux 7.3.8 era; v20261218 = 7.3.8 + P0–P3 fixes.
> Devices on 20261215/20261216 can update incrementally (see README §6 Updating). The
> 20261218 incremental package also carries the P2 service trio, P3 camera-tuning YAML and
> all 4 ESP loader entries — full v20261218 parity without a rootfs reflash.

## Download

Native 7-Zip volume (single volume, under GitHub's 2 GiB single-file limit):

v20261227 (current, Linux 7.3.8 + hotfix rebuild):

| Asset | Size | sha256 |
|-------|------|--------|
| `xiaomi-elish-fedora45-20261227.7z.001` | 1.90 GiB | `2d9554b2146d49108520fcfc5981b5a1122789a07cc30d78f47ca1cb08ab0cf6` |
| `xiaomi-elish-fedora45-20261227.7z.sha256` | — | volume checksum manifest |
| `xiaomi-elish-fedora45-20261218-to-20261227-update.tar.gz` | 110 MiB | `0332016416e3372f433e9eb94fa4c1517f51cac9b51357ad10bed8d58261a68c` |
| `xiaomi-elish-fedora45-20261218-to-20261227-update.tar.gz.sha256` | — | checksum manifest |

v20261226 (Linux 7.3.8 + full upstream sync):

| Asset | Size | sha256 |
|-------|------|--------|
| `xiaomi-elish-fedora45-20261226.7z.001` | 1.92 GiB | `cb31ce966b8cc54380588255a4fee63a8bb8f48ec112e5c4d887fb39dc070dd8` |
| `xiaomi-elish-fedora45-20261226.7z.sha256` | — | volume checksum manifest |
| `xiaomi-elish-fedora45-20261218-to-20261226-update.tar.gz` | 111 MiB | `88a4c0e04d485a4a9af3da5e53fc7ed36180f83bd628c96c8545ccbff74dd8eb` |
| `xiaomi-elish-fedora45-20261218-to-20261226-update.tar.gz.sha256` | — | checksum manifest |

v20261218 (Linux 7.3.8 + P0–P3 fixes):

| Asset | Size | sha256 |
|-------|------|--------|
| `xiaomi-elish-fedora45-20261218.7z.001` | 1.92 GiB | `fc37ec5534b1dcd862d54d305e262b5d63347e856b0460bca317ca9017990d27` |
| `xiaomi-elish-fedora45-20261218.7z.sha256` | — | volume checksum manifest |
| `xiaomi-elish-fedora45-20261216-to-20261218-update.tar.gz` | 112.7 MiB | `f7275fe0b781d378c269efb2203a180733e4945917d3a36b50fa5bf360b68378` |
| `xiaomi-elish-fedora45-20261216-to-20261218-update.tar.gz.sha256` | — | checksum manifest |

v20261216 (Linux 7.3.8):

| Asset | Size | sha256 |
|-------|------|--------|
| `xiaomi-elish-fedora45-20261216.7z.001` | 1.94 GiB | `5086911f845f657d4526945c4ad2c34891ed946c6dfb3fa1a9f26aaee219f858` |
| `xiaomi-elish-fedora45-20261216.7z.sha256` | — | volume checksum manifest |
| `xiaomi-elish-fedora45-20261215-to-20261216-update.tar.gz` | 112.6 MiB | `54f3860b2ebd70cbd56c3946c3e43a2de02ecf1d9e4151c6a30f6043b98a43d9` |
| `xiaomi-elish-fedora45-20261215-to-20261216-update.tar.gz.sha256` | — | checksum manifest |

v20261215 (first public release, Linux 7.2.0):

| Asset | Size | sha256 |
|-------|------|--------|
| `xiaomi-elish-fedora45-20261215.7z.001` | 1.88 GiB | `ee0d9a440b48d16c57ca1c72c33b0fd4f678591cded6bfff76f4946957ac97e6` |
| `xiaomi-elish-fedora45-20261215.7z.sha256` | — | volume checksum manifest |
| `SHA256SUMS` | — | in-package file manifest (also shipped inside the archive) |

> **Incremental update from v20261215 (7.2.0)**: download the `update.tar.gz` asset
> (not part of the 7z image package), push it to the device and run `update.sh` as
> root — installs the 7.3.8 modules, swaps the kernel files on the esp partition
> (with automatic backup) and pins dnf to the USTC mirror. Keeps /home and all
> installed packages. See the README inside the package.

```sh
sha256sum -c xiaomi-elish-fedora45-20261226.7z.sha256   # 1. verify volume
7z x xiaomi-elish-fedora45-20261226.7z.001              # 2. extract
cd xiaomi-elish-fedora45-20261226
sha256sum -c SHA256SUMS                                  # 3. verify all files
```

> Windows: right-click `xiaomi-elish-fedora45-20261226.7z.001` → 7-Zip → "Extract Here".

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

> ⚠️ **v20261218 / v20261226**：已完成重建与校验但**未刷真机验证**——P0–P3 修复（相机闪光灯 / fastrpc CMA / Debug Mode）与 20261226 上游全面同步（充电 / 指纹 / GNSS / HDR / 用户态）仍待真机确认，见 `docs/改造补丁清单.md` 附录「真机验证待办」。

**20261226 更新（当前，Linux 7.3.8，上游全面同步）**：内核补丁 12→34、fragment 7→12——充电安全/控制（0013–0016/0034）、CS35L41 音频（0017–0021）、指纹栈（0022–0025）、Airoha GNSS（0026/0027）、显示 HDR/CTM/60Hz（0028–0030/0033）、相机 VCM（0031/0032），并修订 0001/0005/0007（right_slot 2→1）。**4 DTB + 8 引导项**：面板（csot/boe）× 指纹芯片（Goodix GF3626 / FPC）× 模式（常规/debug）。**指纹芯片为量产二选一、互斥启用**——基础 DTB 启用 Goodix，`*-fpc` DTB 启用 FPC（`xiaomi,elish-fpc-qsee`）并禁用 Goodix；命名里的 fpc **不表示「有无指纹」**，而表示「FPC 还是 Goodix」。用户态 8 个 elish-* 包文件注入（充电控制/显示色彩/扬声器 DSP/GNSS/相机/系统调优）+ qsee-supplicant 0.1.1（RPMB/Gatekeeper 补丁，FPC QSEE TA 加载器）。三件套重建 + 契约校验通过（2026-12-26/27），**尚未真机验证**；BTF 在小内存构建机暂关（fragment 97）。增量更新包 `xiaomi-elish-fedora45-20261218-to-20261226-update.tar.gz`（111 MiB）含内核件 + 模块 + dnf 源 + 用户态全量对等（含编译件）+ 全部 8 个 ESP 引导项，v20261218 设备可直接增量升到 v20261226 完整功能，无需全量重刷。

**20261218 更新（Linux 7.3.8 + P0–P3 上游修复）**：① **P0 — fastrpc CMA 修复**（0012，B-208 硬锁死 / B-205 热重启挂起：先从 CMA 分配可复用页面再 SCM assign，reboot notifier 归还）；② **P1 — 相机**（0010/0011，B-202/B-203：后摄绑定 PM8150L 闪光灯、传感器实现 `get_selection`；新增 fragment `91-camera-support.config`）；③ **P2 — Debug Mode + 可观测性**（`elish-debug.service` 三件套由 cmdline `elish.debug=1` 条件激活，fragment `92-debug-observability.config`，ESP 4 个引导项 csot/boe × 正常/debug；不做 fallback initramfs——上游为同款副本）；④ **P3 — `elish-libcamera-tuning` rpm**（B-202 前摄偏色，ov13b10/ov8856 SoftISP 调优 YAML，本地 noarch rpm `%config(noreplace)`）。内核补丁 9→12、fragment 7 个，2026-12-18 三件套完整重建 + 契约校验通过，**尚未真机验证**。增量更新包（`xiaomi-elish-fedora45-20261216-to-20261218-update.tar.gz`，112.7 MiB）**除内核件 + 模块 + dnf 源外，还携带 P2 服务三件套、P3 相机调优 YAML 与全部 4 个 ESP 引导项**（覆盖前自动备份）；本次为同内核增量（7.3.8→7.3.8），设备端以 `/etc/elish-version` 标记判断是否已更新（无需 `--force`），v20261216 设备可直接增量升到 v20261218 完整功能，无需全量重刷。

**20261216 更新（Linux 7.3.8）**：内核源码同步到 elish-7.3.8（mainline v7.3.8 + SM8250 delta），补丁从 7 个增至 9 个（20261215 为 Linux 7.2.0 + 7 补丁）。四项跟进全部并入：① **HDR tone-map 真正生效**（0006 补丁替换为修复版 B-197/B-200/B-201：20261215 版在 `swap_state()` 后 `crtc_state->state` 为 NULL，PCC/GC 从未写入硬件；现显式传入 commit state，并加入 per-CRTC LUT 缓存与 DSPP 预留；运行时开关 `msm.hdr_curve`）；② **相机方向修复**（新增 0008/0009，B-204：后摄 OV13B10 `rotation=0`、前摄 OV8856 `rotation=180`，原 270 导致 Snapshot 横向竖拍预览；并隐藏 HFLIP/VFLIP 控件避免 libcamera 翻转传感器打断 OV8856 高分辨率出流）；③ **GPU 温控启用**（`CONFIG_DEVFREQ_THERMAL=y`，B-196：GPU 注册为 devfreq cooling device，DTS 85°C passive trip 可真正降频）；④ **mesa-turnip 可选组件**（`scripts/build-rootfs.sh --with-turnip` 编译固定 Mesa main 快照的 Turnip Vulkan ICD，仅替换两个文件、不动 GL/EGL，默认镜像不含，见 `docs/gpu-turnip.md`）。另：dnf 默认源已固定为 USTC 国内镜像（Fedora 45 用 dnf5，repo 文件在 `/usr/share/dnf5/repos.d/`，metalink 自动选中的 qlu 等节点会限流 429、导致软件商店一直转圈），已在重建的 rootfs.img 中实测生效。

**20261215 更新（首个公开发布版本，Linux 7.2.0）**：根文件系统由 btrfs 迁移为 ext4。btrfs 小写入 + fsync 的写放大在闪存上可达 20–32×，而 ext4 小写入约 4×、大写入约 1×，可明显降低 NAND 磨损、延长闪存寿命，且 `fstrim`/discard 支持完善。ext4 保留块由 5% 降为 1%（`mkfs.ext4 -m 1`），esp 引导参数改为 `rootfstype=ext4`。移除遗留的 f2fs 模块，btrfs 仍内置（=y）仅作回退保险。首次启动由 `x-systemd.growfs` 在线 `resize2fs` 自动扩容。本版**完整重编一次**：内核、rootfs、esp、u-boot 全部重编，此前待生效的修复全部并入——U-Boot 补丁 0002（systemd-boot 优先：独立路径 `\EFI\systemd\systemd-bootaa64.efi` 优先 + 规范路径回退，WOA 三启动引导链侧就绪、Windows 系统本体待引入，见 `docs/设计决策记录.md`）与 0003–0005（横屏引导菜单、音量键修复、SMBIOS 型号中性化）、防砖 slot 显式标记 `_b`、Landlock LSM（`CONFIG_SECURITY_LANDLOCK=y`）、libgtop arm64 型号回退 lscpu、ESP 双面板容错 + 契约校验、mpv HDR 系统级配置、initramfs 残留清理。

> 版本号规则：一个构建日期一个版本。**v20261215 为首个公开发布版本**（Linux 7.2.0 时代）；v20261216 = Linux 7.3.8 时代；v20261218 = 7.3.8 + P0–P3 修复；v20261226 = 7.3.8 + 上游全面同步（34 补丁 / 用户态 / 4 DTB·8 引导项）。
> 仍在 20261215/20261216/20261218 的设备可增量更新（见 README §六）；20261226 增量包已包含用户态全量对等与全部 8 个引导项，无需全量重刷即可升到完整功能。

- 启动链：`ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(ext4)`
- 内核：Linux 7.3.8（elish-7.3.8 源码 + 34 设备补丁 + ext4 内置 + 蓝牙 + EFI stub，btrfs 保留内置，f2fs 已移除）
- 双启动：slot A = Android 兜底，slot B = Linux，启动失败自动回退

压缩包为 7-Zip 单卷（1.92 GiB，sha256 `cb31ce96…0dd8`），解压 `.001` 即可。首个公开发布版本 v20261215（Linux 7.2.0）的镜像包 `xiaomi-elish-fedora45-20261215.7z.001`（1.88 GiB，sha256 `ee0d9a44…c97e6`）在对应 Release 页归档。另有**增量更新包** `xiaomi-elish-fedora45-20261218-to-20261226-update.tar.gz`（111 MiB，独立资产、不在 7z 镜像包内）：给 v20261218 设备增量升到 v20261226——推送到设备后 root 运行 `update.sh`，自动装模块 + 挂载 esp 换内核件（先备份）+ USTC 换源 + 用户态全量对等与全部 8 个引导项，**不重刷 rootfs、/home 与已装软件保留**。安装三步：分区（Recovery 里用 `tools/parted` 从 userdata 切出 esp + linux）→ 刷机（Windows 双击 `scripts/flash.bat`）→ 启动（`fastboot set_active b` 进 Linux）。完整教程见 `docs/安装指南.md`。许可证：**GPL-2.0**。
