#!/usr/bin/env bash
# =============================================================================
# build-rootfs.sh — 构建 xiaomi-elish 的 Fedora 45 rootfs 镜像
#
#   以 Fedora 45 Workstation (aarch64) raw 镜像为底，产出可刷入 `linux`
#   分区（PARTLABEL=linux）的 ext4 rootfs.img。
#
#   关键定制（区别于原版 Fedora raw 镜像）：
#     1. 文件系统：btrfs → ext4（关闭透明压缩）
#     2. 移除 LibreOffice 及其全部组件（libreoffice* / autocorr-*）
#     3. 加入 qbootctl（A/B slot 切换工具，装到 /usr/local/bin/qbootctl）
#     4. 移除 Fedora 官方内核，改用自定义 7.2.0 内核模块
#     5. fstab 挂载 PARTLABEL=linux + x-systemd.growfs 首启扩容
#     6. 时区上海 / locale zh_CN.UTF-8 / hostname elish / 不预置用户
#
#   用法: bash scripts/build-rootfs.sh [--skip-download] [--with-turnip] [--out DIR]
#     --with-turnip  opt-in：额外编译 Mesa main 快照的 freedreno Vulkan ICD
#                    （mesa-turnip），覆盖 mesa-vulkan-drivers 同名文件；默认不装。
# =============================================================================
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BUILD_ROOT="$REPO/.build"
DL_DIR="$BUILD_ROOT/dl"
TREE="$BUILD_ROOT/rootfs/tree"
WORK="$BUILD_ROOT/rootfs"

FEDORA_XZ_NAME="Fedora-Workstation-Disk-45-1.4.aarch64.raw.xz"
FEDORA_XZ_URL="https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Workstation/aarch64/images/$FEDORA_XZ_NAME"
FEDORA_RAW="$DL_DIR/${FEDORA_XZ_NAME%.xz}"           # 解压后的 raw
ROOTFS_IMG_NAME="rootfs.img"
ROOTFS_LABEL="linux"

# 自定义内核模块来自本项目 scripts/build-kernel.sh；设备固件归档 + elish-* 服务已
# vendor 进本项目（vendor/），不依赖原项目。SRC_REPO 仅作为可选缓存加速：
# 复用原项目已下载的固件归档（elish-firmware-51e9ac8.tar.gz）。
SRC_REPO="${SRC_REPO:-}"
MODULES_TAR="$REPO/output/kernel/modules.tar.zst"
FW_ARCHIVE="$DL_DIR/elish-firmware-51e9ac8.tar.gz"
FW_ARCHIVE_URL="https://codeload.github.com/lujianhua/xiaomi-elish-firmware/tar.gz/51e9ac8cd91d88de43fb016530b9421a2713467a"
FW_ARCHIVE_SHA="81461fdb0892528a988ba1aada06e8b91de1665ce764a22d08abd7c0ad6f77f8"
FW_COMMIT_DIR="xiaomi-elish-firmware-51e9ac8cd91d88de43fb016530b9421a2713467a"
GPU_FW_BASE="https://gitlab.com/kernel-firmware/linux-firmware/-/raw/20260916/qcom"

OUT_DIR="${OUT_DIR:-$REPO/output/rootfs}"
SKIP_DOWNLOAD=0
WITH_TURNIP=0
for arg in "$@"; do
    case "$arg" in
        --skip-download) SKIP_DOWNLOAD=1 ;;
        --with-turnip) WITH_TURNIP=1 ;;
        --out) : ;;
        *) : ;;
    esac
done

die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
log()  { printf '[rootfs] %s\n' "$*"; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing tool: $1"; }

# ---------------------------------------------------------------------------
# 0. 前置检查
# ---------------------------------------------------------------------------
for t in xz losetup kpartx mount btrfs mkfs.ext4 qemu-aarch64-static chroot rsync; do
    need "$t"
done
[ "$(id -u)" -eq 0 ] || die "需要 root 权限（loop 设备 / chroot）"

# 沙箱 /dev 是 tmpfs，loop 设备节点可能在 hibernate/resume 后消失（内核
# CONFIG_BLK_DEV_LOOP=y 已内置，只是缺 /dev/loopN 节点）。若 losetup 找不到
# 空闲设备，按主设备号 7 重建节点，避免「cannot find an unused loop device」。
if ! losetup -f >/dev/null 2>&1; then
    log "重建 loop 设备节点 /dev/loop0..15"
    for i in $(seq 0 15); do mknod "/dev/loop$i" b 7 "$i" 2>/dev/null; done
    losetup -f >/dev/null 2>&1 || die "无法创建 loop 设备节点（/dev/loop*）"
fi

mkdir -p "$DL_DIR" "$TREE" "$OUT_DIR"

# ---------------------------------------------------------------------------
# 1. 下载 Fedora raw 镜像（断点续传）
# ---------------------------------------------------------------------------
if [ ! -f "$DL_DIR/$FEDORA_XZ_NAME" ]; then
    [ "$SKIP_DOWNLOAD" -eq 1 ] && die "镜像未下载且指定了 --skip-download"
    log "下载 $FEDORA_XZ_NAME"
    curl -fL --retry 3 -C - -o "$DL_DIR/$FEDORA_XZ_NAME.part" "$FEDORA_XZ_URL"
    mv "$DL_DIR/$FEDORA_XZ_NAME.part" "$DL_DIR/$FEDORA_XZ_NAME"
fi
log "Fedora 镜像: $(stat -c%s "$DL_DIR/$FEDORA_XZ_NAME") bytes"

# ---------------------------------------------------------------------------
# 2. 解压 raw.xz（幂等）
# ---------------------------------------------------------------------------
if [ ! -f "$FEDORA_RAW" ]; then
    log "解压 raw.xz -> raw"
    xz -dk "$DL_DIR/$FEDORA_XZ_NAME"
fi
log "raw 镜像: $(stat -c%s "$FEDORA_RAW") bytes"

# ---------------------------------------------------------------------------
# 3. 挂载 btrfs 根分区并提取子卷内容
# ---------------------------------------------------------------------------
cleanup_loop() {
    set +e
    # 卸载顺序：先卸载 chroot 内的绑定挂载（dev/pts dev sys proc），再卸载顶层树与镜像挂载点。
    # 若 chroot 中途失败，这些挂载会残留，导致下次 rm -rf tree 报 Operation not permitted。
    for m in "$TREE/dev/pts" "$TREE/dev" "$TREE/sys" "$TREE/proc" \
             "$TREE" "$WORK/var" "$WORK/root-sub" "$WORK/mnt"; do
        mountpoint -q "$m" 2>/dev/null && umount "$m" 2>/dev/null
    done
    [ -n "${LOOP:-}" ] && losetup -d "$LOOP" 2>/dev/null
    set -e
}
trap cleanup_loop EXIT

# 启动自愈：上次构建被 SIGKILL（如沙箱休眠回收）时 trap 不会执行，会留下
# 残留挂载 + 孤儿 rsync（仍占用挂载点、阻塞下次 mount 报 File exists）。
# 此处先杀占用 WORK 挂载点的进程、卸载残留挂载、解绑本镜像的 loop，保证幂等重启。
heal_stale_state() {
    set +e
    # 杀掉 cwd/打开文件位于本构建挂载点的孤儿进程（典型是上次的 rsync）
    for d in "$WORK/root-sub" "$WORK/mnt" "$WORK/var" "$TREE"; do
        [ -d "$d" ] || continue
        for pid in $(fuser "$d" 2>/dev/null); do
            [ "$pid" = "$$" ] && continue
            cmd=$(ps -p "$pid" -o comm= 2>/dev/null)
            case "$cmd" in
                rsync|chroot|dnf*|rpm*|gcc*|cc1*|make*|dracut*|qemu-aarch64*|systemd-nspawn)
                    log "清理孤儿进程: $cmd (pid $pid)"
                    kill "$pid" 2>/dev/null
                    ;;
            esac
        done
    done
    sleep 0.5
    for d in "$WORK/root-sub" "$WORK/mnt" "$WORK/var" "$TREE"; do
        [ -d "$d" ] || continue
        for pid in $(fuser "$d" 2>/dev/null); do
            [ "$pid" = "$$" ] && continue
            kill -9 "$pid" 2>/dev/null
        done
    done
    cleanup_loop
    # 解绑指向本 Fedora raw 的所有残留 loop（上次的 LOOP 变量已丢失）
    for lp in $(losetup -j "$FEDORA_RAW" 2>/dev/null | cut -d: -f1); do
        losetup -d "$lp" 2>/dev/null
    done
    set -e
}
heal_stale_state

LOOP=$(losetup -f --show -P "$FEDORA_RAW")
log "loop 设备: $LOOP"
# 等内核识别分区
for i in $(seq 1 20); do [ -e "${LOOP}p3" ] && break; sleep 0.5; done
[ -e "${LOOP}p3" ] || die "未找到第 3 个分区（btrfs 根）: ${LOOP}p3"

# 顶层挂载，列出子卷
mkdir -p "$WORK/mnt"
mount -o ro "${LOOP}p3" "$WORK/mnt"
log "btrfs 子卷列表:"
btrfs subvolume list "$WORK/mnt" || true

# 提取 root 子卷（Fedora 默认子卷名 root）
rm -rf "$TREE"; mkdir -p "$TREE"
mkdir -p "$WORK/root-sub"
mount -o ro,subvol=root "${LOOP}p3" "$WORK/root-sub" 2>/dev/null \
    || mount -o ro,subvolid=5 "${LOOP}p3" "$WORK/root-sub"
log "复制 root 子卷内容..."
rsync -a --info=progress2 "$WORK/root-sub/" "$TREE/"
umount "$WORK/root-sub"

# 合并独立子卷（若 var 为独立子卷则并入 tree/var，避免丢失日志/包状态）
if btrfs subvolume list "$WORK/mnt" | grep -q 'var'; then
    mkdir -p "$WORK/var"
    mount -o ro,subvol=var "${LOOP}p3" "$WORK/var" 2>/dev/null || true
    if mountpoint -q "$WORK/var"; then
        log "合并 var 子卷..."
        rsync -a --info=progress2 "$WORK/var/" "$TREE/var/"
        umount "$WORK/var"
    fi
fi
umount "$WORK/mnt"

# ---------------------------------------------------------------------------
# 4. 注入防砖服务（qbootctl 二进制在 chroot 内编译安装，见 GUEST 段）
# ---------------------------------------------------------------------------
log "安装防砖服务 elish-mark-boot.service（开机跑 elish-mark-boot 脚本显式标记 slot _b，可 disable/mask）"
install -D -m644 "$REPO/vendor/rootfs/etc/systemd/system/elish-mark-boot.service" \
    "$TREE/etc/systemd/system/elish-mark-boot.service"

# ---------------------------------------------------------------------------
# 4b. 注入自定义内核模块（modules.tar.zst -> lib/modules/<kver>）
#     必须做：下方 chroot 会 dnf remove 官方内核；若无此步系统将零模块，
#     WiFi/蓝牙/触控（均为 =m 模块）全部失效。
# ---------------------------------------------------------------------------
log "注入内核模块 modules.tar.zst -> lib/modules/"
[ -f "$MODULES_TAR" ] || die "missing modules.tar.zst（先运行 scripts/build-kernel.sh）"
# 注意：这里管道下游 head -1 会提前退出，令 tar 收到 SIGPIPE；在 set -o pipefail
# 下整条管道的退出码非零，若不加 `|| true` 会触发 set -e 静默退出（无任何报错）。
KREL=$(tar -tf "$MODULES_TAR" | sed -n 's|^lib/modules/\([^/]*\)/.*|\1|p' | head -1 || true)
[ -n "$KREL" ] || die "无法从 modules.tar.zst 解析 kernelrelease"
rm -rf "$TREE/lib/modules/$KREL"
mkdir -p "$TREE/lib/modules"
tar -C "$TREE" --zstd -xf "$MODULES_TAR" lib/modules
log "内核模块: kernelrelease=$KREL，$(find "$TREE/lib/modules/$KREL" -name '*.ko*' | wc -l) 个 .ko"

# modules.tar.zst 来自交叉编译的 modules_install，host 上无 depmod 时不会生成
# modules.dep/modules.alias。这两个文件是 dracut 解析模块依赖、以及运行时
# udev 按 MODALIAS 自动加载 WiFi/蓝牙/触控模块的前提，缺失会静默导致
# initramfs 残缺 + 设备模块不加载。这里用 host 的 kmod（架构无关）补齐。
command -v depmod >/dev/null 2>&1 || die "missing depmod（请先 apt-get install -y kmod）"
depmod -b "$TREE" "$KREL" || die "depmod 生成 modules.dep 失败（kernelrelease=$KREL）"
for m in modules.dep modules.alias modules.symbols modules.softdep; do
    [ -s "$TREE/lib/modules/$KREL/$m" ] || die "depmod 未生成 $m（$TREE/lib/modules/$KREL/$m）"
done
log "modules.dep 已生成: $(wc -l < "$TREE/lib/modules/$KREL/modules.dep") 条依赖 / $(wc -l < "$TREE/lib/modules/$KREL/modules.alias") 条别名"

# --- 修复 modules_install 遗留的两个问题 ---
# 1) build/source 符号链接指向宿主编译目录（如 /workspace/.../.build/obj），真机悬空；
#    模块已编译好，运行时加载不需要该链接，删除以免 modinfo/depmod 报错。
# 2) modules_install 默认不安装 .config；复制编译产物 .config 到 /lib/modules/<kver>/config，
#    供 dracut hostonly 检测与工具读取内核配置。
rm -f "$TREE/lib/modules/$KREL/build" "$TREE/lib/modules/$KREL/source" 2>/dev/null || true
KCONFIG_SRC="$REPO/.build/obj/.config"
if [ -f "$KCONFIG_SRC" ]; then
    install -m644 "$KCONFIG_SRC" "$TREE/lib/modules/$KREL/config"
    log "内核 config 已安装: /lib/modules/$KREL/config"
else
    log "WARN: 未找到 $KCONFIG_SRC，跳过 config 安装（不影响首刷：ext4/EFI stub 均内建 =y）"
fi

# ---------------------------------------------------------------------------
# 4c. 注入设备固件树（novatek 触控 / cirrus 扬声器 DSP / sm8250 remoteproc /
#     hexagonfs 传感器）+ GPU 固件（a650_gmu.bin / a650_sqe.fw）。
#     缺失会静默破坏触摸/音频/传感器/视频解码，故 fail-closed 校验。
# ---------------------------------------------------------------------------
log "注入设备固件树"
# 固件归档幂等就绪：优先复用本项目缓存；缺失时复用原项目缓存（可选加速），
# 都没有则从 GitHub 下载，最终以 sha256 锁定。
if [ ! -s "$FW_ARCHIVE" ] || [ "$(sha256sum "$FW_ARCHIVE" | cut -d' ' -f1)" != "$FW_ARCHIVE_SHA" ]; then
    local_shared="$SRC_REPO/.build/dl/elish-firmware-51e9ac8.tar.gz"
    if [ -n "$SRC_REPO" ] && [ -s "$local_shared" ] && \
       [ "$(sha256sum "$local_shared" | cut -d' ' -f1)" = "$FW_ARCHIVE_SHA" ]; then
        log "复用原项目固件归档缓存: $local_shared"
        cp -f "$local_shared" "$FW_ARCHIVE"
    else
        log "下载固件归档: $FW_ARCHIVE_URL"
        curl -fL --retry 3 --connect-timeout 15 --max-time 300 -o "$FW_ARCHIVE" "$FW_ARCHIVE_URL" \
            || die "下载固件归档失败"
    fi
fi
[ "$(sha256sum "$FW_ARCHIVE" | cut -d' ' -f1)" = "$FW_ARCHIVE_SHA" ] || die "固件归档 sha256 不匹配: $FW_ARCHIVE"
FW_TMP=$(mktemp -d)
tar -xzf "$FW_ARCHIVE" -C "$FW_TMP"
FW_SRC="$FW_TMP/$FW_COMMIT_DIR"
[ -d "$FW_SRC" ] || die "固件归档目录结构异常: $FW_SRC"

install -d "$TREE/usr/lib/firmware/novatek" "$TREE/usr/lib/firmware/cirrus" \
           "$TREE/usr/lib/firmware/qcom/sm8250/xiaomi/elish" \
           "$TREE/usr/share/qcom/sm8250/Xiaomi/elish"
cp -a "$FW_SRC/novatek/."   "$TREE/usr/lib/firmware/novatek/"
cp -a "$FW_SRC/cirrus/."    "$TREE/usr/lib/firmware/cirrus/"
cp -a "$FW_SRC/sm8250/."    "$TREE/usr/lib/firmware/qcom/sm8250/xiaomi/elish/"
cp -a "$FW_SRC/hexagonfs/." "$TREE/usr/share/qcom/sm8250/Xiaomi/elish/"

# GPU 固件（a650_gmu.bin / a650_sqe.fw）不在归档内，从 linux-firmware 单独下载
install -d "$TREE/usr/lib/firmware/qcom"
fetch_gpu_fw() { # $1=文件名 $2=sha256
    local f="$1" want="$2" dest="$TREE/usr/lib/firmware/qcom/$1"
    if [ -s "$dest" ] && [ "$(sha256sum "$dest" | cut -d' ' -f1)" = "$want" ]; then
        log "GPU 固件已就绪: $f"; return 0
    fi
    log "下载 GPU 固件: $f"
    curl -fL --retry 3 -o "$dest" "$GPU_FW_BASE/$f" || die "下载 $f 失败"
    [ "$(sha256sum "$dest" | cut -d' ' -f1)" = "$want" ] || die "$f sha256 不匹配"
}
fetch_gpu_fw a650_gmu.bin df79fa8482fcc7587bb239b9c9e2b24bce4729893b990fe3f82b30da8175b01c
fetch_gpu_fw a650_sqe.fw c863ceac3a823af215205d7803776bfdc68098c2c2a5d2fd05b4aa77cd336b4b

# fail-closed 校验（对齐原项目 build-rootfs.sh 的「缺固件必须失败」约定）
for req in adsp.mbn cdsp.mbn slpi.mbn; do
    [ -s "$TREE/usr/lib/firmware/qcom/sm8250/xiaomi/elish/$req" ] || die "缺 remoteproc 固件 $req"
done
compgen -G "$TREE/usr/lib/firmware/novatek/*" >/dev/null || die "缺触控固件 novatek/"
compgen -G "$TREE/usr/lib/firmware/cirrus/*" >/dev/null  || die "缺扬声器 DSP 固件 cirrus/"
[ -s "$TREE/usr/share/qcom/sm8250/Xiaomi/elish/socinfo/hw_platform" ] || die "hexagonfs 不完整（缺 socinfo/hw_platform）"
log "固件树注入完成并校验通过"
rm -rf "$FW_TMP"

# ---------------------------------------------------------------------------
# 4d. 注入 elish-* 设备服务与脚本（源自原项目 configs/rootfs，现 vendor 于 vendor/rootfs/，路径与 Fedora 一致）
#     排除 Arch 专属（makepkg/mkinitcpio/pacman/locale-gen/initcpio）与
#     build-rootfs 自生成的文件（fstab/hostname/locale.conf/resolv.conf），
#     以及 home/（本方案不预置用户）。依赖编译（libssc/hexagonrpcd）见后续阶段。
# ---------------------------------------------------------------------------
log "注入 elish-* 设备服务与脚本"
SRC_CFG="$REPO/vendor/rootfs"
[ -d "$SRC_CFG" ] || die "找不到 vendor 目录: $SRC_CFG"
rsync -a \
    --exclude='etc/makepkg.conf' --exclude='etc/makepkg.conf.d/' \
    --exclude='etc/mkinitcpio.conf.d/' --exclude='etc/mkinitcpio.d/' \
    --exclude='etc/pacman.conf' --exclude='etc/locale.gen.wanted' \
    --exclude='etc/fstab' --exclude='etc/hostname' --exclude='etc/hosts' \
    --exclude='etc/locale.conf' --exclude='etc/resolv.conf' \
    --exclude='etc/sudoers.d/10-wheel' --exclude='etc/chrony.conf' \
    --exclude='usr/lib/initcpio/' --exclude='packages.list' \
    --exclude='home/' \
    "$SRC_CFG/" "$TREE/"
log "设备服务复制完成"

# 屏幕色彩配置（上游 elish-display-color 包 package() 等价步骤）：
# 确定性生成 10 个原厂 ICC（boe/csot × original-srgb/vivid/p3/warm/cold）
# + 5 个 .cube LUT（eyecare low/medium/high、paper color/bw）到
# /usr/share/color/icc/elish。vendor/rootfs 已预置产物，此处幂等再生成
# 并 --verify 校验，防止产物缺失时静默出坏包。
log "生成屏幕色彩配置（ICC + LUT）"
COLOR_GEN="$TREE/usr/local/lib/elish-display-color/generate-icc.py"
[ -f "$COLOR_GEN" ] || die "缺少色彩配置生成脚本: $COLOR_GEN"
python3 "$COLOR_GEN" --out "$TREE/usr/share/color/icc/elish" --with-luts --verify \
    || die "色彩配置生成/校验失败"
chmod 0644 "$TREE/usr/share/color/icc/elish/"*
log "色彩配置就位: $(find "$TREE/usr/share/color/icc/elish" -type f | wc -l) 个（10 ICC + 5 cube）"

# ---------------------------------------------------------------------------
# 4e. 准备本地包源码（libssc / iio-sensor-proxy / hexagonrpcd / qbootctl）
#     传感器/自动旋转依赖 + A/B 防砖工具，Fedora 官方源无对应包（或需打
#     elish 补丁），须在 chroot 内编译。源码在 host 下载并打补丁，再由
#     GUEST 段编译安装。codeberg 对部分出口 IP 封禁，libssc 改用
#     Debian/Ubuntu 的 orig tarball（sha256 与原项目 PKGBUILD 锁定值一致）。
# ---------------------------------------------------------------------------
log "准备本地包源码"
LOCAL_SRC="$BUILD_ROOT/src"
mkdir -p "$LOCAL_SRC" "$TREE/root/build"

# libssc 0.4.4（error-propagation 补丁）
LIBssc_TB="$LOCAL_SRC/libssc-0.4.4.orig.tar.gz"
if [ ! -s "$LIBssc_TB" ]; then
    curl -fL --retry 3 --connect-timeout 15 --max-time 180 -o "$LIBssc_TB" \
        "https://launchpad.net/ubuntu/+archive/primary/+sourcefiles/libssc/0.4.4-2/libssc_0.4.4.orig.tar.gz" \
        || die "下载 libssc 源码失败"
fi
[ "$(sha256sum "$LIBssc_TB" | cut -d' ' -f1)" = "716d6bd6b34d2d753060c6b54c9a87e34fae75b724c763bf9ef487efa3621587" ] \
    || die "libssc 源码 sha256 不匹配"

# iio-sensor-proxy 3.9（claim-race 补丁）
IIO_TB="$LOCAL_SRC/iio-sensor-proxy-3.9.tar.gz"
if [ ! -s "$IIO_TB" ]; then
    curl -fL --retry 3 --connect-timeout 15 --max-time 180 -o "$IIO_TB" \
        "https://gitlab.freedesktop.org/hadess/iio-sensor-proxy/-/archive/3.9/iio-sensor-proxy-3.9.tar.gz" \
        || die "下载 iio-sensor-proxy 源码失败"
fi
[ "$(sha256sum "$IIO_TB" | cut -d' ' -f1)" = "af5edd307dcfa52dc3a242d13b7cc756e90a71640caf332efbad960e21649ae4" ] \
    || die "iio-sensor-proxy 源码 sha256 不匹配"

# hexagonrpc（commit da7a3742）
HEXAGON_SRC="$LOCAL_SRC/hexagonrpc"
if [ ! -d "$HEXAGON_SRC/.git" ]; then
    rm -rf "$HEXAGON_SRC"
    git clone --quiet https://github.com/linux-msm/hexagonrpc.git "$HEXAGON_SRC" || die "clone hexagonrpc 失败"
    git -C "$HEXAGON_SRC" checkout --quiet da7a3742ab8d5273a281b70ee11f16fb2cb6a690 || die "hexagonrpc checkout 失败"
fi

# qbootctl（A/B slot 切换，防砖链核心；仅需 kernel-headers）
QBOOTCTL_REV="39a6e6daaf029fb0a083777679a15ea2c18f72de"
QBOOTCTL_TB="$LOCAL_SRC/qbootctl-$QBOOTCTL_REV.tar.gz"
if [ ! -s "$QBOOTCTL_TB" ]; then
    curl -fL --retry 3 --connect-timeout 15 --max-time 180 -o "$QBOOTCTL_TB" \
        "https://codeload.github.com/linux-msm/qbootctl/tar.gz/$QBOOTCTL_REV" \
        || die "下载 qbootctl 源码失败"
fi
[ "$(sha256sum "$QBOOTCTL_TB" | cut -d' ' -f1)" = "9dc68fdc00309dacedaf5077d83c673f531c4abce37a65453830455b8de8b67b" ] \
    || die "qbootctl 源码 sha256 不匹配"

# qsee-supplicant 0.1.1（RPMB/Gatekeeper 补丁，指纹 QSEE TA 加载器）
# 注意：GitHub auto-generated tarball 的 sha256 与 Arch PKGBUILD 的本地 tarball 不同，
# 这里只做非空检查，补丁能否干净应用才是真正的完整性校验。
QSSEE_TB="$LOCAL_SRC/qsee-supplicant-0.1.1.tar.gz"
if [ ! -s "$QSSEE_TB" ]; then
    curl -fL --retry 3 --connect-timeout 15 --max-time 120 -o "$QSSEE_TB" \
        "https://github.com/wrobelda/qsee-supplicant/archive/refs/tags/v0.1.1.tar.gz" \
        || die "下载 qsee-supplicant 源码失败"
fi
[ -s "$QSSEE_TB" ] || die "qsee-supplicant 源码为空"

# libgtop 2.41.3（arm64 model name 补丁）
# 官方 libgtop2 只读 x86 /proc/cpuinfo 的 "model name" 字段，arm64 无此字段 →
# gnome-control-center 的 About 页处理器一栏为空。补丁在 cpuinfo 缺 model name
# 时回退到 lscpu --parse=cpu,modelname。版本与 Fedora 45 官方包 2.41.3 对齐。
LIBGTOP_TB="$LOCAL_SRC/libgtop-2.41.3.tar.xz"
if [ ! -s "$LIBGTOP_TB" ]; then
    curl -fL --retry 3 --connect-timeout 15 --max-time 180 -o "$LIBGTOP_TB" \
        "https://download.gnome.org/sources/libgtop/2.41/libgtop-2.41.3.tar.xz" \
        || die "下载 libgtop 源码失败"
fi
[ "$(sha256sum "$LIBGTOP_TB" | cut -d' ' -f1)" = "775676df958e2ea2452f7568f28b2ea581063d312773dd5c0b7624c1b9b2da8c" ] \
    || die "libgtop 源码 sha256 不匹配"

# 解压 + 打补丁（幂等：只在目标目录缺失时重建）
log "解压并打补丁 libssc / iio-sensor-proxy / qbootctl / qsee-supplicant / libgtop"
if [ ! -f "$TREE/root/build/libssc/meson.build" ]; then
    rm -rf "$TREE/root/build/libssc"
    # libssc orig tarball 顶层目录即 libssc/（无需 rename）
    tar -xzf "$LIBssc_TB" -C "$TREE/root/build"
    [ -d "$TREE/root/build/libssc" ] || die "libssc 解包目录异常"
    patch -d "$TREE/root/build/libssc" -p1 -i "$REPO/vendor/packages/patches/libssc-error-propagation.patch"
fi
if [ ! -f "$TREE/root/build/iio-sensor-proxy-3.9/meson.build" ]; then
    rm -rf "$TREE/root/build/iio-sensor-proxy-3.9"
    tar -xzf "$IIO_TB" -C "$TREE/root/build"
    patch -d "$TREE/root/build/iio-sensor-proxy-3.9" -p1 -i "$REPO/vendor/packages/patches/iio-sensor-proxy-claim-race.patch"
fi
if [ ! -f "$TREE/root/build/hexagonrpc/meson.build" ]; then
    rm -rf "$TREE/root/build/hexagonrpc"
    mkdir -p "$TREE/root/build/hexagonrpc"
    # git archive 输出的是仓库根内容（无顶层目录），直接解到 hexagonrpc/ 下
    git -C "$HEXAGON_SRC" archive da7a3742ab8d5273a281b70ee11f16fb2cb6a690 | tar -x -C "$TREE/root/build/hexagonrpc"
    [ -f "$TREE/root/build/hexagonrpc/meson.build" ] || die "hexagonrpc 源码解包异常"
fi
if [ ! -f "$TREE/root/build/qbootctl/meson.build" ]; then
    rm -rf "$TREE/root/build/qbootctl"
    mkdir -p "$TREE/root/build/qbootctl"
    tar -xzf "$QBOOTCTL_TB" -C "$TREE/root/build/qbootctl" --strip-components=1 --no-same-owner
    [ -f "$TREE/root/build/qbootctl/meson.build" ] || die "qbootctl 源码解包异常"
fi
if [ ! -f "$TREE/root/build/qsee-supplicant-0.1.1/Makefile" ]; then
    rm -rf "$TREE/root/build/qsee-supplicant-0.1.1"
    tar -xzf "$QSSEE_TB" -C "$TREE/root/build"
    # GitHub tarball 顶层目录是 qsee-supplicant-0.1.1/
    patch -d "$TREE/root/build/qsee-supplicant-0.1.1" -p1 -i "$REPO/vendor/patches/qsee-supplicant-rpmb-gatekeeper.patch"
    [ -f "$TREE/root/build/qsee-supplicant-0.1.1/Makefile" ] || die "qsee-supplicant 源码解包异常"
fi
if [ ! -f "$TREE/root/build/libgtop-2.41.3/configure" ]; then
    rm -rf "$TREE/root/build/libgtop-2.41.3"
    tar -xJf "$LIBGTOP_TB" -C "$TREE/root/build"
    [ -f "$TREE/root/build/libgtop-2.41.3/configure" ] || die "libgtop 解包目录异常"
    patch -d "$TREE/root/build/libgtop-2.41.3" -p1 -i "$REPO/vendor/packages/patches/libgtop-arm64-model-name.patch"
fi

# mesa-turnip（opt-in：--with-turnip 才下载/编译，默认镜像不含）——
# 只编 freedreno Vulkan ICD（libvulkan_freedreno.so + freedreno_icd.aarch64.json），
# 不动 GL/EGL 栈（Fedora 官方 mesa 继续负责）。用于测试比发行版更新的 Adreno 650
# Turnip 驱动（Mesa main 快照，对齐原项目 packages/local/mesa-turnip-git 的 pin）。
# 默认跳过：默认 rootfs 不装 Turnip，缺少它不影响构建缓存一致性。
MESA_COMMIT="42859b98440e52b55bc8e48e1d68b70a21e33fd0"
MESA_TB="$LOCAL_SRC/mesa-$MESA_COMMIT.tar.gz"
if [ "$WITH_TURNIP" -eq 1 ]; then
    if [ ! -s "$MESA_TB" ]; then
        curl -fL --retry 3 --connect-timeout 15 --max-time 600 -o "$MESA_TB" \
            "https://gitlab.freedesktop.org/mesa/mesa/-/archive/$MESA_COMMIT/mesa-$MESA_COMMIT.tar.gz" \
            || die "下载 mesa 源码失败"
    fi
    [ "$(sha256sum "$MESA_TB" | cut -d' ' -f1)" = "cfa6de098966acbd84bf877e1df6b7fdba5ff62e724e694dc6d8a0af9856035e" ] \
        || die "mesa 源码 sha256 不匹配"
    if [ ! -f "$TREE/root/build/mesa-$MESA_COMMIT/meson.build" ]; then
        rm -rf "$TREE/root/build/mesa-$MESA_COMMIT"
        tar -xzf "$MESA_TB" -C "$TREE/root/build"
        [ -f "$TREE/root/build/mesa-$MESA_COMMIT/meson.build" ] || die "mesa 解包目录异常"
    fi
    log "mesa-turnip 源码就绪（opt-in）: $MESA_COMMIT"
else
    log "mesa-turnip 未启用（默认 opt-in 跳过；需要时加 --with-turnip）"
fi

# elish-libcamera-tuning（libcamera SoftISP 调优 YAML，rpm 包装）——
# 等价 Arch pacman NoExtract 守卫：%config(noreplace) 包升级不覆盖本地调优，
# rpm -V 可校验，未来 libcamera 自带同名文件会 file conflict（fail-safe）。
# spec + YAML 在 host 就位，GUEST 段 rpmbuild + dnf install。
LIBCAMERA_TUNING_SRC="$REPO/vendor/rpm/elish-libcamera-tuning"
[ -f "$LIBCAMERA_TUNING_SRC/elish-libcamera-tuning.spec" ] || die "缺少 $LIBCAMERA_TUNING_SRC/elish-libcamera-tuning.spec"
rm -rf "$TREE/root/build/elish-libcamera-tuning"
mkdir -p "$TREE/root/build/elish-libcamera-tuning"
cp -a "$LIBCAMERA_TUNING_SRC/." "$TREE/root/build/elish-libcamera-tuning/"
for f in ov13b10.yaml ov8856.yaml; do
    [ -s "$TREE/root/build/elish-libcamera-tuning/$f" ] || die "缺少 $f（libcamera SoftISP 调优源）"
done
log "elish-libcamera-tuning spec+YAML 就绪"

log "本地包源码就绪"

# ---------------------------------------------------------------------------
# 5. chroot 配置（qemu-aarch64 用户态）
# ---------------------------------------------------------------------------
# 前提：host 必须已注册 qemu-aarch64 的 binfmt_misc，否则 chroot 执行 arm64 程序
# 会报 Exec format error。若未注册则用系统标准定义补上。
#   ★ 必须用 cat 保留字面 \xHH 让内核自行解析；若用 printf 转义，\x00 会变成
#     NUL 字节导致 magic 被截断，误匹配所有 64-bit LE ELF → 所有命令 ELOOP。
if [ ! -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then
    mountpoint -q /proc/sys/fs/binfmt_misc 2>/dev/null || \
        mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc 2>/dev/null || true
    if [ -f /usr/lib/binfmt.d/qemu-aarch64.conf ]; then
        cat /usr/lib/binfmt.d/qemu-aarch64.conf > /proc/sys/fs/binfmt_misc/register 2>/dev/null || true
    fi
fi
[ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ] || \
    die "qemu-aarch64 binfmt 未注册（chroot 将无法执行 arm64 程序）"

log "进入 chroot 配置..."
mount -t proc  /proc "$TREE/proc"
mount -t sysfs /sys  "$TREE/sys"
mount -o bind  /dev  "$TREE/dev"
mount -o bind  /dev/pts "$TREE/dev/pts"
# 沙箱 host 的 /dev 是精简 tmpfs（无 fd/stdin/stdout/stderr），bind 进 chroot 后 dracut 等
# 用进程替换 <(...)（/dev/fd/63）会报 No such file or directory，导致 install_items
# （GPU 固件）与 add_drivers（panel 模块）静默失效。这里补上标准符号链接。
ln -sfn /proc/self/fd "$TREE/dev/fd" 2>/dev/null || true
ln -sfn fd/0 "$TREE/dev/stdin"  2>/dev/null || true
ln -sfn fd/1 "$TREE/dev/stdout" 2>/dev/null || true
ln -sfn fd/2 "$TREE/dev/stderr" 2>/dev/null || true
install -m755 "$(command -v qemu-aarch64-static)" "$TREE/usr/bin/qemu-aarch64-static" 2>/dev/null || true
# chroot 内 dnf 需要 DNS（glibc-langpack-zh 联网安装），复制宿主 resolv.conf，退出后删除
cp /etc/resolv.conf "$TREE/etc/resolv.conf" 2>/dev/null || true
# 沙箱有透明代理（zeroproxy）对 HTTPS 做 MITM，宿主通过 SSL_CERT_FILE 信任其
# WorkBuddy Dedicated CA；chroot 用 env -i 清空环境、且 Fedora 自带 CA bundle 不含该根
# 证书，导致 dnf 联网下载元数据/软件包报 Curl error 60（unable to get local issuer）。
# 这里把代理 CA 幂等追加进 chroot 的 CA bundle，否则 glibc-langpack-zh 等会静默失败。
if [ -f /etc/zeroproxy-tls/ca-bundle.pem ] \
   && ! grep -q "WorkBuddy Dedicated CA" "$TREE/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem" 2>/dev/null; then
    cat /etc/zeroproxy-tls/ca-bundle.pem >> "$TREE/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem"
    log "已追加代理 CA 到 chroot CA bundle（解决 dnf SSL 校验）"
fi

if [ "$WITH_TURNIP" -eq 1 ]; then
    touch "$TREE/root/build/.with-turnip"
else
    rm -f "$TREE/root/build/.with-turnip"
fi

chroot "$TREE" /usr/bin/env -i PATH=/usr/bin:/usr/sbin:/bin:/sbin \
    HOME=/root TERM=xterm /bin/bash -e <<'GUEST'
set -e

# --- fstab：根分区 = PARTLABEL=linux / ext4，首启扩容 ---
# fstab 整个覆盖：只保留 PARTLABEL=linux /，天然清除 /boot、/boot/efi 残留项
cat > /etc/fstab <<'EOF'
PARTLABEL=linux / ext4 rw,relatime,x-systemd.growfs 0 1
EOF

# --- dnf 网络超时保护（沙箱透明代理对个别镜像会挂起连接，防 dnf 无限等待）---
cat > /etc/dnf/dnf.conf <<'EOF'
# see `man dnf.conf` for defaults and possible options

[main]
timeout=30
minrate=1000
retries=3
EOF

# --- 基础配置 ---
echo 'elish' > /etc/hostname
timedatectl set-timezone Asia/Shanghai 2>/dev/null || ln -sf /usr/share/zoneinfo/Asia/Shanghai /etc/localtime
localectl set-locale LANG=zh_CN.UTF-8 2>/dev/null || {
    echo 'LANG=zh_CN.UTF-8' > /etc/locale.conf
}
dnf -y install glibc-langpack-zh 2>/dev/null || true

# --- 移除 Fedora 官方内核（保留 kernel-tools，内核模块已由自定义 7.2.0 提供）---
dnf -y remove 'kernel' 'kernel-core' 'kernel-modules' 'kernel-modules-core' 2>/dev/null || true

# --- 编译并安装本地包（libssc / iio-sensor-proxy / hexagonrpcd，传感器/自动旋转）---
#     源码已由 4e 段解压+打补丁到 /root/build/。Fedora 45 里 protobuf-c 被
#     protobuf3-c 替代，故用 protobuf3-c-devel；libssc 的 mocking 子目录需要
#     python3-devel。iio-sensor-proxy 必须显式 -Dssc-support=enabled，否则编译
#     出的二进制不含 Qualcomm SSC 驱动，传感器永远不可见。
if [ -d /root/build/libssc ]; then
    dnf -y install gcc gcc-c++ meson ninja-build python3-devel \
        glib2-devel libqmi-devel protobuf3-c-devel libqrtr-glib-devel \
        libgudev-devel polkit-devel systemd-devel >/dev/null 2>&1

    echo '--- 编译 libssc ---'
    ( cd /root/build/libssc && rm -rf build && \
      meson setup build --prefix=/usr --buildtype=release --wrap-mode=nodownload && \
      ninja -C build && ninja -C build install )

    echo '--- 编译 iio-sensor-proxy（ssc-support=enabled）---'
    ( cd /root/build/iio-sensor-proxy-3.9 && rm -rf build && \
      meson setup build --prefix=/usr --buildtype=release \
        -Dssc-support=enabled -Dtests=false -Dgtk-tests=false --wrap-mode=nodownload && \
      ninja -C build && ninja -C build install )

    echo '--- 编译 hexagonrpcd ---'
    ( cd /root/build/hexagonrpc && rm -rf build && \
      meson setup build --wrap-mode=nodownload --prefix=/usr --libdir=lib --buildtype=release && \
      ninja -C build && \
      DESTDIR=/root/stage-hexagonrpcd meson install -C build --no-rebuild && \
      install -D -m755 /root/stage-hexagonrpcd/usr/lib/libhexagonrpc.so.0.5 /usr/lib/libhexagonrpc.so.0.5 && \
      install -D -m755 /root/stage-hexagonrpcd/usr/bin/hexagonrpcd /usr/bin/hexagonrpcd )

    ldconfig
    echo '--- 本地包核对 ---'
    ls -la /usr/lib64/libssc.so.2 /usr/libexec/iio-sensor-proxy /usr/bin/hexagonrpcd 2>&1
    command -v hexagonrpcd >/dev/null && echo "OK: hexagonrpcd" || echo "WARN: hexagonrpcd 缺失"
else
    echo 'WARN: /root/build/libssc 不存在，跳过本地包编译（传感器将不可用）'
fi

# --- 编译 qbootctl（A/B slot 切换，防砖链核心；仅需 kernel-headers）---
if [ -d /root/build/qbootctl ]; then
    dnf -y install kernel-headers >/dev/null 2>&1 || true
    echo '--- 编译 qbootctl ---'
    ( cd /root/build/qbootctl && rm -rf build && \
      meson setup build --prefix=/usr --buildtype=release --wrap-mode=nodownload && \
      ninja -C build && \
      install -D -m755 build/qbootctl /usr/local/bin/qbootctl )
    # 显式查 /usr/local/bin（env -i 的 PATH 不含它，command -v 会误报缺失）
    [ -x /usr/local/bin/qbootctl ] && echo 'OK: qbootctl' || echo 'WARN: qbootctl 缺失'
else
    echo 'WARN: /root/build/qbootctl 不存在，跳过 qbootctl 编译（防砖 A/B 切换将不可用）'
fi

# --- 编译 qsee-supplicant（QSEE TA 加载器，指纹硬件支持）---
if [ -d /root/build/qsee-supplicant-0.1.1 ]; then
    echo '--- 编译 qsee-supplicant ---'
    make -C /root/build/qsee-supplicant-0.1.1 all 2>/dev/null \
        && make -C /root/build/qsee-supplicant-0.1.1 install-systemd install-bin 2>/dev/null \
        && echo 'OK: qsee-supplicant' || echo 'WARN: qsee-supplicant 编译失败'
else
    echo 'WARN: /root/build/qsee-supplicant-0.1.1 不存在，跳过 qsee-supplicant 编译（指纹不可用）'
fi

# --- 编译 libgtop（arm64 model name 补丁：About 页处理器型号）---
#     官方 libgtop2 只读 x86 /proc/cpuinfo 的 "model name"，arm64 无此字段 →
#     About 页处理器一栏为空。补丁在 cpuinfo 缺 model name 时回退 lscpu 解析。
#     对齐 Fedora 官方 libgtop2 的构建依赖（glib2-devel + gobject-introspection-devel
#     + gettext），--libdir=/usr/lib64 与官方安装布局一致。
if [ -d /root/build/libgtop-2.41.3 ]; then
    dnf -y install glib2-devel gobject-introspection-devel gettext >/dev/null 2>&1 || true
    echo '--- 编译 libgtop（arm64 model name 补丁）---'
    ( cd /root/build/libgtop-2.41.3 && \
      ./configure --prefix=/usr --libdir=/usr/lib64 --sysconfdir=/etc \
                  --localstatedir=/var --disable-static --disable-gtk-doc --disable-nls \
                  >/tmp/libgtop-configure.log 2>&1 && \
      make -j"$(nproc)" >/tmp/libgtop-make.log 2>&1 && \
      make install >/tmp/libgtop-install.log 2>&1 )
    ldconfig
    LGT_SO=$(find /usr/lib64 -maxdepth 1 -name 'libgtop-2.0.so.*' 2>/dev/null | head -1)
    if [ -n "$LGT_SO" ] && strings "$LGT_SO" 2>/dev/null | grep -q 'lscpu --parse'; then
        echo 'OK: libgtop（含 arm64 model name 补丁，About 页处理器型号可用）'
    else
        echo 'WARN: libgtop 补丁未生效（About 页处理器仍为空）'
    fi
else
    echo 'WARN: /root/build/libgtop-2.41.3 不存在，跳过 libgtop 编译（About 页处理器为空）'
fi

# --- 编译 elish 用户态组件（同步自上游 arch4elish）---
#     4 个 C/C++ 组件在 chroot 内原生编译为 aarch64：
#       elish-speaker-dsp.so       LADSPA 插件（WirePlumber DSP 音效）
#       elish-speaker-compressor.so LADSPA 插件（扬声器压缩器）
#       elish-airoha-gnss           AG3335 GNSS 串口守护
#       elish-camera-engine          libcamera 相机引擎（需 libcamera-devel）
if [ -d /usr/src/elish-userland ]; then
    dnf -y install gcc gcc-c++ libcamera-devel libjpeg-devel >/dev/null 2>&1 || true
    echo '--- 编译 elish 用户态组件 ---'
    # LADSPA 插件输出目录（缺失会导致 -o 路径写入失败）
    mkdir -p /usr/lib/ladspa
    # LADSPA DSP 插件（需 elish-speaker-dsp-ctl.h 同目录）
    gcc -O2 -Wall -Wextra -fPIC -shared -o /usr/lib/ladspa/elish-speaker-dsp.so \
        /usr/src/elish-userland/elish-speaker-dsp.c -lm \
        && echo 'OK: elish-speaker-dsp.so' || { echo 'WARN: elish-speaker-dsp.so 编译失败'; gcc -O2 -fPIC -shared -o /usr/lib/ladspa/elish-speaker-dsp.so /usr/src/elish-userland/elish-speaker-dsp.c -lm 2>&1 | tail -5; }
    # LADSPA 压缩器插件
    gcc -O2 -fPIC -shared -o /usr/lib/ladspa/elish-speaker-compressor.so \
        /usr/src/elish-userland/elish-speaker-compressor.c -lm \
        && echo 'OK: elish-speaker-compressor.so' || { echo 'WARN: elish-speaker-compressor.so 编译失败'; gcc -O2 -fPIC -shared -o /usr/lib/ladspa/elish-speaker-compressor.so /usr/src/elish-userland/elish-speaker-compressor.c -lm 2>&1 | tail -5; }
    # GNSS 串口守护
    gcc -O2 -Wall -Wextra -Wl,-z,relro,-z,now -o /usr/bin/elish-airoha-gnss \
        /usr/src/elish-userland/elish-airoha-gnss.c 2>/dev/null \
        && echo 'OK: elish-airoha-gnss' || echo 'WARN: elish-airoha-gnss 编译失败'
    # 相机引擎（需 libcamera + libjpeg）
    g++ -std=c++20 -O2 -Wall -Wextra \
        /usr/src/elish-userland/elish-camera-engine.cpp \
        $(pkg-config --cflags --libs libcamera libjpeg 2>/dev/null) \
        -lpthread -o /usr/local/bin/elish-camera-engine 2>/dev/null \
        && echo 'OK: elish-camera-engine' || echo 'WARN: elish-camera-engine 编译失败'
    # 清理源文件（编译产物已安装到目标路径）
    rm -rf /usr/src/elish-userland
else
    echo 'WARN: /usr/src/elish-userland 不存在，跳过 elish 用户态组件编译'
fi

# --- 构建并安装 elish-libcamera-tuning（libcamera SoftISP 调优 YAML）---
#     等价 Arch pacman NoExtract 守卫：rpm 包装 + %config(noreplace)——
#     包升级不覆盖本地调优，rpm -V 可校验，未来 libcamera 自带同名文件会
#     触发 file conflict（fail-safe，不静默覆盖）。纯数据 noarch 包，无编译。
if [ -d /root/build/elish-libcamera-tuning ]; then
    dnf -y install rpm-build >/dev/null 2>&1
    echo '--- 构建 elish-libcamera-tuning（libcamera SoftISP 调优）---'
    rpmbuild -bb \
        --define "_sourcedir /root/build/elish-libcamera-tuning" \
        /root/build/elish-libcamera-tuning/elish-libcamera-tuning.spec
    RPM_FILE=$(find /root/rpmbuild/RPMS -name 'elish-libcamera-tuning-*.noarch.rpm' 2>/dev/null | head -1)
    [ -n "$RPM_FILE" ] || { echo '错误: elish-libcamera-tuning rpm 构建失败' >&2; exit 1; }
    dnf -y install "$RPM_FILE" >/dev/null 2>&1
    rpm -q elish-libcamera-tuning || { echo '错误: elish-libcamera-tuning 未安装' >&2; exit 1; }
    rpm -V elish-libcamera-tuning || { echo '错误: elish-libcamera-tuning 校验失败' >&2; exit 1; }
    ls -la /usr/share/libcamera/ipa/simple/ov13b10.yaml /usr/share/libcamera/ipa/simple/ov8856.yaml
    echo 'OK: elish-libcamera-tuning（SoftISP 调优 YAML，%config(noreplace)）'
else
    echo 'WARN: /root/build/elish-libcamera-tuning 不存在，跳过 SoftISP 调优 YAML（相机将回退 uncalibrated.yaml）'
fi

# --- 编译 mesa-turnip（opt-in：仅当 host 传入 --with-turnip 时执行）---
#     只编 freedreno Vulkan ICD（libvulkan_freedreno.so + freedreno_icd.aarch64.json），
#     GL/EGL 仍用 Fedora 官方 mesa。对齐原项目 packages/local/mesa-turnip-git/PKGBUILD
#     的 meson 选项与 Mesa main pin。安装会覆盖 mesa-vulkan-drivers 的同名两个文件，
#     回滚：dnf reinstall mesa-vulkan-drivers。
#     安装路径用 /usr/lib64（Fedora aarch64 标准 libdir；原项目 Arch 用 /usr/lib）。
if [ -f /root/build/.with-turnip ]; then
    MESA_DIR=$(ls -d /root/build/mesa-42859b98* 2>/dev/null | head -1)
    if [ -n "$MESA_DIR" ]; then
        dnf -y install meson ninja-build python3-mako python3-pyyaml python3-packaging \
            libdrm-devel libdisplay-info-devel wayland-devel wayland-protocols-devel \
            vulkan-headers glslang spirv-tools-devel expat-devel zlib-devel \
            gcc gcc-c++ >/dev/null 2>&1
        echo '--- 编译 mesa-turnip（freedreno Vulkan ICD，Mesa main 42859b98）---'
        ( cd "$MESA_DIR" && rm -rf build && \
          meson setup build \
            --prefix=/usr --libdir=lib64 \
            --buildtype=release \
            -Dvulkan-drivers=freedreno \
            -Dgallium-drivers=freedreno \
            -Dplatforms=wayland \
            -Dllvm=disabled \
            -Dopengl=false \
            -Dgles1=disabled \
            -Dgles2=disabled \
            -Degl=disabled \
            -Dglx=disabled \
            -Dgbm=disabled \
            -Dglvnd=disabled && \
          ninja -C build && \
          install -Dm755 build/src/freedreno/vulkan/libvulkan_freedreno.so /usr/lib64/libvulkan_freedreno.so && \
          install -Dm644 build/src/freedreno/vulkan/freedreno_icd.aarch64.json /usr/share/vulkan/icd.d/freedreno_icd.aarch64.json )
        ldconfig
        if [ -s /usr/lib64/libvulkan_freedreno.so ] && [ -s /usr/share/vulkan/icd.d/freedreno_icd.aarch64.json ]; then
            echo 'OK: mesa-turnip 已安装（/usr/lib64/libvulkan_freedreno.so + freedreno_icd.aarch64.json）'
            echo '    回滚: dnf reinstall mesa-vulkan-drivers'
        else
            echo 'WARN: mesa-turnip 安装产物缺失' >&2
        fi
    else
        echo 'WARN: /root/build/mesa-* 不存在，跳过 mesa-turnip 编译'
    fi
else
    echo 'INFO: mesa-turnip 未启用（默认 opt-in 跳过；需要时 host 端加 --with-turnip）'
fi

# --- 生成 dracut initramfs（GPU 早期固件 + 模块加载顺序）---
#   msm / ufs_qcom / ext4 均已内置 =y，initramfs 只需：
#     add_drivers   面板 panel-novatek-nt36523 早期加载（DRM 早期 probe 需 GPU 固件）
#     install_items GPU 固件 a650_gmu.bin / a650_sqe.fw / a650_zap.mbn
#     omit_drivers  触控 nt36523_ts + remoteproc qcom_q6v5_pas 延后到 root 挂载后，
#                   避免固件就绪前 probe 返回 -2 且不重试 → 设备永久失效
cat > /etc/dracut.conf.d/elish.conf <<'DRACUT'
add_drivers+=" panel-novatek-nt36523 "
omit_drivers+=" nt36523_ts qcom_q6v5_pas "
install_items+=" /usr/lib/firmware/qcom/a650_gmu.bin /usr/lib/firmware/qcom/a650_sqe.fw /usr/lib/firmware/qcom/sm8250/xiaomi/elish/a650_zap.mbn "
# 显式 gzip 压缩（对齐原项目 mkinitcpio COMPRESSION="gzip"）
compress="gzip"
# 关闭 x86 microcode 早期段：目标为 arm64 平板，chroot 内 /proc/cpuinfo 读到的是宿主
# AMD x86 CPU，dracut 会误生成 AuthenticAMD.bin（对 arm64 无用）；关闭后 initramfs 更干净，
# 也避免"early microcode cpio + gzip 主镜像"的多段拼接结构。
early_microcode="no"
DRACUT
# 选自定义内核版本：排除 Fedora 官方内核（fc45）残留；管道加 || true 防 pipefail SIGPIPE
KVER=$(ls /lib/modules | grep -v 'fc45' | head -1 || true)
[ -n "$KVER" ] || KVER=$(ls /lib/modules | head -1 || true)
[ -n "$KVER" ] || { echo "错误: /lib/modules 为空，无法确定自定义内核版本" >&2; exit 1; }
dracut --force --kver "$KVER" --no-hostonly "/boot/initramfs-$KVER.img"
ln -sf "initramfs-$KVER.img" /boot/initramfs.img
echo "initramfs 生成完成: $(ls -la /boot/initramfs* 2>/dev/null)"

# --- ★ 移除 LibreOffice 及其全部组件 ---
#     libreoffice* 覆盖 core/calc/writer/impress/draw/base/data/ure/dict-*/langpack-*
#     autocorr-*   是 LibreOffice 的自动更正数据（非 libreoffice 前缀，需单独删）
dnf -y remove 'libreoffice*' 'autocorr-*'

# --- 安装 mpv（对齐原项目：8bit DSI 面板看 HDR 视频靠 gpu-next/libplacebo tone mapping）---
#     Fedora 官方源自带 mpv + libplacebo（HDR tone mapping 可用）；若需 H.264/HEVC
#     硬件解码，真机上再补 rpmfusion 的 ffmpeg（本步不强制，失败仅提示不阻断构建）。
dnf -y install mpv 2>/dev/null || true
command -v mpv >/dev/null && echo 'OK: mpv' || echo 'WARN: mpv 缺失（本地视频播放不可用）'

# --- 创建系统用户（systemd-sysusers，含 fastrpc：hexagonrpcd-sdsp 以 User=fastrpc 运行）---
#     vendor/rootfs 里的 usr/lib/sysusers.d/elish-fastrpc.conf 已随 4d 复制进来。
systemd-sysusers 2>/dev/null || true

# --- 启用设备服务（对齐原项目 apply_systemd；直接建 symlink，不依赖 chroot 内 systemctl）---
# 预置 symlink（multi-user.target.wants / timers.target.wants）已随 vendor/rootfs 复制，
# 覆盖 elish-bt-mac / elish-bt-autoconnect / elish-powerprofiles /
# wlp-mac / elish-flatpak-setup.timer；这里补齐需要手动 enable 的服务。
UNIT=/etc/systemd/system
mkdir -p "$UNIT/multi-user.target.wants" "$UNIT/sysinit.target.wants"

# 防砖服务（oneshot，开机 qbootctl -m 标记 slot 成功；排查时可 disable/mask）
ln -sfn "$UNIT/elish-mark-boot.service" "$UNIT/multi-user.target.wants/elish-mark-boot.service"

# log2ram（/var/log 进 tmpfs，降低 UFS 磨损；WantedBy=sysinit.target）
ln -sfn "$UNIT/log2ram.service" "$UNIT/sysinit.target.wants/log2ram.service"

# 蓝牙（QCA6390；Fedora 默认未 enable）
[ -f /usr/lib/systemd/system/bluetooth.service ] && \
    ln -sfn /usr/lib/systemd/system/bluetooth.service "$UNIT/multi-user.target.wants/bluetooth.service"

# iio-sensor-proxy 是静态单元（无 [Install]），原项目用 ln 到 multi-user.target.wants 启用
[ -f /usr/lib/systemd/system/iio-sensor-proxy.service ] && \
    ln -sfn /usr/lib/systemd/system/iio-sensor-proxy.service "$UNIT/multi-user.target.wants/iio-sensor-proxy.service"

# hexagonrpcd-sdsp（FastRPC 传感器 DSP 守护进程，仅在本地包编译安装后 enable）
# elish-qcom-rootfs.service 通过 hexagonrpcd-sdsp.service 的 Requires= 自动拉起，无需单独 enable
if [ -x /usr/bin/hexagonrpcd ]; then
    ln -sfn /usr/lib/systemd/system/hexagonrpcd-sdsp.service "$UNIT/multi-user.target.wants/hexagonrpcd-sdsp.service"
fi

# GDM + 图形目标（保留 GNOME Initial Setup，不预置用户）
ln -sfn /usr/lib/systemd/system/gdm.service "$UNIT/display-manager.service"
ln -sfn /usr/lib/systemd/system/graphical.target "$UNIT/default.target"

# mask 与 NetworkManager/chrony 冲突或 Fedora 不需要的单元（对齐原项目 apply_systemd）
for u in systemd-networkd.service systemd-networkd.socket \
         systemd-networkd-varlink.socket systemd-networkd-varlink-metrics.socket \
         systemd-networkd-wait-online.service systemd-timesyncd.service \
         systemd-time-wait-sync.service systemd-firstboot.service; do
    ln -sfn /dev/null "$UNIT/$u"
done
# 撤销原项目 f2fs 时代的 fstrim.timer mask：ext4 需要定期 discard 维持 UFS 写入性能
rm -f "$UNIT/fstrim.timer"

# tuned-ppd 是 PPD→tuned 翻译层，与自研 elish-powerprofiles 抢 net.hadess.PowerProfiles
# D-Bus 名，注册失败后 systemd 等到超时（开机拖 45s）。本机电源三档由 elish-powerprofiles
# 直接提供，mask 翻译层并撤销 graphical.target 的自启（vendor/rootfs 预置 mask 软链兜底）。
ln -sfn /dev/null "$UNIT/tuned-ppd.service"
rm -f "$UNIT/graphical.target.wants/tuned-ppd.service"

# --- 编译桌面缓存（gschemas + dconf，对齐原项目 compile_desktop_caches）---
#     注入的 elish-* 服务带 gschema override 与 dconf 配置，须在 chroot 内编译生效
glib-compile-schemas /usr/share/glib-2.0/schemas 2>/dev/null || true
dconf update 2>/dev/null || true

# --- 清理 dnf 缓存，减小镜像体积 ---
dnf clean all 2>/dev/null || true
rm -rf /var/cache/dnf/* 2>/dev/null || true

# --- 默认源切换为国内镜像（USTC）---
# Fedora 45 用 dnf5，发行版 repo 在 /usr/share/dnf5/repos.d/（非旧版 /etc/yum.repos.d），
# 默认 metalink 由 dnf 自动选镜像，国内环境常命中 qlu 等节点且被限流（HTTP 429），
# 导致首次 makecache / GNOME 软件商店一直转圈。这里把启用仓库的 metalink 固定为
# USTC baseurl（aarch64 路径已实测 200）。openh264 走独立域名 codefs.fedoraproject.org
# 且 skip_if_unavailable=True，保持 metalink 不动。
python3 - <<'PYEOF'
import pathlib
repos = {
    '/usr/share/dnf5/repos.d/fedora.repo': {
        '[fedora]': 'baseurl=https://mirrors.ustc.edu.cn/fedora/releases/$releasever/Everything/$basearch/os/',
    },
    '/usr/share/dnf5/repos.d/fedora-updates.repo': {
        '[updates]': 'baseurl=https://mirrors.ustc.edu.cn/fedora/updates/$releasever/Everything/$basearch/',
    },
}
for path, targets in repos.items():
    p = pathlib.Path(path)
    lines = p.read_text().splitlines()
    out, cur = [], None
    for ln in lines:
        if ln.startswith('['):
            cur = ln.strip()
        if cur in targets and ln.startswith('metalink='):
            out.append(targets[cur])
        else:
            out.append(ln)
    p.write_text('\n'.join(out) + '\n')
    print(f'patched {path}')
PYEOF

echo '=== 移除 LibreOffice 后核对（应无输出）==='
rpm -qa | grep -iE 'libreoffice|autocorr' || echo 'OK: LibreOffice 已全部移除'
echo '=== qbootctl 核对 ==='
/usr/local/bin/qbootctl -h 2>&1 | head -3 || true
GUEST

# 卸载 chroot 挂载
rm -f "$TREE/usr/bin/qemu-aarch64-static" "$TREE/etc/resolv.conf" 2>/dev/null || true
for m in "$TREE/dev/pts" "$TREE/dev" "$TREE/sys" "$TREE/proc"; do
    mountpoint -q "$m" 2>/dev/null && umount "$m" 2>/dev/null || true
done

# ---------------------------------------------------------------------------
# 5b. 导出 initramfs（供 scripts/build-esp.sh 使用）
# ---------------------------------------------------------------------------
mkdir -p "$REPO/output/initramfs"
if compgen -G "$TREE/boot/initramfs*.img" >/dev/null; then
    cp -f "$TREE"/boot/initramfs*.img "$REPO/output/initramfs/"
    # 导出后删除 rootfs 内的 initramfs：真正引导走 ESP（systemd-boot 从 ESP 根读），
    # rootfs 里这份是死文件（fstab 不挂载 /boot），删除省 ~86MB 镜像空间。
    # 5c 段校验用的是已导出的 output/initramfs，删除这里不影响。
    rm -f "$TREE"/boot/initramfs*.img "$TREE"/boot/initramfs.img
    log "initramfs 已导出并清理: $(ls -la "$REPO/output/initramfs/")"
else
    die "未找到生成的 initramfs（$TREE/boot/initramfs*.img）——dracut 阶段可能失败"
fi

# ---------------------------------------------------------------------------
# 5c. 校验 initramfs 内容（防 dracut 静默缺件）
#     dracut 产物可能带「early microcode cpio + 压缩主镜像」拼接结构，且主镜像可能
#     是 gzip/zstd，直接用 file/grep 会误判为「缺件」。这里正确解压后核对关键项：
#       panel-novatek-nt36523（面板，add_drivers）
#       a650_gmu.bin / a650_sqe.fw / a650_zap.mbn（GPU 早期固件，install_items）
#       nt36523_ts / qcom_q6v5_pas（须被 omit_drivers 排除）
# ---------------------------------------------------------------------------
INITRD_PATH=$(ls "$REPO"/output/initramfs/initramfs*.img | head -1)
log "校验 initramfs 内容: $INITRD_PATH"
python3 - "$INITRD_PATH" <<'PYEOF'
import gzip, subprocess, sys

p = sys.argv[1]
data = open(p, 'rb').read()

# dracut 产物可能是「纯 gzip」或「early microcode cpio + gzip 主镜像」拼接。
# 只按 gzip 流解出主 initramfs。
if data[:2] == b'\x1f\x8b':
    dec = gzip.decompress(data)
else:
    tr = data.find(b'TRAILER!!!')
    idx = data.find(b'\x1f\x8b', tr) if tr > 0 else -1
    if idx <= 0:
        raise SystemExit("无法识别 initramfs 压缩格式（期望 gzip，或 early_cpio+gzip）")
    dec = gzip.decompress(data[idx:])

# 用 cpio 提取「文件名列表」做精确匹配——不要对解压后的字节做子串搜索：
# modules.dep/modules.alias 里也含 nt36523_ts/q6v5_pas 等文本，会误判为「模块被打包」。
names = subprocess.run(
    ['cpio', '-it', '--quiet'], input=dec, capture_output=True
).stdout.decode('utf-8', 'replace').splitlines()

def has_file(suffix):
    return any(n == suffix or n.endswith('/' + suffix) for n in names)

checks = [
    ("panel-novatek-nt36523.ko.zst (面板模块)", "panel-novatek-nt36523.ko.zst", True),
    ("a650_gmu.bin (GPU 固件)", "a650_gmu.bin", True),
    ("a650_sqe.fw  (GPU 固件)", "a650_sqe.fw",  True),
    ("a650_zap.mbn (GPU 固件)", "a650_zap.mbn", True),
    ("nt36523_ts.ko.zst (触控，应排除)",  "nt36523_ts.ko.zst",  False),
    ("qcom_q6v5_pas.ko.zst (应排除)",      "qcom_q6v5_pas.ko.zst", False),
]
failed = 0
for label, f, want in checks:
    hit = has_file(f)
    ok = (hit == want)
    if not ok:
        failed += 1
    print(f"  {'OK' if ok else 'FAIL'}  {label}: {'命中' if hit else '未命中'} (期望{'命中' if want else '排除'})")
mods = sum(1 for n in names if n.endswith('.ko') or n.endswith('.ko.zst'))
print(f"  主 initramfs 解压后 {len(dec)} 字节，含内核模块 {mods} 个")
if failed:
    raise SystemExit(f"initramfs 内容校验失败：{failed} 项不符")
print("  initramfs 内容校验通过")
PYEOF

# ---------------------------------------------------------------------------
# 5d. 校验 libcamera SoftISP 调优 YAML（等价上游 tar 可读性门禁）
#     上游用 tar 清单断言 other-read/traverse；本流水线无 tar 打包（mkfs.ext4
#     + rsync 直写），改为在树内做等价校验：YAML 存在且非空、文件 other-readable、
#     目录 other-traversable（libcamera 以普通用户读取 IPA 调优）。
# ---------------------------------------------------------------------------
for f in usr/share/libcamera/ipa/simple/ov13b10.yaml usr/share/libcamera/ipa/simple/ov8856.yaml; do
    [ -s "$TREE/$f" ] || die "缺少或为空: $f（libcamera 将回退 uncalibrated.yaml，见 vendor/rpm/elish-libcamera-tuning）"
done
libcam_unreadable=$(find "$TREE/usr/share/libcamera" \
    \( -type f ! -perm -004 \) -o \( -type d ! -perm -001 \) 2>/dev/null || true)
[ -z "$libcam_unreadable" ] || die "libcamera 路径缺少 other-read/traverse 权限: $libcam_unreadable"
log "libcamera 调优 YAML 校验通过（存在 + other-read/traverse）"

# ---------------------------------------------------------------------------
# 5e. 清理构建残留（不进发布镜像）
#     /root/build             libssc / iio-sensor-proxy / hexagonrpc / qbootctl /
#                             qsee-supplicant / elish-libcamera-tuning 源码树（约 25M）
#     /root/stage-hexagonrpcd meson DESTDIR 暂存
#     /root/rpmbuild          elish-libcamera-tuning 的 rpm 构建树
#     /root/.cache            构建期工具缓存
#     源码 tarball 缓存在 host 的 .build/dl 与 .build/src，不随镜像发布；
#     下次构建 TREE 整树重建后从缓存 tarball 重新解包，清理不影响复用。
# ---------------------------------------------------------------------------
log "清理构建残留（/root/build /root/stage-hexagonrpcd /root/rpmbuild /root/.cache）..."
rm -rf "$TREE/root/build" "$TREE/root/stage-hexagonrpcd" "$TREE/root/rpmbuild" "$TREE/root/.cache"
log "构建残留清理完成，/root 下剩余: $(ls -A "$TREE/root" | tr '\n' ' ')"

# ---------------------------------------------------------------------------
# 6. 打包 ext4 镜像（mkfs.ext4 + 复制）
# ---------------------------------------------------------------------------
ROOTFS_IMG="$OUT_DIR/$ROOTFS_IMG_NAME"
# 树内容大小 + 约 30% 余量，最小 8G
TREE_SIZE=$(du -sm "$TREE" | cut -f1)
IMG_SIZE=$(( TREE_SIZE * 130 / 100 ))
[ "$IMG_SIZE" -lt 8192 ] && IMG_SIZE=8192
log "镜像大小: ${IMG_SIZE}M（树内容 ${TREE_SIZE}M）"

rm -f "$ROOTFS_IMG"
truncate -s "${IMG_SIZE}M" "$ROOTFS_IMG"
mkfs.ext4 -F -m 1 -L "$ROOTFS_LABEL" "$ROOTFS_IMG" >/dev/null

mkdir -p "$WORK/img-mnt"
mount -o loop "$ROOTFS_IMG" "$WORK/img-mnt"
log "写入 ext4 镜像内容..."
rsync -a --info=progress2 "$TREE/" "$WORK/img-mnt/"
umount "$WORK/img-mnt"

log "完成: $ROOTFS_IMG ($(stat -c%s "$ROOTFS_IMG") bytes)"
log "校验 sha256: $(sha256sum "$ROOTFS_IMG" | cut -d' ' -f1)"
