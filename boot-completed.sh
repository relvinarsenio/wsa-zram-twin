#!/system/bin/sh

MODDIR=${0%/*}
. "$MODDIR/common.sh"

log INFO "Boot-completed swappiness setup started"
apply_swappiness || log ERROR "Boot-completed swappiness setup failed"
exit 0
