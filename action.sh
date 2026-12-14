#!/system/bin/sh

MODDIR=${0%/*}
. "$MODDIR/common.sh"

case "$1" in
    apply)
        log INFO "Manual ZRAM reconfiguration requested"
        if apply_all; then
            echo "ZRAM configuration and swappiness applied."
        else
            echo "Apply failed or was refused. Check the module log and diagnose output."
            exit 1
        fi
        show_status
        ;;
    status|'')
        show_status
        ;;
    diagnose)
        diagnose
        ;;
    *)
        echo "Usage: $0 [status|apply|diagnose]"
        exit 2
        ;;
esac
