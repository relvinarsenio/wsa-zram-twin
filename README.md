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

1. Disable or uninstall other modules that configure ZRAM. The installer warns when it spots one, but that check is a heuristic (it scans only the top-level `.sh` files of installed modules), so it is not a guarantee.
2. Download `wsa-zram-twin-<version>.zip` from the [Releases](https://github.com/relvinarsenio/wsa-zram-twin/releases) page. Do not use GitHub's "Download ZIP" of the repository: it nests everything in a folder and is not a valid module archive.
3. Install the ZIP in KernelSU-Next Manager.
4. Reboot WSA.
5. Open the module Action button to view status or run diagnostics.

The installer requires `/sys/block/zram0`. If `zram1` does not exist yet it also requires `/sys/class/zram-control/hot_add`, and it warns when `hot_remove` is missing because uninstall then cannot remove a module-created `zram1`.

The module ID remains `wsa_zram_twin`, so KernelSU-Next can update the existing installation in place, and the Manager can offer new releases through `update.json`. Persistent state in `/data/adb/wsa-zram-twin/` is retained across module updates.

## Configuration

`config.conf` accepts `RAM_PERCENT`, `SWAPPINESS`, `SWAP_PRIORITY`, and `COMPRESSOR_POLICY` as plain `KEY=VALUE` lines. The file is parsed, not executed as shell code: unknown keys are ignored with a log warning, and `#` comments, quotes, and CRLF line endings are tolerated. Values are validated before anything is changed.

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

These commands re-run themselves under KernelSU's BusyBox when the shell is Android's `/system/bin/sh`, because that shell does 32-bit arithmetic and cannot compute the ZRAM size. If BusyBox is missing, they refuse with an explicit error instead of applying a wrong size.

## Safety and reconfiguration

The module serializes boot-time configuration, the boot-completed re-check and swappiness update, manual apply, and uninstall cleanup with an atomic directory lock. A manual `apply` holds one lock across both ZRAM configuration and swappiness, so uninstall or another apply cannot enter between those steps. The operation lock is a symlink whose target is the owner's PID, so creating the lock and recording its owner is a single atomic step and a lock without an owner never exists. A lock whose owner process is gone is stale and is cleared on the next operation. Clearing is itself serialized by a second atomic lock, and the owner is re-checked after taking it, so two processes cannot both reclaim the same lock. A reclaimer whose process is still alive is never displaced, even if it is suspended: the module would rather wait (and report "Could not acquire operation lock") than risk two owners. If a process is stuck, kill it; `diagnose` shows whether the lock is held.

At `boot-completed` the module re-checks the ZRAM configuration in case Android changed swap after `post-fs-data`. It re-applies the configuration when swap is still empty and always applies swappiness, even if the configuration step is refused.

Before changing either active ZRAM swap area, `apply` checks `/proc/swaps`. When a target device contains used swap pages, reconfiguration is refused. Reboot WSA or wait until the target swap usage reaches zero, then retry. If the current configuration already matches the requested settings, `apply` leaves it untouched even when it contains swap pages.

The module snapshots the original ZRAM device configuration before its first change. The snapshot includes device existence, disksize, selected compressor, `mem_limit`, swap activation, and swap priority. On uninstall, it restores pre-existing devices and removes `zram1` only when the module has a persistent ownership marker showing that it created the device.

Restoring a previously active swap area requires `swapoff` followed by `mkswap` and `swapon`. Linux migrates resident swap pages back into RAM during a successful `swapoff`, so the swap area is re-created empty. The module never attempts to preserve old swap-slot contents. If `swapoff` or restoration fails, the module leaves the remaining restoration state under `/data/adb/wsa-zram-twin/` for diagnosis instead of deleting the snapshot.

### Upgrading from v1.0.1

v1.0.1 did not persist a ZRAM snapshot, and the log-based reconstruction that v1.0.2 and v1.0.3 shipped has been removed. If no snapshot exists, the module captures the current ZRAM state as the restoration baseline and logs it. On a device that already ran v1.0.1, that baseline is the module-configured state, so uninstalling will not return zram0 to its pre-module values, and an existing `zram1` is preserved instead of removed. An existing `original_swappiness` file is retained and reused.

## Diagnostics and logs

The log is stored at `/data/adb/wsa-zram-twin/module.log`.

The module uses Android's `/system/bin/mkswap` and `/system/bin/swapon` for the `-p` priority option. The KernelSU-Next BusyBox `swapon` does not provide the same priority option in this environment.

`mm_stat` values follow the Linux ZRAM ABI: uncompressed data size, compressed data size, physical memory allocated, memory limit, peak physical memory, same pages, compacted pages, and incompressible pages. `io_stat` reports failed reads, failed writes, invalid I/O, and freed swap slots. The block-layer `stat` line is also shown raw.

## Uninstallation

The uninstall script restores the original ZRAM settings captured before the module first changed them, removes only a module-created `zram1`, and restores the original `vm.swappiness` value when one was saved. Android may reconfigure its own ZRAM during a later boot.
