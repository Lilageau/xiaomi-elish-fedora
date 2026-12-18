<!--
  Ported from upstream (Magma-71453/xiaomi-mipad5pro-archlinuxarm). The hardware
  knowledge applies to the Fedora port unchanged. Paths are remapped:
    configs/kernel/patches/ -> vendor/kernel/patches/
    configs/rootfs/        -> vendor/rootfs/
    scripts/build-*.sh     -> scripts/build-rootfs.sh (inlined)
    packages/local/*       -> vendor/packages/patches/ (patches)
  B-xxx references the upstream defect ledger (bug.md); "device pass" is the Arch
  on-device result. Fedora port re-verified on real hardware 2026-12-16: HDR passes.
-->

# Display and HDR

The panel receives 8 bit per channel (8+2 FRC, perceived as 10 bit), the DPU has a
1024-entry `GAMMA_LUT` and a CTM, and GNOME already uses an XR30 10-bit
framebuffer. What was missing was software: the DSI connector exposed neither a
colorspace property nor HDR metadata, so Mutter could never offer BT.2100. The
kernel patches add both, and the system-level colour mode is switchable on the
device.

| Capability | State |
|---|---|
| HDR10 playback | mpv `gpu-next` + libplacebo tone-map to SDR at the renderer; acceptable quality |
| System-level BT.2100 | implemented: `[default, sdr-native, bt2100]` both ways, KMS `Colorspace=9` |
| PQ → panel curve | implemented, uncalibrated; `msm.hdr_curve` can bypass it at runtime |
| Dolby Vision output | impossible: mainline has no DV display path; the ceiling is post-decode tone mapping |
| Panel calibration | not done: no peak-luminance/EOTF/primary measurements, 400 nit is a conservative assumption |

## Usage

```sh
elish-hdr status   # current and available colour modes
elish-hdr on       # switch to BT.2100 (HDR sources, HDR games)
elish-hdr off      # back to SDR default (normal desktop)
```

GNOME settings has no colour-mode UI; the script wraps `gdctl set -L -M DSI-1
--primary --color-mode …`. Source of truth:
`vendor/rootfs/usr/local/bin/elish-hdr`.

Dolby Vision: play directly with mpv; decoding and RPU reshaping are done by
libplacebo.

```sh
mpv 'Dolby Vision source.mkv'
mpv --vf=format=dolbyvision=no 'a.mkv'    # comparison: RPU reshaping off
```

Profile 5 has no reliable HDR10 fallback and needs the RPU; profile 7 usually has
an HDR10 base layer. With `elish-hdr on`, DV content is output in HDR10 form.

## Known trade-offs

**Mutter 51.2's bt2100 mode has no real HDR effect, only side effects.** Screenshots
are pixel-identical to the source (Mutter does not encode SDR content as PQ) while
the backlight is forced to maximum 2047/2047 — the washed-out look is the
backlight, not a colour transform.

The default therefore stays `default`. The kernel curve is built for a 100 nit
reference white (100 nit PQ output lands at about 94% white, above that an
exponential shoulder compresses to 1.0); normalising to a 400 nit peak would leave
SDR white at 54% grey and the whole screen dark.

- In bt2100 mode an SDR desktop is dim (SDR white is a quarter of peak). That is
  normal HDR behaviour but wrong for daily use.
- 400 nit is a conservative estimate; real peak, EOTF and primaries need a
  colorimeter before replacing the LUT or matrix.
- Lowering the refresh rate is not required: 10-bit at 90 Hz costs about 6.25%
  less bandwidth than 8-bit at 120 Hz. DSC is configurable upstream, but elish
  does not set `dsi->dsc`, and panel decompression would have to be proven first.

## Implementation

| Step | Location |
|---|---|
| Connector publishes HDR capabilities | `vendor/kernel/patches/0005-drm-msm-dsi-publish-hdr-capabilities.patch` |
| PQ → panel mapping | `vendor/kernel/patches/0006-drm-msm-dpu-tone-map-pq-for-bt2020.patch` (B-197/B-200/B-201 fixed) |
| User entry point | `vendor/rootfs/usr/local/bin/elish-hdr` |

Patch essentials: synthesise a 256-byte EDID (native timing 1600×2560@120 plus a
CTA extension advertising ST2084/type 1 and BT2020RGB), attach
`HDR_OUTPUT_METADATA` and `Colorspace` (`Default`/`BT2020_RGB`), and let the DPU
program DSPP GC (1024-entry PQ→sRGB) and PCC (BT.2020→BT.709) automatically when
the connector is in BT2020 and the user has no custom LUT. The runtime knob is
the `msm.hdr_curve` module parameter (0 off, 1 SDR white at 100 nit, 2 at 203
nit, 3 inverted diagnostic).

0006 fix record (synced from upstream, 2026-12-16): the earlier revision never
programmed PCC/GC on the device (B-200: `crtc_state->state` is NULL after
`swap_state()`, so the guard bailed out every commit), dropped connectors on
plane-only commits, and had no per-CRTC LUT caching (B-197) nor DSPP reservation
at modeset (B-201). The current revision passes the atomic commit state into
`_dpu_crtc_setup_cp_blocks()` explicitly, caches `hdr_programmed`/`hdr_programmed_curve`
plus one `devm_kzalloc` GC LUT per CRTC, reserves LM-paired DSPP blocks
unconditionally, and scans current connector states via `drm_connector_list_iter`.
Device-verified on Arch (CSOT, 7.3.8): `elish-hdr on` programs PCC/GC once per
mixer, subsequent window commits trigger zero extra calls, `elish-hdr off` clears
both.

Two traps that cost time: the EDID Colorimetry block is rejected as empty by
libdisplay-info when it carries a one-byte payload (it must be two), and creating
the Colorspace property is not enough — it must be attached with
`drm_connector_attach_colorspace_property()`, otherwise Mutter cannot see it.
Mutter matches properties by name, so order does not matter.

## Verification

```sh
modetest -M msm -c | grep -E 'Colorspace|HDR_OUTPUT_METADATA'
gdctl show --verbose | grep -i color          # expect bt2100 present
elish-hdr on && modetest -M msm -c            # Colorspace value: 9
mpv -v /tmp/hdr10.mp4 2>&1 | grep 'wayland\] transfer'   # expect gamma2.2 / bt.709
```

Device result: `di-edid-decode` reports EDID conformity PASS with all three
capabilities, colour-mode switching keeps output alive, no DPU/atomic errors and
no failed units.

## Do not

Fake EDID/HDR metadata, force 10-bit, invent refresh-rate options, or treat
`DXVK_HDR=1` as a display solution. Capabilities must be verified in order: active
framebuffer, link configuration, instrument reading.
