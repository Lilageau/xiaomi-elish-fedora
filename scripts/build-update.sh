#!/usr/bin/env bash
# =============================================================================
# build-update.sh — 组装「增量更新包」（如 20261215 → 20261216）
#
#   从 git 与构建产物中取件，组装设备端增量更新包并打成确定性 tar.gz：
#     update.sh            ← scripts/update.sh（git）
#     boot/vmlinuz         ← output/kernel/Image（scripts/build-kernel.sh）
#     boot/initramfs.img   ← output/initramfs/initramfs-<TO>.img（scripts/build-rootfs.sh）
#     boot/dtbs/qcom/*.dtb ← output/kernel/dtbs/qcom/（scripts/build-kernel.sh）
#     modules.tar.zst      ← output/kernel/modules.tar.zst（scripts/build-kernel.sh）
#     rootfs-delta/dnf5-repos/*.repo ← .build/rootfs/tree/usr/share/dnf5/repos.d/
#                                      （scripts/build-rootfs.sh 的 USTC 换源产物）
#     rootfs-delta/files/* + MANIFEST/SYMLINKS ← vendor/rootfs/ 与 vendor/rpm/
#                                      （v20261218 P2 Debug 三件套 + P3 调优 YAML）
#     esp-delta/loader/entries/*.conf ← output/esp/ 镜像内的 4 个引导项
#                                      （常规+debug × 双面板）
#     UPDATE-META / README.md / SHA256SUMS ← 本脚本按版本参数生成
#
#   --esp-img 可选：传入 output/esp/esp-csot.img，用于提取 4 个 loader entry。
#                   不传则跳过引导项增量（仅含内核件时仍可用）。
#
#   前置：已按序跑完 scripts/build-kernel.sh 与 scripts/build-rootfs.sh（见 README §三）。
#
#   用法:
#     bash scripts/build-update.sh \
#         --from v20261215 --to v20261216 \
#         --kernel-from 7.2.0 --kernel-to 7.3.8 [--out DIR]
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

FROM_D=${FROM#v}; TO_D=${TO#v}
PKG="xiaomi-elish-fedora45-${FROM_D}-to-${TO_D}-update"
OUT="${OUT:-$REPO/output/update}"
STAGE="$OUT/$PKG"

# ---- 取件源（缺失即报错，提示先跑对应构建）----
KERNEL_OUT="$REPO/output/kernel"
INITRAMFS="$REPO/output/initramfs/initramfs-$KTO.img"
REPOS_TREE="$REPO/.build/rootfs/tree/usr/share/dnf5/repos.d"

[ -f "$REPO/scripts/update.sh" ]        || die "缺 scripts/update.sh"
[ -f "$KERNEL_OUT/Image" ]              || die "缺 output/kernel/Image（先跑 scripts/build-kernel.sh）"
[ -f "$KERNEL_OUT/modules.tar.zst" ]    || die "缺 output/kernel/modules.tar.zst（先跑 scripts/build-kernel.sh）"
[ -f "$KERNEL_OUT/dtbs/qcom/sm8250-xiaomi-elish-csot.dtb" ] || die "缺 csot DTB（先跑 scripts/build-kernel.sh）"
[ -f "$KERNEL_OUT/dtbs/qcom/sm8250-xiaomi-elish-boe.dtb" ]  || die "缺 boe DTB（先跑 scripts/build-kernel.sh）"
[ -f "$INITRAMFS" ]                     || die "缺 $INITRAMFS（先跑 scripts/build-rootfs.sh）"
[ -f "$REPOS_TREE/fedora.repo" ]        || die "缺 $REPOS_TREE/fedora.repo（先跑 scripts/build-rootfs.sh 生成 USTC 换源产物）"
[ -f "$REPOS_TREE/fedora-updates.repo" ] || die "缺 $REPOS_TREE/fedora-updates.repo（同上）"

# ---- 组装 ----
rm -rf "$STAGE"
mkdir -p "$STAGE/boot/dtbs/qcom" "$STAGE/rootfs-delta/dnf5-repos"

install -m755 "$REPO/scripts/update.sh" "$STAGE/update.sh"
install -m644 "$KERNEL_OUT/Image"                "$STAGE/boot/vmlinuz"
install -m644 "$INITRAMFS"                       "$STAGE/boot/initramfs.img"
install -m644 "$KERNEL_OUT/dtbs/qcom/sm8250-xiaomi-elish-csot.dtb" "$STAGE/boot/dtbs/qcom/"
install -m644 "$KERNEL_OUT/dtbs/qcom/sm8250-xiaomi-elish-boe.dtb"  "$STAGE/boot/dtbs/qcom/"
install -m644 "$KERNEL_OUT/modules.tar.zst"      "$STAGE/modules.tar.zst"
install -m644 "$REPOS_TREE/fedora.repo"          "$STAGE/rootfs-delta/dnf5-repos/"
install -m644 "$REPOS_TREE/fedora-updates.repo"  "$STAGE/rootfs-delta/dnf5-repos/"

# ---- rootfs 增量：P2 Debug 三件套 + P3 调优 YAML ----
# MANIFEST 每行 "<相对根路径>\t<mode>"；SYMLINKS 每行 "<链接路径>\t<目标>"。
# 仅当 vendor 源文件存在时纳入（向前兼容旧版本构建）。
RFILES="$STAGE/rootfs-delta/files"
: > "$STAGE/rootfs-delta/MANIFEST"
: > "$STAGE/rootfs-delta/SYMLINKS"
add_rfile() { # $1=源 $2=相对根路径 $3=mode
    [ -f "$1" ] || { log "WARN 缺增量源 $1，跳过 $2"; return; }
    install -D -m"$3" "$1" "$RFILES/$2"
    printf '%s\t%s\n' "$2" "$3" >> "$STAGE/rootfs-delta/MANIFEST"
    log "  rootfs 增量: $2"
}
VROOT="$REPO/vendor/rootfs"
add_rfile "$VROOT/etc/systemd/system/elish-debug.service" etc/systemd/system/elish-debug.service 644
add_rfile "$VROOT/etc/elish-debug.conf"                  etc/elish-debug.conf 644
add_rfile "$VROOT/usr/local/bin/elish-debug-mode"        usr/local/bin/elish-debug-mode 755
add_rfile "$VROOT/etc/NetworkManager/conf.d/20-usb0-unmanaged.conf" etc/NetworkManager/conf.d/20-usb0-unmanaged.conf 644
add_rfile "$REPO/vendor/rpm/elish-libcamera-tuning/ov13b10.yaml" usr/share/libcamera/ipa/simple/ov13b10.yaml 644
add_rfile "$REPO/vendor/rpm/elish-libcamera-tuning/ov8856.yaml"  usr/share/libcamera/ipa/simple/ov8856.yaml 644
# P2 debug 服务由 wants 软链启用
printf '%s\t%s\n' etc/systemd/system/multi-user.target.wants/elish-debug.service /usr/lib/systemd/system/elish-debug.service >> "$STAGE/rootfs-delta/SYMLINKS"
# 若没有任何普通文件则删掉空 MANIFEST，避免 update.sh 进入空部署分支
[ -s "$STAGE/rootfs-delta/MANIFEST" ] || rm -f "$STAGE/rootfs-delta/MANIFEST"
[ -s "$STAGE/rootfs-delta/SYMLINKS" ] || rm -f "$STAGE/rootfs-delta/SYMLINKS"

# ---- esp 引导项增量：从 esp 镜像提取 4 个 loader entry ----
if [ -n "$ESP_IMG" ]; then
    [ -f "$ESP_IMG" ] || die "缺 esp 镜像 $ESP_IMG"
    command -v mcopy >/dev/null || die "缺 mcopy（mtools），无法提取引导项；或去掉 --esp-img"
    mkdir -p "$STAGE/esp-delta/loader/entries"
    mcopy -i "$ESP_IMG" '::loader/entries/*' "$STAGE/esp-delta/loader/entries/" \
        || die "从 $ESP_IMG 提取 loader entries 失败"
    log "  esp 引导项增量: $(find "$STAGE/esp-delta/loader/entries" -name '*.conf' | wc -l) 个 entry"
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
