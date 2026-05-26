#!/usr/bin/env bash
# =============================================================================
# 03_run_fio.sh  –  Wrapper to launch the FIO mixed workload
# =============================================================================
# Runs 03_fio_workload.fio against the ANF NFS volume, captures JSON output,
# and prints a human-readable summary table.
#
# Usage:
#   bash 03_run_fio.sh [OPTIONS]
#
# OPTIONS
#   --mount-point  <path>   NFS mount root              (default: /mnt/anf)
#   --runtime      <sec>    Test duration in seconds    (default: 300)
#   --rate-mbs     <n>      Total write MB/s cap        (default: 128)
#   --jobs         <n>      Write jobs per section      (default: 4)
#   --output       <file>   JSON result file            (auto-named if omitted)
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ---------- Defaults ----------------------------------------------------------
MOUNT_POINT="/mnt/anf"
RUNTIME=300
RATE_MBS=128
WRITE_JOBS=4
OUTPUT_FILE=""

# Locate the .fio job file relative to this script's directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FIO_JOB_FILE="${SCRIPT_DIR}/03_fio_workload.fio"

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# ---------- Parse arguments ---------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --mount-point) MOUNT_POINT="$2"; shift 2 ;;
        --runtime)     RUNTIME="$2";     shift 2 ;;
        --rate-mbs)    RATE_MBS="$2";    shift 2 ;;
        --jobs)        WRITE_JOBS="$2";  shift 2 ;;
        --output)      OUTPUT_FILE="$2"; shift 2 ;;
        -h|--help)     sed -n '2,20p' "$0"; exit 0 ;;
        *) echo "Unknown argument: $1 (use --help)"; exit 1 ;;
    esac
done

[[ -z "$OUTPUT_FILE" ]] && OUTPUT_FILE="fio_results_$(date +%Y%m%d_%H%M%S).json"

# ---------- Dependency checks -------------------------------------------------
command -v fio &>/dev/null \
    || { log "ERROR: fio not found.  Install: sudo apt-get install fio"; exit 1; }

mountpoint -q "$MOUNT_POINT" \
    || { log "ERROR: $MOUNT_POINT is not mounted.  Run 01_setup.sh first."; exit 1; }

[[ -f "$FIO_JOB_FILE" ]] \
    || { log "ERROR: Job file not found: $FIO_JOB_FILE"; exit 1; }

# ---------- Per-job rate calculation ------------------------------------------
# seq-write and rand-write each have WRITE_JOBS jobs.
# Total write rate = 2 sections × WRITE_JOBS jobs × per_job_rate
# => per_job_rate = RATE_MBS / (2 × WRITE_JOBS)
PER_JOB_RATE=$(( RATE_MBS / (2 * WRITE_JOBS) ))
(( PER_JOB_RATE < 1 )) && PER_JOB_RATE=1

FIO_DIR="${MOUNT_POINT}/fio_test"
mkdir -p "$FIO_DIR"

log "========================================================"
log " FIO Mixed Workload  –  ANF CRR Performance Test"
log "========================================================"
log "  Job file     : $FIO_JOB_FILE"
log "  Directory    : $FIO_DIR"
log "  Runtime      : ${RUNTIME} s"
log "  Write jobs   : ${WRITE_JOBS} per section  (seq-write + rand-write)"
log "  Total rate   : ${RATE_MBS} MB/s  (${PER_JOB_RATE} MB/s per job)"
log "  Output       : $OUTPUT_FILE"
log "========================================================"

# ---------- Run FIO -----------------------------------------------------------
# Parameters passed on the CLI override the values in the .fio file.
# --numjobs and --rate apply to ALL sections; the .fio file values are
# ignored when these flags are supplied, which is the intended behaviour.
fio \
    --directory="$FIO_DIR" \
    --runtime="$RUNTIME" \
    --numjobs="$WRITE_JOBS" \
    --rate="${PER_JOB_RATE}m" \
    --output="$OUTPUT_FILE" \
    --output-format=json \
    "$FIO_JOB_FILE"

log "FIO complete.  Results written to: $OUTPUT_FILE"

# ---------- Print human-readable summary --------------------------------------
# Requires Python 3.  Gracefully skipped if unavailable.
if command -v python3 &>/dev/null; then
    python3 - "$OUTPUT_FILE" <<'PYEOF'
import json, sys

try:
    with open(sys.argv[1]) as f:
        data = json.load(f)
except (FileNotFoundError, json.JSONDecodeError) as e:
    print(f"Could not parse results file: {e}")
    sys.exit(0)

print("\n" + "=" * 64)
print("  FIO Results Summary")
print("=" * 64)
print(f"  {'Job':<14}  {'Write MB/s':>10}  {'W-IOPS':>8}  {'W-lat µs':>10}  {'Read MB/s':>10}  {'R-IOPS':>8}")
print("  " + "-" * 60)

for job in data.get("jobs", []):
    name      = job.get("jobname", "?")
    wr        = job.get("write", {})
    rd        = job.get("read",  {})
    w_bw_mbs  = wr.get("bw",   0) / 1024
    w_iops    = wr.get("iops", 0)
    w_lat_us  = wr.get("lat_ns", {}).get("mean", 0) / 1000
    r_bw_mbs  = rd.get("bw",   0) / 1024
    r_iops    = rd.get("iops", 0)
    print(f"  {name:<14}  {w_bw_mbs:>10.1f}  {w_iops:>8.0f}  {w_lat_us:>10.1f}  {r_bw_mbs:>10.1f}  {r_iops:>8.0f}")

print("=" * 64 + "\n")
PYEOF
else
    log "python3 not found — skipping summary. Inspect $OUTPUT_FILE manually."
fi

# ---------- Tip ---------------------------------------------------------------
log "Per-second bandwidth/IOPS logs:"
log "  fio_bw.1.log    fio_iops.1.log    fio_lat.1.log"
log "Convert to CSV:  awk '{print \$1\",\"\$2}' fio_bw.1.log > bw.csv"
