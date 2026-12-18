#!/usr/bin/env bash
# =============================================================================
# build-kernel.sh — Fedora 版内核构建（xiaomi-elish / SM8250）
#
# 复用原项目 Magma-71453/xiaomi-mipad5pro-archlinuxarm 的 elish-7.3.8 内核源码
# （mainline v7.3.8 + SM8250 设备 delta）、12 个补丁和基础 config，
# 仅替换 fragments（ext4 根分区 / btrfs 保留内置 / f2fs 移除 + 蓝牙补全 + THP
# + GPU 温控 + 相机支持 + Debug 观测，共 7 个），
# 跳过 Arch 专属的 headers 导出和 pacman 打包。
#
# 产物: output/kernel/{Image, Image.gz, dtbs/qcom/*.dtb, modules.tar.zst, config-fedora, SHA256SUMS}
# 用法: bash scripts/build-kernel.sh    （环境变量可覆盖 JOBS / REPO_DIR 等）
# =============================================================================
set -euo pipefail

STAGE="init"
trap 'rc=$?; echo "[build-kernel-fedora] FAILED stage=${STAGE} rc=${rc}" >&2' ERR

# 可选：原项目路径。仅用于复用其已预热的下载缓存（内核源码 tarball），
# 加速重复构建；不设置时本项目独立下载，无任何硬编码依赖。
REPO_DIR="${REPO_DIR:-}"
FEDORA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

KERNEL_TAG="${KERNEL_TAG:-elish-7.3.8}"
KERNEL_SRC_NAME="linux-$KERNEL_TAG"
SRC_URL="${SRC_URL:-https://github.com/Magma-71453/xiaomi-mipad5pro-archlinuxarm/releases/download/kernel-${KERNEL_TAG}/${KERNEL_SRC_NAME}.tar.gz}"
KERNEL_SHA512="${KERNEL_SHA512:-3b9d89effded10222a842794a3d62a3aa47babadc95fd0fd3eb82c25e017ba8fb5efc1f3a9d8872760de2511ae3044aa8c759b89b151aa74a270fc3b54397ddf}"

# 内核 base config + 补丁已 vendor 进本项目（见 vendor/kernel/），不再依赖原项目。
CFG_IN="$FEDORA_DIR/vendor/kernel/config-postmarketos-qcom-sm8250.aarch64"
FRAG_DIR="$FEDORA_DIR/vendor/kernel/fragments"
PATCH_DIR="$FEDORA_DIR/vendor/kernel/patches"

BUILD_DIR="$FEDORA_DIR/.build"
DL_DIR="$BUILD_DIR/dl"                # 本项目的下载缓存
SRC_DIR="$BUILD_DIR/src/$KERNEL_SRC_NAME"
OBJ_DIR="$BUILD_DIR/obj"
MODROOT="$BUILD_DIR/modinstall"
OUT_DIR="$FEDORA_DIR/output/kernel"
LOG_FILE="$BUILD_DIR/build.log"

JOBS="${JOBS:-4}"
ARCH=arm64
TARBALL="$DL_DIR/$KERNEL_SRC_NAME.tar.gz"

log()  { printf '[build-kernel-fedora] %s\n' "$*"; }
die()  { printf '[build-kernel-fedora] ERROR: %s\n' "$*" >&2; exit 1; }
stage(){ STAGE="$1"; log "==== stage: $1 ===="; }

prepare_tools() {
  stage tools
  for t in bc clang ld.lld llvm-ar llvm-nm llvm-objcopy pahole flex bison make python3 perl dtc; do
    command -v "$t" >/dev/null 2>&1 || die "missing tool: $t"
  done
  log "toolchain ok (clang $(clang --version | head -1))"
}

verify_tarball() { [ -f "$1" ] && [ "$(sha512sum "$1" | cut -d' ' -f1)" = "$KERNEL_SHA512" ]; }

fetch_source() {
  stage fetch
  mkdir -p "$DL_DIR"
  if [ -f "$SRC_DIR/Makefile" ]; then log "source cached: $SRC_DIR"; return 0; fi
  if ! verify_tarball "$TARBALL"; then
    # 优先复用原项目缓存（若设置了 REPO_DIR 且 tarball 完整），否则独立下载。
    local shared="$REPO_DIR/.build/dl/$KERNEL_SRC_NAME.tar.gz"
    if [ -n "$REPO_DIR" ] && verify_tarball "$shared"; then
      log "复用原项目内核源码缓存: $shared"
      cp -f "$shared" "$TARBALL"
    else
      log "download $SRC_URL"
      curl -fL --retry 3 --retry-delay 5 -C - -o "$TARBALL" "$SRC_URL" || die "download failed"
      verify_tarball "$TARBALL" || die "sha512 mismatch for $TARBALL"
    fi
  fi
  log "tarball ok: $(stat -c%s "$TARBALL") bytes"
}

extract_source() {
  stage extract
  if [ -f "$SRC_DIR/Makefile" ]; then log "source cached: $SRC_DIR"; return 0; fi
  mkdir -p "$(dirname "$SRC_DIR")"
  tar -xzf "$TARBALL" -C "$(dirname "$SRC_DIR")" --no-same-owner || die "extract failed"
  [ -f "$SRC_DIR/Makefile" ] || die "unexpected archive layout under $(dirname "$SRC_DIR")"
}

apply_patches() {
  stage patches
  local files=("$PATCH_DIR"/*.patch) p applied=0 skipped=0
  for p in "${files[@]}"; do
    if patch -p1 -d "$SRC_DIR" --forward --dry-run --reverse --fuzz=0 --silent <"$p" >/dev/null 2>&1; then
      skipped=$((skipped+1)); continue
    fi
    log "apply: $(basename "$p")"
    patch -p1 -d "$SRC_DIR" --forward --batch --fuzz=0 --silent <"$p" || die "patch failed: $p"
    applied=$((applied+1))
  done
  log "patches: applied=$applied already-present=$skipped"
  # 音频补丁关键验证：TERTIARY_TDM_RX_0 必须有且仅有一个 codec loop，
  # 且包含 RX-slot channel map 与 CS35L41 component sysclk，否则扬声器静音。
  awk '
    /case TERTIARY_TDM_RX_0:/ { inside = 1; next }
    inside && /^\tcase [A-Z]/ { inside = 0 }
    inside && /for_each_rtd_codec_dais\(rtd/ { loops++ }
    inside && /snd_soc_dai_set_channel_map\(codec_dai/ { cmap = 1 }
    inside && /snd_soc_component_set_sysclk\(codec_dai->component/ { clk = 1 }
    END { exit((loops == 1 && cmap && clk) ? 0 : 1) }
  ' "$SRC_DIR/sound/soc/qcom/sm8250.c" || die "TERTIARY_TDM_RX_0 校验失败（音频补丁错位或缺失）"
  grep -q '^static int right_slot = 2;$' "$SRC_DIR/sound/soc/qcom/sm8250.c" || die "right_slot 默认值不是 2"
  log "audio patch placement verified (right_slot=2)"
}

configure() {
  stage configure
  mkdir -p "$OBJ_DIR"
  local frags=()
  shopt -s nullglob; frags=("$FRAG_DIR"/*.config); shopt -u nullglob
  log "merge fragments: ${frags[*]}"
  ( cd "$OBJ_DIR" && KCONFIG_CONFIG="$OBJ_DIR/.config" \
      "$SRC_DIR/scripts/kconfig/merge_config.sh" -m -O "$OBJ_DIR" \
      "$CFG_IN" "${frags[@]}" ) >"$BUILD_DIR/config-merge.log" 2>&1 || die "merge_config failed"
  make -C "$SRC_DIR" O="$OBJ_DIR" ARCH="$ARCH" LLVM=1 olddefconfig >"$BUILD_DIR/config.log" 2>&1 || die "olddefconfig failed"
  [ -f "$OBJ_DIR/.config" ] || die "olddefconfig produced no .config"
  grep -qx 'CONFIG_EXT4_FS=y' "$OBJ_DIR/.config" || die "CONFIG_EXT4_FS 不是 =y（ext4 必须内置）"
  # config 硬性断言（对齐原项目 config-requirements 机制，仅保留本项目用到的符号）：
  # olddefconfig 可能静默丢弃 fragment 符号，缺失时必须失败而不是带病出包。
  grep -qx 'CONFIG_SECURITY_LANDLOCK=y' "$OBJ_DIR/.config" || die "CONFIG_SECURITY_LANDLOCK 不是 =y（Flatpak 沙箱依赖）"
  grep -qx 'CONFIG_DEVFREQ_THERMAL=y' "$OBJ_DIR/.config" || die "CONFIG_DEVFREQ_THERMAL 不是 =y（GPU 温控依赖，见 vendor/kernel/fragments/90-devfreq-thermal.config）"
  # 相机 M3 支持（B-202/B-203，见 vendor/kernel/fragments/91-camera-support.config + 补丁 0010/0011）：
  grep -qx 'CONFIG_V4L2_FLASH_LED_CLASS=y' "$OBJ_DIR/.config" || die "CONFIG_V4L2_FLASH_LED_CLASS 不是 =y（闪光灯 V4L2 子设备依赖，见 vendor/kernel/fragments/91-camera-support.config）"
  grep -qx 'CONFIG_VIDEO_DW9714=m' "$OBJ_DIR/.config" || die "CONFIG_VIDEO_DW9714 不是 =m（对焦马达 VCM 依赖，见 vendor/kernel/fragments/91-camera-support.config）"
  # Debug Mode 观测（B-205/B-208 排查基础设施，见 vendor/kernel/fragments/92-debug-observability.config）：
  # 检测器编译内置、日常引导由 cmdline nowatchdog 关闭，debug 引导项开启（elish.debug=1）。
  grep -qx 'CONFIG_DETECT_HUNG_TASK=y' "$OBJ_DIR/.config" || die "CONFIG_DETECT_HUNG_TASK 不是 =y（D-state 挂死检测，见 vendor/kernel/fragments/92-debug-observability.config）"
  grep -qx 'CONFIG_SOFTLOCKUP_DETECTOR=y' "$OBJ_DIR/.config" || die "CONFIG_SOFTLOCKUP_DETECTOR 不是 =y（软锁死检测，见 vendor/kernel/fragments/92-debug-observability.config）"
  grep -qx 'CONFIG_HARDLOCKUP_DETECTOR=y' "$OBJ_DIR/.config" || die "CONFIG_HARDLOCKUP_DETECTOR 不是 =y（硬锁死检测，见 vendor/kernel/fragments/92-debug-observability.config）"
  grep -qx 'CONFIG_ARM64_PSEUDO_NMI=y' "$OBJ_DIR/.config" || die "CONFIG_ARM64_PSEUDO_NMI 不是 =y（伪 NMI 回溯，见 vendor/kernel/fragments/92-debug-observability.config）"
  log "config ready: $(grep -c '=y$' "$OBJ_DIR/.config") =y symbols, EXT4=y, EFI_STUB=$(grep -c '^CONFIG_EFI_STUB=y$' "$OBJ_DIR/.config")"
}

build_kernel() {
  stage build
  local t0 rc
  t0=$(date +%s)
  set +e
  make -C "$SRC_DIR" O="$OBJ_DIR" ARCH="$ARCH" LLVM=1 -j"$JOBS" Image.gz dtbs modules >"$LOG_FILE" 2>&1
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || die "make failed rc=$rc after $(( $(date +%s) - t0 ))s; see $LOG_FILE"
  log "build ok in $(( $(date +%s) - t0 ))s"
}

install_modules() {
  stage modules
  local KREL
  KREL="$(make -s -C "$SRC_DIR" O="$OBJ_DIR" ARCH="$ARCH" LLVM=1 kernelrelease)"
  [ -n "$KREL" ] || die "kernelrelease empty"
  rm -rf "$MODROOT"; mkdir -p "$MODROOT"
  make -C "$SRC_DIR" O="$OBJ_DIR" ARCH="$ARCH" LLVM=1 INSTALL_MOD_PATH="$MODROOT" INSTALL_MOD_STRIP=1 modules_install >>"$LOG_FILE" 2>&1 || die "modules_install failed"
  mkdir -p "$OUT_DIR"
  tar -C "$MODROOT" --zstd --owner=0 --group=0 -cf "$OUT_DIR/modules.tar.zst" lib/modules || die "modules tar failed"
  log "modules: kernelrelease=$KREL -> $(stat -c%s "$OUT_DIR/modules.tar.zst") bytes"
}

collect() {
  stage collect
  mkdir -p "$OUT_DIR/dtbs/qcom"
  install -m0644 "$OBJ_DIR/arch/arm64/boot/Image.gz"  "$OUT_DIR/Image.gz"
  install -m0644 "$OBJ_DIR/arch/arm64/boot/Image"     "$OUT_DIR/Image"
  install -m0644 "$OBJ_DIR/arch/arm64/boot/dts/qcom/sm8250-xiaomi-elish-csot.dtb" "$OUT_DIR/dtbs/qcom/"
  install -m0644 "$OBJ_DIR/arch/arm64/boot/dts/qcom/sm8250-xiaomi-elish-boe.dtb"  "$OUT_DIR/dtbs/qcom/"
  install -m0644 "$OBJ_DIR/.config" "$OUT_DIR/config-fedora"
  ( cd "$OUT_DIR" && sha256sum Image Image.gz dtbs/qcom/sm8250-xiaomi-elish-csot.dtb dtbs/qcom/sm8250-xiaomi-elish-boe.dtb modules.tar.zst > SHA256SUMS )
  log "collect done: Image $(stat -c%s "$OUT_DIR/Image") bytes, dtb csot $(stat -c%s "$OUT_DIR/dtbs/qcom/sm8250-xiaomi-elish-csot.dtb") bytes"
}

main() {
  prepare_tools
  fetch_source
  extract_source
  apply_patches
  configure
  build_kernel
  install_modules
  collect
  stage done
  log "OUT_DIR $OUT_DIR"
}

main "$@"
