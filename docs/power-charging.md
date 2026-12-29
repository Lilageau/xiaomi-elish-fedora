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

  2026-12-29 revision: the charge-pump stack is now the in-kernel SC8551 driver
  (southchip,sc8551 dual-pump, sc8551-cp-manager). The old bq2597x-era supervisor
  elish-fastcharge is retired and removed from the tree; see the history note
  below. System health check: 《小米平板5Pro_elish_系统体检报告_20261229》.
-->

# Power and charging

Two fuel gauges (`bq27z561-0` / `bq27z561-1`), the SouthChip SC8551 charge pump
(dual node, in-kernel `sc8551-cp-manager`), PM8150B linear charging and the
suspend policy. Suspend/resume is device-confirmed; charge rate and temperature
rise are not quantified.

| Symptom | Root cause | Handling | Source of truth |
|---|---|---|---|
| Power reported at half | only `bq27z561-0` was read, `-1` missed (B-121) | enumerate every `type=Battery`, sum current and voltage | kernel power_supply tree |
| PM8150B current too low | linear branch only, no charge pump | never treat that value as total input power | same |
| 9 V does not engage the pump | a 2:1 pump needs VBUS ≈ 2× VBAT | negotiated/managed by in-kernel `sc8551-cp-manager` | `journalctl -k -b \| grep sc8551-cp-manager` |
| Charge UI / limits | user-facing charge control | `elish-charge-control.service` owns `/org/elish/ChargeControl` | `vendor/rootfs/usr/local/bin/elish-charge-control` |
| Power key shuts down unexpectedly (B-097) | grabbing one evdev node cannot cover every power-key source | keep the logind `HandlePowerKey` policy | `vendor/rootfs/etc/systemd/logind.conf.d/10-power-key.conf` |

## Current architecture (v20261227+)

| Piece | Role |
|---|---|
| SC8551A dual pump (`sc8551-master` / `sc8551-slave`) | in-kernel driver bound to `15-0065`/`15-0066`; standard `power_supply` interface |
| `sc8551-cp-manager` (kernel) | pump state machine; waits for 9 V PD (`restarting at 8000mV` is the normal idle marker, not a fault) |
| `elish-charge-control.service` | D-Bus charge control UI/backend (`/org/elish/ChargeControl`) |
| `elish-powerprofiles.service` | SM8250 CPU power profiles on the power-profiles-daemon API (`net.hadess.PowerProfiles`) |
| PM8150B + `bq27z561-*` | linear fallback / dual-pack gauge (sum both packs) |

VBUS stays at 5 V until the charger/cable settles a 9 V PD contract; battery
current in the tens of mA while idle is the negotiation state, not a fault.

`tuned-ppd` (PPD→tuned translator shipped by Fedora) is masked: it fights
`elish-powerprofiles` for the same D-Bus name and stalls boot ~45 s. Do not
write charge-pump registers from a document; `current_max` on the PM8150B
branch is the linear-branch input current limit, not a "pump unlock" interface.
B-097 is a power-key protection incident, not a suspend bug.

## History note (retired: elish-fastcharge / bq2597x)

Upstream's `elish-fastcharge` supervisor drove the bq2597x pump through the
debug file `/sys/bus/i2c/devices/15-0065/registers` (`0c c7` / `0c 47`). The
SC8551 driver does not expose that file, so the script exits immediately and
`Restart=always` spun it every 5 s. It is removed from `vendor/rootfs` as of
2026-12-29; `vendor/removed-files.list` + the update package's `REMOVED` list
purge it from upgraded devices. Do not reintroduce it.

## Verification

```sh
ls /sys/class/power_supply/
grep -H . /sys/class/power_supply/*/type
cat /sys/class/power_supply/bq27z561-0/uevent
cat /sys/class/power_supply/bq27z561-1/uevent
cat /sys/class/power_supply/sc8551-master/{model_name,manufacturer,online,status,voltage_now}
journalctl -k -b | grep -i sc8551-cp-manager
systemctl status elish-charge-control upower --no-pager
systemctl status elish-fastcharge.service   # expect: Unit ... not found
systemctl list-unit-files | grep tuned-ppd  # expect: masked
```

Voltages and currents are usually µV/µA; convert to V×A and sum both packs with
the correct sign.

| Acceptance | Criterion | State |
|---|---|---|
| Dual-pack display | GNOME/UPower shows both packs | summation in tree, display not separately checked |
| Suspend/resume | power key wakes, session usable | device pass |
| Charging | PD contract, both packs, temperature observed together; pump stops when unplugged | SC8551 bound + manager active (2026-12-29); rate not quantified |
| Retired supervisor | `elish-fastcharge` absent, no restart loop | tree + REMOVED cleanup (2026-12-29) |

Prepare an on-site recovery path before suspending, and never inject `KEY_POWER`
remotely.
