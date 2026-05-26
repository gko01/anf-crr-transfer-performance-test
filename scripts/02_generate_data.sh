#!/usr/bin/env bash
# =============================================================================
# 02_generate_data.sh  –  VDI profile data generator with throughput control
# =============================================================================
# Generates realistic VDI profile data on an ANF NFS volume using parallel
# workers, each rate-limited with 'pv'.  Uses a file-based shared counter so
# all workers honour a single global byte target.
#
# Usage:
#   bash 02_generate_data.sh [OPTIONS]
#
# OPTIONS
#   --mount-point  <path>   NFS mount root          (default: /mnt/anf)
#   --target-gb    <n>      Total GB to generate    (default: 1024)
#   --rate-mbs     <n>      Total write MB/s cap    (default: 128)
#   --workers      <n>      Parallel writer threads (default: 8)
#   --log-file     <path>   Log output file         (auto-named if omitted)
#   --no-random             Use /dev/zero instead of /dev/urandom
#                           (faster generation; data is compressible)
#
# File-size distribution per write:
#   70 %  small  –  1 KB  –  1 MB   (registry, config, session tokens)
#   25 %  medium –  1 MB  – 100 MB  (office docs, browser cache)
#    5 %  large  –  1 GB            (VHDX, FSLogix containers)
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ---------- Defaults ----------------------------------------------------------
MOUNT_POINT="/mnt/anf"
TARGET_GB=1024
RATE_MBS=128
WORKERS=8
LOG_FILE=""
USE_RANDOM=true      # Use /dev/urandom; pass --no-random to switch to /dev/zero

# ---------- Parse arguments ---------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mount-point) MOUNT_POINT="$2"; shift 2 ;;
        --target-gb)   TARGET_GB="$2";   shift 2 ;;
        --rate-mbs)    RATE_MBS="$2";    shift 2 ;;
        --workers)     WORKERS="$2";     shift 2 ;;
        --log-file)    LOG_FILE="$2";    shift 2 ;;
        --no-random)   USE_RANDOM=false; shift   ;;
        -h|--help)     sed -n '2,32p' "$0"; exit 0 ;;
        *) echo "Unknown argument: $1 (use --help for usage)"; exit 1 ;;
    esac
done

# Auto-name log file if not provided
[[ -z "$LOG_FILE" ]] && LOG_FILE="/tmp/datagen_$(date +%Y%m%d_%H%M%S).log"

# ---------- Logging -----------------------------------------------------------
log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $*"
    echo  "$msg"
    echo  "$msg" >> "$LOG_FILE"
}

# ---------- Derived values ----------------------------------------------------
PROFILES_DIR="${MOUNT_POINT}/profiles"
TARGET_BYTES=$(( TARGET_GB * 1024 * 1024 * 1024 ))
TARGET_MB=$(( TARGET_GB * 1024 ))

# Per-worker throughput cap in MB/s (integer; at least 1)
PER_WORKER_RATE=$(( RATE_MBS / WORKERS ))
(( PER_WORKER_RATE < 1 )) && PER_WORKER_RATE=1

# Data source: /dev/urandom produces incompressible data; /dev/zero is faster
DATA_SOURCE=$( $USE_RANDOM && echo "/dev/urandom" || echo "/dev/zero" )

# ---------- Dependency checks -------------------------------------------------
command -v pv &>/dev/null \
    || { echo "ERROR: 'pv' is required for rate-limiting.  Install: sudo apt-get install pv"; exit 1; }

mountpoint -q "$MOUNT_POINT" \
    || { echo "ERROR: $MOUNT_POINT is not mounted.  Run 01_setup.sh first."; exit 1; }

# Discover user directories that were created by 01_setup.sh
mapfile -t USER_DIRS < <(find "$PROFILES_DIR" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort)
USER_COUNT=${#USER_DIRS[@]}
(( USER_COUNT == 0 )) \
    && { echo "ERROR: No user dirs in $PROFILES_DIR.  Run 01_setup.sh first."; exit 1; }

# ---------- Startup banner ----------------------------------------------------
log "========================================================"
log " ANF CRR Data Generator"
log "========================================================"
log "  Mount point   : $MOUNT_POINT"
log "  Data source   : $DATA_SOURCE"
log "  Target        : ${TARGET_GB} GB  (${TARGET_MB} MB)"
log "  Total rate    : ${RATE_MBS} MB/s"
log "  Workers       : $WORKERS  (${PER_WORKER_RATE} MB/s each)"
log "  Log file      : $LOG_FILE"
log "  User dirs     : $USER_COUNT"
log "========================================================"

# ---------- Shared byte counter (flock-protected file) -----------------------
# Multiple subshells write concurrently; flock prevents races.
COUNTER_FILE="/tmp/.datagen_counter_$$"
LOCK_FILE="/tmp/.datagen_lock_$$"
echo "0" > "$COUNTER_FILE"

# Atomically add N bytes to the shared counter
add_bytes() {
    local n="$1"
    (
        flock -x 200
        local cur
        cur=$(cat "$COUNTER_FILE")
        echo $(( cur + n )) > "$COUNTER_FILE"
    ) 200>"$LOCK_FILE"
}

# ---------- VDI subdirectory distribution ------------------------------------
# Simulates typical Windows roaming profile directories.
VDI_SUBDIRS=(
    "AppData/Local/Temp"
    "AppData/Local/Microsoft/Windows/INetCache"
    "AppData/Roaming/Microsoft"
    "AppData/LocalLow"
    "Documents"
    "Desktop"
    "Downloads"
    "Pictures"
    "Cache"
    "Temp"
)

pick_subdir() {
    echo "${VDI_SUBDIRS[$(( RANDOM % ${#VDI_SUBDIRS[@]} ))]}"
}

# ---------- File-size selector -----------------------------------------------
# Returns a file size in bytes according to the VDI distribution.
pick_file_size_bytes() {
    local r=$(( RANDOM % 100 ))
    if   (( r < 70 )); then
        # Small: 1 KB – 1 MB  (1024 possible sizes in 1 KB steps)
        echo $(( (RANDOM % 1023 + 1) * 1024 ))
    elif (( r < 95 )); then
        # Medium: 1 MB – 100 MB  (99 possible sizes in 1 MB steps)
        echo $(( (RANDOM % 99 + 1) * 1024 * 1024 ))
    else
        # Large: exactly 1 GB  (FSLogix / VHDX placeholder)
        echo $(( 1 * 1024 * 1024 * 1024 ))
    fi
}

# ---------- Worker function ---------------------------------------------------
# Each worker runs as a background subshell.  It loops, picks a random user
# directory and subdirectory, chooses a file size, and streams data through
# 'pv' to cap throughput.  It stops when the global byte counter reaches the
# target.
worker() {
    local id="$1"
    local bytes_this_worker=0
    local BS=65536   # 64 KB I/O block size (good balance for NFS and dd)

    log "[worker-${id}] Started  |  rate: ${PER_WORKER_RATE} MB/s  |  source: $DATA_SOURCE"

    while true; do
        # Read the shared counter; stop if target already reached
        local total_so_far
        total_so_far=$(cat "$COUNTER_FILE")
        (( total_so_far >= TARGET_BYTES )) && break

        # Pick destination
        local user_idx=$(( (RANDOM + id * 31) % USER_COUNT ))
        local udir="${USER_DIRS[$user_idx]}"
        local subdir
        subdir=$(pick_subdir)
        local dest_dir="${udir}/${subdir}"
        mkdir -p "$dest_dir"

        # Choose file size; clamp to remaining bytes so we don't overshoot
        local file_bytes
        file_bytes=$(pick_file_size_bytes)
        local remaining=$(( TARGET_BYTES - total_so_far ))
        (( file_bytes > remaining )) && file_bytes=$remaining
        (( file_bytes <= 0 )) && break

        # Number of 64 KB blocks to write
        local blocks=$(( file_bytes / BS ))
        (( blocks < 1 )) && blocks=1

        # Unique filename: worker id + nanosecond timestamp avoids collisions
        local fname="${dest_dir}/w${id}_$(date +%s%N).dat"

        # Pipeline:  dd (read from source)  →  pv (rate cap)  →  dd (write to NFS)
        # pv -L <n>m  : limit to n megabytes per second
        # oflag=direct : bypass page cache for realistic NFS write behaviour
        dd if="$DATA_SOURCE" bs="$BS" count="$blocks" 2>/dev/null \
            | pv -L "${PER_WORKER_RATE}m" -q \
            | dd of="$fname" bs="$BS" oflag=direct 2>/dev/null \
            || { log "[worker-${id}] Write error on $fname — skipping"; continue; }

        # Record actual size (may differ from request if disk is nearly full)
        local actual_bytes
        actual_bytes=$(stat -c%s "$fname" 2>/dev/null || echo 0)
        bytes_this_worker=$(( bytes_this_worker + actual_bytes ))
        add_bytes "$actual_bytes"

        local total_mb=$(( $(cat "$COUNTER_FILE") / 1024 / 1024 ))
        log "[worker-${id}]  $(basename "$fname")  $(( actual_bytes / 1024 )) KB  |  total ${total_mb}/${TARGET_MB} MB"
    done

    log "[worker-${id}] Done  |  wrote $(( bytes_this_worker / 1024 / 1024 )) MB"
}

# ---------- Launch workers ----------------------------------------------------
START_TIME=$(date +%s)
PIDS=()

for (( i=0; i<WORKERS; i++ )); do
    worker "$i" &
    PIDS+=($!)
done

log "Launched $WORKERS workers  (PIDs: ${PIDS[*]})"
log "Press Ctrl+C to stop early."

# ---------- Progress reporter -------------------------------------------------
# Runs in the main shell while workers run in the background.
# Prints throughput every 30 seconds until the target is reached.
trap 'log "Interrupted — waiting for workers to finish…"' INT

while true; do
    sleep 30

    local_total=$(cat "$COUNTER_FILE")
    local_mb=$(( local_total / 1024 / 1024 ))
    elapsed=$(( $(date +%s) - START_TIME ))
    (( elapsed > 0 )) && rate=$(( local_mb / elapsed )) || rate=0

    log "[progress]  ${local_mb}/${TARGET_MB} MB  |  avg ${rate} MB/s  |  ${elapsed}s elapsed"
    (( local_total >= TARGET_BYTES )) && break
done

# Wait for all background workers to exit cleanly
for pid in "${PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
done

# ---------- Final summary -----------------------------------------------------
END_TIME=$(date +%s)
ELAPSED=$(( END_TIME - START_TIME ))
TOTAL_WRITTEN=$(cat "$COUNTER_FILE")
TOTAL_WRITTEN_MB=$(( TOTAL_WRITTEN / 1024 / 1024 ))
(( ELAPSED > 0 )) && AVG_RATE=$(( TOTAL_WRITTEN_MB / ELAPSED )) || AVG_RATE=0

log "========================================================"
log " Data generation complete"
log "   Start time  : $(date -d @"$START_TIME" '+%Y-%m-%d %H:%M:%S')"
log "   End time    : $(date -d @"$END_TIME"   '+%Y-%m-%d %H:%M:%S')"
log "   Elapsed     : ${ELAPSED} s"
log "   Data written: ${TOTAL_WRITTEN_MB} MB"
log "   Avg rate    : ${AVG_RATE} MB/s"
log "========================================================"

rm -f "$COUNTER_FILE" "$LOCK_FILE"
