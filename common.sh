#!/system/bin/sh

MODDIR=${0%/*}
[ -d "$MODDIR" ] || MODDIR=/data/adb/modules/wsa_zram_twin

BB=/data/adb/ksu/bin/busybox

# Android's /system/bin/sh (mksh) does 32-bit integer arithmetic, which overflows
# in the ZRAM size calculation (MemTotal * 1024 * RAM_PERCENT is about 1.5e11).
# KernelSU runs module hooks and the Manager Action button under BusyBox ash
# (64-bit); do the same for manual runs such as `su -c .../action.sh apply`.
ARITH_64BIT=1
[ "$((2147483647 + 1))" -gt 0 ] 2>/dev/null || ARITH_64BIT=0
if [ "$ARITH_64BIT" = 0 ] && [ -z "$WSA_ZRAM_TWIN_REEXEC" ] && [ -x "$BB" ]; then
    WSA_ZRAM_TWIN_REEXEC=1 ASH_STANDALONE=1 exec "$BB" sh "$0" "$@"
fi
STATE_DIR=/data/adb/wsa-zram-twin
LOG_FILE=$STATE_DIR/module.log
SNAPSHOT_FILE=$STATE_DIR/snapshot.conf
OWNED_ZRAM1=$STATE_DIR/zram1.created
ORIGINAL_SWAPPINESS=$STATE_DIR/original_swappiness
# Locks are symlinks whose target is the owner PID. Creating one is a single
# atomic call that also records the owner, so a lock without an owner never exists.
LOCK_LINK=$STATE_DIR/op.lock
REAP_LINK=$STATE_DIR/op.lock.reap
LEGACY_LOCK_DIR=$STATE_DIR/lock
CONFIG_FILE=$MODDIR/config.conf

umask 077
mkdir -p "$STATE_DIR" 2>/dev/null
chmod 700 "$STATE_DIR" 2>/dev/null

RAM_PERCENT=${RAM_PERCENT:-75}
SWAPPINESS=${SWAPPINESS:-80}
SWAP_PRIORITY=${SWAP_PRIORITY:-100}
COMPRESSOR_POLICY=${COMPRESSOR_POLICY:-auto}
TARGET_DEVICES="0 1"
PAGE_SIZE=
DEVICE_BYTES=
TOTAL_CONFIGURED_BYTES=
LOCK_HELD=0

log() {
    log_level=$1
    shift
    log_timestamp=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)
    [ -n "$log_timestamp" ] || log_timestamp=unknown-time
    printf '%s [%s] %s\n' "$log_timestamp" "$log_level" "$*" >> "$LOG_FILE" 2>/dev/null

    if [ -f "$LOG_FILE" ]; then
        log_size=$(wc -c < "$LOG_FILE" 2>/dev/null)
        if is_uint "$log_size" && [ "$log_size" -gt 262144 ]; then
            mv -f "$LOG_FILE" "$LOG_FILE.old" 2>/dev/null
        fi
    fi
}

run_applet_logged() {
    applet_name=$1
    shift

    if [ -x "$BB" ]; then
        applet_output=$("$BB" "$applet_name" "$@" 2>&1)
    else
        applet_output=$("$applet_name" "$@" 2>&1)
    fi
    applet_status=$?

    if [ "$applet_status" -ne 0 ]; then
        log ERROR "$applet_name failed (exit=$applet_status): ${applet_output:-no diagnostic output}"
        return "$applet_status"
    fi

    [ -n "$applet_output" ] && log INFO "$applet_name: $applet_output"
    return 0
}

run_system_applet_logged() {
    applet_name=$1
    shift
    applet_binary=/system/bin/$applet_name

    [ -x "$applet_binary" ] || {
        log ERROR "$applet_binary is missing or not executable"
        return 127
    }

    applet_output=$("$applet_binary" "$@" 2>&1)
    applet_status=$?
    if [ "$applet_status" -ne 0 ]; then
        log ERROR "$applet_name failed (exit=$applet_status): ${applet_output:-no diagnostic output}"
        return "$applet_status"
    fi

    [ -n "$applet_output" ] && log INFO "$applet_name: $applet_output"
    return 0
}

is_uint() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
        *) return 0 ;;
    esac
}

is_int() {
    case "$1" in
        ''|-) return 1 ;;
        -*) is_uint "${1#-}" ;;
        *) is_uint "$1" ;;
    esac
}

# Reads KEY=VALUE pairs for the four supported settings without executing the
# file as shell code. Tolerates CRLF line endings, spaces around "=", quotes,
# and trailing "# comments". Values are validated later by validate_config.
load_config_file() {
    cfg_file=$1
    [ -r "$cfg_file" ] || return 0

    while IFS='=' read -r cfg_key cfg_value || [ -n "$cfg_key" ]; do
        cfg_key=$(printf '%s' "$cfg_key" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        case "$cfg_key" in
            ''|'#'*) continue ;;
        esac
        cfg_value=$(printf '%s' "$cfg_value" | tr -d '\r' | sed \
            -e 's/[[:space:]]*#.*$//' \
            -e 's/^[[:space:]]*//' \
            -e 's/[[:space:]]*$//' \
            -e 's/^"\(.*\)"$/\1/' \
            -e "s/^'\\(.*\\)'\$/\\1/")

        case "$cfg_key" in
            RAM_PERCENT) RAM_PERCENT=$cfg_value ;;
            SWAPPINESS) SWAPPINESS=$cfg_value ;;
            SWAP_PRIORITY) SWAP_PRIORITY=$cfg_value ;;
            COMPRESSOR_POLICY) COMPRESSOR_POLICY=$cfg_value ;;
            *) log WARN "Ignoring unknown config key '$cfg_key' in $cfg_file" ;;
        esac
    done < "$cfg_file"
    return 0
}

load_config_file "$CONFIG_FILE"

# Atomically creates $1 as a symlink to this process's PID. Fails if the name is
# taken. If the name is a directory, ln would silently create the link *inside*
# it and look successful, so the result is verified and undone.
create_pid_link() {
    ln -s "$$" "$1" 2>/dev/null || return 1
    if [ "$(readlink "$1" 2>/dev/null)" != "$$" ]; then
        rm -f "$1/$$" 2>/dev/null
        return 1
    fi
    return 0
}

# Prints nothing when the lock is absent.
read_lock_pid() {
    lock_read_pid=$(readlink "$LOCK_LINK" 2>/dev/null)
}

lock_owner_alive() {
    is_uint "$1" && [ "$1" -gt 1 ] && kill -0 "$1" 2>/dev/null || return 1
    if [ -r "/proc/$1/cmdline" ]; then
        owner_command=$(tr '\000' ' ' < "/proc/$1/cmdline" 2>/dev/null)
        case "$owner_command" in
            *wsa_zram_twin*|*wsa-zram-twin*) return 0 ;;
        esac
        return 1
    fi
    return 0
}

# v1.0.3 and earlier used a directory lock. Nothing can still own one after the
# reboot that activates this version, so remove a leftover.
cleanup_legacy_lock() {
    [ -d "$LEGACY_LOCK_DIR" ] || return 0
    rm -f "$LEGACY_LOCK_DIR/pid" 2>/dev/null
    rmdir "$LEGACY_LOCK_DIR" 2>/dev/null
}

# A reclaimer whose process is gone is removed. A reclaimer whose process is
# still alive is never displaced, however long it takes: taking over a live
# (for example suspended) reclaimer would break exclusivity, which is worse than
# waiting. Reclaiming normally takes milliseconds.
expire_abandoned_reaper() {
    reap_owner=$(readlink "$REAP_LINK" 2>/dev/null)
    [ -n "$reap_owner" ] || return 0
    lock_owner_alive "$reap_owner" && return 0
    rm -f "$REAP_LINK" 2>/dev/null
    log WARN "Cleared an abandoned stale-lock reclaimer (pid=$reap_owner)"
}

# Exclusive stale-lock reclamation. Only the holder of $REAP_LINK may remove a
# lock it did not create, and it re-reads and re-validates the owner after
# taking that right, so a lock re-created by someone else in the meantime is
# never removed.
# Returns: 0 reclaimed, 1 nothing to reclaim (retry now), 2 reclaimer busy.
reap_stale_lock() {
    if ! create_pid_link "$REAP_LINK"; then
        expire_abandoned_reaper
        return 2
    fi

    # Decide from this single read. A second look at the lock (for example
    # "does it exist?") could observe a different lock that another process
    # created in between, and removing that one would break exclusivity.
    read_lock_pid
    if [ -z "$lock_read_pid" ] || lock_owner_alive "$lock_read_pid"; then
        rm -f "$REAP_LINK" 2>/dev/null
        return 1
    fi

    rm -f "$LOCK_LINK" 2>/dev/null
    log WARN "Cleared stale operation lock (pid=${lock_read_pid:-none})"
    rm -f "$REAP_LINK" 2>/dev/null
    return 0
}

acquire_lock() {
    cleanup_legacy_lock

    lock_attempt=0
    while [ "$lock_attempt" -lt 3 ]; do
        if create_pid_link "$LOCK_LINK"; then
            LOCK_HELD=1
            return 0
        fi

        read_lock_pid
        if lock_owner_alive "$lock_read_pid"; then
            log WARN "Another WSA ZRAM Twin operation is running (pid=$lock_read_pid)"
            return 1
        fi

        reap_stale_lock
        reap_status=$?
        [ "$reap_status" = 2 ] && sleep 1
        lock_attempt=$((lock_attempt + 1))
    done

    log ERROR "Could not acquire operation lock"
    return 1
}

release_lock() {
    [ "$LOCK_HELD" = 1 ] || return 0
    read_lock_pid
    if [ "$lock_read_pid" = "$$" ]; then
        rm -f "$LOCK_LINK" 2>/dev/null
    fi
    LOCK_HELD=0
}

validate_config() {
    is_uint "$RAM_PERCENT" && [ "$RAM_PERCENT" -ge 1 ] && [ "$RAM_PERCENT" -le 100 ] || {
        log ERROR "RAM_PERCENT must be an integer from 1 to 100"
        return 1
    }

    is_uint "$SWAPPINESS" && [ "$SWAPPINESS" -le 200 ] || {
        log ERROR "SWAPPINESS must be an integer from 0 to 200"
        return 1
    }

    is_uint "$SWAP_PRIORITY" && [ "$SWAP_PRIORITY" -le 32767 ] || {
        log ERROR "SWAP_PRIORITY must be an integer from 0 to 32767"
        return 1
    }

    [ "$COMPRESSOR_POLICY" = auto ] || {
        log ERROR "Unsupported COMPRESSOR_POLICY='$COMPRESSOR_POLICY'; only 'auto' is supported"
        return 1
    }

    return 0
}

get_page_size() {
    page_size_value=$(getconf PAGESIZE 2>/dev/null)
    if ! is_uint "$page_size_value" || [ "$page_size_value" -le 0 ]; then
        page_size_value=$(getconf PAGE_SIZE 2>/dev/null)
    fi

    if ! is_uint "$page_size_value" || [ "$page_size_value" -le 0 ]; then
        page_size_value=$(awk '$1 == "KernelPageSize:" { print $2 * 1024; exit }' /proc/self/smaps 2>/dev/null)
    fi

    is_uint "$page_size_value" && [ "$page_size_value" -gt 0 ] || {
        log ERROR "Unable to detect kernel page size (getconf and /proc/self/smaps unavailable)"
        return 1
    }

    case "$page_size_value" in
        4096|16384|65536) ;;
        *)
            log ERROR "Unsupported or unexpected kernel page size: ${page_size_value} bytes"
            return 1
            ;;
    esac

    PAGE_SIZE=$page_size_value
    log INFO "Detected kernel page size=${PAGE_SIZE} bytes"
    return 0
}

read_memtotal_kib() {
    awk '$1 == "MemTotal:" { print $2; exit }' /proc/meminfo 2>/dev/null
}

calculate_device_size() {
    if [ "$ARITH_64BIT" != 1 ]; then
        log ERROR "Shell arithmetic is 32-bit (Android /system/bin/sh), so the size calculation would overflow; run through the Manager Action button or with: $BB sh <script>"
        return 1
    fi

    memtotal_kib=$(read_memtotal_kib)
    is_uint "$memtotal_kib" && [ "$memtotal_kib" -gt 0 ] || {
        log ERROR "Unable to read MemTotal from /proc/meminfo"
        return 1
    }

    get_page_size || return 1
    target_bytes=$((memtotal_kib * 1024 * RAM_PERCENT / 100))
    target_bytes=$((target_bytes / PAGE_SIZE * PAGE_SIZE))
    DEVICE_BYTES=$((target_bytes / 2 / PAGE_SIZE * PAGE_SIZE))
    TOTAL_CONFIGURED_BYTES=$((DEVICE_BYTES * 2))

    [ "$DEVICE_BYTES" -gt 0 ] || {
        log ERROR "Calculated per-device ZRAM size is zero"
        return 1
    }

    log INFO "MemTotal=${memtotal_kib}KiB target=${target_bytes}B per_device=${DEVICE_BYTES}B total_configured=${TOTAL_CONFIGURED_BYTES}B page_size=${PAGE_SIZE}B"
    return 0
}

get_device_path() {
    lookup_device_id=$1
    if [ -b "/dev/block/zram$lookup_device_id" ] || [ -e "/dev/block/zram$lookup_device_id" ]; then
        printf '%s' "/dev/block/zram$lookup_device_id"
    elif [ -b "/dev/zram$lookup_device_id" ] || [ -e "/dev/zram$lookup_device_id" ]; then
        printf '%s' "/dev/zram$lookup_device_id"
    fi
}

get_active_swap_path() {
    lookup_device_id=$1
    awk -v id="$lookup_device_id" '
        NR > 1 {
            name = $1
            sub(/^.*\//, "", name)
            if (name == "zram" id) {
                print $1
                exit
            }
        }
    ' /proc/swaps 2>/dev/null
}

get_active_swap_priority() {
    lookup_swap_path=$1
    awk -v path="$lookup_swap_path" 'NR > 1 && $1 == path { print $5; exit }' /proc/swaps 2>/dev/null
}

get_active_swap_used() {
    lookup_swap_path=$1
    awk -v path="$lookup_swap_path" 'NR > 1 && $1 == path { print $4; exit }' /proc/swaps 2>/dev/null
}

get_mem_limit_value() {
    mem_limit_id=$1
    mem_limit_mm=$(cat "/sys/block/zram${mem_limit_id}/mm_stat" 2>/dev/null)
    set -- $mem_limit_mm
    if is_uint "${4:-}"; then
        printf '%s' "$4"
        return 0
    fi

    if [ -r "/sys/block/zram${mem_limit_id}/mem_limit" ]; then
        mem_limit_raw=$(cat "/sys/block/zram${mem_limit_id}/mem_limit" 2>/dev/null)
        is_uint "$mem_limit_raw" && {
            printf '%s' "$mem_limit_raw"
            return 0
        }
    fi
    printf '%s' unknown
}

is_mounted() {
    lookup_device_id=$1
    awk -v id="$lookup_device_id" '
        {
            name = $1
            sub(/^.*\//, "", name)
            if (name == "zram" id) found = 1
        }
        END { exit !found }
    ' /proc/mounts 2>/dev/null
}

save_original_swappiness() {
    [ -f "$ORIGINAL_SWAPPINESS" ] && return 0
    [ -r /proc/sys/vm/swappiness ] || {
        log ERROR "Cannot read /proc/sys/vm/swappiness"
        return 1
    }

    swappiness_before=$(cat /proc/sys/vm/swappiness 2>/dev/null)
    is_uint "$swappiness_before" || {
        log ERROR "Current vm.swappiness is not a valid integer"
        return 1
    }

    printf '%s\n' "$swappiness_before" > "$ORIGINAL_SWAPPINESS" || {
        log ERROR "Could not persist original vm.swappiness"
        return 1
    }
    chmod 600 "$ORIGINAL_SWAPPINESS" 2>/dev/null
    log INFO "Saved original vm.swappiness=${swappiness_before}"
    return 0
}

set_swappiness() {
    desired_swappiness=$1
    printf '%s\n' "$desired_swappiness" > /proc/sys/vm/swappiness 2>/dev/null || return 1
    current_swappiness=$(cat /proc/sys/vm/swappiness 2>/dev/null)
    [ "$current_swappiness" = "$desired_swappiness" ]
}

capture_current_device() {
    capture_id=$1
    capture_sys=/sys/block/zram${capture_id}

    if [ ! -d "$capture_sys" ]; then
        case "$capture_id" in
            0) P0_EXISTS=0 ;;
            1) P1_EXISTS=0 ;;
        esac
        return 0
    fi

    capture_size=$(cat "$capture_sys/disksize" 2>/dev/null)
    capture_algorithm_output=$(cat "$capture_sys/comp_algorithm" 2>/dev/null)
    capture_algorithm=$(printf '%s\n' "$capture_algorithm_output" | sed -n 's/.*\[\([^]]*\)\].*/\1/p')
    capture_mem_limit=$(get_mem_limit_value "$capture_id")
    capture_active_path=$(get_active_swap_path "$capture_id")
    capture_priority=
    [ -n "$capture_active_path" ] && capture_priority=$(get_active_swap_priority "$capture_active_path")

    case "$capture_id" in
        0)
            P0_EXISTS=1
            P0_SIZE=$capture_size
            P0_ALGORITHM=$capture_algorithm
            P0_MEM_LIMIT=$capture_mem_limit
            P0_ACTIVE_PATH=$capture_active_path
            P0_PRIORITY=$capture_priority
            ;;
        1)
            P1_EXISTS=1
            P1_SIZE=$capture_size
            P1_ALGORITHM=$capture_algorithm
            P1_MEM_LIMIT=$capture_mem_limit
            P1_ACTIVE_PATH=$capture_active_path
            P1_PRIORITY=$capture_priority
            ;;
    esac
}

set_original_from_current() {
    original_id=$1
    case "$original_id" in
        0)
            O0_EXISTS=$P0_EXISTS
            O0_SIZE=${P0_SIZE:-0}
            O0_ALGORITHM=${P0_ALGORITHM:-unknown}
            O0_MEM_LIMIT=${P0_MEM_LIMIT:-unknown}
            O0_ACTIVE_PATH=${P0_ACTIVE_PATH:-}
            O0_PRIORITY=${P0_PRIORITY:-}
            ;;
        1)
            O1_EXISTS=$P1_EXISTS
            O1_SIZE=${P1_SIZE:-0}
            O1_ALGORITHM=${P1_ALGORITHM:-unknown}
            O1_MEM_LIMIT=${P1_MEM_LIMIT:-unknown}
            O1_ACTIVE_PATH=${P1_ACTIVE_PATH:-}
            O1_PRIORITY=${P1_PRIORITY:-}
            ;;
    esac
}

save_original_snapshot() {
    snapshot_tmp=$SNAPSHOT_FILE.tmp
    {
        printf 'O0_EXISTS=%s\n' "$O0_EXISTS"
        printf 'O0_SIZE=%s\n' "$O0_SIZE"
        printf 'O0_ALGORITHM=%s\n' "$O0_ALGORITHM"
        printf 'O0_MEM_LIMIT=%s\n' "$O0_MEM_LIMIT"
        printf 'O0_ACTIVE_PATH=%s\n' "$O0_ACTIVE_PATH"
        printf 'O0_PRIORITY=%s\n' "$O0_PRIORITY"
        printf 'O1_EXISTS=%s\n' "$O1_EXISTS"
        printf 'O1_SIZE=%s\n' "$O1_SIZE"
        printf 'O1_ALGORITHM=%s\n' "$O1_ALGORITHM"
        printf 'O1_MEM_LIMIT=%s\n' "$O1_MEM_LIMIT"
        printf 'O1_ACTIVE_PATH=%s\n' "$O1_ACTIVE_PATH"
        printf 'O1_PRIORITY=%s\n' "$O1_PRIORITY"
    } > "$snapshot_tmp" || {
        rm -f "$snapshot_tmp"
        log ERROR "Could not write persistent ZRAM snapshot"
        return 1
    }

    chmod 600 "$snapshot_tmp" 2>/dev/null
    mv -f "$snapshot_tmp" "$SNAPSHOT_FILE" || {
        rm -f "$snapshot_tmp"
        log ERROR "Could not commit persistent ZRAM snapshot"
        return 1
    }
    log INFO "Persistent pre-module ZRAM snapshot saved"
    return 0
}

load_original_snapshot() {
    [ -r "$SNAPSHOT_FILE" ] || return 1

    O0_EXISTS=
    O0_SIZE=
    O0_ALGORITHM=
    O0_MEM_LIMIT=
    O0_ACTIVE_PATH=
    O0_PRIORITY=
    O1_EXISTS=
    O1_SIZE=
    O1_ALGORITHM=
    O1_MEM_LIMIT=
    O1_ACTIVE_PATH=
    O1_PRIORITY=

    while IFS='=' read -r snapshot_key snapshot_value; do
        case "$snapshot_key" in
            O0_EXISTS) O0_EXISTS=$snapshot_value ;;
            O0_SIZE) O0_SIZE=$snapshot_value ;;
            O0_ALGORITHM) O0_ALGORITHM=$snapshot_value ;;
            O0_MEM_LIMIT) O0_MEM_LIMIT=$snapshot_value ;;
            O0_ACTIVE_PATH) O0_ACTIVE_PATH=$snapshot_value ;;
            O0_PRIORITY) O0_PRIORITY=$snapshot_value ;;
            O1_EXISTS) O1_EXISTS=$snapshot_value ;;
            O1_SIZE) O1_SIZE=$snapshot_value ;;
            O1_ALGORITHM) O1_ALGORITHM=$snapshot_value ;;
            O1_MEM_LIMIT) O1_MEM_LIMIT=$snapshot_value ;;
            O1_ACTIVE_PATH) O1_ACTIVE_PATH=$snapshot_value ;;
            O1_PRIORITY) O1_PRIORITY=$snapshot_value ;;
        esac
    done < "$SNAPSHOT_FILE"

    case "$O0_EXISTS:$O1_EXISTS" in
        1:0|1:1) ;;
        *)
            log ERROR "Persistent ZRAM snapshot is incomplete or invalid"
            return 1
            ;;
    esac

    is_uint "$O0_SIZE" || {
        log ERROR "Persistent zram0 disksize is invalid"
        return 1
    }
    if [ "$O1_EXISTS" = 1 ]; then
        is_uint "$O1_SIZE" || {
            log ERROR "Persistent zram1 disksize is invalid"
            return 1
        }
    fi
    case "$O0_ACTIVE_PATH:$O1_ACTIVE_PATH" in
        *[!a-zA-Z0-9_./:-]*)
            log ERROR "Persistent snapshot contains an invalid device path"
            return 1
            ;;
    esac
    return 0
}

ensure_original_snapshot() {
    [ -f "$SNAPSHOT_FILE" ] && return 0

    log INFO "No snapshot found; capturing the current ZRAM state as the restoration baseline"
    capture_current_device 0
    capture_current_device 1
    set_original_from_current 0
    set_original_from_current 1
    [ "$O0_EXISTS" = 1 ] || {
        log ERROR "Cannot create a restoration snapshot without zram0"
        return 1
    }
    save_original_snapshot
}

choose_algorithm() {
    choose_id=$1
    choose_file=/sys/block/zram${choose_id}/comp_algorithm
    [ -r "$choose_file" ] || {
        log ERROR "Cannot read compressor list for zram${choose_id}"
        return 1
    }

    choose_output=$(cat "$choose_file" 2>/dev/null)
    choose_available=$(printf '%s\n' "$choose_output" | tr -d '[]')
    choose_current=$(printf '%s\n' "$choose_output" | sed -n 's/.*\[\([^]]*\)\].*/\1/p')
    CHOSEN_ALGORITHM=

    for choose_candidate in lzo-rle lzo; do
        case " $choose_available " in
            *" $choose_candidate "*)
                CHOSEN_ALGORITHM=$choose_candidate
                break
                ;;
        esac
    done

    if [ -z "$CHOSEN_ALGORITHM" ]; then
        if [ -n "$choose_current" ]; then
            CHOSEN_ALGORITHM=$choose_current
        else
            CHOSEN_ALGORITHM=$(printf '%s\n' "$choose_available" | awk '{ print $1 }')
        fi
    fi

    [ -n "$CHOSEN_ALGORITHM" ] || {
        log ERROR "No compression algorithm reported for zram${choose_id}"
        return 1
    }

    log INFO "Auto compressor for zram${choose_id}: selected=${CHOSEN_ALGORITHM}, available='${choose_available}'"
    return 0
}

get_selected_algorithm() {
    selected_id=$1
    selected_output=$(cat "/sys/block/zram${selected_id}/comp_algorithm" 2>/dev/null)
    printf '%s\n' "$selected_output" | sed -n 's/.*\[\([^]]*\)\].*/\1/p'
}

select_algorithm() {
    select_id=$1
    select_file=/sys/block/zram${select_id}/comp_algorithm
    choose_algorithm "$select_id" || return 1

    if ! printf '%s\n' "$CHOSEN_ALGORITHM" > "$select_file" 2>/dev/null; then
        log ERROR "Cannot select ${CHOSEN_ALGORITHM} for zram${select_id}"
        return 1
    fi

    selected_now=$(get_selected_algorithm "$select_id")
    [ "$selected_now" = "$CHOSEN_ALGORITHM" ] || {
        log ERROR "Compressor selection mismatch on zram${select_id}: expected=${CHOSEN_ALGORITHM} actual=${selected_now:-unknown}"
        return 1
    }
    return 0
}

is_device_configured() {
    check_id=$1
    check_sys=/sys/block/zram${check_id}
    [ -d "$check_sys" ] || return 1

    check_size=$(cat "$check_sys/disksize" 2>/dev/null)
    [ "$check_size" = "$DEVICE_BYTES" ] || return 1

    choose_algorithm "$check_id" || return 1
    check_algorithm=$(get_selected_algorithm "$check_id")
    [ "$check_algorithm" = "$CHOSEN_ALGORITHM" ] || return 1

    check_mem_limit=$(get_mem_limit_value "$check_id")
    if is_uint "$check_mem_limit"; then
        [ "$check_mem_limit" = 0 ] || return 1
    fi

    check_active_path=$(get_active_swap_path "$check_id")
    [ -n "$check_active_path" ] || return 1
    check_priority=$(get_active_swap_priority "$check_active_path")
    [ "$check_priority" = "$SWAP_PRIORITY" ] || return 1
    return 0
}

is_configuration_applied() {
    is_device_configured 0 || return 1
    is_device_configured 1 || return 1
    return 0
}

wait_for_device_node() {
    wait_id=$1
    wait_attempt=0
    while [ "$wait_attempt" -lt 5 ]; do
        wait_path=$(get_device_path "$wait_id")
        [ -n "$wait_path" ] && return 0
        sleep 1
        wait_attempt=$((wait_attempt + 1))
    done

    log ERROR "Device node for zram${wait_id} did not appear"
    return 1
}

ensure_second_device() {
    if [ -d /sys/block/zram1 ]; then
        return 0
    fi

    [ -r /sys/class/zram-control/hot_add ] || {
        log ERROR "Kernel does not expose /sys/class/zram-control/hot_add"
        return 1
    }

    added_id=$(cat /sys/class/zram-control/hot_add 2>/dev/null)
    [ "$added_id" = 1 ] || {
        log ERROR "Expected hot_add to create zram1, received '${added_id:-empty}'"
        if is_uint "$added_id" && [ "$added_id" -gt 0 ] && [ -w /sys/class/zram-control/hot_remove ]; then
            printf '%s\n' "$added_id" > /sys/class/zram-control/hot_remove 2>/dev/null
        fi
        return 1
    }

    if [ "${O1_EXISTS:-0}" = 0 ]; then
        printf '1\n' > "$OWNED_ZRAM1" || {
            log ERROR "Could not persist zram1 ownership marker"
            printf '1\n' > /sys/block/zram1/reset 2>/dev/null
            printf '1\n' > /sys/class/zram-control/hot_remove 2>/dev/null
            return 1
        }
        chmod 600 "$OWNED_ZRAM1" 2>/dev/null
    fi

    log INFO "Created /sys/block/zram1 through zram-control hot_add"
    return 0
}

stop_swap_for_device() {
    stop_id=$1
    stop_refuse_used=${2:-0}
    stop_active_path=$(get_active_swap_path "$stop_id")
    [ -n "$stop_active_path" ] || return 0

    if [ "$stop_refuse_used" = 1 ]; then
        stop_used=$(get_active_swap_used "$stop_active_path")
        is_uint "$stop_used" || stop_used=0
        if [ "$stop_used" -gt 0 ]; then
            log ERROR "Safe apply recheck refused zram${stop_id}: ${stop_used} KiB is now in use"
            return 1
        fi
    fi

    log INFO "Disabling existing swap ${stop_active_path}"
    run_applet_logged swapoff "$stop_active_path" || {
        log ERROR "swapoff failed for ${stop_active_path}; refusing to reset the device"
        return 1
    }
    return 0
}

prepare_device() {
    prepare_id=$1
    prepare_sys=/sys/block/zram${prepare_id}

    [ -d "$prepare_sys" ] || {
        log ERROR "Missing $prepare_sys"
        return 1
    }

    is_mounted "$prepare_id" && {
        log ERROR "zram${prepare_id} is mounted; refusing to reset it"
        return 1
    }

    wait_for_device_node "$prepare_id" || return 1
    stop_swap_for_device "$prepare_id" 1 || return 1

    prepare_current_size=$(cat "$prepare_sys/disksize" 2>/dev/null)
    if is_uint "$prepare_current_size" && [ "$prepare_current_size" -gt 0 ]; then
        printf '1\n' > "$prepare_sys/reset" 2>/dev/null || {
            log ERROR "Unable to reset zram${prepare_id}"
            return 1
        }
    fi

    if [ -e "$prepare_sys/mem_limit" ]; then
        printf '0\n' > "$prepare_sys/mem_limit" 2>/dev/null || {
            log ERROR "Could not clear mem_limit on zram${prepare_id}"
            return 1
        }
        prepare_mem_limit=$(get_mem_limit_value "$prepare_id")
        if is_uint "$prepare_mem_limit" && [ "$prepare_mem_limit" != 0 ]; then
            log ERROR "mem_limit verification failed on zram${prepare_id}: ${prepare_mem_limit}"
            return 1
        fi
        [ "$prepare_mem_limit" = unknown ] && log WARN "Could not verify mem_limit for zram${prepare_id}"
    fi

    select_algorithm "$prepare_id" || return 1

    printf '%s\n' "$DEVICE_BYTES" > "$prepare_sys/disksize" 2>/dev/null || {
        log ERROR "Unable to set disksize on zram${prepare_id}"
        return 1
    }

    prepare_actual_size=$(cat "$prepare_sys/disksize" 2>/dev/null)
    [ "$prepare_actual_size" = "$DEVICE_BYTES" ] || {
        log ERROR "zram${prepare_id} disksize mismatch: expected=${DEVICE_BYTES} actual=${prepare_actual_size}"
        return 1
    }

    prepare_device_path=$(get_device_path "$prepare_id")
    [ -n "$prepare_device_path" ] || {
        log ERROR "No device node found for zram${prepare_id}"
        return 1
    }
    run_system_applet_logged mkswap "$prepare_device_path" || return 1
    run_system_applet_logged swapon -p "$SWAP_PRIORITY" "$prepare_device_path" || return 1

    prepare_active_path=$(get_active_swap_path "$prepare_id")
    prepare_active_priority=$(get_active_swap_priority "$prepare_active_path")
    [ -n "$prepare_active_path" ] && [ "$prepare_active_priority" = "$SWAP_PRIORITY" ] || {
        log ERROR "Swap activation verification failed for zram${prepare_id}"
        return 1
    }

    log INFO "Activated ${prepare_device_path} size=${prepare_actual_size} priority=${SWAP_PRIORITY}"
    return 0
}

reset_device() {
    reset_id=$1
    reset_sys=/sys/block/zram${reset_id}
    [ -d "$reset_sys" ] || return 0

    is_mounted "$reset_id" && {
        log ERROR "Cannot reset mounted zram${reset_id}"
        return 1
    }
    stop_swap_for_device "$reset_id" || return 1
    reset_current_size=$(cat "$reset_sys/disksize" 2>/dev/null)
    if is_uint "$reset_current_size" && [ "$reset_current_size" -gt 0 ]; then
        printf '1\n' > "$reset_sys/reset" 2>/dev/null || return 1
    fi
    return 0
}

remove_second_device() {
    [ -d /sys/block/zram1 ] || return 0
    [ -w /sys/class/zram-control/hot_remove ] || {
        log ERROR "Kernel does not expose writable zram-control/hot_remove"
        return 1
    }
    is_mounted 1 && {
        log ERROR "Cannot remove mounted zram1"
        return 1
    }
    [ -z "$(get_active_swap_path 1)" ] || {
        log ERROR "Cannot remove active zram1"
        return 1
    }
    printf '1\n' > /sys/class/zram-control/hot_remove 2>/dev/null || return 1
    log INFO "Removed module-owned zram1"
    return 0
}

load_restore_original() {
    restore_id=$1
    case "$restore_id" in
        0)
            R_EXISTS=$O0_EXISTS
            R_SIZE=$O0_SIZE
            R_ALGORITHM=$O0_ALGORITHM
            R_MEM_LIMIT=$O0_MEM_LIMIT
            R_ACTIVE_PATH=$O0_ACTIVE_PATH
            R_PRIORITY=$O0_PRIORITY
            ;;
        1)
            R_EXISTS=$O1_EXISTS
            R_SIZE=$O1_SIZE
            R_ALGORITHM=$O1_ALGORITHM
            R_MEM_LIMIT=$O1_MEM_LIMIT
            R_ACTIVE_PATH=$O1_ACTIVE_PATH
            R_PRIORITY=$O1_PRIORITY
            ;;
    esac
}

load_restore_previous() {
    restore_id=$1
    case "$restore_id" in
        0)
            R_EXISTS=${P0_EXISTS:-0}
            R_SIZE=${P0_SIZE:-0}
            R_ALGORITHM=${P0_ALGORITHM:-}
            R_MEM_LIMIT=${P0_MEM_LIMIT:-unknown}
            R_ACTIVE_PATH=${P0_ACTIVE_PATH:-}
            R_PRIORITY=${P0_PRIORITY:-}
            ;;
        1)
            R_EXISTS=${P1_EXISTS:-0}
            R_SIZE=${P1_SIZE:-0}
            R_ALGORITHM=${P1_ALGORITHM:-}
            R_MEM_LIMIT=${P1_MEM_LIMIT:-unknown}
            R_ACTIVE_PATH=${P1_ACTIVE_PATH:-}
            R_PRIORITY=${P1_PRIORITY:-}
            ;;
    esac
}

restore_device_matches_snapshot() {
    restore_check_id=$1
    restore_check_sys=/sys/block/zram${restore_check_id}
    [ -d "$restore_check_sys" ] || return 1

    restore_check_size=$(cat "$restore_check_sys/disksize" 2>/dev/null)
    [ "$restore_check_size" = "$R_SIZE" ] || return 1

    if [ -n "$R_ALGORITHM" ] && [ "$R_ALGORITHM" != unknown ]; then
        restore_check_algorithm=$(get_selected_algorithm "$restore_check_id")
        [ "$restore_check_algorithm" = "$R_ALGORITHM" ] || return 1
    fi

    if is_uint "$R_MEM_LIMIT"; then
        restore_check_mem_limit=$(get_mem_limit_value "$restore_check_id")
        if is_uint "$restore_check_mem_limit"; then
            [ "$restore_check_mem_limit" = "$R_MEM_LIMIT" ] || return 1
        fi
    fi

    restore_check_active=$(get_active_swap_path "$restore_check_id")
    if [ -n "$R_ACTIVE_PATH" ]; then
        [ -n "$restore_check_active" ] || return 1
        restore_check_priority=$(get_active_swap_priority "$restore_check_active")
        [ "$restore_check_priority" = "$R_PRIORITY" ] || return 1
    else
        [ -z "$restore_check_active" ] || return 1
    fi
    return 0
}

restore_device_from_snapshot() {
    restore_id=$1
    restore_sys=/sys/block/zram${restore_id}

    [ "$R_EXISTS" = 1 ] || return 0
    [ -d "$restore_sys" ] || {
        log ERROR "Cannot restore zram${restore_id}: device disappeared"
        return 1
    }

    if restore_device_matches_snapshot "$restore_id"; then
        log INFO "zram${restore_id} already matches its restoration snapshot; leaving active swap untouched"
        return 0
    fi

    is_mounted "$restore_id" && {
        log ERROR "Cannot restore zram${restore_id}: device is mounted"
        return 1
    }

    stop_swap_for_device "$restore_id" || return 1
    restore_current_size=$(cat "$restore_sys/disksize" 2>/dev/null)
    if is_uint "$restore_current_size" && [ "$restore_current_size" -gt 0 ]; then
        printf '1\n' > "$restore_sys/reset" 2>/dev/null || {
            log ERROR "Cannot reset zram${restore_id} during restoration"
            return 1
        }
    fi

    if [ -n "$R_ALGORITHM" ] && [ "$R_ALGORITHM" != unknown ]; then
        printf '%s\n' "$R_ALGORITHM" > "$restore_sys/comp_algorithm" 2>/dev/null || {
            log ERROR "Cannot restore zram${restore_id} algorithm=${R_ALGORITHM}"
            return 1
        }
        restored_algorithm=$(get_selected_algorithm "$restore_id")
        [ "$restored_algorithm" = "$R_ALGORITHM" ] || {
            log ERROR "Restored compressor mismatch on zram${restore_id}"
            return 1
        }
    fi

    if is_uint "$R_MEM_LIMIT" && [ -e "$restore_sys/mem_limit" ]; then
        printf '%s\n' "$R_MEM_LIMIT" > "$restore_sys/mem_limit" 2>/dev/null || {
            log ERROR "Cannot restore zram${restore_id} mem_limit"
            return 1
        }
        restored_mem_limit=$(get_mem_limit_value "$restore_id")
        if is_uint "$restored_mem_limit" && [ "$restored_mem_limit" != "$R_MEM_LIMIT" ]; then
            log ERROR "Restored mem_limit mismatch on zram${restore_id}"
            return 1
        fi
    elif [ "$R_MEM_LIMIT" = unknown ]; then
        log WARN "Original mem_limit for zram${restore_id} is unknown; left at kernel default"
    fi

    if is_uint "$R_SIZE" && [ "$R_SIZE" -gt 0 ]; then
        printf '%s\n' "$R_SIZE" > "$restore_sys/disksize" 2>/dev/null || {
            log ERROR "Cannot restore zram${restore_id} disksize=${R_SIZE}"
            return 1
        }
    fi

    if [ -n "$R_ACTIVE_PATH" ]; then
        [ -n "$(get_device_path "$restore_id")" ] || return 1
        [ "$R_SIZE" -gt 0 ] 2>/dev/null || {
            log ERROR "Snapshot marks zram${restore_id} active without a valid disksize"
            return 1
        }
        restore_device_path=$(get_device_path "$restore_id")
        run_system_applet_logged mkswap "$restore_device_path" || return 1
        case "$R_PRIORITY" in
            ''|-[0-9]*) run_system_applet_logged swapon "$restore_device_path" || return 1 ;;
            *) run_system_applet_logged swapon -p "$R_PRIORITY" "$restore_device_path" || return 1 ;;
        esac
        log WARN "Restored zram${restore_id} as an empty swap area; swapoff migrated any resident pages to RAM"
    fi

    log INFO "Restored zram${restore_id} snapshot"
    return 0
}

rollback_devices() {
    log WARN "Rolling back ZRAM setup after an error"

    if [ "${TOUCHED_ZRAM1:-0}" = 1 ]; then
        if [ "${P1_EXISTS:-0}" = 1 ]; then
            load_restore_previous 1
            restore_device_from_snapshot 1 || log ERROR "Rollback could not fully restore zram1"
        else
            reset_device 1 || log WARN "Could not reset newly created zram1"
            remove_second_device || log WARN "Could not remove newly created zram1"
        fi
    elif [ "${CREATED_ZRAM1_THIS_RUN:-0}" = 1 ] && [ "${P1_EXISTS:-0}" = 0 ]; then
        reset_device 1 || log WARN "Could not reset newly created zram1"
        remove_second_device || log WARN "Could not remove newly created zram1"
    fi

    if [ "${TOUCHED_ZRAM0:-0}" = 1 ] && [ "${P0_EXISTS:-0}" = 1 ]; then
        load_restore_previous 0
        restore_device_from_snapshot 0 || log ERROR "Rollback could not fully restore zram0"
    fi
}

swap_used_for_device() {
    used_device_id=$1
    used_swap_path=$(get_active_swap_path "$used_device_id")
    [ -n "$used_swap_path" ] || {
        printf '0'
        return 0
    }
    used_value=$(get_active_swap_used "$used_swap_path")
    is_uint "$used_value" || used_value=0
    printf '%s' "$used_value"
}

apply_configuration_locked() {
    validate_config || return 1
    calculate_device_size || return 1

    [ -d /sys/block/zram0 ] || {
        log ERROR "Kernel does not expose /sys/block/zram0"
        return 1
    }

    ensure_original_snapshot || return 1
    load_original_snapshot || return 1

    P0_EXISTS=0
    P1_EXISTS=0
    TOUCHED_ZRAM0=0
    TOUCHED_ZRAM1=0
    capture_current_device 0
    capture_current_device 1
    CREATED_ZRAM1_THIS_RUN=0

    if [ ! -d /sys/block/zram1 ]; then
        ensure_second_device || return 1
        CREATED_ZRAM1_THIS_RUN=1
    fi

    if is_mounted 0 || is_mounted 1; then
        log ERROR "A target ZRAM device is mounted; refusing to reconfigure"
        rollback_devices
        return 1
    fi

    if is_configuration_applied; then
        log INFO "Configuration already matches requested values; no reset or swapoff needed"
        return 0
    fi

    for guarded_id in 0 1; do
        guarded_used=$(swap_used_for_device "$guarded_id")
        if [ "$guarded_used" -gt 0 ]; then
            log ERROR "Safe apply refused: zram${guarded_id} currently contains ${guarded_used} KiB of swap data. Reboot or let swap usage reach zero before applying changes"
            rollback_devices
            return 1
        fi
    done

    TOUCHED_ZRAM0=1
    prepare_device 0 || {
        rollback_devices
        return 1
    }

    TOUCHED_ZRAM1=1
    prepare_device 1 || {
        rollback_devices
        return 1
    }

    log INFO "Configuration complete: parallel zram0/zram1, combined disksize=${TOTAL_CONFIGURED_BYTES} bytes (${RAM_PERCENT}% target), priority=${SWAP_PRIORITY}, compressor=auto"
    return 0
}

apply_configuration() {
    acquire_lock || return 1
    apply_configuration_locked
    apply_status=$?
    release_lock
    return "$apply_status"
}

apply_swappiness_locked() {
    validate_config || return 1
    save_original_swappiness || return 1

    current_swappiness=$(cat /proc/sys/vm/swappiness 2>/dev/null)
    if [ "$current_swappiness" = "$SWAPPINESS" ]; then
        log INFO "vm.swappiness already equals ${SWAPPINESS}; no write needed"
        return 0
    fi

    set_swappiness "$SWAPPINESS" || {
        log ERROR "Unable to set vm.swappiness=${SWAPPINESS}"
        return 1
    }
    log INFO "Applied vm.swappiness=${SWAPPINESS}"
    return 0
}

apply_swappiness() {
    acquire_lock || return 1
    apply_swappiness_locked
    swappiness_status=$?
    release_lock
    return "$swappiness_status"
}

# Boot-completed re-check. Android may have touched swap after post-fs-data, so
# verify the ZRAM configuration is still in place and re-apply it if it is not
# (apply refuses while swap holds data). Swappiness is applied either way: a
# configuration failure must not leave vm.swappiness at the Android default.
apply_boot_completed() {
    acquire_lock || return 1

    boot_status=0
    if ! apply_configuration_locked; then
        log WARN "Boot-completed re-check: ZRAM configuration is not in the requested state"
        boot_status=1
    fi
    apply_swappiness_locked || boot_status=1

    release_lock
    return "$boot_status"
}

apply_all() {
    acquire_lock || return 1

    apply_all_status=0
    apply_configuration_locked || apply_all_status=$?
    if [ "$apply_all_status" -eq 0 ]; then
        apply_swappiness_locked || apply_all_status=$?
    fi

    release_lock
    return "$apply_all_status"
}

format_bytes() {
    format_value=$1
    is_uint "$format_value" || {
        printf '%s' 'unknown'
        return 0
    }
    awk -v bytes="$format_value" 'BEGIN {
        if (bytes >= 1073741824) printf "%.2f GiB", bytes / 1073741824;
        else if (bytes >= 1048576) printf "%.2f MiB", bytes / 1048576;
        else if (bytes >= 1024) printf "%.2f KiB", bytes / 1024;
        else printf "%.0f B", bytes;
    }'
}

show_device_statistics() {
    stats_id=$1
    stats_sys=/sys/block/zram${stats_id}
    [ -d "$stats_sys" ] || {
        printf '\nzram%s: unavailable\n' "$stats_id"
        return 0
    }

    printf '\n[zram%s]\n' "$stats_id"
    stats_size=$(cat "$stats_sys/disksize" 2>/dev/null)
    printf 'Virtual size: %s (%s bytes)\n' "$(format_bytes "$stats_size")" "${stats_size:-unknown}"
    printf 'Compressor: %s\n' "$(get_selected_algorithm "$stats_id")"
    printf 'Available compressors: %s\n' "$(cat "$stats_sys/comp_algorithm" 2>/dev/null)"
    printf 'Memory limit: %s\n' "$(get_mem_limit_value "$stats_id")"

    stats_active_path=$(get_active_swap_path "$stats_id")
    if [ -n "$stats_active_path" ]; then
        printf 'Swap: active, priority=%s, used=%s KiB\n' \
            "$(get_active_swap_priority "$stats_active_path")" \
            "$(get_active_swap_used "$stats_active_path")"
    else
        printf 'Swap: inactive\n'
    fi

    stats_mm=$(cat "$stats_sys/mm_stat" 2>/dev/null)
    if [ -n "$stats_mm" ]; then
        set -- $stats_mm
        stats_orig=${1:-0}
        stats_compr=${2:-0}
        stats_mem=${3:-0}
        stats_limit=${4:-0}
        stats_max=${5:-0}
        stats_same=${6:-0}
        stats_compacted=${7:-0}
        stats_huge=${8:-0}
        stats_huge_since=${9:-0}
        printf 'Original data: %s\n' "$(format_bytes "$stats_orig")"
        printf 'Compressed data: %s\n' "$(format_bytes "$stats_compr")"
        printf 'Physical memory used: %s\n' "$(format_bytes "$stats_mem")"
        printf 'Peak physical memory: %s\n' "$(format_bytes "$stats_max")"
        printf 'Memory limit (mm_stat): %s\n' "$(format_bytes "$stats_limit")"
        printf 'Same pages: %s\n' "$stats_same"
        printf 'Pages compacted: %s\n' "$stats_compacted"
        printf 'Incompressible pages: %s (since reset: %s)\n' "$stats_huge" "$stats_huge_since"
        if is_uint "$stats_orig" && is_uint "$stats_mem" && [ "$stats_mem" -gt 0 ]; then
            stats_ratio=$(awk -v orig="$stats_orig" -v mem="$stats_mem" 'BEGIN { printf "%.2f", orig / mem }')
            stats_saved=$((stats_orig - stats_mem))
            printf 'Effective compression ratio: %sx\n' "$stats_ratio"
            if [ "$stats_saved" -ge 0 ]; then
                printf 'Net memory saved vs uncompressed: %s\n' "$(format_bytes "$stats_saved")"
            else
                printf 'Net memory overhead vs uncompressed: %s\n' "$(format_bytes "$((-stats_saved))")"
            fi
        else
            printf 'Effective compression ratio: n/a\n'
        fi
    else
        printf 'mm_stat: unavailable\n'
    fi

    stats_io=$(cat "$stats_sys/io_stat" 2>/dev/null)
    if [ -n "$stats_io" ]; then
        set -- $stats_io
        printf 'I/O counters: failed_reads=%s failed_writes=%s invalid_io=%s notify_free=%s\n' \
            "${1:-?}" "${2:-?}" "${3:-?}" "${4:-?}"
    else
        printf 'io_stat: unavailable\n'
    fi

    stats_block=$(cat "$stats_sys/stat" 2>/dev/null)
    [ -n "$stats_block" ] && printf 'Block stats (raw): %s\n' "$stats_block"
}

show_status() {
    calculate_device_size >/dev/null 2>&1 || true
    printf '%s\n' 'WSA ZRAM Twin status'
    printf 'Version: '
    sed -n 's/^version=//p' "$MODDIR/module.prop" 2>/dev/null
    printf 'Kernel: '
    uname -r 2>/dev/null
    printf 'Page size: '
    get_page_size >/dev/null 2>&1 && printf '%s bytes\n' "$PAGE_SIZE" || printf '%s\n' 'unavailable'
    printf 'MemTotal: '
    awk '$1 == "MemTotal:" { print $2 " " $3; exit }' /proc/meminfo 2>/dev/null
    printf 'Swappiness: '
    cat /proc/sys/vm/swappiness 2>/dev/null
    printf 'Configured target: %s%% RAM, total virtual size %s\n' "$RAM_PERCENT" "$(format_bytes "$TOTAL_CONFIGURED_BYTES")"
    printf 'Swap layout: parallel, priority=%s per device\n' "$SWAP_PRIORITY"
    printf '\n%s\n' 'Active swap areas:'
    cat /proc/swaps 2>/dev/null

    show_device_statistics 0
    show_device_statistics 1

    if [ -f "$SNAPSHOT_FILE" ]; then
        printf '\nRestoration snapshot: present\n'
    else
        printf '\nRestoration snapshot: missing\n'
    fi
    if [ -f "$OWNED_ZRAM1" ]; then
        printf 'zram1 ownership: module-created\n'
    else
        printf 'zram1 ownership: not owned by module\n'
    fi
    printf '\nLog: %s\n' "$LOG_FILE"
}

print_check() {
    print_label=$1
    print_result=$2
    printf '%-34s %s\n' "$print_label" "$print_result"
}

diagnose() {
    diagnose_failed=0
    printf '%s\n' 'WSA ZRAM Twin diagnostics'
    printf 'Kernel: %s\n' "$(uname -r 2>/dev/null)"
    if validate_config; then
        print_check 'Module configuration' "RAM=${RAM_PERCENT}% swappiness=${SWAPPINESS} priority=${SWAP_PRIORITY} compressor=${COMPRESSOR_POLICY} [OK]"
    else
        print_check 'Module configuration' 'invalid [ERROR]'
        diagnose_failed=1
    fi

    if get_page_size; then
        print_check 'Kernel page size' "${PAGE_SIZE} bytes [OK]"
    else
        print_check 'Kernel page size' 'ERROR'
        diagnose_failed=1
    fi

    if [ -d /sys/block/zram0 ] && [ -r /sys/block/zram0/comp_algorithm ]; then
        print_check 'zram0 sysfs' 'available [OK]'
    else
        print_check 'zram0 sysfs' 'missing [ERROR]'
        diagnose_failed=1
    fi

    if [ -d /sys/block/zram1 ] && [ -r /sys/block/zram1/comp_algorithm ]; then
        print_check 'zram1 sysfs' 'available [OK]'
    else
        print_check 'zram1 sysfs' 'not present [WARN]'
    fi

    if [ -r /sys/class/zram-control/hot_add ] && [ -w /sys/class/zram-control/hot_remove ]; then
        print_check 'ZRAM hot-add/hot-remove' 'available [OK]'
    else
        print_check 'ZRAM hot-add/hot-remove' 'incomplete [WARN]'
    fi

    for diagnose_id in 0 1; do
        diagnose_sys=/sys/block/zram${diagnose_id}
        if [ -d "$diagnose_sys" ]; then
            diagnose_algorithms=$(cat "$diagnose_sys/comp_algorithm" 2>/dev/null)
            case " $diagnose_algorithms " in
                *lzo-rle*|*lzo*) print_check "zram${diagnose_id} LZO support" "${diagnose_algorithms} [OK]" ;;
                *) print_check "zram${diagnose_id} LZO support" "${diagnose_algorithms:-unavailable} [WARN]" ;;
            esac
            diagnose_node=$(get_device_path "$diagnose_id")
            [ -n "$diagnose_node" ] && diagnose_node_result="$diagnose_node [OK]" || diagnose_node_result='device node missing [ERROR]'
            print_check "zram${diagnose_id} device node" "$diagnose_node_result"
            [ -n "$diagnose_node" ] || diagnose_failed=1
        fi
    done

    if [ -w /proc/sys/vm/swappiness ]; then
        print_check 'vm.swappiness writable' 'yes [OK]'
    else
        print_check 'vm.swappiness writable' 'no [WARN]'
    fi

    if [ -f "$SNAPSHOT_FILE" ]; then
        print_check 'Persistent snapshot' 'present [OK]'
    else
        print_check 'Persistent snapshot' 'missing [WARN]'
        diagnose_failed=1
    fi

    if [ -L "$LOCK_LINK" ]; then
        print_check 'Operation lock' 'currently held [WARN]'
    else
        print_check 'Operation lock' 'free [OK]'
    fi

    printf '\n%s\n' 'Active swap:'
    cat /proc/swaps 2>/dev/null
    printf '\n%s\n' 'Recent module log:'
    if [ -f "$LOG_FILE" ]; then
        tail -n 30 "$LOG_FILE" 2>/dev/null
    else
        printf '%s\n' 'No log file yet.'
    fi

    return "$diagnose_failed"
}

restore_configuration_locked() {
    log INFO "Uninstall cleanup started"

    if ! ensure_original_snapshot; then
        log ERROR "No safe restoration snapshot is available; leaving ZRAM devices untouched"
        return 1
    fi
    load_original_snapshot || return 1

    restore_failed=0
    if [ "$O1_EXISTS" = 1 ]; then
        load_restore_original 1
        restore_device_from_snapshot 1 || restore_failed=1
    elif [ -f "$OWNED_ZRAM1" ]; then
        reset_device 1 || restore_failed=1
        if [ "$restore_failed" = 0 ]; then
            remove_second_device || restore_failed=1
        fi
    fi

    if [ "$O0_EXISTS" = 1 ]; then
        load_restore_original 0
        restore_device_from_snapshot 0 || restore_failed=1
    fi

    if [ -f "$ORIGINAL_SWAPPINESS" ]; then
        original_swappiness_value=$(cat "$ORIGINAL_SWAPPINESS" 2>/dev/null)
        if is_uint "$original_swappiness_value"; then
            set_swappiness "$original_swappiness_value" || {
                log WARN "Could not restore vm.swappiness=${original_swappiness_value}"
                restore_failed=1
            }
            [ "$restore_failed" = 1 ] || log INFO "Restored vm.swappiness=${original_swappiness_value}"
        else
            log WARN "Saved original swappiness is invalid; leaving current value unchanged"
            restore_failed=1
        fi
    fi

    if [ "$restore_failed" = 0 ]; then
        rm -f "$SNAPSHOT_FILE" "$OWNED_ZRAM1" "$ORIGINAL_SWAPPINESS"
        log INFO "Uninstall cleanup finished; persistent restoration state removed"
        return 0
    fi

    log ERROR "Uninstall cleanup was incomplete; restoration state retained at ${STATE_DIR}"
    return 1
}

restore_configuration() {
    acquire_lock || return 1
    restore_configuration_locked
    restore_status=$?
    release_lock
    return "$restore_status"
}
