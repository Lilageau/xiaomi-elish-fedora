#!/usr/bin/env bash
# =============================================================================
# build-update.sh — 组装「增量更新包」（如 20261218 → 20261226）
#
#   从 git 与构建产物中取件，组装设备端增量更新包并打成确定性 tar.gz：
#     update.sh            ← scripts/update.sh（git）
#     boot/vmlinuz         ← output/kernel/Image（scripts/build-kernel.sh）
#     boot/initramfs.img   ← output/initramfs/initramfs-<TO>.img（scripts/build-rootfs.sh）
#     boot/dtbs/qcom/*.dtb ← output/kernel/dtbs/qcom/（4 个：csot/boe × fpc 有无）
#     modules.tar.zst      ← output/kernel/modules.tar.zst（scripts/build-kernel.sh）
#     rootfs-delta/dnf5-repos/*.repo ← .build/rootfs/tree/usr/share/dnf5/repos.d/
#                                      （scripts/build-rootfs.sh 的 USTC 换源产物）
#     rootfs-delta/files/* + MANIFEST/SYMLINKS ← vendor/rootfs/ 全量运行时文件
#                                      （与 build-rootfs.sh 同套排除项）+ 构建树
#                                      内编译件（ladspa/airoha/camera-engine/qsee）
#     esp-delta/loader/entries/*.conf ← output/esp/ 镜像内全部 loader entry
#                                      （8 个：面板 × 指纹芯片 × 常规/debug）
#     UPDATE-META / README.md / SHA256SUMS ← 本脚本按版本参数生成
#
#   设计：rootfs 增量按「全量对等」取件（而非最小 diff）——设备无论处在哪个
#   旧版本，执行后均达到 <TO> 的 vendor/rootfs + 编译件对等状态；覆盖前
#   update.sh 自动备份，可回滚。
#
#   --esp-img 可选：传入 output/esp/esp-csot.img，用于提取 loader entry。
#                   不传则跳过引导项增量（仅含内核件时仍可用）。
#
#   前置：已按序跑完 scripts/build-kernel.sh 与 scripts/build-rootfs.sh（见 README §三）。
#
#   用法:
#     bash scripts/build-update.sh \
#         --from v20261218 --to v20261226 \
#         --kernel-from 7.3.8 --kernel-to 7.3.8 [--out DIR]
#
#   产物: <DIR>/xiaomi-elish-fedora45-<FROM去掉v>-to-<TO去掉v>-update.tar.gz
#         + 同名 .sha256（卷校验）+ 解包目录（含 SHA256SUMS 包内清单）
#   打包为确定性归档（--sort=name + 固定 mtime + owner 0），同输入字节级可复现。
# =============================================================================
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

FROM="" TO="" KFROM="" KTO="" OUT="" ESP_IMG=""
while [ $# -gt 0 ]; do
    case "$1" in
        --from)        FROM="$2"; shift 2 ;;
        --to)          TO="$2"; shift 2 ;;
        --kernel-from) KFROM="$2"; shift 2 ;;
        --kernel-to)   KTO="$2"; shift 2 ;;
        --out)         OUT="$2"; shift 2 ;;
        --esp-img)     ESP_IMG="$2"; shift 2 ;;
        *) printf 'error: unknown arg: %s\n' "$1" >&2; exit 1 ;;
    esac
done
[ -n "$FROM" ] && [ -n "$TO" ] && [ -n "$KFROM" ] && [ -n "$KTO" ] \
    || { echo "usage: $0 --from vYYYYMMDD --to vYYYYMMDD --kernel-from X --kernel-to Y [--out DIR]" >&2; exit 1; }

die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
log()  { printf '[update-pkg] %s\n' "$*"; }

# ELF 架构断言：编译件必须是 aarch64。20261227 曾因宿主 gcc（x86-64）补编
# ladspa 插件流入包内，设备侧 dlopen 失败；此处读 ELF 头 e_machine 强制校验
# （AArch64=0x00B7，小端 b700），非 ELF 文件跳过。
assert_aarch64() { # $1=文件路径 $2=显示名（可省）
    local _name="${2:-$1}" _magic _mach
    _magic=$(od -An -tx1 -N4 "$1" | tr -d ' \n')
    [ "$_magic" = "7f454c46" ] || return 0
    _mach=$(od -An -tx1 -j18 -N2 "$1" | tr -d ' \n')
    [ "$_mach" = "b700" ] || die "$_name 非 aarch64 ELF（e_machine=$_mach）——疑似宿主编译污染，拒绝入包"
}

FROM_D=${FROM#v}; TO_D=${TO#v}
PKG="xiaomi-elish-fedora45-${FROM_D}-to-${TO_D}-update"
OUT="${OUT:-$REPO/output/update}"
STAGE="$OUT/$PKG"

# ---- 取件源（缺失即报错，提示先跑对应构建）----
KERNEL_OUT="$REPO/output/kernel"
INITRAMFS="$REPO/output/initramfs/initramfs-$KTO.img"
REPOS_TREE="$REPO/.build/rootfs/tree/usr/share/dnf5/repos.d"
TREE="$REPO/.build/rootfs/tree"

[ -f "$REPO/scripts/update.sh" ]        || die "缺 scripts/update.sh"
[ -f "$KERNEL_OUT/Image" ]              || die "缺 output/kernel/Image（先跑 scripts/build-kernel.sh）"
[ -f "$KERNEL_OUT/modules.tar.zst" ]    || die "缺 output/kernel/modules.tar.zst（先跑 scripts/build-kernel.sh）"
for _d in csot boe csot-fpc boe-fpc; do
    [ -f "$KERNEL_OUT/dtbs/qcom/sm8250-xiaomi-elish-$_d.dtb" ] \
        || die "缺 $_d DTB（先跑 scripts/build-kernel.sh）"
done
[ -f "$INITRAMFS" ]                     || die "缺 $INITRAMFS（先跑 scripts/build-rootfs.sh）"
[ -f "$REPOS_TREE/fedora.repo" ]        || die "缺 $REPOS_TREE/fedora.repo（先跑 scripts/build-rootfs.sh 生成 USTC 换源产物）"
[ -f "$REPOS_TREE/fedora-updates.repo" ] || die "缺 $REPOS_TREE/fedora-updates.repo（同上）"

# 编译件（elish-userland + qsee-supplicant，build-rootfs.sh chroot 阶段产物）——
# 本次增量包的核心交付物之一，缺失即视为 rootfs 构建不完整。
require_built() { # $1=构建树内相对路径
    [ -f "$TREE/$1" ] || die "缺编译件 $1（先跑 scripts/build-rootfs.sh，确保 elish-userland/qsee 编译成功）"
}
require_built usr/lib/ladspa/elish-speaker-dsp.so
require_built usr/lib/ladspa/elish-speaker-compressor.so
require_built usr/bin/elish-airoha-gnss
require_built usr/local/bin/elish-camera-engine
require_built usr/bin/qsee-supplicant
require_built usr/bin/qsee-app-loader

# ---- 组装 ----
rm -rf "$STAGE"
mkdir -p "$STAGE/boot/dtbs/qcom" "$STAGE/rootfs-delta/dnf5-repos"

install -m755 "$REPO/scripts/update.sh" "$STAGE/update.sh"
install -m644 "$KERNEL_OUT/Image"                "$STAGE/boot/vmlinuz"
install -m644 "$INITRAMFS"                       "$STAGE/boot/initramfs.img"
for _d in csot boe csot-fpc boe-fpc; do
    install -m644 "$KERNEL_OUT/dtbs/qcom/sm8250-xiaomi-elish-$_d.dtb" "$STAGE/boot/dtbs/qcom/"
done
install -m644 "$KERNEL_OUT/modules.tar.zst"      "$STAGE/modules.tar.zst"
install -m644 "$REPOS_TREE/fedora.repo"          "$STAGE/rootfs-delta/dnf5-repos/"
install -m644 "$REPOS_TREE/fedora-updates.repo"  "$STAGE/rootfs-delta/dnf5-repos/"

# ---- rootfs 增量：全量对等取件 ----
# MANIFEST 每行 "<相对根路径>\t<mode>"；SYMLINKS 每行 "<链接路径>\t<目标>"；
# REMOVED 每行 "<相对根路径>"（废弃路径，update.sh 部署后删除存量残留）。
# 取件两路：
#   A. vendor/rootfs 全量运行时文件（与 build-rootfs.sh 4d 段同一套排除项，
#      另排除 usr/src/ 源码——设备侧不需要）；符号链接写入 SYMLINKS。
#   B. 构建树内编译件（elish-userland 四件 + qsee-supplicant 两件+两 unit）。
# REMOVED 源自 vendor/removed-files.list（注释行自动忽略）。
# 覆盖前 update.sh 自动备份，可回滚；重复执行幂等。
RFILES="$STAGE/rootfs-delta/files"
: > "$STAGE/rootfs-delta/MANIFEST"
: > "$STAGE/rootfs-delta/SYMLINKS"

add_rfile() { # $1=源 $2=相对根路径 $3=mode
    [ -f "$1" ] || die "缺增量源 $1"
    install -D -m"$3" "$1" "$RFILES/$2"
    printf '%s\t%s\n' "$2" "$3" >> "$STAGE/rootfs-delta/MANIFEST"
}
add_rlink() { # $1=相对根路径（链接本身） $2=链接目标
    printf '%s\t%s\n' "$1" "$2" >> "$STAGE/rootfs-delta/SYMLINKS"
}

# A. vendor/rootfs 全量运行时文件
VROOT="$REPO/vendor/rootfs"
[ -d "$VROOT" ] || die "缺 $VROOT"
_n_reg=0; _n_lnk=0
while IFS= read -r -d '' src; do
    rel="${src#"$VROOT"/}"
    case "$rel" in
        # 与 build-rootfs.sh 4d 排除项对齐 + 设备侧不需要的源码
        etc/makepkg.conf|etc/makepkg.conf.d/*|etc/mkinitcpio.conf.d/*|\
        etc/mkinitcpio.d/*|etc/pacman.conf|etc/locale.gen.wanted|\
        etc/fstab|etc/hostname|etc/hosts|etc/locale.conf|etc/resolv.conf|\
        etc/sudoers.d/10-wheel|etc/chrony.conf|usr/lib/initcpio/*|\
        packages.list|home/*|usr/src/*)
            continue ;;
    esac
    if [ -L "$src" ]; then
        add_rlink "$rel" "$(readlink "$src")"
        _n_lnk=$((_n_lnk + 1))
    elif [ -f "$src" ]; then
        mode=$(stat -c '%a' "$src")
        add_rfile "$src" "$rel" "$mode"
        _n_reg=$((_n_reg + 1))
    fi
done < <(find "$VROOT" \( -type f -o -type l \) -print0)
log "  rootfs 增量 A: vendor/rootfs $_n_reg 个文件 + $_n_lnk 个软链"

# B. 构建树编译件（LADSPA DSP、GNSS 守护、相机引擎、QSEE 指纹栈）
add_built() { # $1=构建树相对路径 $2=mode
    assert_aarch64 "$TREE/$1" "$1"
    add_rfile "$TREE/$1" "$1" "$2"
    log "  rootfs 增量 B: $1"
}
add_built usr/lib/ladspa/elish-speaker-dsp.so        755
add_built usr/lib/ladspa/elish-speaker-compressor.so 755
add_built usr/bin/elish-airoha-gnss                 755
add_built usr/local/bin/elish-camera-engine          755
add_built usr/bin/qsee-supplicant                    755
add_built usr/bin/qsee-app-loader                    755
add_built usr/lib/systemd/system/qsee-supplicant.service   644
add_built usr/lib/systemd/system/qsee-app-loader@.service  644

# libcamera 调优 YAML（vendor/rpm 源，与 rootfs 构建安装路径一致）
add_rfile "$REPO/vendor/rpm/elish-libcamera-tuning/ov13b10.yaml" \
    usr/share/libcamera/ipa/simple/ov13b10.yaml 644
add_rfile "$REPO/vendor/rpm/elish-libcamera-tuning/ov8856.yaml" \
    usr/share/libcamera/ipa/simple/ov8856.yaml 644

# 若没有任何普通文件则删掉空 MANIFEST，避免 update.sh 进入空部署分支
[ -s "$STAGE/rootfs-delta/MANIFEST" ] || rm -f "$STAGE/rootfs-delta/MANIFEST"
[ -s "$STAGE/rootfs-delta/SYMLINKS" ] || rm -f "$STAGE/rootfs-delta/SYMLINKS"

# C. 废弃路径清单 → REMOVED（只保留非注释行；不存在则不生成）
REMOVED_SRC="$REPO/vendor/removed-files.list"
if [ -f "$REMOVED_SRC" ]; then
    grep -v '^[[:space:]]*#' "$REMOVED_SRC" | grep -v '^[[:space:]]*$' \
        > "$STAGE/rootfs-delta/REMOVED" || true
    [ -s "$STAGE/rootfs-delta/REMOVED" ] || rm -f "$STAGE/rootfs-delta/REMOVED"
fi

log "  rootfs 增量合计: $(wc -l < "$STAGE/rootfs-delta/MANIFEST") 文件 + $(wc -l < "$STAGE/rootfs-delta/SYMLINKS") 软链 + $([ -f "$STAGE/rootfs-delta/REMOVED" ] && wc -l < "$STAGE/rootfs-delta/REMOVED" || echo 0) 待清理"

# 最终架构清点：暂存区 rootfs-delta 内全部 ELF 必须是 aarch64（含 A 路
# vendor 取件，兜底任何来源的宿主编译污染）
while IFS= read -r -d '' _f; do
    assert_aarch64 "$_f" "${_f#"$RFILES"/}"
done < <(find "$RFILES" -type f -print0)
log "  架构清点: rootfs-delta 全部 ELF 均为 aarch64"

# ---- esp 引导项增量：从 esp 镜像提取全部 loader entry ----
if [ -n "$ESP_IMG" ]; then
    [ -f "$ESP_IMG" ] || die "缺 esp 镜像 $ESP_IMG"
    command -v mcopy >/dev/null || die "缺 mcopy（mtools），无法提取引导项；或去掉 --esp-img"
    mkdir -p "$STAGE/esp-delta/loader/entries"
    mcopy -i "$ESP_IMG" '::loader/entries/*' "$STAGE/esp-delta/loader/entries/" \
        || die "从 $ESP_IMG 提取 loader entries 失败"
    _n_ent=$(find "$STAGE/esp-delta/loader/entries" -name '*.conf' | wc -l)
    [ "$_n_ent" -ge 1 ] || die "$ESP_IMG 内未提取到任何 loader entry"
    log "  esp 引导项增量: $_n_ent 个 entry"
else
    log "  未指定 --esp-img，跳过引导项增量"
fi

# ---- UPDATE-META ----
cat > "$STAGE/UPDATE-META" <<EOF
UPDATE_FROM=$FROM
UPDATE_TO=$TO
KERNEL_FROM=$KFROM
KERNEL_TO=$KTO
EOF

# ---- README.md（版本参数化模板）----
sed \
    -e "s/@@FROM_D@@/$FROM_D/g" \
    -e "s/@@TO_D@@/$TO_D/g" \
    -e "s/@@FROM@@/$FROM/g" \
    -e "s/@@TO@@/$TO/g" \
    -e "s/@@KFROM@@/$KFROM/g" \
    -e "s/@@KTO@@/$KTO/g" \
    "$REPO/scripts/update-package-README.md.in" > "$STAGE/README.md"

# ---- SHA256SUMS（包内清单，update.sh 执行时自动校验）----
( cd "$STAGE" && find . -type f ! -name SHA256SUMS -printf '%P\n' | LC_ALL=C sort \
    | xargs -d '\n' sha256sum > SHA256SUMS )

# ---- 确定性 tar.gz ----
mkdir -p "$OUT"
TAR="$OUT/$PKG.tar.gz"
( cd "$OUT" && tar --sort=name --owner=0 --group=0 --numeric-owner \
        --mtime='UTC 2026-01-01' -cf - "$PKG" | gzip -n > "$PKG.tar.gz" )
( cd "$OUT" && sha256sum "$PKG.tar.gz" > "$PKG.tar.gz.sha256" )

log "done: $TAR"
log "sha256: $(cut -d' ' -f1 "$OUT/$PKG.tar.gz.sha256")"
log "内包清单: $STAGE/SHA256SUMS"
