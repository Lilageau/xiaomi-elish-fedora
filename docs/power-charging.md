<!--
  Ported from upstream (Magma-71453/xiaomi-mipad5pro-archlinuxarm). The hardware
  knowledge applies to the Fedora port unchanged. Paths are remapped:
    configs/kernel/patches/ -> vendor/kernel/patches/
    configs/rootfs/        -> vendor/rootfs/
    scripts/build-*.sh     -> scripts/build-rootfs.sh (inlined)
    packages/local/*       -> vendor/packages/patches/ (patches)
  B-xxx references the upstream defect ledger (bug.md); "device pass" is the Arch
  on-device result. Fedora port re-verified on real hardware 2026-12-16: charging
  and suspend/resume both pass.
-->

# Power and charging

Two fuel gauges, the bq2597x charge pump and the suspend policy. Suspend/resume is
device-confirmed; charge rate and temperature rise are not quantified.

| Symptom | Root cause | Handling | Source of truth |
|---|---|---|---|
| Power reported at half | only `bq27z561-0` was read, `-1` missed (B-121) | enumerate every `type=Battery`, sum current and voltage | `vendor/rootfs/usr/local/bin/elish-fastcharge` |
| PM8150B current too low | linear branch only, no charge pump | never treat that value as total input power | same |
| 9 V does not engage the pump | a 2:1 pump needs VBUS ≈ 2× VBAT | controlled by `elish-fastcharge.service` | `vendor/rootfs/etc/systemd/system/elish-fastcharge.service` |
| Trim blocks reboots | historical `fstrim` `D` state | mask `fstrim.timer` in the rootfs | `scripts/build-rootfs.sh` |
| Power key shuts down unexpectedly (B-097) | grabbing one evdev node cannot cover every power-key source | keep the logind `HandlePowerKey` policy | `vendor/rootfs/etc/systemd/logind.conf.d/10-power-key.conf` |

| Parameter | Value |
|---|---|
| Register entry | `/sys/bus/i2c/devices/15-0065/registers` |
| VBUS | ≥ 8,000,000 µV (9 V PDO) |
| VBAT | 3,400,000–4,350,000 µV |
| Temperature ceiling | 420 (42.0 °C) |
| Poll interval / exit | 10 s; pump off on exit |
| Over-current protection | 5 A |

The script's decision comes from a single pack and is not a full thermal-safety
guarantee for both packs. Do not write registers from a document; `current_max` is
the linear-branch input current limit, not a "pump unlock" interface. B-097 is a
power-key protection incident, not a suspend bug.

## Verification

```sh
ls /sys/class/power_supply/
grep -H . /sys/class/power_supply/*/type
cat /sys/class/power_supply/bq27z561-0/uevent
cat /sys/class/power_supply/bq27z561-1/uevent
systemctl status elish-fastcharge upower --no-pager
systemctl is-enabled fstrim.timer     # expect masked
```

Voltages and currents are usually µV/µA; convert to V×A and sum both packs with
the correct sign.

| Acceptance | Criterion | State |
|---|---|---|
| Dual-pack display | GNOME/UPower shows both packs | summation in tree, display not separately checked |
| Suspend/resume | power key wakes, session usable | device pass |
| Charging | PD contract, both packs, temperature observed together; pump stops when unplugged | not quantified |
| Timer | `fstrim.timer` masked | device pass |

Prepare an on-site recovery path before suspending, and never inject `KEY_POWER`
remotely.
