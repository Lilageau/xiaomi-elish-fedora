<!--
  Ported from upstream (Magma-71453/xiaomi-mipad5pro-archlinuxarm). The hardware
  knowledge applies to the Fedora port unchanged. Paths are remapped:
    configs/kernel/patches/ -> vendor/kernel/patches/
    configs/rootfs/        -> vendor/rootfs/
    scripts/build-*.sh     -> scripts/build-rootfs.sh (inlined)
    packages/local/*       -> vendor/packages/patches/ (patches)
  B-xxx references the upstream defect ledger (bug.md); "device pass" is the Arch
  on-device result. Fedora port re-verified on real hardware 2026-12-16: speakers
  and microphone both pass.
-->

# Audio

Speakers and microphone both work on the device (listening confirmed by the
maintainer; acoustic metrics are not quantified). The hardware contract is the
kernel patch set plus UCM2 — never override it with generic desktop settings.

| Issue | Root cause | Fix | Source of truth |
|---|---|---|---|
| Left channel only (B-034 / B-159 / B-168) | RX selector is not a slot index; the fix once sat in the unexecuted PRIMARY branch | loop inside `TERTIARY_TDM_RX_0`, left group slot 0, right group slot 2 | `vendor/kernel/patches/0001-sm8250-per-codec-tdm-slots.patch` |
| Volume too low (B-036) | amplifier gain initialised too low and reset when a stream started | `Analog=20` (+20.5 dB ceiling) carries loudness, DSP preload + DRE | `vendor/rootfs/usr/share/alsa/ucm2/Xiaomi/elish/HiFi.conf` |
| Hiss at high volume (B-174) | digital stage at the +12 dB ceiling, clipping in front of the DAC above ~63% slider | eight amps `Digital=865` (+6 dB), `Analog=20` unchanged | same |
| Silent speakers (B-176) | CS35L41 PLL reference frequency never programmed, so `PUP_DONE` never arrived | component sysclk with `TDM_BCLK_RATE` in the TDM loop | `0001` patch, `TERTIARY_TDM_RX_0` |
| Recording all zeros (B-131) | ADC1/ADC4 never powered, shared front-end conflict | ADC switches + independent MultiMedia2, PCM device 1 | `HiFi.conf`; `0002-sm8250-xiaomi-elish-wcd938x-capture.patch` |
| Microphone noise floor (B-132) | default sample format does not suit this capture device | force S16LE for the mic source only | `etc/wireplumber/wireplumber.conf.d/61-elish-mic-format.conf` |
| Regression after rebuild (B-059) | repository/device drift | UCM, modprobe and kernel fixes are all assembled from the repository | `etc/modprobe.d/50-snd-soc-sm8250.conf` |

All eight CS35L41 amps (TLH/TLL/TRH/TRL/BLH/BLL/BRH/BRL) are set identically to
`865/20` with `PCM Source = DSP`. Do not bypass the protection path and do not
raise gain "to be safe".

## The seven kernel patches

`0001`–`0007` apply in filename order with `-p1`. Audio-relevant ones:

| Patch | Purpose |
|---|---|
| `0001-sm8250-per-codec-tdm-slots.patch` | TDM per-codec slots, `right_slot=2` default, channel map **and** CS35L41 component sysclk in one `for_each_rtd_codec_dais` loop inside `TERTIARY_TDM_RX_0` |
| `0002-sm8250-xiaomi-elish-wcd938x-capture.patch` | WCD938x analogue capture on an independent MultiMedia2 front-end |
| `0006-drm-msm-dpu-tone-map-pq-for-bt2020.patch` | display tone mapping, unrelated to audio but built in the same pass |

`0001` is one loop on purpose: two loops in the same branch is what allowed the
channel map and the sysclk call to drift into `PRIMARY_TDM_RX_0` (B-159, B-168).
`scripts/build-kernel.sh` asserts after patching that the call lives in
`TERTIARY_TDM_RX_0` and that exactly one loop exists there.

## Numbering: control value versus register

`AMP_VOL_PCM` has two numbering schemes, and mixing them wastes hours:

| ALSA control value | Meaning | Register `0x6000` readback |
|---|---|---|
| 817 | neutral, 0.00 dB | `0x8004` |
| 865 | +6.00 dB (current default) | `0x8184` |
| 913 | +12.00 dB, the ceiling used historically | `0x8304` |

The register field is the control value minus 817, shifted left 3 bits. `865` is
a control value, not `0x361`.

Desktop volume is **software** volume: UCM uses bare `PlaybackVolume` /
`PlaybackMixerElem` names without the amp prefix, so `amixer` cannot find them
and the slider never touches the digital stage. PipeWire's curve is cubic
(`gain ≈ 60·log10(slider)`), which is why the old 913 setting began clipping at
roughly 63% of the slider and 865 clips only at full scale above ~79%.

Expected side effect when retesting: material with peaks below −12 dBFS is 6 dB
quieter than with 913 and no longer clips. That is the intended trade-off, not a
regression. Returning to 817 gives zero clipping at 100% but is audibly too quiet
for this device.

## UCM mapping

`conf.d/sm8250/sm8250.conf` is the mandatory mapping for the hardware card and
falls back to `/Xiaomi/elish/HiFi.conf` by card name/driver. Do not add
`conf.virt.d/Pro.conf`: the virtual branch only produces a dummy sink.

## Verification

Run inside the `elish` GNOME session; read `-l` first for the card number. Record
to device `/tmp` only.

```sh
aplay -l
arecord -l
wpctl status
systemctl --user status wireplumber pipewire
speaker-test -c 2 -t wav
arecord -f S16_LE -r 48000 -c 2 -d 5 /tmp/elish-mic.wav && aplay /tmp/elish-mic.wav
```

| Check | Criterion | State |
|---|---|---|
| Channels | after 2 s of stereo, i2c1 amps read `00000102`, i2c3 amps `00000100` | device pass 2026-12-05 |
| Audible output | speakers and microphone usable | maintainer confirmed |
| PLL/amp state | 8 × `0x2c04 = 0x00000670`, 8 × `0x6000 = 0x00008184`, playback `0x2014 = 1` | device pass 2026-12-12 (playback frame not sampled) |
| Gain | start at low volume; no clipping, popping or unusual heat | not quantified |
| Full duplex | playback and recording together, no `q6asm error 0x9` | not separately verified |

Before touching the driver, confirm which `reg` case the DTS actually uses: a
merged patch is not an executed branch, which is the B-159/B-168 lesson. With
`snd_soc_sm8250=m` a fix only changes the module, so an unchanged `Image.gz` hash
does not prove the change is missing.
