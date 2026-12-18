<!--
  Ported from upstream (Magma-71453/xiaomi-mipad5pro-archlinuxarm). The hardware
  knowledge applies to the Fedora port unchanged. Paths are remapped:
    configs/kernel/patches/ -> vendor/kernel/patches/
    configs/rootfs/        -> vendor/rootfs/
    scripts/build-*.sh     -> scripts/build-rootfs.sh (inlined)
    packages/local/*       -> vendor/packages/patches/ (patches)
  B-xxx references the upstream defect ledger (bug.md); "device pass" is the Arch
  on-device result — pending re-verification on the Fedora port's first flash.
-->

# Logging: log2ram

`/var/log` lives on a 256M tmpfs with a disk copy in `/var/hdd.log`, and journald
is capped at 64M. This reduces eMMC writes at the cost of losing RAM-resident log
lines on an unclean power cut.

| Item | Value | Source of truth |
|---|---|---|
| Version | vendored log2ram 1.7.2 (script and licence ship with the repository) | `vendor/rootfs/etc/systemd/system/log2ram.service` |
| RAM log | `SIZE=256M`, `PATH_DISK=/var/log` | `vendor/rootfs/etc/log2ram.conf` |
| Sync | `USE_RSYNC=true`, `JOURNALD_AWARE=true` | same |
| zram | `ZL2R=false`; swap is managed by zram-generator | same |
| journal | `Storage=persistent`, `SystemMaxUse`/`RuntimeMaxUse` = 64M, 16M per file | `vendor/rootfs/etc/systemd/journald.conf.d/10-log2ram.conf` |
| tmpfiles | creates `/var/hdd.log`, 0755 root:root | `vendor/rootfs/usr/lib/tmpfiles.d/log2ram.conf` |
| unit | oneshot + `RemainAfterExit`; `reload` flushes, `stop` syncs | `vendor/rootfs/etc/systemd/system/log2ram.service` |

## First boot

At boot the disk copy is copied back into the tmpfs. If the disk copy exceeds
256M, mounting is refused and logging falls back to disk. In that case inspect the
historical log size and decide on archiving or `journalctl --vacuum-size` — do not
delete audit logs blindly. 256M is a ceiling, not something filled at boot.

The unit flushes on `reload`/`stop` but cannot guarantee that data reached the disk
before a power cut, and there is no periodic timer.

## Verification

```sh
systemctl status log2ram --no-pager
findmnt /var/log                     # expect 256M tmpfs
du -sh /var/hdd.log
journalctl --disk-usage
sudo systemctl reload log2ram        # writes RAM logs to disk; run deliberately
```

| Check | Expectation | State |
|---|---|---|
| First boot | unit succeeds, `/var/log` is a 256M tmpfs | device pass |
| Backfill | disk copy smaller than the limit, no "RAM disk too small" | device pass |
| journal | steady state bounded by the 64M configuration | config in tree |

Troubleshooting trade-off: logs on tmpfs are lost across reboots. To investigate a
crash, temporarily persist logs to disk **with authorisation**; do not change the
default for everyone.
