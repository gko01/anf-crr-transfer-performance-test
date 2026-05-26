#!/usr/bin/env bash
# =============================================================================
# 01_setup.sh  –  ANF NFS mount setup and VDI profile folder scaffold
# =============================================================================
# Mounts an Azure NetApp Files NFS volume, validates the mount, and creates
# a realistic VDI user-profile directory tree under <mount>/profiles/.
#
# Run as root:
#   sudo bash 01_setup.sh --nfs-server 10.1.1.4 --nfs-export /anfvol01
#
# OPTIONS
#   --nfs-server   <IP|hostname>  ANF NFS server IP       (required)
#   --nfs-export   <path>         NFS export path         (required)
#   --mount-point  <path>         Local mount target      (default: /mnt/anf)
#   --user-count   <n>            VDI user count          (default: 50)
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ---------- Defaults ----------------------------------------------------------
NFS_SERVER=""
NFS_EXPORT=""
MOUNT_POINT="/mnt/anf"
USER_COUNT=50

# ANF-recommended NFSv4.1 options:
#   rsize/wsize=262144  →  256 KB R/W buffer (maximises ANF throughput)
#   hard                →  Retry on timeout (important for HA)
#   timeo=600           →  10-second NFS timeout before retry
#   retrans=2           →  Retries before returning an error
#   noresvport          →  Required for some ANF configurations
NFS_OPTIONS="nfsvers=4.1,rsize=262144,wsize=262144,hard,timeo=600,retrans=2,noresvport"

# ---------- Helpers -----------------------------------------------------------
log()  { printf '[%s] %s\n'       "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { printf '[%s] WARN:  %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; exit 1; }

# ---------- Argument parsing --------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --nfs-server)  NFS_SERVER="$2";  shift 2 ;;
        --nfs-export)  NFS_EXPORT="$2";  shift 2 ;;
        --mount-point) MOUNT_POINT="$2"; shift 2 ;;
        --user-count)  USER_COUNT="$2";  shift 2 ;;
        -h|--help)     sed -n '2,26p' "$0"; exit 0 ;;
        *) die "Unknown argument: $1  (use --help for usage)" ;;
    esac
done

[[ -z "$NFS_SERVER" ]] && die "--nfs-server is required"
[[ -z "$NFS_EXPORT" ]] && die "--nfs-export is required"
[[ $EUID -ne 0 ]]      && die "Run this script as root: sudo bash $0 ..."

# ---------- Install prerequisites ---------------------------------------------
log "Checking prerequisites…"

PKGS_NEEDED=()
dpkg -l nfs-common &>/dev/null || PKGS_NEEDED+=(nfs-common)  # NFS mount support
dpkg -l pv         &>/dev/null || PKGS_NEEDED+=(pv)           # Rate limiter in 02_generate_data.sh
dpkg -l fio        &>/dev/null || PKGS_NEEDED+=(fio)           # FIO workload in 03_run_fio.sh
dpkg -l sysstat    &>/dev/null || PKGS_NEEDED+=(sysstat)       # iostat/sar in 04_monitor.sh

if [[ ${#PKGS_NEEDED[@]} -gt 0 ]]; then
    log "Installing missing packages: ${PKGS_NEEDED[*]}"
    apt-get update -qq
    apt-get install -y "${PKGS_NEEDED[@]}"
else
    log "All prerequisites already installed."
fi

# ---------- Create mount point ------------------------------------------------
log "Creating mount point: $MOUNT_POINT"
mkdir -p "$MOUNT_POINT"

# ---------- Mount NFS volume --------------------------------------------------
if mountpoint -q "$MOUNT_POINT"; then
    warn "$MOUNT_POINT is already mounted — skipping mount step."
    mount | grep " $MOUNT_POINT " | head -1
else
    log "Mounting ${NFS_SERVER}:${NFS_EXPORT}  →  ${MOUNT_POINT}"
    log "  Options: $NFS_OPTIONS"
    mount -t nfs -o "$NFS_OPTIONS" "${NFS_SERVER}:${NFS_EXPORT}" "$MOUNT_POINT" \
        || die "mount failed.  Check: NFS server IP, export path, network, and firewall rules."
    log "Mount succeeded."
fi

# ---------- Validate mount ----------------------------------------------------
log "Validating mount…"

# Show filesystem info
df -Th "$MOUNT_POINT"

# Confirm visible in mount table
mount | grep -E " ${MOUNT_POINT} type nfs" \
    || die "Mount not found in mount table — unexpected state."

# Write + read + delete probe file to confirm I/O works
TEST_FILE="${MOUNT_POINT}/.mount_probe_$$"
log "Write probe: writing 1 MB to $TEST_FILE"
dd if=/dev/zero of="$TEST_FILE" bs=1M count=1 oflag=direct conv=fsync 2>/dev/null
log "Read probe: reading back $TEST_FILE"
dd if="$TEST_FILE" of=/dev/null bs=1M 2>/dev/null
rm -f "$TEST_FILE"
log "Mount I/O validation passed."

# ---------- Create VDI profile folder tree ------------------------------------
log "Creating VDI profile folder structure for $USER_COUNT users…"
PROFILES_ROOT="${MOUNT_POINT}/profiles"
mkdir -p "$PROFILES_ROOT"

for i in $(seq -w 1 "$USER_COUNT"); do
    udir="${PROFILES_ROOT}/user${i}"

    # Mirrors a typical Windows roaming / FSLogix profile layout
    mkdir -p \
        "${udir}/AppData/Local/Temp" \
        "${udir}/AppData/Local/Microsoft/Windows/INetCache" \
        "${udir}/AppData/Roaming/Microsoft" \
        "${udir}/AppData/LocalLow" \
        "${udir}/Documents" \
        "${udir}/Desktop" \
        "${udir}/Downloads" \
        "${udir}/Pictures" \
        "${udir}/Videos" \
        "${udir}/Temp" \
        "${udir}/Cache"
done

DIR_COUNT=$(find "$PROFILES_ROOT" -type d | wc -l)
log "Folder scaffold complete: $DIR_COUNT directories created."

log ""
log "=================================================="
log "  Setup complete"
log "  Mount point  : $MOUNT_POINT"
log "  Profiles dir : $PROFILES_ROOT"
log "  Users        : $USER_COUNT"
log "=================================================="
log ""
log "Next step:"
log "  bash 02_generate_data.sh --mount-point $MOUNT_POINT"
