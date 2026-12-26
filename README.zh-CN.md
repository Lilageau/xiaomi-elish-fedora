# xiaomi-elish Fedora 45 移植

[English](README.md) | **简体中文**

把小米平板 5 Pro（代号 elish，高通 SM8250）从原项目 [Magma-71453/xiaomi-mipad5pro-archlinuxarm](https://github.com/Magma-71453/xiaomi-mipad5pro-archlinuxarm)
的 Arch Linux ARM 方案，改造为 **Fedora 45 Workstation + ext4 + GNOME**。

启动链（与原项目最新版 U-Boot/ESP 方案一致）：

```
ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(ext4 Fedora 根分区)
```

---

## 一、目录结构

```
fedora-elish/
├── scripts/                # 构建与刷机脚本
│   ├── build-uboot.sh      #   ⓪ U-Boot 构建（可复用原项目产物，见下）
│   ├── build-kernel.sh     #   ① 内核构建（Image/dtbs/modules）
│   ├── build-rootfs.sh     #   ② rootfs 构建（固件树/服务/本地包注入 + initramfs）
│   ├── build-esp.sh        #   ③ ESP 镜像构建（systemd-boot + 内核 + initramfs + DTB）
│   ├── build-update.sh     #   ④ 增量更新包组装（确定性 tar.gz，见 §四）
│   ├── update.sh           #   设备端增量更新脚本（随增量包分发）
│   ├── update-package-README.md.in # 增量包内 README 模板
│   └── flash.bat           #   Windows 一键刷机（擦 dtbo_b + 刷 boot_b/esp/linux）
├── vendor/                 # vendor 的静态资产（本项目已自包含，不依赖原项目）
│   ├── kernel/             #   pmOS 内核 base config + 34 个设备补丁 + config fragment
│   │   ├── config-postmarketos-qcom-sm8250.aarch64
│   │   ├── fragments/      #   Fedora 版内核 config fragment（ext4/btrfs 保留/landlock/蓝牙/THP/温控/相机/Debug/充电/指纹/ThinLTO/GPS/no-BTF）
│   │   └── patches/        #   0001–0034 设备补丁
│   ├── patches/            #   qsee-supplicant RPMB/Gatekeeper 补丁（build-rootfs 4e 段使用）
│   ├── rootfs/             #   elish-* 设备服务/脚本/UCM/dconf（含防砖服务 elish-mark-boot.service）
│   ├── packages/patches/   #   libssc / iio-sensor-proxy / libgtop 本地包补丁
│   ├── rpm/                #   elish-libcamera-tuning（libcamera SoftISP 调优，%config(noreplace)）
│   └── uboot/              #   U-Boot config fragment + 补丁 + make-bootimg.py
├── docs/                   # 项目文档
│   ├── 技术路线.md         #   整体技术方案蓝图（怎么做、按什么顺序）
│   ├── 安装指南.md         #   从零到开机（分区 + 刷机 + 双启动，面向最终用户）
│   ├── RELEASE.md          #   发布说明与更新记录
│   ├── 设计决策记录.md     #   已实施设计决策存档（三系统引导整合 + btrfs→ext4）
│   ├── 改造补丁清单.md     #   全部补丁与系统级改造清单（来源/日期/状态/实现方式）
│   ├── gpu-turnip.md       #   mesa-turnip（Turnip Vulkan）opt-in 说明
│   ├── hdr.md              #   HDR 能力发布与 PQ tone-map
│   ├── audio.md            #   音频（TDM 扬声器 / 麦克风）
│   ├── power-charging.md   #   电源与快充
│   ├── network-mac.md      #   网络与 MAC
│   ├── log2ram.md          #   日志写内存方案
│   ├── sensors-camera-plan.md # 传感器与相机规划
│   ├── Technical-Roadmap.md #   技术路线英文版
│   └── Installation-Guide.md #  安装指南英文版
├── tools/                  # 随发布包分发的工具（git 忽略，不进仓库）
│   ├── parted              #   aarch64 静态分区工具（手动分区时推送到平板）
│   └── windows/            #   fastboot.exe / adb.exe + 运行库
├── output/                 # 构建产物（刷机用，勿手改；git 忽略）
└── .build/                 # 构建缓存与中间产物（git 忽略，可整目录删除重建）
```

---

## 二、前置依赖

### tools/（发布包二进制，git 忽略）

`tools/` 随发布包分发，**有意不进 git**。只有「重新打包发布」或「在 Windows 上刷机」才需要它；仅编译镜像（内核/rootfs/esp）用不到。

| 文件 | 获取方式 |
|------|---------|
| `tools/windows/`（`adb.exe`、`fastboot.exe`、`AdbWinApi.dll`、`AdbWinUsbApi.dll`、`NOTICE.txt`、`source.properties`） | Google Android SDK platform-tools（Windows 版）——从 [developer.android.com/tools/releases/platform-tools](https://developer.android.com/tools/releases/platform-tools) 下载 `platform-tools-latest-windows.zip`，解压后把上述文件拷入 `tools/windows/` |
| `tools/parted`（aarch64 **静态** parted 3.5，手动分区时推送到平板） | 无稳定公开下载源。最简做法：直接复用最新 GitHub release 包里的 `tools/parted`；否则用 GNU parted 3.5 源码做 aarch64 静态交叉编译，或从 renegade-project 的 `tools/parted.7z`（[链接](https://renegade-project.tech/tools/parted.7z)，可能被地域/UA 拦截）解压提取 |

### 通用（所有脚本）
- Linux（x86_64 或 aarch64 均可），**root 权限**（loop 设备 / chroot / 挂载）
- `bash` `curl` `git` `rsync` `python3` `sha256sum` `tar` `gzip` `xz`

### scripts/build-kernel.sh（交叉编译，clang/LLVM）
- `clang` `ld.lld` `llvm-ar` `llvm-nm` `llvm-objcopy` `pahole` `flex` `bison` `bc` `make` `perl` `dtc`

### scripts/build-rootfs.sh（chroot + qemu 用户态）
- `qemu-aarch64-static`（并已注册 binfmt_misc）
- `losetup` `kpartx` `mount` `btrfs` `mkfs.ext4` `depmod`（kmod 包）`xz`
- 内核模块注入用 `tar --zstd`（zstd 支持）

### scripts/build-esp.sh
- `mkfs.fat` `fsck.fat`（dosfstools）`mcopy` `mdir` `mmd`（mtools）
- `bsdtar`（libarchive-tools）或 `rpm2cpio`（rpm）+ `cpio`（自动提取 systemd-boot 用）

### scripts/build-uboot.sh（可选）
- `aarch64-linux-gnu-gcc` + `aarch64-linux-gnu-ld.bfd`（GNU 交叉工具链，**不能用 ld.lld**）

> 建议在 Debian/Ubuntu 系上：`apt install qemu-user-static binfmt-support kmod btrfs-progs dosfstools mtools xz-utils clang lld llvm pahole flex bison bc libelf-dev gcc-aarch64-linux-gnu`

---

## 三、构建流程

按依赖顺序执行，产物写入 `output/`：

```sh
# ⓪（可选）U-Boot → output/uboot/u-boot.img
#   也可直接复用原项目已验证产物（sha256 见 docs/安装指南.md），无需重编。
bash scripts/build-uboot.sh

# ① 内核 → output/kernel/{Image, Image.gz, dtbs/, modules.tar.zst, config-fedora}
bash scripts/build-kernel.sh

# ② rootfs → output/rootfs/rootfs.img + output/initramfs/initramfs-*.img
#   耗时最长（下载 3.2G Fedora raw + qemu 模拟编译 5 个本地包），约 40-60 分钟。
bash scripts/build-rootfs.sh            # 已下载过可加 --skip-download 跳过镜像下载

# ③ ESP → output/esp/esp-csot.img
#    --efi 可省略：缺省自动下载 systemd-boot 并提取到 output/efi/BOOTAA64.EFI
#    --dtb-*-fpc 可选：FPC 指纹芯片变体（不传则镜像内仅含 Goodix 变体的 2 个 DTB）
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

三件刷机产物最终汇齐于：

| 产物 | 目标分区 | 用途 |
|------|----------|------|
| `output/uboot/u-boot.img` | `boot_b` | U-Boot（A/B 启动链第一环） |
| `output/esp/esp-csot.img` / `esp-boe.img` | `esp` | systemd-boot + 内核 + initramfs + 4 个 DTB（面板 × 指纹芯片全量放入，引导菜单再选变体） |
| `output/rootfs/rootfs.img` | `linux` | Fedora ext4 根分区 |

刷写与真机验证见 `docs/安装指南.md`（手动分区教程 + Windows 一键刷机脚本）。

---

## 四、可移植性说明

本项目已做到**自包含**，在任意 Linux 机器上均可复现构建：

- **静态资产已 vendor**：内核 base config、9 个补丁、elish-* 设备服务、UCM、dconf、
  本地包补丁、U-Boot config/patch/make-bootimg.py 全部收录在 `vendor/`，不再读取原项目。
- **大文件走网络下载**（URL + sha256 固化在脚本内，落盘前校验）：
  - Fedora 45 raw 镜像（3.2G）
  - elish-7.3.8 内核源码 tarball（~258 MiB，GitHub Magma-71453 release）
  - 设备固件归档 elish-firmware（~27M，GitHub）
  - libssc / iio-sensor-proxy / hexagonrpc / qbootctl / libgtop 源码
  - （可选）mesa-turnip 源码（`--with-turnip` 时才下载）
  - GPU 固件 a650_gmu.bin / a650_sqe.fw / a650_zap.mbn
  - U-Boot v2026.10 源码（~47M）
- **可选缓存加速**：设置 `SRC_REPO` / `REPO_DIR` 指向原项目克隆，可复用其已预热的
  下载缓存（内核源码、固件归档），避免重复下载。不设置则独立下载，功能等价。
- **增量更新包同样可复现**：`scripts/build-update.sh` 从 git（`update.sh`）与构建产物
  （内核件/模块/USTC 源配置）组装增量包，生成包内 `SHA256SUMS` 并打**确定性 tar.gz**
  （固定排序/mtime/owner），相同输入字节级复现。用法见脚本头部注释。

```sh
# 可选：复用原项目缓存加速（仅加速，非必需）
SRC_REPO=/path/to/xiaomi-mipad5pro-archlinuxarm bash scripts/build-rootfs.sh
```

### 与原项目的关键差异

| 维度 | 原项目 (Arch) | 本项目 (Fedora) |
|------|--------------|-----------------|
| 根文件系统 | f2fs | ext4（开 discard） |
| initramfs | mkinitcpio | dracut（模块加载顺序 + GPU 早期固件） |
| 内核 | elish-7.3.8 源码 + 补丁 | 同源码 + 补丁，换 ext4/landlock/蓝牙/THP fragment（btrfs 保留内置、f2fs 移除） |
| 包管理 | pacman | dnf（移除 LibreOffice、官方内核） |
| A/B 防砖 | qbootctl | qbootctl（chroot 内编译安装） |
| 传感器栈 | libssc + iio-sensor-proxy + hexagonrpcd | 同源，dnf 安装依赖后本地编译 |

---

## 五、已知状态（2026-12-26）

- ✅ 启动链（U-Boot / ESP / rootfs）三件产物可构建、已校验
- ✅ 内核（34 补丁 + ext4 内置 + 蓝牙补全 + THP + 充电/指纹/GPS/ThinLTO；btrfs 保留内置、f2fs 已移除）本地重建验证通过（2026-12-26 全面同步）——34/34 补丁、12 fragment、4 DTB、7 项 SHA256 全过；BTF 因构建环境内存受限暂关（fragment 97，大内存机器可恢复）
- ✅ 根文件系统 btrfs → ext4 迁移完成（卷标 `linux`、保留块 1%、e2fsck 干净）
- ✅ rootfs 定制：移除 LibreOffice、qbootctl 编译成功（aarch64 ELF）、ext4 根分区、
  固件树注入、elish-* 服务注入、传感器本地包（libssc/iio-sensor-proxy/hexagonrpcd）
  编译安装；Arch 专属文件已由 rsync 排除
- ✅ ESP：引导项 `rootfstype=ext4`；systemd-boot 同时写入回退路径（`\EFI\BOOT\BOOTAA64.EFI`）与独立路径（`\EFI\systemd\systemd-bootaa64.efi`）
- ✅ initramfs：含面板模块 + GPU 早期固件，排除触控/remoteproc
- ✅ 版本号按构建日期区分：**v20261215**（首个公开发布版本，Linux 7.2.0：ext4 迁移 + 完整重编修复集）与 **v20261216**（Linux 7.3.8：内核同步 + 四项跟进 + USTC 国内源，当前版）各自独立发版；7z + sha256 清单随版生成、flash.bat 校验值已同步
- ✅ Landlock LSM 本次构建已启用（CONFIG_SECURITY_LANDLOCK=y；Flatpak 沙箱加固）
- ✅ schedplace 已评估、有意不移植：纯体验优化（线程放置微调），内核 EAS（ENERGY_MODEL/schedutil）已兜底，非必需
- ✅ 防砖 slot 标记已修复：elish-mark-boot 显式传 slot _b（无参数 qbootctl 会回退 GPT active bit，可能标记到 Android 的 slot）
- ✅ U-Boot 补丁 0002（systemd-boot 优先）：先试独立路径 `\EFI\systemd\systemd-bootaa64.efi`，Windows bcdboot 覆盖 `\EFI\BOOT\BOOTAA64.EFI` 后 Linux 仍可引导——WOA（Windows on ARM）三启动**引导链侧就绪**（Windows 系统本体待引入，见 `docs/设计决策记录.md`）
- ✅ 从原项目移植 U-Boot 补丁 0003–0005：控制台旋转（横屏引导菜单）、音量键修复（PMIC 上拉 + release 标志）、SMBIOS 型号中性化
- ✅ ESP：同时放 **4 个 DTB + 8 个引导项**（面板 csot/boe × 指纹芯片 Goodix/FPC × 常规/debug），刷错面板或指纹芯片变体也能在引导菜单选对应项救回。指纹芯片为量产二选一：基础 DTB 启用 Goodix GF3626、`*-fpc` DTB 启用 FPC（`xiaomi,elish-fpc-qsee`），两节点互斥
- ✅ libgtop arm64 型号补丁已生效（「关于」页处理器字段回退 lscpu 解析）
- ✅ initramfs 清理：dracut 输出遗留的 `/boot` initramfs（约 88 MiB）已从镜像移除
- ✅ ESP 契约校验：default 引导项存在 + 每个引导项均含 `root=PARTLABEL=linux` + `rootfstype=ext4` + 匹配的变体 DTB（面板 × 指纹芯片）
- ✅ mpv HDR 配置已迁至系统级 `/etc/mpv/mpv.conf`（不再被 `home/` 的 rsync 排除规则丢弃）
- ✅ 四项跟进已并入（随 v20261216 发布，同步自 Arch 上游 2026-12-15）：HDR tone-map 修复（0006 补丁 B-197/B-200/B-201，PCC/GC 真正写入硬件，`msm.hdr_curve` 运行时开关）、相机方向修复（新增 0008/0009：后摄 rotation=0 / 前摄 180，隐藏 HFLIP/VFLIP）、GPU 温控启用（`CONFIG_DEVFREQ_THERMAL=y`，85°C passive trip 可降频）、mesa-turnip 可选组件（`--with-turnip`，默认镜像不含）
- ✅ 真机验证通过（2026-12-15~16）：GNOME 桌面、触摸 / Wi-Fi / 蓝牙 / 相机 / 充电 / 睡眠唤醒 / 音频 / 光线传感器 / HDR 均正常——自动旋转（加速度计）待确认
- ✅ dnf 默认源已固定为 USTC 国内镜像（随 v20261216 生效；Fedora 45 用 dnf5，repo 文件在 `/usr/share/dnf5/repos.d/`，metalink 自动选中的 qlu 等节点会限流 429、导致软件商店一直转圈）——已随 rootfs 重建生效
- ✅ P0–P3 上游修复移植已落树并重建验证（2026-12-18，未刷真机）：0012 fastrpc CMA（B-205/B-208，P0）、0010/0011 相机（B-202/B-203，P1）、Debug Mode 三件套 + 双面板×normal/debug 引导项（P2）、`elish-libcamera-tuning` SoftISP 调优 rpm（P3）——详见 `docs/改造补丁清单.md`

---

## 六、从 v20261215（7.2.0）增量更新

**推荐：用增量更新包**（`xiaomi-elish-fedora45-20261215-to-20261216-update.tar.gz`，约 112.6 MiB，Release 独立资产、不在 7z 镜像包内）。不重刷 rootfs，**/home 与已装软件全部保留**：

```bash
# 1. 推送到设备
adb push xiaomi-elish-fedora45-20261215-to-20261216-update.tar.gz /data/local/tmp/

# 2. 解压并 root 执行
adb shell su -c 'cd /data/local/tmp && tar xf *update.tar.gz && \
  ./xiaomi-elish-fedora45-20261215-to-20261216-update/update.sh'

# 3. 重启生效（uname -r 应显示 7.3.8）
reboot
```

`update.sh` 自动完成三件事，全程校验与备份：

| 步骤 | 内容 | 回滚 |
|---|---|---|
| ① 装模块 | 内核模块 7.3.8 → `/lib/modules/` | 旧 7.2.0 模块保留，无需回滚 |
| ② 换内核件 | 挂载 esp 分区替换 `/vmlinuz` `/initramfs.img` `/dtbs`（loader entries 不变） | 自动备份到 `/var/lib/elish-update/backup-*/boot/` |
| ③ 换源 | dnf 源固化 USTC（幂等，已换过则跳过） | 备份的 `*.repo.orig` 覆盖回去 |

备选路径（esp 挂载失败时脚本会提示）：PC 端 `adb reboot bootloader` → `fastboot flash esp esp-<面板>.img`（面板选择见安装指南）→ 设备上 `./update.sh --no-kernel` 补模块与换源。U-Boot 未变，`boot_b` 不用动。

全量重刷（`flash.bat`）仅在需要彻底重置系统时使用——会清空 /home，请先备份。

---

## 七、许可证

本项目基于 [Magma-71453/xiaomi-mipad5pro-archlinuxarm](https://github.com/Magma-71453/xiaomi-mipad5pro-archlinuxarm)
（GPL-2.0）改造，沿用 **GPL-2.0** 许可证，详见 [LICENSE](./LICENSE)。

---

*技术方案蓝图见《docs/技术路线.md》，刷写步骤见《docs/安装指南.md》。*
