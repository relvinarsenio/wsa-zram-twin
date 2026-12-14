#!/system/bin/sh

MODDIR=${0%/*}
. "$MODDIR/common.sh"

log INFO "Boot-time ZRAM setup started"
apply_configuration || log ERROR "Boot-time ZRAM setup failed"
exit 0
