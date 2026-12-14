# WSA ZRAM Twin

KernelSU-Next module for WSA-Next. It configures `zram0` and `zram1` as parallel swap areas with a combined virtual disk size of 75% of Android's detected `MemTotal`.

## Defaults

| Setting | Value |
| --- | --- |
| ZRAM devices | `zram0` and `zram1` |
| Combined disksize | 75% of `/proc/meminfo` `MemTotal` |
| Per-device disksize | Half of the target, rounded down to the detected kernel page size |
| Compressor policy | Automatic: prefer `lzo-rle`, then `lzo`, then the kernel-selected algorithm |
| Swap layout | Parallel, both devices use the same priority |
| Swap priority | `100` for both devices |
| `vm.swappiness` | `80`, applied at `boot-completed` |
| `mem_limit` | `0` (unlimited) |

ZRAM `disksize` is virtual capacity. It does not reserve the full amount of physical RAM at activation; physical memory use grows as pages are stored.

## WSA-Next compatibility

The upstream WSA-Next Linux 6.18 x86_64 and ARM64 configurations enable ZRAM, LZO, and LZO-RLE. Both configurations disable the ZRAM LZ4 and ZSTD backends, ZRAM writeback, ZRAM idle tracking, and ZRAM multi-compression. They also use 4 KiB pages.

The module detects the active kernel page size at runtime and selects `lzo-rle` when exposed by sysfs, otherwise `lzo`. It does not ship or load a kernel driver. The auto policy is deliberately constrained to algorithms supported by the WSA-Next kernel build.

References:

- <https://github.com/wesmar/wsa-next/blob/main/android/tools/kernel/config-6.18-x86_64>
- <https://github.com/wesmar/wsa-next/blob/main/android/tools/kernel/config-6.18-arm64>
- <https://docs.kernel.org/admin-guide/blockdev/zram.html>

## Installation

1. Disable or uninstall other modules that configure ZRAM.
2. Install this ZIP in KernelSU-Next Manager.
3. Reboot WSA.
4. Open the module Action button to view status or run diagnostics.

The module ID remains `wsa_zram_twin`, so KernelSU-Next can update the existing installation in place. Persistent state in `/data/adb/wsa-zram-twin/` is retained across module updates.

## Actions

- `status`: shows active swap areas, device configuration, readable compression statistics, I/O counters, and restoration state.
- `apply`: re-detects RAM and page size, applies the two-device configuration if it differs, and applies swappiness immediately under one operation lock.
- `diagnose`: checks kernel page size, ZRAM sysfs, device nodes, hot-add support, compressor availability, swappiness access, and persistent state.

Run the commands from a root shell:

```sh
su -c '/data/adb/modules/wsa_zram_twin/action.sh status'
su -c '/data/adb/modules/wsa_zram_twin/action.sh apply'
su -c '/data/adb/modules/wsa_zram_twin/action.sh diagnose'
```

## Safety and reconfiguration

The module serializes boot-time configuration, boot-completed swappiness updates, manual apply, and uninstall cleanup with an atomic directory lock. A manual `apply` holds one lock across both ZRAM configuration and swappiness, so uninstall or another apply cannot enter between those steps. A stale lock is detected using its PID and can be cleared on the next operation.

Before changing either active ZRAM swap area, `apply` checks `/proc/swaps`. When a target device contains used swap pages, reconfiguration is refused. Reboot WSA or wait until the target swap usage reaches zero, then retry. If the current configuration already matches the requested settings, `apply` leaves it untouched even when it contains swap pages.

The module snapshots the original ZRAM device configuration before its first change. The snapshot includes device existence, disksize, selected compressor, `mem_limit`, swap activation, and swap priority. On uninstall, it restores pre-existing devices and removes `zram1` only when the module has a persistent ownership marker showing that it created the device.

Restoring a previously active swap area requires `swapoff` followed by `mkswap` and `swapon`. Linux migrates resident swap pages back into RAM during a successful `swapoff`, so the swap area is re-created empty. The module never attempts to preserve old swap-slot contents. If `swapoff` or restoration fails, the module leaves the remaining restoration state under `/data/adb/wsa-zram-twin/` for diagnosis instead of deleting the snapshot.

### Updating from v1.0.1

The v1.0.1 release did not persist a ZRAM snapshot, but it logged the first observed device sizes, compressors, activation state, and priorities. On an in-place upgrade, v1.0.3 reconstructs the original snapshot from the first v1.0.1 snapshot entries after the most recent successful `Uninstall cleanup finished` marker in `module.log.old` and `module.log`. Entries from an earlier installation generation are ignored. This prevents a fresh installation from reusing stale logs left behind by a previous uninstall. v1.0.1 did not log the original `mem_limit`, so that field cannot be reconstructed. If the relevant log entries are missing or rotated away, the module captures the current state as the restoration baseline and records a warning. The original pre-v1.0.1 ZRAM configuration cannot be recovered automatically in that case.

The existing `original_swappiness` file is retained and reused during an in-place upgrade.

## Diagnostics and logs

The log is stored at `/data/adb/wsa-zram-twin/module.log`.

The module uses Android's `/system/bin/mkswap` and `/system/bin/swapon` for the `-p` priority option. The KernelSU-Next BusyBox `swapon` does not provide the same priority option in this environment.

`mm_stat` values follow the Linux ZRAM ABI: uncompressed data size, compressed data size, physical memory allocated, memory limit, peak physical memory, same pages, compacted pages, and incompressible pages. `io_stat` reports failed reads, failed writes, invalid I/O, and freed swap slots. The block-layer `stat` line is also shown raw.

## Uninstallation

The uninstall script restores the original ZRAM settings captured before the module first changed them, removes only a module-created `zram1`, and restores the original `vm.swappiness` value when one was saved. Android may reconfigure its own ZRAM during a later boot.
