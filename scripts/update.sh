#!/bin/bash
# =============================================================================
# update.sh — xiaomi-elish Fedora 45 增量更新（设备端一键执行）
#
# 把旧版本设备增量更新到 UPDATE_TO（内核版本见 UPDATE-META，同内核补丁级时
# 版本号不变）。除内核三件套外，同步部署 rootfs/ESP 增量，不碰 /home：
#   1. 内核模块  → /lib/modules/<KERNEL_TO>（原位替换，先备份）
#   2. 内核件    → esp 分区 /vmlinuz /initramfs.img /dtbs（4 个 DTB：面板
#                  csot/boe × 指纹芯片 Goodix/FPC，挂载后原位替换，先备份）
#   3. dnf 源    → /usr/share/dnf5/repos.d/ 固化 USTC（幂等，已改过则跳过）
#   4. rootfs 增量（可选，包内含 MANIFEST 时）：elish-* 用户态全量对等
#      （充电控制/显示色彩/扬声器 DSP/GNSS/相机引擎/QSEE 指纹栈/调优 YAML 等，
#      含 ladspa 插件与编译件；覆盖前自动备份）
#   5. esp 引导项（可选，包内含时）：全部 loader entry
#      （面板 × 指纹芯片 × 常规/debug，共 8 个）
#   6. 版本标记  → /etc/elish-version（写入 UPDATE_TO，用于防重复执行）
#
# 用法（设备上，root）：
#   adb push xiaomi-elish-fedora45-<FROM>-to-<TO>-update.tar.gz /data/local/tmp/
#   adb shell su -c 'cd /data/local/tmp && tar xf *update.tar.gz && \
#        ./xiaomi-elish-fedora45-<FROM>-to-<TO>-update/update.sh'
#
# 可选参数：
#   --force           跳过版本检查（重复执行/修复用）
#   --skip-checksum   跳过包内 SHA256SUMS 自校验
#   --no-kernel       只装模块/增量文件+换源，不动 esp（配合 PC 端 fastboot 刷 esp 时用）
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
VERSION_FILE="/etc/elish-version"
APPLIED="$(cat "$VERSION_FILE" 2>/dev/null || true)"
if [ "$FORCE" = 0 ]; then
    # 主判据：版本标记文件（本次增量会写入 UPDATE_TO）
    if [ "$APPLIED" = "$UPDATE_TO" ]; then
        die "本机已标记为 $UPDATE_TO（$VERSION_FILE），无需重复更新。要强制重装加 --force"
    fi
    # 辅判据：内核版本。仅当 FROM≠TO 时用它判断——同内核增量（FROM==TO，如
    # 7.3.8→7.3.8 的补丁级更新）不能靠内核版本判断，否则会误报"已是最新"。
    if [ "$KERNEL_FROM" != "$KERNEL_TO" ]; then
        case "$KREL" in
            *"$KERNEL_TO"*) die "当前内核已是 $KREL（$KERNEL_TO），无需更新。要强制重装加 --force" ;;
            *"$KERNEL_FROM"*) log "当前内核 $KREL，符合更新条件" ;;
            *) warn "当前内核 $KREL 既非 $KERNEL_FROM 也非 $KERNEL_TO，继续（确属本设备可加 --force 消除此警告）" ;;
        esac
    else
        log "同内核增量（$KERNEL_FROM → $KERNEL_TO，补丁级）：跳过内核版本判据，以 $VERSION_FILE 为准（当前: ${APPLIED:-无标记}）"
    fi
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
log "[1/4] 安装内核模块 $KERNEL_TO ..."
tar -I zstd -xf "$PKG_DIR/modules.tar.zst" -C / || die "modules.tar.zst 解压失败"
[ -d "/lib/modules/$KERNEL_TO" ] || die "解压后 /lib/modules/$KERNEL_TO 不存在"
depmod -a "$KERNEL_TO" || die "depmod 失败"
log "模块就绪: $(ls /lib/modules/$KERNEL_TO/kernel | wc -l) 个目录，旧 $KERNEL_FROM 模块保留（可回滚）"

# --- 2. esp 分区内核件（挂载 → 备份 → 原位替换） ----------------------------
if [ "$NO_KERNEL" = 1 ]; then
    warn "[2/4] 跳过内核件更新（--no-kernel）：记得用 fastboot 刷 esp，否则内核与模块版本不匹配！"
else
    log "[2/4] 更新 esp 分区内核件 ..."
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
    mkdir -p "$BACKUP/boot/dtbs/qcom"
    for f in vmlinuz initramfs.img; do
        [ -f "$MNT/$f" ] && cp -f "$MNT/$f" "$BACKUP/boot/$f" 2>/dev/null
    done
    # DTB 备份：包内有的全部备份（4 个：面板 × 指纹芯片）
    for d in "$PKG_DIR"/boot/dtbs/qcom/*.dtb; do
        [ -f "$d" ] || continue
        b="$(basename "$d")"
        [ -f "$MNT/dtbs/qcom/$b" ] && cp -f "$MNT/dtbs/qcom/$b" "$BACKUP/boot/dtbs/qcom/$b" 2>/dev/null
    done
    log "已备份 esp 内核件 → $BACKUP/boot/"

    replace_file() { # $1=源 $2=esp 上的目标路径
        local src="$1" dst="$MNT$2" tmp="$MNT$2.new"
        [ -f "$src" ] || die "包内缺少 $src"
        mkdir -p "$(dirname "$dst")"
        cp -f "$src" "$tmp" || die "写入 $tmp 失败（esp 空间不足？）"
        [ "$(stat -c%s "$tmp")" = "$(stat -c%s "$src")" ] || die "$2 大小校验失败"
        mv -f "$tmp" "$dst" || die "替换 $2 失败"
        log "  $2 ← $(basename "$src") ($(stat -c%s "$src") bytes)"
    }

    replace_file "$PKG_DIR/boot/vmlinuz"    "/vmlinuz"
    replace_file "$PKG_DIR/boot/initramfs.img" "/initramfs.img"
    for d in "$PKG_DIR"/boot/dtbs/qcom/*.dtb; do
        [ -f "$d" ] || continue
        replace_file "$d" "/dtbs/qcom/$(basename "$d")"
    done

    # 引导项增量（可选）：包内含 esp-delta/loader/entries/ 时，逐项覆盖/新增。
    # 覆盖前备份旧 entry，新增的 debug entry 由包提供，default 仍指向原 entry。
    if [ -d "$PKG_DIR/esp-delta/loader/entries" ]; then
        mkdir -p "$BACKUP/loader-entries" "$MNT/loader/entries"
        for e in "$PKG_DIR"/esp-delta/loader/entries/*.conf; do
            [ -f "$e" ] || continue
            base="$(basename "$e")"
            [ -f "$MNT/loader/entries/$base" ] && cp -f "$MNT/loader/entries/$base" "$BACKUP/loader-entries/$base" 2>/dev/null
            install -m644 "$e" "$MNT/loader/entries/$base" || die "写入引导项 $base 失败"
            log "  引导项 $base ← 已部署"
        done
    fi

    sync
    if [ "$MOUNTED_BY_US" = 1 ]; then
        umount "$MNT" && log "esp 分区已卸载"
    else
        warn "esp 分区原本已被挂载在 $MNT，未卸载（内容已替换）"
    fi
    log "内核件更新完成（loader entries 引用路径不变，无需改引导配置）"
fi

# --- 3. dnf 源固化 USTC（幂等） ---------------------------------------------
log "[3/4] 检查 dnf 源（USTC）..."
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

# --- 4. rootfs 增量的普通文件（可选，包内含 MANIFEST 时）--------------------
# MANIFEST 每行 "<相对根路径>\t<mode>"，逐项从 rootfs-delta/files/ 取件安装，
# 覆盖前备份到 $BACKUP/rootfs-delta/（保留目录结构）。符号链接单列在
# rootfs-delta/SYMLINKS（每行 "<链接路径>\t<目标>"）。
if [ -f "$PKG_DIR/rootfs-delta/MANIFEST" ]; then
    log "[4/4] 部署 rootfs 增量文件 ..."
    while IFS=$'\t' read -r rel mode; do
        [ -z "$rel" ] && continue
        case "$rel" in \#*) continue ;; esac
        src="$PKG_DIR/rootfs-delta/files/$rel"
        dst="/$rel"
        [ -f "$src" ] || { warn "  包内缺 $rel，跳过"; continue; }
        [ -n "$mode" ] || mode=644
        [ -e "$dst" ] && { mkdir -p "$BACKUP/rootfs-delta/$(dirname "$rel")"; cp -a "$dst" "$BACKUP/rootfs-delta/$rel" 2>/dev/null; }
        mkdir -p "$(dirname "$dst")"
        install -m"$mode" "$src" "$dst" || die "安装 $rel 失败"
        log "  $rel ← 已部署 (mode $mode)"
    done < "$PKG_DIR/rootfs-delta/MANIFEST"
    if [ -f "$PKG_DIR/rootfs-delta/SYMLINKS" ]; then
        while IFS=$'\t' read -r link target; do
            [ -z "$link" ] && continue
            case "$link" in \#*) continue ;; esac
            mkdir -p "$(dirname "/$link")"
            # 覆盖前备份旧链接
            [ -e "/$link" ] || [ -L "/$link" ] && {
                mkdir -p "$BACKUP/rootfs-delta/$(dirname "$link")"
                cp -a "/$link" "$BACKUP/rootfs-delta/$link" 2>/dev/null
            }
            ln -sfn "$target" "/$link" || die "创建软链 $link 失败"
            log "  $link → $target"
        done < "$PKG_DIR/rootfs-delta/SYMLINKS"
    fi
    # 废弃路径清理（REMOVED 每行一个根相对路径；幂等，删除前备份可回滚）
    if [ -f "$PKG_DIR/rootfs-delta/REMOVED" ]; then
        while IFS= read -r rel; do
            [ -z "$rel" ] && continue
            case "$rel" in \#*) continue ;; esac
            if [ -e "/$rel" ] || [ -L "/$rel" ]; then
                mkdir -p "$BACKUP/rootfs-delta/$(dirname "$rel")"
                cp -a "/$rel" "$BACKUP/rootfs-delta/$rel" 2>/dev/null
                rm -f "/$rel" || { warn "  清理 $rel 失败"; continue; }
                log "  $rel → 已清理"
            fi
        done < "$PKG_DIR/rootfs-delta/REMOVED"
    fi
    # 让 systemd 识别单元增删（user 单元下次登录生效）
    command -v systemctl >/dev/null && systemctl daemon-reload 2>/dev/null \
        && log "  systemd daemon-reload 完成（user 单元下次图形会话生效）"
else
    log "[4/4] 包内无 rootfs-delta/MANIFEST，跳过普通文件部署"
fi

# --- 版本标记（仅在完整执行后写入，防重复执行）-----------------------------
if [ "$FORCE" = 1 ] || [ "$APPLIED" != "$UPDATE_TO" ]; then
    printf '%s\n' "$UPDATE_TO" > "$VERSION_FILE" || warn "无法写 $VERSION_FILE（本次仍已完成，但下次可能重复执行）"
    log "版本标记: $VERSION_FILE = $UPDATE_TO"
fi

# --- 完成 -------------------------------------------------------------------
echo
log "========== 更新完成 =========="
log "内核模块 : $KERNEL_TO 已安装（旧 $KERNEL_FROM 保留）"
log "内核件   : $([ "$NO_KERNEL" = 1 ] && echo '未更新（--no-kernel）' || echo "已替换为 $KERNEL_TO")"
log "dnf 源   : USTC"
log "版本标记 : $UPDATE_TO（$VERSION_FILE）"
log "备份位置 : $BACKUP"
log "音频 DSP  : ladspa 插件重启后由 wireplumber 自动加载；如暂不重启，"
log "           在图形会话执行: systemctl --user restart wireplumber"
echo
log "现在重启生效: reboot"
echo
log "回滚方法（如需）:"
log "  1. 挂载 esp 后用 $BACKUP/boot/ 与 $BACKUP/loader-entries/ 覆盖回去，重启"
log "  2. rootfs 增量文件原备份在 $BACKUP/rootfs-delta/，按需覆盖回去"
log "  3. 或 PC 端 fastboot 重刷 esp-<面板>.img（主发布包内）"
log "  4. 模块回滚不需要——旧模块仍在 /lib/modules/"
