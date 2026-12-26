#!/usr/bin/env bash
# =============================================================================
# build-esp.sh — Fedora 版 ESP 镜像构建（xiaomi-elish）
#
# 生成 384 MiB、4096 字节逻辑扇区的 FAT32 ESP 镜像，供 U-Boot 的
# bootefi bootmgr → systemd-boot 加载 Fedora 内核。
#
# 与原项目 make-esp-image.sh 的差异：
#   - cmdline 用 rootfstype=ext4（Fedora 根分区）
#   - 内核/initramfs/loader entry 使用 Fedora 命名
#
# 用法:
#   scripts/build-esp.sh --kernel <Image> --initrd <file> --dtb-csot <file> --dtb-boe <file>
#                [--dtb-csot-fpc <file> --dtb-boe-fpc <file>]
#                --out-dir <dir> [--panel csot|boe|both] [--cmdline "..."]
#                [--efi <BOOTAA64.EFI>]
#   --dtb-csot / --dtb-boe 均必填；--dtb-*-fpc 可选（FPC 指纹芯片变体——
#   量产机指纹传感器为 Goodix GF3626 / FPC 二选一、互斥启用；不传 fpc 参数时
#   镜像仅含 Goodix 变体的 2 个 DTB）。
#   镜像内放全部已提供 DTB + 对应 entry（每变体：常规 + debug），
#   仅 loader.conf default 随 --panel 变化
#   （刷错面板或指纹芯片变体仍可在 boot menu 救回）。debug 条目带 elish.debug=1（Debug Mode
#   观测：挂死/锁死检测器 + elish-debug.service），日常条目以 nowatchdog 关闭检测器。
#
# --efi 可省略：缺省自动从 Fedora 仓库下载 systemd-boot-unsigned rpm 并提取
# systemd-bootaa64.efi 到 output/efi/BOOTAA64.EFI（URL+sha256 固化，见 fetch_systemd_boot）。
# =============================================================================
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

log() { printf '[build-esp] %s\n' "$*"; }
die() { printf '[build-esp] ERROR: %s\n' "$*" >&2; exit 1; }

# systemd-boot 引导器的官方来源（Fedora 45 Everything aarch64 仓库）。
# 提取产物 systemd-bootaa64.efi 与旧 release 包内 BOOTAA64.EFI 逐字节一致。
SD_BOOT_URL="https://dl.fedoraproject.org/pub/fedora/linux/releases/45/Everything/aarch64/os/Packages/s/systemd-boot-unsigned-262-3.fc45.aarch64.rpm"
SD_BOOT_SHA256="63201c90d8809b520a011f213d88ecbdbd9bcc81ae66a9ebb86132ac9537fd19"

fetch_systemd_boot() { # $1=dest
  local dest="$1" dl="$REPO_DIR/.build/dl" tmp
  local rpm="$dl/systemd-boot-unsigned-262-3.fc45.aarch64.rpm"
  command -v bsdtar >/dev/null || command -v rpm2cpio >/dev/null || die "缺 bsdtar(libarchive-tools) 或 rpm2cpio(rpm)"
  command -v cpio >/dev/null || die "缺 cpio"
  mkdir -p "$dl" "$(dirname "$dest")"
  if [ ! -s "$rpm" ] || [ "$(sha256sum "$rpm" | cut -d' ' -f1)" != "$SD_BOOT_SHA256" ]; then
    log "下载 systemd-boot-unsigned rpm（~128K）..."
    curl -fL --retry 3 --connect-timeout 15 --max-time 300 -o "$rpm.part" "$SD_BOOT_URL" \
      || die "下载 systemd-boot rpm 失败"
    [ "$(sha256sum "$rpm.part" | cut -d' ' -f1)" = "$SD_BOOT_SHA256" ] || die "systemd-boot rpm sha256 不匹配"
    mv -f "$rpm.part" "$rpm"
  fi
  tmp="$(mktemp -d "$dl/.sdboot.XXXXXX")"
  if command -v bsdtar >/dev/null; then
    bsdtar -xf "$rpm" -C "$tmp" || { rm -rf "$tmp"; die "解包 systemd-boot rpm 失败"; }
  else
    ( cd "$tmp" && rpm2cpio "$rpm" | cpio -idm --quiet ) || { rm -rf "$tmp"; die "解包 systemd-boot rpm 失败"; }
  fi
  cp -- "$tmp/usr/lib/systemd/boot/efi/systemd-bootaa64.efi" "$dest" \
    || { rm -rf "$tmp"; die "提取 systemd-bootaa64.efi 失败"; }
  rm -rf "$tmp"
  log "systemd-boot → $dest（$(stat -c%s "$dest") bytes，sha256 校验通过）"
}

KERNEL=""
INITRD=""
DTB_CSOT=""
DTB_BOE=""
DTB_CSOT_FPC=""
DTB_BOE_FPC=""
EFI=""
OUT_DIR=""
SIZE_MIB=384
PANEL="csot"
CMDLINE="quiet rootwait root=PARTLABEL=linux rootfstype=ext4 console=tty0 loglevel=4 systemd.gpt_auto=no cma=256M"
# daily/debug 模式差异（对齐上游 make-esp-image.sh）：检测器编译内置（vendor/kernel/fragments/92），
# 日常条目用 nowatchdog 等关闭（零周期扫描成本），debug 条目开启观测 + 伪 NMI 回溯。
DAILY_CMDLINE_EXTRA="nowatchdog workqueue.watchdog_thresh=0"
DEBUG_CMDLINE_EXTRA="elish.debug=1 ignore_loglevel irqchip.gicv3_pseudo_nmi=1 workqueue.watchdog_thresh=30 sysrq_always_enabled systemd.debug-shell=1"
LABEL="ELISH_ESP"

while [ $# -gt 0 ]; do
  case "$1" in
    --kernel)   KERNEL="${2:?}"; shift 2 ;;
    --initrd)   INITRD="${2:?}"; shift 2 ;;
    --dtb-csot) DTB_CSOT="${2:?}"; shift 2 ;;
    --dtb-boe)  DTB_BOE="${2:?}"; shift 2 ;;
    --dtb-csot-fpc) DTB_CSOT_FPC="${2:?}"; shift 2 ;;
    --dtb-boe-fpc)  DTB_BOE_FPC="${2:?}"; shift 2 ;;
    --efi)      EFI="${2:?}"; shift 2 ;;
    --out-dir)  OUT_DIR="${2:?}"; shift 2 ;;
    --size-mib) SIZE_MIB="${2:?}"; shift 2 ;;
    --panel)    PANEL="${2:?}"; shift 2 ;;
    --cmdline)  CMDLINE="${2:?}"; shift 2 ;;
    -h|--help)  sed -n '2,20p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

[ -n "$KERNEL" ] && [ -n "$OUT_DIR" ] || die "--kernel --out-dir 必填"
[ -f "$KERNEL" ] || die "no kernel: $KERNEL"
if [ -z "$EFI" ]; then
  EFI="$REPO_DIR/output/efi/BOOTAA64.EFI"
fi
[ -f "$EFI" ] || fetch_systemd_boot "$EFI"
[ -s "$INITRD" ] || die "no/empty initrd: $INITRD"
[ "$SIZE_MIB" -ge 320 ] || die "--size-mib 需 >= 320（4096 字节扇区 FAT32 的下限）"
case "$PANEL" in csot|boe|both) ;; *) die "--panel 必须是 csot/boe/both" ;; esac

command -v mkfs.fat >/dev/null || die "缺 mkfs.fat（dosfstools）"
command -v mcopy >/dev/null || die "缺 mcopy（mtools）"
command -v fsck.fat >/dev/null || die "缺 fsck.fat（dosfstools）"
command -v mdir >/dev/null || die "缺 mdir（mtools）"

mkdir -p "$OUT_DIR"

build_daily_cmdline() {
  printf '%s %s' "$CMDLINE" "$DAILY_CMDLINE_EXTRA"
}

build_debug_cmdline() {
  local base="$CMDLINE"
  # 串口控制台：debug 模式把内核 printk 同时导出到 USB CDC-ACM（ttyGS0）。
  case " $base " in
    *" console=tty0 "*) base="${base/console=tty0/console=ttyGS0,115200 console=tty0}" ;;
    *) base="$base console=ttyGS0,115200 console=tty0" ;;
  esac
  printf '%s %s' "$base" "$DEBUG_CMDLINE_EXTRA"
}

write_entry() { # $1=dest $2=title $3=initrd basename $4=panel [$5=options]
  local initrd_line="" opts="${5:-$(build_daily_cmdline)}"
  [ -n "$3" ] && initrd_line="initrd $3"$'\n'
  {
    printf 'title   %s\n' "$2"
    printf 'linux   /vmlinuz\n'
    printf '%s' "$initrd_line"
    printf 'devicetree /dtbs/qcom/sm8250-xiaomi-elish-%s.dtb\n' "$4"
    printf 'options %s\n' "$opts"
  } >"$1"
}

build_one() { # $1=panel
  local panel="$1" img="$OUT_DIR/esp-$1.img" work def ep DEBUG_OPTS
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

  def="fedora-elish-$panel.conf"
  printf 'default %s\ntimeout 3\nconsole-mode max\neditor no\n' "$def" >"$work/loader/loader.conf"

  # 容错：放进所有已提供的变体 DTB + 对应 entry（每变体：常规 + debug），
  # 仅 loader.conf 的 default 指向当前面板。这样即使刷错面板
  # （csot/boe 混淆），镜像里仍有另一面板的 DTB + entry，可在 boot menu 手动选
  # 对应 entry 救回。指纹芯片变体（Goodix 基础版 / FPC 版）同理——fpc DTB
  # 启用 fingerprint-fpc 节点并禁用 goodix 节点，非 fpc DTB 反之。
  [ -f "$DTB_CSOT" ] || die "缺 DTB_CSOT: ${DTB_CSOT:-（未传 --dtb-csot）}"
  [ -f "$DTB_BOE" ]  || die "缺 DTB_BOE: ${DTB_BOE:-（未传 --dtb-boe）}"
  # 收集全部可用变体
  local variants="csot boe"
  cp -- "$DTB_CSOT" "$work/dtbs/qcom/sm8250-xiaomi-elish-csot.dtb"
  cp -- "$DTB_BOE"  "$work/dtbs/qcom/sm8250-xiaomi-elish-boe.dtb"
  [ -n "$DTB_CSOT_FPC" ] && [ -f "$DTB_CSOT_FPC" ] && { cp -- "$DTB_CSOT_FPC" "$work/dtbs/qcom/sm8250-xiaomi-elish-csot-fpc.dtb"; variants="$variants csot-fpc"; }
  [ -n "$DTB_BOE_FPC" ]  && [ -f "$DTB_BOE_FPC" ]  && { cp -- "$DTB_BOE_FPC"  "$work/dtbs/qcom/sm8250-xiaomi-elish-boe-fpc.dtb";  variants="$variants boe-fpc"; }
  DEBUG_OPTS="$(build_debug_cmdline)"
  for p in $variants; do
    write_entry "$work/loader/entries/fedora-elish-$p.conf" \
      "Fedora elish ($p panel)" "/initramfs.img" "$p"
    # Debug Mode 条目（elish.debug=1 → elish-debug.service 激活挂死/锁死观测）
    write_entry "$work/loader/entries/fedora-elish-$p-debug.conf" \
      "Fedora elish ($p panel, debug)" "/initramfs.img" "$p" "$DEBUG_OPTS"
  done

  export MTOOLS_SKIP_CHECK=1
  mmd -i "$img" ::/EFI ::/EFI/BOOT ::/EFI/systemd ::/loader ::/loader/entries ::/dtbs ::/dtbs/qcom || die "mmd 失败"
  mcopy -o -i "$img" "$work/BOOTAA64.EFI" ::/EFI/BOOT/BOOTAA64.EFI || die "mcopy EFI 失败"
  mcopy -o -i "$img" "$work/EFI/systemd/systemd-bootaa64.efi" ::/EFI/systemd/systemd-bootaa64.efi || die "mcopy systemd EFI 失败"
  mcopy -o -i "$img" "$work/vmlinuz" ::/vmlinuz || die "mcopy kernel 失败"
  mcopy -o -i "$img" "$work/initramfs.img" ::/initramfs.img || die "mcopy initrd 失败"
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

  # 校验 3：mdir 确认 entry 引用的内核/initramfs/DTB 都真实存在于镜像内
  for f in /EFI/BOOT/BOOTAA64.EFI /EFI/systemd/systemd-bootaa64.efi /loader/loader.conf /vmlinuz /initramfs.img; do
    mdir -i "$img" </dev/null "::${f}" >/dev/null 2>&1 || die "$img: ${f} 缺失或不可读"
  done
  for p in $variants; do
    mdir -i "$img" </dev/null "::/dtbs/qcom/sm8250-xiaomi-elish-$p.dtb" >/dev/null 2>&1 || die "$img: DTB $p 缺失"
    mdir -i "$img" </dev/null "::/loader/entries/fedora-elish-$p.conf" >/dev/null 2>&1 || die "$img: entry $p 缺失"
    mdir -i "$img" </dev/null "::/loader/entries/fedora-elish-$p-debug.conf" >/dev/null 2>&1 || die "$img: entry $p-debug 缺失"
  done
  log "mdir: 所有 loader 文件存在（$variants）"

  # 校验 4：契约校验（对齐上游 verify-boot-payload.sh 的 check_entry）
  #   读取镜像内的 loader.conf 与 entry，确认 default 指向真实存在的 entry、
  #   每个 entry 的 options 含 root=PARTLABEL=linux + rootfstype=ext4、
  #   devicetree 与面板匹配。
  default_entry=$(mtype -i "$img" "::/loader/loader.conf" 2>/dev/null | sed -n 's/^default  *//p' | head -1)
  [ -n "$default_entry" ] || die "$img: loader.conf 缺少 default 条目"
  mdir -i "$img" </dev/null "::/loader/entries/$default_entry" >/dev/null 2>&1 \
    || die "$img: default 指向不存在的 entry: $default_entry"
  for en in $variants; do
    names="$en $en-debug"
    for n in $names; do
      entry=$(mtype -i "$img" "::/loader/entries/fedora-elish-$n.conf" 2>/dev/null) \
        || die "$img: 读取 /loader/entries/fedora-elish-$n.conf 失败"
      echo "$entry" | grep -q 'root=PARTLABEL=linux' || die "$img: fedora-elish-$n.conf 缺 root=PARTLABEL=linux"
      echo "$entry" | grep -q 'rootfstype=ext4' || die "$img: fedora-elish-$n.conf 缺 rootfstype=ext4"
      echo "$entry" | grep -q "sm8250-xiaomi-elish-$en.dtb" \
        || die "$img: fedora-elish-$n.conf 的 devicetree 与变体 $en 不匹配"
      # 模式标记（P2 Debug Mode 双入口契约）：debug 条目必须携带 elish.debug=1；
      # daily 条目必须用 nowatchdog 关闭编译内置的锁死检测器。
      case "$n" in
        *-debug)
          echo "$entry" | grep -q 'elish.debug=1' || die "$img: fedora-elish-$n.conf 缺 elish.debug=1（Debug Mode 入口）"
          ;;
        *)
          echo "$entry" | grep -q 'nowatchdog' || die "$img: fedora-elish-$n.conf 缺 nowatchdog（daily 条目须关闭锁死检测器）"
          ;;
      esac
    done
  done
  log "契约校验通过：default + root=PARTLABEL=linux + rootfstype=ext4 + 变体 DTB + daily/debug 模式标记"

  ( cd "$OUT_DIR" && sha256sum "esp-$1.img" >"esp-$1.img.sha256" )
  log "esp-$panel.img $(stat -c%s "$img") bytes"
  rm -rf -- "$work"
  trap - RETURN
}

case "$PANEL" in
  both) build_one csot; build_one boe ;;
  *) build_one "$PANEL" ;;
esac
log "OUT_DIR $OUT_DIR"
