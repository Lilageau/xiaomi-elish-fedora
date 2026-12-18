<!--
  Ported from upstream (Magma-71453/xiaomi-mipad5pro-archlinuxarm). The hardware
  knowledge applies to the Fedora port unchanged. Paths are remapped:
    configs/kernel/patches/ -> vendor/kernel/patches/
    configs/rootfs/        -> vendor/rootfs/
    scripts/build-*.sh     -> scripts/build-rootfs.sh (inlined)
    packages/local/*       -> vendor/packages/patches/ (patches)
  B-xxx references the upstream defect ledger (bug.md); "device pass" is the Arch
  on-device result. Fedora port re-verified on real hardware 2026-12-16: camera
  and ambient-light sensor pass; auto-rotation (accelerometer) still to confirm.
-->

# Sensors and cameras

Both work on the device, but only up to "delivers data": auto-rotation works;
cameras deliver RAW frames and libcamera single-frame/live capture. There is no
autofocus and no application-level capture path.

## Sensors

Data path: physical sensor → SLPI (`sensor_process`) → QRTR/QMI service 400 →
libssc → iio-sensor-proxy → GNOME. Accel, gyro and ambient light all live on the
DSP; there is no kernel iio driver to write.

| Component | Role | Location |
|---|---|---|
| hexagonfs | DSP `socinfo`, `sensors/config`, registry data | `scripts/build-rootfs.sh (firmware fetch section)` → `/usr/share/qcom/sm8250/Xiaomi/elish` |
| hexagonrpcd | FastRPC daemon exposing `/dev/fastrpc-sdsp` | `scripts/build-rootfs.sh (hexagonrpcd compile section)`, injected through the device overlay |
| libssc | user-space SSC library (locally patched) | `vendor/packages/patches/libssc-error-propagation.patch` |
| iio-sensor-proxy | D-Bus SensorProxy (locally patched) | `vendor/packages/patches/iio-sensor-proxy-claim-race.patch` |
| elish-autorotate | reads libssc samples, decides orientation, calls `elish-rotate` | `vendor/rootfs/usr/local/bin/elish-autorotate`, user unit |

Key conventions:

- hexagonfs is pinned to commit `51e9ac8` (`lujianhua/xiaomi-elish-firmware`),
  28 MB / 289 files on the device, fetched by script — firmware is never committed.
- The registry must be overridden with this device's `/persist` data: it is indexed
  by msm-id/board-id, so copying another unit's data fails outright.
- iio-sensor-proxy ships only a static unit without a D-Bus activation file, so the
  builder must create the `multi-user.target.wants` link; otherwise GNOME sees no
  sensors at all (bug.md B-160).
- `hexagonrpcd-sdsp.service` in the overlay is configuration only. Without the
  daemon binary from the overlay, `ConditionFileIsExecutable` skips the unit and
  the accelerometer silently disappears (B-167).
- When debugging QRTR, create the socket and read the local node with
  `getsockname`; do not bind explicitly (it returns `EINVAL` on this device).

Checks:

```sh
systemctl status hexagonrpcd-sdsp iio-sensor-proxy
monitor-sensor
elish-accel-status      # DSP samples, body-frame conversion, inferred vs actual transform
```

Device result: `HasAccelerometer=true`, `HasAmbientLight=true`, ~3 Hz samples with
a magnitude of ≈ 9.9 m/s², four-way rotation matching the touch direction. The root
cause chain (claim race, udev mount matrix, portrait sign) is recorded in bug.md
B-162.

## Cameras

Hardware: rear OV13B10 (CSIPHY1 → CSID1 → VFE1 RDI0 → `/dev/video3`), front OV8856
(csiphy4 → `/dev/video0`). The depth sensor (Hi556 / S5K5E8YX depending on the
supplier) is disabled in the device tree **and** both endpoints are detached —
disabling the node alone leaves the unbound remote blocking CAMSS async completion.

| Step | Explanation |
|---|---|
| Driver match | `0003-ov13b10-dt-match.patch` adds the OF match; `ov13b10 20-0010` appears in the media graph |
| Depth removal | `0004-elish-depth-detach.patch`; both panels share the dtsi, and this does not make the depth camera work |
| Rotation fix | `0008-elish-camera-rotation-landscape.patch` (B-204): rear OV13B10 `rotation = <0>`, front OV8856 `rotation = <180>` — with upstream `rotation = <270>` Snapshot rendered sideways portrait previews via PipeWire's `image-orientation` tag |
| Flip controls hidden | `0009-ov8856-ov13b10-drop-flip-controls.patch` (B-204): drops `V4L2_CID_HFLIP`/`VFLIP` from both drivers so libcamera never programs sensor flips (OV8856 vflip breaks its ≥1920x1080 modes) |
| Frame capture | `elish-cam-raw` resolves csiphy/csid/rdi/video from the media graph, sets the format, links the pipeline and captures |
| libcamera | needs `cma=256M` on the cmdline and the `/dev/dma_heap/linux,cma` alias (created by tmpfiles) |

```sh
elish-cam-raw -s ov8856 -d 3280x2464     # front
elish-cam-raw -s ov13b10 -d 4208x3120    # rear
cam -l                                   # enumeration order varies; check before capturing
```

**Two sources of `EPIPE`:** the sensor pad is `SGRBG10_1X10`, so writing
`SGBRG10_1X10` fails; and the video node still defaults to UYVY, so it needs
`--set-fmt-video=pixelformat=pgAA` — changing the subdev pad alone is not enough.

**Dangerous operation:** tearing down a live pipeline with `media-ctl` triggers a
CAMSS use-after-free and an immediate reboot. The helper refuses to touch a busy
pipeline.

Device result: front 3280×2464 delivers 10,131,968 B, rear 4208×3120 delivers
16,423,680 B; repeated captures in either order succeed and do not reboot the
device by themselves.

## Limits

- Autofocus (CN3927 motor) and video-call pipelines are not implemented.
- The depth sensor is unusable; mainline SM8250 has no working VFE480 processed
  YUV/RGB output, so do not spend time on that path.
- `CONFIG_DMABUF_HEAPS_SYSTEM=y` prevents the kernel from booting (three attempts,
  backlight only, then fastboot); the CMA heap alias is used instead.
- The camera is not "daily usable": no auto-exposure or focus tuning, only RAW and
  libcamera capture.

## References

- Device tree and firmware: [pmOS elish](https://wiki.postmarketos.org/wiki/Xiaomi_Mi_Pad_5_Pro_(xiaomi-elish)), [elish-firmware](https://github.com/lujianhua/xiaomi-elish-firmware)
- Sensor stack: [m2172 vendor-data](https://github.com/meizu-m2172-mainline/vendor-data), [gts6l SENSORS.md](https://raw.githubusercontent.com/Bentlybro/gts6l-mainline-linux/master/docs/SENSORS.md)
- Camera: [proyy/xiaomi-nabu-camera](https://github.com/proyy/xiaomi-nabu-camera), [lmi CAMERA_BRINGUP](https://github.com/ccc007ccc/linux-sm8250-xiaomi-lmi/blob/master/lmi/CAMERA_BRINGUP.md)

Nabu is SM8150: its sensor register settings can be borrowed, its CAMSS/CSIPHY
drivers cannot.
