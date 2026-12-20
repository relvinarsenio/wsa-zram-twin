# Changelog

## 1.0.4

- `config.conf` is now parsed instead of sourced as shell code (CRLF, quotes, and comments are tolerated; unknown keys are logged and ignored).
- Operation lock: rebuilt as an atomic PID symlink, so a lock without an owner can no longer exist and a just-created lock cannot be mistaken for a stale one. Stale-lock reclamation is serialized by an exclusive reclaimer lock that re-validates the owner, so two processes can no longer both reclaim the same lock or remove a lock another process just created. A live reclaimer is never displaced. A leftover directory lock from v1.0.3 is cleaned up.
- `boot-completed` now re-checks the ZRAM configuration and re-applies it when swap is still empty. Swappiness is applied even if the configuration step is refused.
- Added `customize.sh`: checks the runtime prerequisites (`zram0`, and `hot_add` when `zram1` must be created) and warns about other modules that configure ZRAM.
- Removed the log-based v1.0.1 snapshot migration. Without a snapshot, the current state is captured as the baseline.
- Fixed `su -c .../action.sh apply` failing with "Calculated per-device ZRAM size is zero": Android's `/system/bin/sh` does 32-bit arithmetic and the size calculation overflowed. Manual runs now re-execute under KernelSU's BusyBox, and a 32-bit shell is refused with a clear error.
- Added `updateJson` support and an automated release workflow that checks the tag, `module.prop`, and `update.json` (including `zipUrl`) agree.

## 1.0.3

- Previous release.
