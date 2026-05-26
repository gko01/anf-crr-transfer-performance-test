#!/usr/bin/env bash
# =============================================================================
# 04_monitor.sh  –  NFS throughput, IOPS, and CPU monitor → CSV
# =============================================================================
# Samples NFS I/O statistics and CPU usage at a configurable interval and
# appends each sample as a row in a CSV file.  Run this in a *separate
# terminal* while 02_generate_data.sh or 03_run_fio.sh is active.
#
# Metric sources (no external tools required beyond the kernel):
#   CPU           →  /proc/stat          (delta between samples)
#   NFS bytes     →  /proc/self/mountstats  "bytes:" line
#   NFS ops       →  /proc/self/mountstats  per-op "READ:" / "WRITE:" lines
#   NFS avg RTT   →  /proc/self/mountstats  per-op execute-time / ops
#
# Usage:
#   bash 04_monitor.sh [OPTIONS]
#
# OPTIONS
#   --mount-point  <path>   NFS mount to monitor           (default: /mnt/anf)
#   --interval     <sec>    Sample interval in seconds     (default: 5)
#   --duration     <sec>    Stop after N seconds; 0 = run until Ctrl+C
#   --output       <file>   CSV output file  (auto-named if omitted)
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ---------- Defaults ----------------------------------------------------------
MOUNT_POINT="/mnt/anf"
INTERVAL=5
DURATION=0
OUTPUT_FILE=""

# ---------- Parse arguments ---------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mount-point) MOUNT_POINT="$2"; shift 2 ;;
        --interval)    INTERVAL="$2";    shift 2 ;;
        --duration)    DURATION="$2";    shift 2 ;;
        --output)      OUTPUT_FILE="$2"; shift 2 ;;
        -h|--help)     sed -n '2,24p' "$0"; exit 0 ;;
        *) echo "Unknown argument: $1 (use --help)"; exit 1 ;;
    esac
done

[[ -z "$OUTPUT_FILE" ]] && OUTPUT_FILE="metrics_$(date +%Y%m%d_%H%M%S).csv"

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# ---------- Validate environment ----------------------------------------------
if ! mountpoint -q "$MOUNT_POINT" 2>/dev/null; then
    log "WARN: $MOUNT_POINT is not currently mounted — NFS stats will show zeros."
fi

NFS_SOURCE=$(findmnt -n -o SOURCE "$MOUNT_POINT" 2>/dev/null || echo "unknown")
log "Monitoring : $MOUNT_POINT  (source: $NFS_SOURCE)"
log "Output CSV : $OUTPUT_FILE"
log "Interval   : ${INTERVAL}s"
[[ $DURATION -gt 0 ]] && log "Duration   : ${DURATION}s" || log "Duration   : until Ctrl+C"

# ---------- CSV header --------------------------------------------------------
# One row per sample; all rate/IOPS values are per-interval averages.
cat > "$OUTPUT_FILE" <<'CSV_HEADER'
timestamp,elapsed_s,cpu_user_pct,cpu_sys_pct,cpu_iowait_pct,cpu_idle_pct,nfs_read_mbs,nfs_write_mbs,nfs_read_iops,nfs_write_iops,nfs_read_avg_rtt_ms,nfs_write_avg_rtt_ms
CSV_HEADER

# ---------- CPU stats helper --------------------------------------------------
# Returns the raw jiffies from /proc/stat for the aggregate "cpu" line.
# Fields: user nice system idle iowait irq softirq steal
get_cpu_jiffies() {
    awk '/^cpu /{print $2,$3,$4,$5,$6,$7,$8,$9}' /proc/stat
}

# Calculate CPU percentages from two jiffy snapshots.
# Arguments: "<prev_jiffies>" "<cur_jiffies>"  (each a space-separated string)
# Outputs:   "user_pct sys_pct iowait_pct idle_pct"
cpu_pct_from_delta() {
    local prev="$1" cur="$2"
    awk -v p="$prev" -v c="$cur" '
    BEGIN {
        n = split(p, P)
        split(c, C)
        total = 0
        for (i = 1; i <= n; i++) total += C[i] - P[i]
        if (total == 0) total = 1   # prevent divide-by-zero
        user   = (C[1]-P[1] + C[2]-P[2]) / total * 100   # user + nice
        sys    = (C[3]-P[3])              / total * 100
        iowait = (C[5]-P[5])              / total * 100
        idle   = (C[4]-P[4])              / total * 100
        printf "%.1f %.1f %.1f %.1f", user, sys, iowait, idle
    }'
}

# ---------- NFS mountstats helper ---------------------------------------------
# Parses /proc/self/mountstats for a specific mount point and extracts:
#   read_bytes  write_bytes  read_ops  write_ops
#   read_execute_ms  write_execute_ms   (cumulative execute-time in ms)
#
# Output (space-separated, for easy 'read' consumption):
#   <read_bytes> <write_bytes> <read_ops> <write_ops> <read_exec_ms> <write_exec_ms>
get_nfs_stats() {
    local mp="$1"
    awk -v mp="$mp" '
    # Detect which mount block we are inside
    /mounted on/ {
        cur_mp = ""
        for (i = 1; i <= NF; i++) {
            if ($i == "on") { cur_mp = $(i+1); break }
        }
        in_target  = (cur_mp == mp)
        in_perops  = 0
        read_bytes = 0; write_bytes = 0
        read_ops   = 0; write_ops   = 0
        read_exec  = 0; write_exec  = 0
    }

    # "bytes: nread nwrite ndread ndwrite nrserv nwserv npread npwrite"
    # Column 2 = normal read bytes, Column 3 = normal write bytes
    in_target && /bytes:/ {
        read_bytes  = $2
        write_bytes = $3
    }

    in_target && /per-op statistics/ { in_perops = 1 }

    # Per-op line format:
    #   OPNAME: ops rpc-count queue-time-ms rtt-ms execute-time-ms
    in_target && in_perops && /^[[:space:]]*READ:/ {
        read_ops  = $2          # cumulative op count
        read_exec = ($6 > 0) ? $6 : 0   # cumulative execute-time (ms)
    }
    in_target && in_perops && /^[[:space:]]*WRITE:/ {
        write_ops  = $2
        write_exec = ($6 > 0) ? $6 : 0
    }

    END {
        printf "%s %s %s %s %s %s\n",
            (read_bytes  ? read_bytes  : 0),
            (write_bytes ? write_bytes : 0),
            (read_ops    ? read_ops    : 0),
            (write_ops   ? write_ops   : 0),
            (read_exec   ? read_exec   : 0),
            (write_exec  ? write_exec  : 0)
    }
    ' /proc/self/mountstats 2>/dev/null || echo "0 0 0 0 0 0"
}

# ---------- Calculate avg RTT from delta exec-time and delta ops --------------
# Returns average RTT in milliseconds; "0.000" if no ops occurred.
avg_rtt_ms() {
    local delta_exec="$1"   # milliseconds (cumulative, delta between samples)
    local delta_ops="$2"    # op count delta
    awk -v de="$delta_exec" -v do_="$delta_ops" \
        'BEGIN { printf "%.3f", (do_ > 0 ? de / do_ : 0) }'
}

# ---------- Sampling loop -----------------------------------------------------
trap 'log "Monitoring stopped.  Output: $OUTPUT_FILE"; exit 0' INT TERM

START_EPOCH=$(date +%s)
PREV_CPU=$(get_cpu_jiffies)
PREV_NFS=$(get_nfs_stats "$MOUNT_POINT")
SAMPLE=0

log "Sampling started…"

while true; do
    sleep "$INTERVAL"

    NOW=$(date +%s)
    ELAPSED=$(( NOW - START_EPOCH ))
    TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S')

    # ---- CPU -----------------------------------------------------------------
    CUR_CPU=$(get_cpu_jiffies)
    IFS=' ' read -r cpu_u cpu_s cpu_w cpu_i <<< "$(cpu_pct_from_delta "$PREV_CPU" "$CUR_CPU")"
    PREV_CPU="$CUR_CPU"

    # ---- NFS -----------------------------------------------------------------
    CUR_NFS=$(get_nfs_stats "$MOUNT_POINT")

    # Split previous and current counters
    IFS=' ' read -r prv_rb prv_wb prv_ro prv_wo prv_re prv_we <<< "$PREV_NFS"
    IFS=' ' read -r cur_rb cur_wb cur_ro cur_wo cur_re cur_we <<< "$CUR_NFS"

    # Byte deltas  →  MB/s
    read_mbs=$(  awk -v d="$(( cur_rb - prv_rb ))" -v t="$INTERVAL" \
                     'BEGIN { printf "%.2f", d / t / 1048576 }')
    write_mbs=$( awk -v d="$(( cur_wb - prv_wb ))" -v t="$INTERVAL" \
                     'BEGIN { printf "%.2f", d / t / 1048576 }')

    # Op-count deltas  →  IOPS
    read_iops=$( awk -v d="$(( cur_ro - prv_ro ))" -v t="$INTERVAL" \
                     'BEGIN { printf "%.0f", d / t }')
    write_iops=$(awk -v d="$(( cur_wo - prv_wo ))" -v t="$INTERVAL" \
                     'BEGIN { printf "%.0f", d / t }')

    # Average RTT per operation (exec-time delta / op-count delta)
    read_rtt_ms=$(  avg_rtt_ms "$(( cur_re - prv_re ))" "$(( cur_ro - prv_ro ))")
    write_rtt_ms=$( avg_rtt_ms "$(( cur_we - prv_we ))" "$(( cur_wo - prv_wo ))")

    PREV_NFS="$CUR_NFS"
    SAMPLE=$(( SAMPLE + 1 ))

    # ---- Write CSV row -------------------------------------------------------
    echo "${TIMESTAMP},${ELAPSED},${cpu_u},${cpu_s},${cpu_w},${cpu_i},${read_mbs},${write_mbs},${read_iops},${write_iops},${read_rtt_ms},${write_rtt_ms}" \
        >> "$OUTPUT_FILE"

    # ---- Console summary (human-readable) ------------------------------------
    printf '[%s] CPU: usr=%5s%% iowait=%5s%%  |  Write: %7s MB/s  %6s IOPS  rtt=%s ms  |  Read: %7s MB/s  %6s IOPS\n' \
        "$TIMESTAMP" "$cpu_u" "$cpu_w" \
        "$write_mbs" "$write_iops" "$write_rtt_ms" \
        "$read_mbs"  "$read_iops"

    # ---- Stop if duration limit reached -------------------------------------
    if (( DURATION > 0 && ELAPSED >= DURATION )); then
        log "Duration limit reached (${DURATION}s).  Samples collected: $SAMPLE"
        break
    fi
done

log "Monitoring complete.  CSV: $OUTPUT_FILE  (${SAMPLE} samples)"
