#!/system/bin/sh
# Runs inside KernelSU-Next Manager while the ZIP is installed.

ABORT_ON_CONFLICT=0   # set to 1 to abort instead of warn on a conflicting module

ui_print "- WSA ZRAM Twin"

# Mirror the runtime prerequisites in common.sh: it reconfigures an existing
# zram0 and needs hot_add to create zram1 when the kernel has not.
if [ ! -d /sys/block/zram0 ]; then
    abort "! /sys/block/zram0 is missing: this kernel has no active zram0 device"
fi
if [ ! -d /sys/block/zram1 ]; then
    if [ ! -r /sys/class/zram-control/hot_add ]; then
        abort "! zram1 does not exist and ZRAM hot_add is unavailable: the second device cannot be created"
    fi
    if [ ! -w /sys/class/zram-control/hot_remove ]; then
        ui_print "! hot_remove is unavailable: uninstall will not be able to remove the module-created zram1"
    fi
fi

# WSA-Next ships x86_64 and arm64 kernels.
case "$ARCH" in
    x64|arm64|'') ;;
    *) ui_print "! Unexpected ARCH='$ARCH' (WSA-Next is x86_64/arm64); continuing" ;;
esac

# Look for other enabled modules that configure ZRAM. This is a heuristic: it
# only scans top-level *.sh files of modules under /data/adb/modules, so it
# cannot see pending updates, subdirectories, or non-shell configuration.
CONFLICTS=""
for module_dir in /data/adb/modules/*/; do
    [ -d "$module_dir" ] || continue
    module_id=${module_dir%/}
    module_id=${module_id##*/}
    [ "$module_id" = wsa_zram_twin ] && continue
    if [ -f "${module_dir}disable" ] || [ -f "${module_dir}remove" ]; then
        continue
    fi

    conflict=0
    case "$module_id" in
        *zram*|*swap*) conflict=1 ;;
    esac
    if [ "$conflict" = 0 ] && grep -qsE 'zram[0-9]*/(disksize|comp_algorithm|reset)|zram-control' "${module_dir}"*.sh 2>/dev/null; then
        conflict=1
    fi
    [ "$conflict" = 1 ] && CONFLICTS="$CONFLICTS $module_id"
done

if [ -n "$CONFLICTS" ]; then
    ui_print "! These modules appear to configure ZRAM. Disable them first:"
    for conflicting_module in $CONFLICTS; do
        ui_print "    - $conflicting_module"
    done
    [ "$ABORT_ON_CONFLICT" = 1 ] && abort "! Aborting because of conflicting modules"
fi

set_perm_recursive "$MODPATH" 0 0 0755 0644
for script in action.sh boot-completed.sh post-fs-data.sh uninstall.sh common.sh; do
    [ -f "$MODPATH/$script" ] && set_perm "$MODPATH/$script" 0 0 0755
done
