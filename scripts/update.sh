#!/bin/bash
# =============================================================================
# update.sh — xiaomi-elish Fedora 45 增量更新（设备端一键执行）
#
# 把 v20261215（内核 7.2.0）的设备增量更新到 v20261216（内核 7.3.8）。
# 只动三样东西，不碰 rootfs 分区其余内容、不碰 /home：
#   1. 内核模块  → /lib/modules/7.3.8（旧 7.2.0 模块保留，可回滚）
#   2. 内核件    → esp 分区 /vmlinuz /initramfs.img /dtbs（挂载后原位替换，先备份）
#   3. dnf 源    → /usr/share/dnf5/repos.d/ 固化 USTC（幂等，已改过则跳过）
#
# 用法（设备上，root）：
#   adb push xiaomi-elish-fedora45-20261215-to-20261216-update.tar.gz /data/local/tmp/
#   adb shell su -c 'cd /data/local/tmp && tar xf *update.tar.gz && \
#        ./xiaomi-elish-fedora45-20261215-to-20261216-update/update.sh'
#
# 可选参数：
#   --force           跳过“当前已是 7.3.8”的版本检查（重复执行/修复用）
#   --skip-checksum   跳过包内 SHA256SUMS 自校验
#   --no-kernel       只装模块+换源，不动 esp（配合 PC 端 fastboot 刷 esp 时用）
# =============================================================================
set -uo pipefail

PKG_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_ROOT="/var/lib/elish-update"
FORCE=0
SKIP_CKSUM=0
NO_KERNEL=0
for arg in "$@"; do
    case "$arg" in
        --force) FORCE=1 ;;
        --skip-checksum) SKIP_CKSUM=1 ;;
        --no-kernel) NO_KERNEL=1 ;;
        -h|--help) sed -n '2,25p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "未知参数: $arg（--help 看用法）" >&2; exit 2 ;;
    esac
done

log()  { printf '\033[1;32m[update]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[update]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[update] 错误:\033[0m %s\n' "$*" >&2; exit 1; }

# --- 0. 前置检查 -----------------------------------------------------------
[ "$(id -u)" = "0" ] || die "请用 root 运行（adb shell 后 su -c '...' 或 sudo -i）"
[ -f "$PKG_DIR/UPDATE-META" ] || die "缺少 UPDATE-META，包不完整或脚本放错了目录"
# shellcheck disable=SC1091
. "$PKG_DIR/UPDATE-META"

log "增量更新 $UPDATE_FROM → $UPDATE_TO（内核 $KERNEL_FROM → $KERNEL_TO）"

MODEL="$(tr -d '\0' </proc/device-tree/model 2>/dev/null || true)"
case "${MODEL,,}" in
    *elish*|*mipad*|*pad*5*|*xiaomi*) log "设备型号: ${MODEL:-未知}" ;;
    *) warn "设备型号识别异常（$MODEL）——继续执行，如非小米平板 5 Pro(elish) 请 Ctrl+C 中止" ;;
esac

KREL="$(uname -r)"
if [ "$FORCE" = 0 ]; then
    case "$KREL" in
        *"$KERNEL_TO"*) die "当前内核已是 $KREL（$KERNEL_TO），无需更新。要强制重装加 --force" ;;
        *"$KERNEL_FROM"*) log "当前内核 $KREL，符合更新条件" ;;
        *) warn "当前内核 $KREL 既非 $KERNEL_FROM 也非 $KERNEL_TO，继续（确属本设备可加 --force 消除此警告）" ;;
    esac
fi

# 包完整性自校验（防止传输损坏）
if [ "$SKIP_CKSUM" = 0 ] && [ -f "$PKG_DIR/SHA256SUMS" ]; then
    log "校验包完整性 SHA256SUMS ..."
    ( cd "$PKG_DIR" && sha256sum -c --quiet SHA256SUMS ) || die "包校验失败：文件损坏或不完整，请重新下载/传输"
    log "包校验通过"
else
    warn "跳过包完整性校验"
fi

command -v zstd >/dev/null || die "缺 zstd（dnf -y install zstd）"
command -v depmod >/dev/null || die "缺 depmod（kmod）"

TS="$(date +%Y%m%d-%H%M%S)"
BACKUP="$BACKUP_ROOT/backup-$TS"
mkdir -p "$BACKUP" || die "无法创建备份目录 $BACKUP"
log "备份目录: $BACKUP"

# --- 1. 内核模块（先装，失败即停——这是最安全的一步） -----------------------
log "[1/3] 安装内核模块 $KERNEL_TO ..."
tar -I zstd -xf "$PKG_DIR/modules.tar.zst" -C / || die "modules.tar.zst 解压失败"
[ -d "/lib/modules/$KERNEL_TO" ] || die "解压后 /lib/modules/$KERNEL_TO 不存在"
depmod -a "$KERNEL_TO" || die "depmod 失败"
log "模块就绪: $(ls /lib/modules/$KERNEL_TO/kernel | wc -l) 个目录，旧 $KERNEL_FROM 模块保留（可回滚）"

# --- 2. esp 分区内核件（挂载 → 备份 → 原位替换） ----------------------------
if [ "$NO_KERNEL" = 1 ]; then
    warn "[2/3] 跳过内核件更新（--no-kernel）：记得用 fastboot 刷 esp，否则内核与模块版本不匹配！"
else
    log "[2/3] 更新 esp 分区内核件 ..."
    ESP_DEV=""
    for p in /dev/disk/by-partlabel/esp /dev/disk/by-partlabel/ESP; do
        [ -e "$p" ] && { ESP_DEV="$(readlink -f "$p")"; break; }
    done
    if [ -z "$ESP_DEV" ] && command -v blkid >/dev/null; then
        ESP_DEV="$(blkid -L ELISH_ESP 2>/dev/null || true)"
    fi

    MNT=""
    MOUNTED_BY_US=0
    if [ -n "$ESP_DEV" ] && [ -b "$ESP_DEV" ]; then
        MNT="$(findmnt -n -o TARGET -S "$ESP_DEV" 2>/dev/null || true)"
        if [ -z "$MNT" ]; then
            MNT="/run/elish-esp"
            mkdir -p "$MNT"
            mount -t vfat -o rw "$ESP_DEV" "$MNT" || MNT=""
            [ -n "$MNT" ] && MOUNTED_BY_US=1
        fi
    fi

    if [ -z "$MNT" ] || [ ! -f "$MNT/vmlinuz" ]; then
        warn "无法挂载 esp 分区（设备=$ESP_DEV）——内核件未更新！"
        warn "备选方案（PC 端 fastboot）: 下载主发布包，adb reboot bootloader 后执行"
        warn "    fastboot flash esp esp-<面板>.img     # 面板选择见安装指南"
        warn "模块已装好，刷完 esp 重启即可生效。"
        [ "$MOUNTED_BY_US" = 1 ] && umount "$MNT" 2>/dev/null
        exit 2
    fi

    # 备份现有内核件到 rootfs 侧（ESP 空间有限，备份放 /var）
    mkdir -p "$BACKUP/boot"
    for f in vmlinuz initramfs.img initramfs-fallback.img \
             dtbs/qcom/sm8250-xiaomi-elish-csot.dtb dtbs/qcom/sm8250-xiaomi-elish-boe.dtb; do
        [ -f "$MNT/$f" ] && cp -f "$MNT/$f" "$BACKUP/boot/$(basename "$f")" 2>/dev/null
    done
    log "已备份 esp 内核件 → $BACKUP/boot/"

    replace_file() { # $1=源 $2=esp 上的目标路径
        local src="$1" dst="$MNT$2" tmp="$MNT$2.new"
        [ -f "$src" ] || die "包内缺少 $src"
        cp -f "$src" "$tmp" || die "写入 $tmp 失败（esp 空间不足？）"
        [ "$(stat -c%s "$tmp")" = "$(stat -c%s "$src")" ] || die "$2 大小校验失败"
        mv -f "$tmp" "$dst" || die "替换 $2 失败"
        log "  $2 ← $(basename "$src") ($(stat -c%s "$src") bytes)"
    }

    replace_file "$PKG_DIR/boot/vmlinuz"    "/vmlinuz"
    replace_file "$PKG_DIR/boot/initramfs.img" "/initramfs.img"
    # 若 esp 上存在 fallback initramfs，同步替换为新版（保持 entry 可用）
    if [ -f "$MNT/initramfs-fallback.img" ]; then
        replace_file "$PKG_DIR/boot/initramfs.img" "/initramfs-fallback.img"
    fi
    replace_file "$PKG_DIR/boot/dtbs/qcom/sm8250-xiaomi-elish-csot.dtb" "/dtbs/qcom/sm8250-xiaomi-elish-csot.dtb"
    replace_file "$PKG_DIR/boot/dtbs/qcom/sm8250-xiaomi-elish-boe.dtb"  "/dtbs/qcom/sm8250-xiaomi-elish-boe.dtb"

    sync
    if [ "$MOUNTED_BY_US" = 1 ]; then
        umount "$MNT" && log "esp 分区已卸载"
    else
        warn "esp 分区原本已被挂载在 $MNT，未卸载（内容已替换）"
    fi
    log "内核件更新完成（loader entries 引用路径不变，无需改引导配置）"
fi

# --- 3. dnf 源固化 USTC（幂等） ---------------------------------------------
log "[3/3] 检查 dnf 源（USTC）..."
REPO_DIR=""
for d in /usr/share/dnf5/repos.d /etc/yum.repos.d; do
    [ -d "$d" ] && { REPO_DIR="$d"; break; }
done
if [ -n "$REPO_DIR" ] && [ -d "$PKG_DIR/rootfs-delta/dnf5-repos" ]; then
    for f in fedora.repo fedora-updates.repo; do
        src="$PKG_DIR/rootfs-delta/dnf5-repos/$f"
        dst="$REPO_DIR/$f"
        [ -f "$src" ] || continue
        if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
            log "  $f 已是 USTC 配置，跳过"
        else
            [ -f "$dst" ] && cp -f "$dst" "$BACKUP/$f.orig"
            install -m644 "$src" "$dst" && log "  $f → USTC 镜像源"
        fi
    done
    log "dnf 源就绪（中科大镜像；其余 debug/source 仓库保持默认）"
else
    warn "未找到 repos 目录或包内 rootfs-delta，跳过换源"
fi

# --- 完成 -------------------------------------------------------------------
echo
log "========== 更新完成 =========="
log "内核模块 : $KERNEL_TO 已安装（旧 $KERNEL_FROM 保留）"
log "内核件   : $([ "$NO_KERNEL" = 1 ] && echo '未更新（--no-kernel）' || echo '已替换为 7.3.8')"
log "dnf 源   : USTC"
log "备份位置 : $BACKUP"
echo
log "现在重启生效: reboot"
echo
log "回滚方法（如需）:"
log "  1. 挂载 esp 后用 $BACKUP/boot/ 里的文件覆盖回去，重启"
log "  2. 或 PC 端 fastboot 重刷 esp-<面板>.img（主发布包内）"
log "  3. 模块回滚不需要——7.2.0 模块仍在 /lib/modules/7.2.0"
