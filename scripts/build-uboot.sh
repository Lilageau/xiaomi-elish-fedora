#!/usr/bin/env bash
# =============================================================================
# build-uboot.sh — build the U-Boot payload that goes into boot_b for
#                  xiaomi-elish (SM8250) and wrap it in an Android v0 boot image.
#
#   config : qcom_defconfig + board/qualcomm/qcom-phone.config + vendor/uboot/elish.config
#   image  : u-boot-nodtb.bin.gz immediately followed by the elish CSOT DTB,
#            with no padding, packed by vendor/uboot/make-bootimg.py; no ramdisk.
#   output : <OUT_DIR>/u-boot.img, u-boot.img.sha256, + rows in --manifest
#
# Usage: build-uboot.sh [--rebuild] [--fetch] [--out-dir <dir>]
#                       [--manifest <file>] [--help]
#
# Toolchain: the linker is ALWAYS GNU ld.bfd, native or cross, and the script
# refuses to run without it. Native aarch64: gcc + binutils (ld.bfd). x86_64:
# aarch64-linux-gnu-gcc + binutils-aarch64-linux-gnu when installed, otherwise
# clang + GNU aarch64-linux-gnu-ld.bfd (auto-fetched into .build/tools/ from
# the Arch x86_64 repo). LLVM ld.lld MUST NOT link U-Boot here: its OVERLAY
# handling places .bss at 0x0 (overlapping _start) and empties
# .efi_runtime_rel. The kernel is unaffected: it stays LLVM=1 (ld.lld).
# =============================================================================
set -euo pipefail

STAGE="init"
trap 'rc=$?; echo "[build-uboot] FAILED stage=${STAGE} rc=${rc}" >&2' ERR

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
ROOT_DIR="${ROOT_DIR:-$REPO_DIR}"

UBOOT_TAG="${UBOOT_TAG:-v2026.10}"
UBOOT_URL="${UBOOT_URL:-https://github.com/u-boot/u-boot/archive/refs/tags/${UBOOT_TAG}.tar.gz}"
UBOOT_SHA256="${UBOOT_SHA256:-f943a88389c8fd70a6b0d061a88267465e143c7ca6ea2b75837ab20f5b60c739}"
FRAGMENT="${FRAGMENT:-$REPO_DIR/vendor/uboot/elish.config}"
PATCH_DIR="${PATCH_DIR:-$REPO_DIR/vendor/uboot/patches}"
# A payload without these patches is not the elish payload; the build stops
# instead of producing an image from a silently emptied patch directory.
REQUIRED_PATCHES="${REQUIRED_PATCHES:-0001-lib-rsa-openssl4-engine-stubs.patch 0002-efi-bootmgr-systemd-boot-first.patch 0003-elish-panel-neutral-smbios-model.patch 0004-elish-console-rotation.patch 0005-elish-volume-up-key.patch}"
DTB_NAME="${DTB_NAME:-sm8250-xiaomi-elish-csot.dtb}"

DL_DIR="${DL_DIR:-$ROOT_DIR/.build/dl}"
PKG_DL_DIR="${PKG_DL_DIR:-$DL_DIR/pkg}"
TOOLS_DIR="${TOOLS_DIR:-$ROOT_DIR/.build/tools}"
MIRROR="${MIRROR:-https://geo.mirror.pkgbuild.com}"
BUILD_DIR="${BUILD_DIR:-$ROOT_DIR/.build/uboot}"
SRC_DIR="${SRC_DIR:-$BUILD_DIR/src/u-boot-${UBOOT_TAG#v}}"
OBJ_DIR="${OBJ_DIR:-$BUILD_DIR/obj}"
OUT_DIR="${OUT_DIR:-$ROOT_DIR/output/uboot}"
MANIFEST="${MANIFEST:-$OUT_DIR/MANIFEST.boot}"
JOBS="${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 8)}"
TARBALL="$DL_DIR/u-boot-${UBOOT_TAG}.tar.gz"

REBUILD=0
FORCE_FETCH=0
PRINT_INPUTS=0

usage() { cat <<'EOF'
usage: build-uboot.sh [--rebuild] [--fetch] [--out-dir <dir>] [--manifest <file>]
                      [--print-inputs-digest] [--help]

  --rebuild        remove $OBJ_DIR before building (source tree is kept)
  --fetch          re-download the pinned U-Boot tarball and re-extract the
                   source tree (drops a cached patch set; it is reapplied)
  --out-dir <dir>  output directory (default: <repo>/output/uboot)
  --manifest <f>   manifest file to update (default: <out-dir>/MANIFEST.boot)
  --print-inputs-digest
                   print the digest of every build input (this script, the
                   config fragment, patches/*.patch, U-Boot tag/sha256) and
                   exit; u-boot.inputs records the same digest, so a reused
                   boot artifact can be rejected when the inputs moved
  --help           this text

Products: u-boot.img (boot_b Android v0 image), u-boot.img.sha256, u-boot.inputs,
          manifest rows.
env: ROOT_DIR DL_DIR PKG_DL_DIR TOOLS_DIR MIRROR BUILD_DIR SRC_DIR OBJ_DIR JOBS UBOOT_TAG
     UBOOT_URL UBOOT_SHA256 FRAGMENT PATCH_DIR DTB_NAME OUT_DIR MANIFEST
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --rebuild)     REBUILD=1; shift ;;
    --fetch)       FORCE_FETCH=1; shift ;;
    --out-dir)     OUT_DIR="${2:?}"; MANIFEST="$OUT_DIR/MANIFEST.boot"; shift 2 ;;
    --manifest)    MANIFEST="${2:?}"; shift 2 ;;
    --print-inputs-digest) PRINT_INPUTS=1; shift ;;
    -h|--help)     usage; exit 0 ;;
    *) echo "[build-uboot] unknown arg: $1" >&2; usage >&2; exit 2 ;;
  esac
done

log()   { printf '[build-uboot] %s\n' "$*"; }
die()   { printf '[build-uboot] ERROR: %s\n' "$*" >&2; exit 1; }
stage() { STAGE="$1"; log "==== stage: $1 ===="; }

# --------------------------------------------------------------- toolchain ---
# Printed before anything is built so a failed compile immediately shows which
# compiler was picked and whether the fallback happened silently.
#
# Print the path of the named GNU ld.bfd. Diagnostics go to stderr because the
# caller captures stdout, and a linker that is not GNU ld (ld.lld, ld.gold) is
# a hard error here, not something to discover from a corrupt .bss later.
gnu_ld_bfd() {
  local name=$1 ld_bin ver
  ld_bin="$(command -v "$name" 2>/dev/null || true)"
  if [ -z "$ld_bin" ] && [ -x "$TOOLS_DIR/usr/bin/$name" ]; then
    ld_bin="$TOOLS_DIR/usr/bin/$name"
  fi
  [ -n "$ld_bin" ] ||
    die "GNU $name not found; install binutils (native) or binutils-aarch64-linux-gnu (cross). U-Boot must not be linked with ld.lld"
  ver="$("$ld_bin" --version 2>/dev/null | head -1)"
  case "$ver" in
    "GNU ld"*) ;;
    *) die "$ld_bin is not GNU ld.bfd (${ver:-cannot execute}); ld.lld/ld.gold break the .bss OVERLAY" ;;
  esac
  printf '%s\n' "$ld_bin"
}

# Fetch GNU aarch64-linux-gnu-binutils into $TOOLS_DIR on x86_64 hosts when
# neither aarch64-linux-gnu-gcc nor aarch64-linux-gnu-ld.bfd is installed.
# stdout is reserved for the resulting path (the caller captures it), so every
# message and the download progress stay on stderr.
ensure_aarch64_ld_bfd() {
  if ! command -v aarch64-linux-gnu-ld.bfd >/dev/null 2>&1 &&
     [ ! -x "$TOOLS_DIR/usr/bin/aarch64-linux-gnu-ld.bfd" ]; then
    [ "$(uname -m)" = "x86_64" ] ||
      die "aarch64-linux-gnu-ld.bfd is required (install binutils-aarch64-linux-gnu)"
    mkdir -p "$PKG_DL_DIR" "$TOOLS_DIR"
    local db="$PKG_DL_DIR/extra.db" fname urlfname
    [ -f "$db" ] || curl -fsSL --retry 3 --retry-delay 3 -o "$db" "$MIRROR/extra/os/x86_64/extra.db" ||
      die "cannot download Arch extra.db to fetch aarch64-linux-gnu-binutils"
    fname="$(bsdtar -xOf "$db" --include='aarch64-linux-gnu-binutils-*/desc' 2>/dev/null \
      | awk '/^%FILENAME%$/{getline; print; exit}')"
    [ -n "$fname" ] || die "cannot resolve aarch64-linux-gnu-binutils in $db"
    urlfname="${fname//:/%3A}"
    if [ ! -f "$PKG_DL_DIR/$fname" ]; then
      log "fetch $fname (GNU ld.bfd for U-Boot OVERLAY .bss)" >&2
      curl -fsSL --retry 3 --retry-delay 3 -o "$PKG_DL_DIR/$fname" \
        "$MIRROR/extra/os/x86_64/$urlfname" || die "cannot download $fname"
    fi
    bsdtar -xf "$PKG_DL_DIR/$fname" -C "$TOOLS_DIR" --no-same-owner ||
      die "cannot extract $fname"
  fi
  gnu_ld_bfd aarch64-linux-gnu-ld.bfd
}

detect_toolchain() {
  stage toolchain
  local host_arch; host_arch="$(uname -m)"
  TC_ENV=()
  if [ "$host_arch" = "aarch64" ] || [ "$host_arch" = "arm64" ]; then
    local ld_bfd
    if command -v gcc >/dev/null 2>&1; then
      ld_bfd="$(gnu_ld_bfd ld.bfd)"
      TC_ENV=(LD="$ld_bfd")
      log "native aarch64 gcc: $(gcc -dumpversion 2>/dev/null || echo gcc) + GNU ld.bfd"
    elif command -v clang >/dev/null 2>&1; then
      ld_bfd="$(gnu_ld_bfd ld.bfd)"
      TC_ENV=(CROSS_COMPILE= CC=clang LD="$ld_bfd" AR=llvm-ar NM=llvm-nm
              OBJCOPY=llvm-objcopy STRIP=llvm-strip OBJDUMP=llvm-objdump READELF=llvm-readelf)
      log "native aarch64 clang + GNU ld.bfd: $(clang --version | head -1)"
    else
      die "no aarch64 compiler on this host (install gcc or clang + binutils)"
    fi
    return 0
  fi

  if command -v aarch64-linux-gnu-gcc >/dev/null 2>&1; then
    local ld_bfd
    ld_bfd="$(gnu_ld_bfd aarch64-linux-gnu-ld.bfd)"
    TC_ENV=(CROSS_COMPILE=aarch64-linux-gnu- LD="$ld_bfd")
    log "cross gcc: $(aarch64-linux-gnu-gcc -dumpversion) + GNU ld.bfd"
    return 0
  fi

  command -v clang >/dev/null 2>&1 || die "no aarch64-linux-gnu-gcc and no clang"
  local ld_bfd
  ld_bfd="$(ensure_aarch64_ld_bfd)"
  export PATH="$TOOLS_DIR/usr/bin:$PATH"
  # U-Boot appends -no-integrated-as to CLANG_FLAGS whenever CROSS_COMPILE is
  # set. Passing CLANG_FLAGS on the command line keeps clang's integrated
  # assembler while LD=$ld_bfd uses GNU ld.bfd so .bss OVERLAY and
  # .efi_runtime_rel link properly.
  TC_ENV=(ARCH=arm CROSS_COMPILE=aarch64-linux-gnu- CC=clang HOSTCC=gcc HOSTLD=ld
          LD="$ld_bfd" AR=llvm-ar NM=llvm-nm OBJCOPY=llvm-objcopy
          STRIP=llvm-strip OBJDUMP=llvm-objdump READELF=llvm-readelf
          CLANG_FLAGS=--target=aarch64-linux-gnu)
  log "cross clang + GNU ld.bfd: $(clang --version | head -1) / $ld_bfd"
}

# ------------------------------------------------------------------ source ---
verify_tarball() {
  [ -f "$TARBALL" ] || return 1
  [ "$(sha256sum "$TARBALL" | cut -d' ' -f1)" = "$UBOOT_SHA256" ]
}

# Digest of every input that changes the produced image: this script, the config
# fragment, the patch set and the pinned tarball identity. Paths are normalised
# (hashes only, repo-relative labels), so a checkout at a different location
# produces the same digest. Recorded in u-boot.inputs next to the image, so a
# reused boot artifact whose inputs moved can be rejected instead of flashed.
file_sha() { sha256sum <"$1" | cut -d' ' -f1; }

rel_label() {
  case "$1" in
    "$REPO_DIR"/*) printf '%s\n' "${1#"$REPO_DIR"/}" ;;
    *)             printf '%s\n' "$(basename "$1")" ;;
  esac
}

inputs_digest() {
  local p
  {
    printf 'script %s\n' "$(file_sha "$SCRIPT_PATH")"
    printf 'fragment %s %s\n' "$(rel_label "$FRAGMENT")" "$(file_sha "$FRAGMENT")"
    if [ -d "$PATCH_DIR" ]; then
      for p in "$PATCH_DIR"/*.patch; do
        [ -f "$p" ] && printf 'patch %s %s\n' "$(basename "$p")" "$(file_sha "$p")"
      done
    fi
    printf 'uboot %s %s\n' "$UBOOT_TAG" "$UBOOT_SHA256"
  } | sha256sum | cut -d' ' -f1
}

write_inputs_stamp() {
  local p img_sha
  img_sha="$(file_sha "$OUT_DIR/u-boot.img")"
  {
    printf 'inputs_sha256=%s\n' "$(inputs_digest)"
    printf 'image_sha256=%s\n' "$img_sha"
    printf 'image_size=%s\n' "$(stat -c%s "$OUT_DIR/u-boot.img")"
    printf 'script %s %s\n' "$(rel_label "$SCRIPT_PATH")" "$(file_sha "$SCRIPT_PATH")"
    printf 'fragment %s %s\n' "$(rel_label "$FRAGMENT")" "$(file_sha "$FRAGMENT")"
    for p in "$PATCH_DIR"/*.patch; do
      [ -f "$p" ] && printf 'patch %s %s\n' "$(basename "$p")" "$(file_sha "$p")"
    done
    printf 'uboot_tag=%s\nuboot_sha256=%s\n' "$UBOOT_TAG" "$UBOOT_SHA256"
  } >"$OUT_DIR/u-boot.inputs"
}

# Verify the pinned tarball and unpack it into an empty $SRC_DIR. Used for the
# first fetch and to restore a pristine tree when the patch set changes.
extract_source() {
  verify_tarball || die "missing or corrupt $TARBALL (sha256); rerun with --fetch"
  rm -rf -- "$SRC_DIR"
  mkdir -p "$SRC_DIR"
  log "extract $(basename "$TARBALL") -> $SRC_DIR"
  tar -xzf "$TARBALL" -C "$SRC_DIR" --no-same-owner --strip-components=1 || die "extract failed"
  [ -f "$SRC_DIR/Makefile" ] || die "unexpected tarball layout"
}

fetch_source() {
  stage fetch
  mkdir -p "$DL_DIR"
  if [ "$FORCE_FETCH" = 0 ] && [ -f "$SRC_DIR/Makefile" ]; then
    log "source tree cached: $SRC_DIR"
    return 0
  fi
  if [ "$FORCE_FETCH" = 1 ] || ! verify_tarball; then
    log "download $UBOOT_URL"
    rm -f -- "$TARBALL"
    curl -fsSL --retry 3 --retry-delay 5 -o "$TARBALL" "$UBOOT_URL" || die "download failed"
  fi
  extract_source
}

# Files the patch series touches, read from its own +++ headers, so the cached
# tree can be checked against what the patches actually produced.
patched_files() {
  local p
  for p in "$@"; do sed -n 's|^+++ b/||p' "$p"; done | grep -v '^/dev/null$' | sort -u
}

# A cached tree is only trusted when its stamp names the current inputs AND every
# file the patches touched still hashes to what they produced: a stamp copied
# onto an edited tree must not pass.
stamp_matches() {
  local stamp=$1 kind path hash
  [ -f "$stamp" ] || return 1
  [ "$(sed -n 's/^inputs //p' "$stamp")" = "$want" ] || return 1
  while read -r kind path hash; do
    [ "$kind" = file ] || continue
    [ "$(file_sha "$SRC_DIR/$path" 2>/dev/null)" = "$hash" ] || return 1
  done <"$stamp"
  return 0
}

apply_patches() {
  stage patches
  [ -d "$PATCH_DIR" ] ||
    die "patch dir missing: $PATCH_DIR (the elish payload needs $REQUIRED_PATCHES)"
  local files=() stamp="$SRC_DIR/.elish-uboot-patchset" want p req f
  shopt -s nullglob; files=("$PATCH_DIR"/*.patch); shopt -u nullglob
  [ "${#files[@]}" -gt 0 ] ||
    die "no *.patch in $PATCH_DIR: the elish payload needs at least $REQUIRED_PATCHES"
  for req in $REQUIRED_PATCHES; do
    [ -f "$PATCH_DIR/$req" ] || die "required patch missing: $PATCH_DIR/$req"
  done
  want="$(inputs_digest)"
  # The stamp is the ONLY evidence a cached tree carries this patch set, and it
  # also records the post-patch hash of every touched file, so a tree that was
  # edited after a valid stamp is restored too. No reverse-apply probe: a patch
  # that merely reverse-applies cleanly is not proof that it was applied.
  if stamp_matches "$stamp"; then
    log "cached source matches the patch set and its own file hashes: $want"
    return 0
  fi
  log "cached source does not match the current inputs $want (missing stamp, changed patch set or edited source), restoring pristine source"
  extract_source
  for p in "${files[@]}"; do
    # --fuzz=0 for every hunk: a fuzzy apply means the tree is not the pinned one.
    log "apply: $(basename "$p")"
    patch -p1 -d "$SRC_DIR" --forward --batch --fuzz=0 <"$p" ||
      die "$(basename "$p") does not apply to u-boot ${UBOOT_TAG} (no fuzz, no reverse guess)"
  done
  {
    printf 'inputs %s\n' "$want"
    for p in "${files[@]}"; do printf 'patch %s %s\n' "$(basename "$p")" "$(file_sha "$p")"; done
    for f in $(patched_files "${files[@]}"); do
      [ -f "$SRC_DIR/$f" ] || die "patch set did not create $f"
      printf 'file %s %s\n' "$f" "$(file_sha "$SRC_DIR/$f")"
    done
  } >"$stamp.new" && mv -f "$stamp.new" "$stamp"
}

configure() {
  stage configure
  [ -f "$FRAGMENT" ] || die "config fragment not found: $FRAGMENT"
  mkdir -p "$OBJ_DIR"
  local mk=(make -C "$SRC_DIR" O="$OBJ_DIR" "${TC_ENV[@]}")
  local phone_cfg="$SRC_DIR/board/qualcomm/qcom-phone.config"
  [ -f "$phone_cfg" ] || die "upstream phone fragment not found: $phone_cfg"
  log "qcom_defconfig"
  "${mk[@]}" qcom_defconfig >"$BUILD_DIR/defconfig.log" 2>&1 || die "qcom_defconfig failed"
  log "merge qcom-phone.config + $(basename "$FRAGMENT")"
  ( cd "$SRC_DIR" && KCONFIG_CONFIG="$OBJ_DIR/.config" \
      ./scripts/kconfig/merge_config.sh -m -O "$OBJ_DIR" "$OBJ_DIR/.config" "$phone_cfg" "$FRAGMENT" ) \
      >"$BUILD_DIR/merge.log" 2>&1 || die "merge_config failed"
  "${mk[@]}" olddefconfig >"$BUILD_DIR/olddefconfig.log" 2>&1 || die "olddefconfig failed"

  # The payload is worthless without an EFI runtime and the elish DTB, and a
  # silent olddefconfig downgrade is the usual way that happens.
  local sym
  for sym in CONFIG_EFI_LOADER=y CONFIG_EFI_DT_FIXUP=y CONFIG_UFS_QCOM=y \
             CONFIG_PHY_QCOM_QMP_UFS=y CONFIG_VIDEO_SIMPLE=y CONFIG_FS_FAT=y \
             CONFIG_USE_PREBOOT=y CONFIG_BOOTSTD_FULL=y CONFIG_BOOTSTD_BOOTCOMMAND=y \
             CONFIG_CMD_BOOTMENU=y CONFIG_BUTTON_QCOM_PMIC=y CONFIG_BUTTON_KEYBOARD=y \
             CONFIG_DM_KEYBOARD=y CONFIG_PANIC_HANG=y CONFIG_TEXT_BASE=0x80000000; do
    grep -qx "$sym" "$OBJ_DIR/.config" || die "missing $sym in $OBJ_DIR/.config"
  done
  grep -qx '# CONFIG_REQUIRE_SERIAL_CONSOLE is not set' "$OBJ_DIR/.config" ||
    die "CONFIG_REQUIRE_SERIAL_CONSOLE must stay unset on elish (no UART stdout-path)"
  # The default environment text file is what actually boots: preboot must scan
  # SCSI (the UFS partition shows up there) and bootcmd must enter the EFI boot
  # manager that runs systemd-boot from the ESP.
  local envf
  envf="$(sed -n 's/^CONFIG_ENV_DEFAULT_ENV_TEXT_FILE="\(.*\)"/\1/p' "$OBJ_DIR/.config")"
  [ -n "$envf" ] || die "no CONFIG_ENV_DEFAULT_ENV_TEXT_FILE: the default environment would have no bootcmd"
  grep -q '^preboot=scsi scan' "$SRC_DIR/$envf" ||
    die "$envf: preboot does not run 'scsi scan' (UFS is a SCSI device)"
  grep -q 'bootefi bootmgr' "$SRC_DIR/$envf" ||
    die "$envf: bootcmd does not enter 'bootefi bootmgr' (systemd-boot hand-off)"
  log "boot env: preboot='$(sed -n 's/^preboot=//p' "$SRC_DIR/$envf")' bootcmd='$(sed -n 's/^bootcmd=//p' "$SRC_DIR/$envf")'"
  grep -q "^CONFIG_DEFAULT_DEVICE_TREE=\"qcom/${DTB_NAME%.dtb}\"" "$OBJ_DIR/.config" ||
    die "DEFAULT_DEVICE_TREE is not qcom/${DTB_NAME%.dtb}"
  log "config ready: DEFAULT_DEVICE_TREE=$(sed -n 's/^CONFIG_DEFAULT_DEVICE_TREE="\(.*\)"/\1/p' "$OBJ_DIR/.config")"
}

build() {
  stage build
  local log_file="$BUILD_DIR/build.log" t0 t1 rc
  : >"$log_file"
  t0="$(date +%s)"
  set +e
  make -C "$SRC_DIR" O="$OBJ_DIR" "${TC_ENV[@]}" -j"$JOBS" 2>&1 | tee "$log_file"
  rc="${PIPESTATUS[0]}"
  set -e
  t1="$(date +%s)"
  [ "$rc" -eq 0 ] || die "make failed (rc=$rc) after $((t1 - t0))s; see $log_file"
  log "build ok in $((t1 - t0))s ($(grep -c 'warning:' "$log_file" || true) warnings)"
}

# ----------------------------------------------------------------- package ---
collect_dtb() {
  local f
  for f in "$OBJ_DIR/dts/upstream/src/arm64/qcom/$DTB_NAME" \
           "$OBJ_DIR/arch/arm/dts/$DTB_NAME" \
           "$OBJ_DIR/dts/upstream/$DTB_NAME"; do
    [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }
  done
  die "built DTB not found: $DTB_NAME (looked under $OBJ_DIR/dts and arch/arm/dts)"
}

write_manifest() {
  local ts name sha size tmp target
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  tmp="$(mktemp "$OUT_DIR/.manifest.XXXXXX")"
  {
    printf '# MANIFEST.boot — 可刷入 U-Boot 产物 | 字段: 路径|目标分区|SHA256|构建时间(UTC)|大小(字节)\n'
    printf '# 生成: scripts/build-uboot.sh (module=boot)  uboot=%s  dtb=%s\n' "$UBOOT_TAG" "$DTB_NAME"
    # boot/ 前缀标注该产物刷入的目标分区（boot_b）。
    for name in u-boot.img u-boot.img.sha256; do
      sha="$(sha256sum "$OUT_DIR/$name" | cut -d' ' -f1)"
      size="$(stat -c%s "$OUT_DIR/$name")"
      target=-; [ "$name" != u-boot.img ] || target=boot_b
      printf 'boot/%s|%s|%s|%s|%s\n' "$name" "$target" "$sha" "$ts" "$size"
    done
  } >"$tmp"
  mkdir -p "$(dirname "$MANIFEST")"
  ( flock 9
    local keep="$tmp.keep"
    if [ -f "$MANIFEST" ]; then grep -v -E '^(boot/|#)' "$MANIFEST" >"$keep" || :; else : >"$keep"; fi
    head -2 "$tmp" >"$MANIFEST.new"
    [ -s "$keep" ] && cat "$keep" >>"$MANIFEST.new"
    tail -n +3 "$tmp" >>"$MANIFEST.new"
    mv -f "$MANIFEST.new" "$MANIFEST"
    rm -f "$keep"
  ) 9>"$MANIFEST.lock"
  rm -f "$tmp"
  log "MANIFEST: $MANIFEST"
}

verify_elf_and_header() {
  local elf="$OBJ_DIR/u-boot" nodtb="$OBJ_DIR/u-boot-nodtb.bin"
  [ -f "$elf" ] || die "missing ELF $elf"
  [ -f "$nodtb" ] || die "missing $nodtb"
  local readelf_bin="readelf"
  command -v llvm-readelf >/dev/null 2>&1 && readelf_bin="llvm-readelf"
  # Reject ld.lld's broken OVERLAY .bss placement (.bss at 0x0 overlapping
  # _start) and empty .efi_runtime_rel, and validate the 64-byte ARM64 Linux
  # Image header (text_offset == 0, sane image_size, magic == ARMd).
  "$readelf_bin" -SW "$elf" | python3 -c '
import sys, re
secs = {}
for line in sys.stdin:
    m = re.match(r"^\s*\[\s*\d+\]\s+(\S+)\s+\S+\s+([0-9a-fA-F]+)\s+[0-9a-fA-F]+\s+([0-9a-fA-F]+)", line)
    if m:
        secs[m.group(1)] = (int(m.group(2), 16), int(m.group(3), 16))
for req in (".text", ".rela.dyn", ".bss", ".efi_runtime_rel"):
    if req not in secs:
        sys.exit(f"missing required ELF section {req}")
text_a, _ = secs[".text"]
rela_a, _ = secs[".rela.dyn"]
bss_a, bss_sz = secs[".bss"]
efi_a, efi_sz = secs[".efi_runtime_rel"]
if bss_a == 0 or bss_a != rela_a or bss_a <= text_a:
    sys.exit(f"corrupt .bss placement: .text={text_a:#x} .rela.dyn={rela_a:#x} .bss={bss_a:#x} (do not link U-Boot with ld.lld)")
if bss_sz == 0 or efi_sz == 0:
    sys.exit(f"empty critical section: .bss={bss_sz:#x} .efi_runtime_rel={efi_sz:#x}")
print(f"elf ok: .text={text_a:#x} .bss={bss_a:#x} ({bss_sz:#x}) .efi_runtime_rel={efi_sz:#x}")
' || die "U-Boot ELF section layout gate failed"

  python3 -c '
import struct, sys
with open(sys.argv[1], "rb") as f:
    hdr = f.read(64)
if len(hdr) < 64:
    sys.exit("u-boot-nodtb.bin shorter than 64 bytes")
code0, code1, text_off, img_sz, flags, res2, res3, res4, magic, res5 = struct.unpack("<IIQQQQQQ4sI", hdr)
if magic != b"ARMd":
    sys.exit(f"bad ARM64 Image magic: {magic!r}")
if text_off != 0:
    sys.exit(f"bad ARM64 Image text_offset={text_off:#x}, expected 0 (check CONFIG_TEXT_BASE vs LNX_KRNL_IMG_TEXT_OFFSET_BASE)")
if img_sz == 0 or img_sz >= 0x10000000:
    sys.exit(f"bad ARM64 Image image_size={img_sz:#x}")
print(f"arm64-header ok: text_offset={text_off:#x} image_size={img_sz:#x} flags={flags:#x} magic=ARMd")
' "$nodtb" || die "U-Boot ARM64 Image header gate failed"
}

pack_image() {
  stage package
  local nodtb="$OBJ_DIR/u-boot-nodtb.bin" dtb gz="$OBJ_DIR/u-boot-nodtb.bin.gz"
  [ -f "$nodtb" ] || die "missing $nodtb (is CONFIG_OF_SEPARATE enabled?)"
  verify_elf_and_header
  dtb="$(collect_dtb)"
  gzip -9 -n -c "$nodtb" >"$gz"
  mkdir -p "$OUT_DIR"
  log "kernel: $(stat -c%s "$gz") bytes gz + dtb $(stat -c%s "$dtb") bytes, no padding"
  # No --ramdisk: an empty segment, U-Boot has no initramfs.
  python3 "$REPO_DIR/vendor/uboot/make-bootimg.py" \
    --kernel "$gz" --dtb "$dtb" \
    --cmdline "quiet" --name "u-boot" \
    --out "$OUT_DIR/u-boot.img" >"$BUILD_DIR/pack.log" 2>&1 ||
    { cat "$BUILD_DIR/pack.log" >&2; die "make-bootimg.py failed"; }
  python3 "$REPO_DIR/vendor/uboot/make-bootimg.py" --verify --input "$OUT_DIR/u-boot.img" \
    >"$BUILD_DIR/verify.log" 2>&1 ||
    { cat "$BUILD_DIR/verify.log" >&2; die "u-boot.img failed verification"; }
  grep -qx 'verify.status = OK' "$BUILD_DIR/verify.log" || die "verify.status is not OK"
  ( cd "$OUT_DIR" && sha256sum u-boot.img >u-boot.img.sha256 )
  write_inputs_stamp
  write_manifest
  log "u-boot.img $(stat -c%s "$OUT_DIR/u-boot.img") bytes  $(cut -d' ' -f1 "$OUT_DIR/u-boot.img.sha256")"
  log "inputs $(inputs_digest) (u-boot.inputs)"
  log "OUT_DIR $OUT_DIR"
}

main() {
  if [ "$PRINT_INPUTS" = 1 ]; then
    inputs_digest
    return 0
  fi
  if [ "$REBUILD" = 1 ]; then
    stage clean
    log "--rebuild: removing $OBJ_DIR"
    rm -rf -- "$OBJ_DIR"
  fi
  mkdir -p "$BUILD_DIR"
  detect_toolchain
  fetch_source
  apply_patches
  configure
  build
  pack_image
  stage done
}

main
