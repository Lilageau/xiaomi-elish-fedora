# xiaomi-elish Fedora 45 Installation Guide (zero to boot)

**English** | [简体中文](安装指南.md)

> This guide is for **end users** and merges "partitioning" and "flashing" into one complete flow.
> Everything runs from a Windows PC: **partition manually following this guide**, then **flash with the one-click script `flash.bat`**.

---

## 0. What this is

Turns the Xiaomi Pad 5 Pro (`elish`, Snapdragon 870) into **Fedora 45** while keeping **Android dual-boot**:

| Slot | System | Partitions | Notes |
|------|--------|------------|-------|
| **slot A** | Android | `boot_a` + `super` (system/vendor/product) | left untouched |
| **slot B** | Linux | `boot_b`(U-Boot) → `esp`(systemd-boot+kernel) → `linux`(Fedora ext4) | written by this project |

Boot chain: `ABL → boot_b(U-Boot) → esp(systemd-boot) → linux(ext4 Fedora)`.

---

## 1. Release package contents

Directory layout after extraction:

```
├── Installation-Guide.md  ← this document
├── images/
│   ├── u-boot.img         # U-Boot (flashed to boot_b)
│   ├── esp-csot.img       # esp for CSOT panels (systemd-boot+kernel+initramfs+DTB)
│   ├── esp-boe.img        # esp for BOE  panels
│   └── rootfs.img         # Fedora ext4 root partition (flashed to linux)
├── tools/
│   ├── windows/           # fastboot.exe / adb.exe + runtime libraries
│   └── parted             # partitioning tool (aarch64 static, pushed to the tablet for manual partitioning)
├── scripts/
│   └── flash.bat          # Windows one-click flash (erase dtbo_b + flash boot_b/esp/linux)
└── SHA256SUMS            # checksum manifest for all files
```

> **Extract to a path with no Chinese characters and no spaces** (e.g. `D:\elish`) to avoid adb/fastboot path issues.

---

## 2. Prerequisites

1. **Bootloader unlocked (BL)**. Unlocking wipes all tablet data; if not done yet, unlock first and re-initialize Android.
2. **Back up your data**. Partitioning shrinks and destroys the `userdata` filesystem; Android user data (photos, apps, etc.) will be lost.
3. **Drivers installed**. With the tablet connected, Device Manager should show `Android Bootloader Interface` (Fastboot mode) or `ADB Interface` (Recovery/system mode).
4. **A Recovery environment** (for partitioning): TWRP or OFRP; temporary boot (`fastboot boot`, no flash) is recommended — see §3.

---

## 3. Prepare: reboot to Recovery and enable ADB

Manual partitioning requires a **rooted Recovery (rec)** environment. Do the following **three steps manually**, then come back to partition.

### 3.1 Reboot to Recovery

Choose one of three methods:

| Method | Steps | Notes |
|--------|-------|-------|
| **Temporary boot** (recommended) | Power off → hold 「Vol− + Power」 to enter Fastboot → connect to PC → run `fastboot boot twrp.img` | loads only, does not flash; a reboot restores it |
| **Installed rec** | Power off → hold 「Vol+ + Power」 to enter Recovery | requires a previously flashed TWRP/OFRP |
| **Reboot from system** | enable 「USB debugging」 in Android → run `adb reboot recovery` on the PC | requires an installed third-party rec |

> Recommended **temporary boot**: use your own elish TWRP/OFRP image and run
> `fastboot boot <your-image>.img`. `fastboot boot` only loads it temporarily and **does not write
> the recovery partition**; a reboot restores it, leaving Android untouched.

### 3.2 Enable ADB inside Recovery

Once in rec:

1. Most TWRP / OFRP builds **have ADB enabled by default** — nothing to do.
2. If the PC cannot connect, check whether **ADB / MTP** is enabled in the rec's 「Mount」 or 「Advanced」 menu.
3. Some rec builds require tapping **ADB Sideload** in 「Advanced」 first to start the `adbd` service.

### 3.3 Connect and verify

```sh
adb devices
```

It should show something like `<serial>  recovery`:

```
List of devices attached
abc12345        recovery
```

> - Shows `unauthorized` → accept the authorization prompt on the rec screen;
> - Shows blank / `no device` → check the cable and drivers, or go back to 3.2 and confirm ADB is enabled.

Once the device is visible, continue to the next step.

---

## 4. Identify the panel model (decides which esp to flash)

In the ADB shell connected above, run:

```sh
adb shell cat /proc/cmdline
```

Look for the value of `msm_drm.dsi_display0=` (e.g. `qcom,mdss_dsi_k81_42_02_0a_dual_cphy_video`):

| Panel vendor | Feature string in the value | esp image to use |
|--------------|------------------------------|------------------|
| CSOT (Huaxing) | contains `k81_42_02_0a` | `esp-csot.img` |
| BOE | contains `k81_35_02_0b` | `esp-boe.img` |

Not sure? Flash CSOT first; if the display is wrong, switch to BOE.

---

## 5. Step 1: Partition (manual, carve half of userdata for Linux)

> ⚠️ Partitioning shrinks and wipes `userdata` — back up first. All numbers below are examples;
> **use the values from your own device's `print` output**.

### 5.1 Push the parted tool

```sh
adb push tools\parted /tmp/parted
adb shell chmod 755 /tmp/parted
```

### 5.2 Read the partition table and find userdata

```sh
adb shell
/tmp/parted -s /dev/block/sda unit GiB print
```

Find the `userdata` line and note its **partition number, start, and end**:

```
34   11.0GB   126GB   115GB   ext4   userdata
```

> Example above: partition number `34`, start `11.0 GB`, end `126 GB`, size = 126 − 11 = **115 GB**.

### 5.3 Compute the boundaries of the three partitions

Goal: split `userdata` **evenly in half** — one half stays Android, the other goes to Linux (of which esp takes 512 MiB).

Using the §5.2 example values (start 11GB, end 126GB, size 115GB):

| Boundary | Formula | Example value |
|----------|---------|---------------|
| new userdata end | start + size ÷ 2 = 11 + 57.5 | **68.5 GB** |
| esp end | new userdata end + 0.5 | **69.0 GB** |
| linux end | end of disk | **100%** |

> For your device: `new userdata end = start + (end − start) ÷ 2`.

### 5.4 Perform the partition (three commands)

```sh
/tmp/parted -s /dev/block/sda resizepart 34 68.5GB
/tmp/parted -s /dev/block/sda mkpart esp fat32 68.5GB 69.0GB
/tmp/parted -s /dev/block/sda mkpart linux ext4 69.0GB 100%
```

- `resizepart 34 68.5GB`: shrink userdata to 68.5GB (`34` is your userdata partition number).
- `mkpart esp fat32 68.5GB 69.0GB`: create the `esp` partition (512 MiB, PARTLABEL=`esp`).
- `mkpart linux ext4 69.0GB 100%`: give the remaining space to `linux` (PARTLABEL=`linux`).

### 5.5 Set the esp partition flag

```sh
/tmp/parted -s /dev/block/sda print
```

Find the number of the new `esp` partition (e.g. `35`; use your `print` output), then:

```sh
/tmp/parted -s /dev/block/sda set 35 esp on
```

### 5.6 Review

```sh
/tmp/parted -s /dev/block/sda unit GiB print
```

Confirm: userdata is shrunk, the `esp` partition exists with the ESP flag, the `linux` partition exists, and slot A (`boot_a`/`super` etc.) was never touched.

### 5.7 Exit the adb shell and wipe data in rec

```sh
exit
```

After shrinking userdata its ext4 filesystem is corrupted — you **must format data in rec**, otherwise Android cannot initialize properly:

1. Back on the rec main screen, tap **Wipe** → **Format Data**, type `yes` to confirm.
2. This rebuilds the userdata filesystem; Android user data is wiped completely (§2 warned you to back up).

### 5.8 Reboot to Fastboot

```sh
adb reboot bootloader
```

> ⚠️ Android user data is now wiped; the next boot into Android will re-initialize — this is normal.

---

## 6. Step 2: Flash (one-click script)

In Fastboot, double-click `scripts\flash.bat`. The script will:

1. Detect the Fastboot device;
2. ask you to pick the panel (`csot` / `boe`);
3. **verify the sha256** of the three images (aborts on mismatch);
4. then run:

```sh
fastboot erase dtbo_b            # required first time: remove Android DTBO overlay
fastboot flash boot_b  u-boot.img
fastboot flash esp     esp-<panel>.img
fastboot flash linux   rootfs.img
fastboot set_active b
```

5. and prompt you to reboot when done.

### Why erasing dtbo_b is required

On boot, ABL overlays the Android DTBO in `dtbo_b` onto the kernel device tree; a leftover overlay
makes the kernel start with the **wrong panel/touch/power nodes**, showing up as "black screen with
backlight". Erase once, erase-only: Android rebuilds `dtbo_a` on its own slot, and this project never
restores `dtbo_b`.

---

## 7. Image sha256 (the release package ships SHA256SUMS for one-shot verification)

| Artifact | Target partition | Size | sha256 |
|----------|------------------|------|--------|
| `images/u-boot.img` | `boot_b` | 679,936 | `da3c27e919fff10e458b5e5148b914fd28b17d145be006f11605001d9eb8b925` |
| `images/esp-csot.img` | `esp` | 402,653,184 | `3709af974d1fefac508533dadfb71f6a6fe66aa9f04d34ad799397e26fee5cac` |
| `images/esp-boe.img` | `esp` | 402,653,184 | `bc3a3aa37ab32174568631c93d0c675cbed3823d186a9c9ff5c9145f75d41ea7` |
| `images/rootfs.img` | `linux` | 9,294,577,664 | `ffe665d51f63a87b150d161004780542d7e81157b4494346a5108483172dcded` |

> `flash.bat` has these values baked in for auto-verification; you can also verify manually:
> `certutil -hashfile <file> SHA256` (Windows) or `sha256sum <file>` (Linux).

---

## 8. Reboot and dual-boot switching

After flashing with `set_active b`, `fastboot reboot` boots into Fedora.

| Want to boot | Action |
|--------------|--------|
| **Linux** | `fastboot set_active b` (inside Linux: `sudo qbootctl -s b`, same as `-s 1`) |
| **Android** | `fastboot set_active a` (inside Linux: `sudo qbootctl -s a`, same as `-s 0`) |

- **Anti-brick fallback**: inside Linux, `elish-mark-boot.service` runs `qbootctl -m` after a
  successful boot to reset the slot retry counter; if Linux fails to boot repeatedly, ABL falls back
  to **slot a (Android)** automatically — no brick.
- The two systems never write to each other's partitions and can coexist long-term.

---

## 9. Post-flash verification

| Check | Method | Expected |
|-------|--------|----------|
| Boot | power on → systemd-boot menu → GDM | reaches the graphical desktop |
| Display | GNOME desktop rendering | panel/DPU working |
| Root partition | `lsblk -f` / `df -h` | `linux` mounted as ext4, auto-growfs done |
| Anti-brick service | `ls -l /usr/local/bin/qbootctl && sudo qbootctl -m` | binary present, slot can be marked successful |
| Sensor packages | `ls /usr/lib64/libssc.so.2 /usr/libexec/iio-sensor-proxy /usr/bin/hexagonrpcd` | all three present |
| Device capabilities | test touch/bluetooth/Wi-Fi/sensors/audio one by one | see below |

> **Device capabilities (touch/bluetooth/Wi-Fi/sensors/audio)**: the firmware tree, `elish-*`
> userspace services, and sensor local packages are all injected in this rootfs and were verified
> on-device (2026-12-15~16): touch / Wi-Fi / Bluetooth / camera / charging / suspend+resume /
> audio / ambient-light sensor / HDR all working (auto-rotation still to confirm). If a device
> misbehaves, trace it with `docs/Technical-Roadmap.md` (kernel patches / cmdline / module order /
> firmware tree / services).

---

## 10. Troubleshooting

| Symptom | Cause | Fix |
|---------|-------|-----|
| Black screen with backlight | dtbo_b not erased, Android overlay polluting the device tree | `fastboot erase dtbo_b`, then reflash |
| Flash reports FAILED | driver / cable / partitions not created | switch cable/port, confirm `esp`/`linux` exist |
| Stuck at systemd-boot menu | wrong panel | reflash with the other panel's esp image |
| parted won't run | not in rec / ADB off / not root | go back to §3 and re-enter rec, confirm ADB |
| Boot falls back to Android | Linux failed repeatedly, ABL fell back | reflash esp and confirm the panel |

---

## 11. References

- Upstream partition conventions (esp 512 MiB, PARTLABEL addressing, slot conventions).
- Blog: 《小米平板5Pro安装Linux Armbian(Debian系)教程》: <https://loliconhentai.top/posts/post-418>
- Armbian for xiaomi-elish wiki: <https://github.com/amazingfate/armbian-xiaomi-elish/wiki/Flashing-Guide>
- Source & build: see `README.md` and `docs/Technical-Roadmap.md`.
