#!/system/bin/sh

MODDIR=${0%/*}
. "$MODDIR/common.sh"

log INFO "Boot-completed ZRAM re-check and swappiness setup started"
apply_boot_completed || log ERROR "Boot-completed setup finished with errors"
exit 0
