#!/usr/bin/env bash
# =============================================================================
# build-esp.sh — Fedora 版 ESP 镜像构建（xiaomi-elish）
#
# 生成 384 MiB、4096 字节逻辑扇区的 FAT32 ESP 镜像，供 U-Boot 的
# bootefi bootmgr → systemd-boot 加载 Fedora 内核。
#
# 与原项目 make-esp-image.sh 的差异：
#   - cmdline 用 rootfstype=btrfs（Fedora 根分区）
#   - 内核/initramfs/loader entry 使用 Fedora 命名
#
# 用法:
#   build-esp.sh --kernel <Image> --initrd <file> --dtb-csot <file>
#                --efi <BOOTAA64.EFI> --out-dir <dir> [--panel csot|boe|both]
#                [--cmdline "..."]
# =============================================================================
set -euo pipefail

log() { printf '[build-esp] %s\n' "$*"; }
die() { printf '[build-esp] ERROR: %s\n' "$*" >&2; exit 1; }

KERNEL=""
INITRD=""
INITRD_FB=""
DTB_CSOT=""
DTB_BOE=""
EFI=""
OUT_DIR=""
SIZE_MIB=384
PANEL="csot"
CMDLINE="quiet rootwait root=PARTLABEL=linux rootfstype=btrfs console=tty0 loglevel=4 systemd.gpt_auto=no cma=256M"
LABEL="ELISH_ESP"

while [ $# -gt 0 ]; do
  case "$1" in
    --kernel)   KERNEL="${2:?}"; shift 2 ;;
    --initrd)   INITRD="${2:?}"; shift 2 ;;
    --initrd-fb) INITRD_FB="${2:?}"; shift 2 ;;
    --dtb-csot) DTB_CSOT="${2:?}"; shift 2 ;;
    --dtb-boe)  DTB_BOE="${2:?}"; shift 2 ;;
    --efi)      EFI="${2:?}"; shift 2 ;;
    --out-dir)  OUT_DIR="${2:?}"; shift 2 ;;
    --size-mib) SIZE_MIB="${2:?}"; shift 2 ;;
    --panel)    PANEL="${2:?}"; shift 2 ;;
    --cmdline)  CMDLINE="${2:?}"; shift 2 ;;
    -h|--help)  sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

[ -n "$KERNEL" ] && [ -n "$EFI" ] && [ -n "$OUT_DIR" ] || die "--kernel --efi --out-dir 必填"
[ -f "$KERNEL" ] || die "no kernel: $KERNEL"
[ -f "$EFI" ] || die "no efi: $EFI"
[ -s "$INITRD" ] || die "no/empty initrd: $INITRD"
[ "$SIZE_MIB" -ge 320 ] || die "--size-mib 需 >= 320（4096 字节扇区 FAT32 的下限）"
case "$PANEL" in csot|boe|both) ;; *) die "--panel 必须是 csot/boe/both" ;; esac

command -v mkfs.fat >/dev/null || die "缺 mkfs.fat（dosfstools）"
command -v mcopy >/dev/null || die "缺 mcopy（mtools）"
command -v fsck.fat >/dev/null || die "缺 fsck.fat（dosfstools）"
command -v mdir >/dev/null || die "缺 mdir（mtools）"

mkdir -p "$OUT_DIR"

write_entry() { # $1=dest $2=title $3=initrd basename $4=panel
  local initrd_line=""
  [ -n "$3" ] && initrd_line="initrd $3"$'\n'
  {
    printf 'title   %s\n' "$2"
    printf 'linux   /vmlinuz\n'
    printf '%s' "$initrd_line"
    printf 'devicetree /dtbs/qcom/sm8250-xiaomi-elish-%s.dtb\n' "$4"
    printf 'options %s\n' "$CMDLINE"
  } >"$1"
}

build_one() { # $1=panel
  local panel="$1" img="$OUT_DIR/esp-$1.img" work def
  log "构建 esp-$panel.img ($SIZE_MIB MiB)"
  rm -f -- "$img"
  truncate -s "$((SIZE_MIB * 1024 * 1024))" "$img"
  mkfs.fat -F 32 -S 4096 -n "$LABEL" "$img" >/dev/null 2>&1 || die "mkfs.fat 失败"

  work="$(mktemp -d "$OUT_DIR/.esp-$panel.XXXXXX")"
  trap 'rm -rf -- "${work:-}"' RETURN
  mkdir -p "$work/loader/entries" "$work/dtbs/qcom" "$work/EFI/systemd"

  cp -- "$EFI" "$work/BOOTAA64.EFI"
  cp -- "$EFI" "$work/EFI/systemd/systemd-bootaa64.efi"
  cp -- "$KERNEL" "$work/vmlinuz"
  [ -n "$INITRD" ] && cp -- "$INITRD" "$work/initramfs.img"
  [ -n "$INITRD_FB" ] && cp -- "$INITRD_FB" "$work/initramfs-fallback.img"

  def="fedora-elish-$panel.conf"
  printf 'default %s\ntimeout 3\nconsole-mode max\neditor no\n' "$def" >"$work/loader/loader.conf"

  # 分面板独立文件：只放当前面板的 DTB + entry。
  # --panel both 时由外层分别调用 build_one csot / build_one boe，各自生成独立镜像。
  dtb_var="DTB_$(echo "$panel" | tr 'a-z' 'A-Z')"
  [ -f "${!dtb_var}" ] || die "缺 ${!dtb_var}"
  cp -- "${!dtb_var}" "$work/dtbs/qcom/sm8250-xiaomi-elish-$panel.dtb"
  write_entry "$work/loader/entries/fedora-elish-$panel.conf" \
    "Fedora elish ($panel panel)" "/initramfs.img" "$panel"
  if [ -n "$INITRD_FB" ]; then
    write_entry "$work/loader/entries/fedora-elish-$panel-fallback.conf" \
      "Fedora elish ($panel panel, fallback)" "/initramfs-fallback.img" "$panel"
  fi

  export MTOOLS_SKIP_CHECK=1
  mmd -i "$img" ::/EFI ::/EFI/BOOT ::/EFI/systemd ::/loader ::/loader/entries ::/dtbs ::/dtbs/qcom || die "mmd 失败"
  mcopy -o -i "$img" "$work/BOOTAA64.EFI" ::/EFI/BOOT/BOOTAA64.EFI || die "mcopy EFI 失败"
  mcopy -o -i "$img" "$work/EFI/systemd/systemd-bootaa64.efi" ::/EFI/systemd/systemd-bootaa64.efi || die "mcopy systemd EFI 失败"
  mcopy -o -i "$img" "$work/vmlinuz" ::/vmlinuz || die "mcopy kernel 失败"
  mcopy -o -i "$img" "$work/initramfs.img" ::/initramfs.img || die "mcopy initrd 失败"
  [ -n "$INITRD_FB" ] && mcopy -o -i "$img" "$work/initramfs-fallback.img" ::/initramfs-fallback.img
  mcopy -o -i "$img" "$work"/dtbs/qcom/*.dtb ::/dtbs/qcom/ || die "mcopy dtb 失败"
  mcopy -o -i "$img" "$work/loader/loader.conf" ::/loader/loader.conf || die "mcopy loader.conf 失败"
  mcopy -o -i "$img" "$work"/loader/entries/*.conf ::/loader/entries/ || die "mcopy entries 失败"

  # 校验 1：fsck.fat 完整性（原 make-esp-image.sh 同款，stdin 重定向避免交互）
  fsck.fat -n "$img" </dev/null >"$img.fsck.log" 2>&1 \
    || { cat "$img.fsck.log" >&2; die "fsck.fat 拒绝 $img"; }

  # 校验 2：BPB（4096 字节扇区 FAT32 + label + clusters 下限，对齐原项目）
  python3 - "$img" <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as f:
    b = f.read(512)
bps = struct.unpack("<H", b[11:13])[0]
spc = b[13]
reserved = struct.unpack("<H", b[14:16])[0]
fats = b[16]
total16 = struct.unpack("<H", b[19:21])[0]
total32 = struct.unpack("<I", b[32:36])[0]
fat32_sectors = struct.unpack("<I", b[36:40])[0]
fstype = b[82:90].decode("ascii", "replace").strip()
label = b[71:82].decode("ascii", "replace").rstrip()
errs = []
if bps != 4096:
    errs.append("bytes_per_sector=%d, 需要 4096" % bps)
if fstype != "FAT32":
    errs.append("fstype=%r, 需要 FAT32" % fstype)
if label != "ELISH_ESP":
    errs.append("label=%r, 需要 ELISH_ESP" % label)
total = total16 if total16 else total32
if total == 0:
    errs.append("total sector count 为 0")
else:
    clusters = (total - reserved - fats * fat32_sectors) // spc
    if clusters < 65525:
        errs.append("clusters=%d < 65525，非有效 FAT32 布局" % clusters)
if errs:
    for e in errs:
        print("BPB error:", e, file=sys.stderr)
    sys.exit(1)
print("BPB ok: %d-byte sectors, FAT32, label=%s" % (bps, label))
PY

  # 校验 3：mdir 确认 entry 引用的内核/initramfs/DTB 都真实存在于镜像内（仅当前面板）
  for f in /EFI/BOOT/BOOTAA64.EFI /EFI/systemd/systemd-bootaa64.efi /loader/loader.conf /vmlinuz /initramfs.img \
           "/dtbs/qcom/sm8250-xiaomi-elish-$panel.dtb" \
           "/loader/entries/fedora-elish-$panel.conf"; do
    mdir -i "$img" </dev/null "::${f}" >/dev/null 2>&1 || die "$img: ${f} 缺失或不可读"
  done
  log "mdir: 所有 loader 文件存在"

  ( cd "$OUT_DIR" && sha256sum "esp-$panel.img" >"esp-$panel.img.sha256" )
  log "esp-$panel.img $(stat -c%s "$img") bytes"
  rm -rf -- "$work"
  trap - RETURN
}

case "$PANEL" in
  both) build_one csot; build_one boe ;;
  *) build_one "$PANEL" ;;
esac
log "OUT_DIR $OUT_DIR"
