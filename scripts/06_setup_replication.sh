#!/usr/bin/env bash
# =============================================================================
# 06_setup_replication.sh  –  Create ANF CRR DataProtection volume and
#                              authorize cross-region replication
# =============================================================================
# Run this BEFORE generating test data — immediately after 00_provision_infra.sh.
#
# What this script does
# ---------------------
#   1. Verifies that the destination ANF account and capacity pool exist
#      (created by 00_provision_infra.sh).
#   2. Creates the destination DataProtection volume in Malaysia West,
#      paired with the source volume in Southeast Asia.
#   3. Authorizes replication and waits for the baseline sync to complete
#      (fast when the source volume is still empty).
#   4. Suspends replication — destination is now frozen at a known empty state.
#
# After this script completes:
#   • Run 02_generate_data.sh to write test data to the source volume.
#   • Then resume replication + write timing marker simultaneously to measure
#     the full incremental transfer window.
#
# Usage
# -----
#   bash 06_setup_replication.sh [OPTIONS]
#
# OPTIONS
#   --prefix        <str>   Short resource-name prefix           (default: anfcrr)
#   --subscription  <id>    Azure subscription ID                (default: current)
#   --src-rg        <name>  Source resource group                (default: <prefix>-src-rg)
#   --dst-rg        <name>  Destination resource group           (default: <prefix>-dst-rg)
#   --vol-size      <GiB>   Volume quota in GiB                  (default: 1024)
#   --vol-throughput <MiB/s>  Volume throughput (manual QoS)    (default: 128)
#   --replication-schedule  <str>  CRR schedule: _10minutely|hourly|daily
#                                                                (default: _10minutely)
#   --baseline-timeout  <sec>  Max wait for baseline completion  (default: 28800 = 8h)
#   --clean-dst             Delete & recreate destination volume before each run so
#                           every execution does a full baseline transfer.
#                           Use this for repeated measurements to get an average.
#   --dry-run               Print commands without executing
#   -h|--help               Show this help and exit
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ---------- Helpers -----------------------------------------------------------
log()   { printf '[%s] %s\n'         "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
skip()  { printf '[%s] SKIP:  %s\n'  "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn()  { printf '[%s] WARN:  %s\n'  "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()   { printf '[%s] ERROR: %s\n'  "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; exit 1; }

run() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        printf '[DRY-RUN] %s\n' "$*"
    else
        "$@"
    fi
}

exists() {
    "$@" --output none 2>/dev/null
}

create_if_missing() {
    local label="$1"; shift
    local check_cmd=()
    local create_cmd=()
    local in_create=false
    for arg in "$@"; do
        if [[ "$arg" == "---" ]]; then
            in_create=true
            continue
        fi
        if $in_create; then
            create_cmd+=("$arg")
        else
            check_cmd+=("$arg")
        fi
    done
    if exists "${check_cmd[@]}"; then
        skip "${label} already exists — skipping."
    else
        log "Creating ${label}…"
        run "${create_cmd[@]}"
    fi
}

# ---------- Defaults ----------------------------------------------------------
PREFIX="anfcrr"
SUBSCRIPTION=""
SRC_RG=""
DST_RG=""
VOL_SIZE_GIB=1024
VOL_THROUGHPUT_MIBPS=128
REPLICATION_SCHEDULE="_10minutely"
BASELINE_TIMEOUT=28800   # 8 hours — increase for large volumes
CLEAN_DST=false
DRY_RUN=false

# Fixed topology (must match 00_provision_infra.sh)
SRC_REGION="southeastasia"
DST_REGION="malaysiawest"
POOL_SERVICE_LEVEL="Flexible"
VOL_PROTOCOL="NFSv4.1"

# ---------- Argument parsing --------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix)               PREFIX="$2";               shift 2 ;;
        --subscription)         SUBSCRIPTION="$2";         shift 2 ;;
        --src-rg)               SRC_RG="$2";               shift 2 ;;
        --dst-rg)               DST_RG="$2";               shift 2 ;;
        --vol-size)             VOL_SIZE_GIB="$2";         shift 2 ;;
        --vol-throughput)       VOL_THROUGHPUT_MIBPS="$2"; shift 2 ;;
        --replication-schedule) REPLICATION_SCHEDULE="$2"; shift 2 ;;
        --baseline-timeout)     BASELINE_TIMEOUT="$2";    shift 2 ;;
        --clean-dst)            CLEAN_DST=true;            shift ;;
        --dry-run)              DRY_RUN=true;              shift ;;
        -h|--help)              sed -n '2,35p' "$0";       exit 0 ;;
        *) die "Unknown argument: $1  (use --help for usage)" ;;
    esac
done

# Derive names from prefix (must match 00_provision_infra.sh conventions)
SRC_RG="${SRC_RG:-${PREFIX}-src-rg}"
DST_RG="${DST_RG:-${PREFIX}-dst-rg}"

SRC_ANF_ACCOUNT="${PREFIX}-src-anf"
DST_ANF_ACCOUNT="${PREFIX}-dst-anf"
SRC_POOL="${PREFIX}-src-pool"
DST_POOL="${PREFIX}-dst-pool"
SRC_VOLUME="${PREFIX}-src-vol"
DST_VOLUME="${PREFIX}-dst-vol"
DST_VNET="${PREFIX}-dst-vnet"
DST_ANF_SUBNET_NAME="anf-subnet"

# ---------- Pre-flight --------------------------------------------------------
log "=== ANF CRR Replication Setup ==="
log "Source region        : ${SRC_REGION}"
log "Destination region   : ${DST_REGION}"
log "Source RG            : ${SRC_RG}"
log "Destination RG       : ${DST_RG}"
log "Replication schedule : ${REPLICATION_SCHEDULE}"
log "Dry-run              : ${DRY_RUN}"
echo ""

command -v az &>/dev/null || die "Azure CLI not found.  Install from https://aka.ms/install-azure-cli"

if [[ -n "${SUBSCRIPTION}" ]]; then
    log "Setting subscription: ${SUBSCRIPTION}"
    az account set --subscription "${SUBSCRIPTION}"
fi

# Verify prerequisite resources created by 00_provision_infra.sh
if [[ "${DRY_RUN}" == "false" ]]; then
    az netappfiles pool show \
        --resource-group "${DST_RG}" \
        --account-name   "${DST_ANF_ACCOUNT}" \
        --pool-name      "${DST_POOL}" \
        --output none 2>/dev/null \
        || die "Destination pool ${DST_POOL} not found in ${DST_RG}. Run 00_provision_infra.sh first."
    log "Pre-flight: destination pool ${DST_POOL} confirmed."
fi

# ---------- Retrieve source volume resource ID --------------------------------
log "Retrieving source volume resource ID…"
if [[ "${DRY_RUN}" == "true" ]]; then
    SRC_VOL_ID="/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/${SRC_RG}/providers/Microsoft.NetApp/netAppAccounts/${SRC_ANF_ACCOUNT}/capacityPools/${SRC_POOL}/volumes/${SRC_VOLUME}"
else
    SRC_VOL_ID=$(az netappfiles volume show \
        --resource-group "${SRC_RG}" \
        --account-name   "${SRC_ANF_ACCOUNT}" \
        --pool-name      "${SRC_POOL}" \
        --volume-name    "${SRC_VOLUME}" \
        --query          id -o tsv 2>/dev/null || echo "")
    [[ -z "${SRC_VOL_ID}" ]] && die "Could not find source volume ${SRC_VOLUME} in ${SRC_RG}. Run 00_provision_infra.sh first."
fi
log "Source volume ID: ${SRC_VOL_ID}"

# ---------- (Optional) Clean destination for a fresh full transfer ------------
if [[ "${CLEAN_DST}" == "true" && "${DRY_RUN}" == "false" ]]; then
    if exists az netappfiles volume show \
        --resource-group "${DST_RG}" \
        --account-name   "${DST_ANF_ACCOUNT}" \
        --pool-name      "${DST_POOL}" \
        --volume-name    "${DST_VOLUME}"; then
        log "--clean-dst: suspending replication before delete (safe no-op if already suspended)…"
        az netappfiles volume replication suspend \
            --resource-group "${DST_RG}" \
            --account-name   "${DST_ANF_ACCOUNT}" \
            --pool-name      "${DST_POOL}" \
            --volume-name    "${DST_VOLUME}" \
            --output none 2>/dev/null || true
        log "--clean-dst: force-deleting destination volume ${DST_VOLUME} (removes replication peer + volume)…"
        SUBSCRIPTION_ID=$(az account show --query id -o tsv)
        az rest --method delete \
            --url "https://management.azure.com/subscriptions/${SUBSCRIPTION_ID}/resourceGroups/${DST_RG}/providers/Microsoft.NetApp/netAppAccounts/${DST_ANF_ACCOUNT}/capacityPools/${DST_POOL}/volumes/${DST_VOLUME}?api-version=2023-05-01&forceDelete=true"
        log "--clean-dst: waiting for volume deletion to complete…"
        CLEAN_WAIT=0
        while (( CLEAN_WAIT < 300 )); do
            if ! exists az netappfiles volume show \
                --resource-group "${DST_RG}" \
                --account-name   "${DST_ANF_ACCOUNT}" \
                --pool-name      "${DST_POOL}" \
                --volume-name    "${DST_VOLUME}"; then
                break
            fi
            sleep 5
            (( CLEAN_WAIT += 5 ))
        done
        log "--clean-dst: destination volume deleted. Proceeding with fresh creation…"
    else
        log "--clean-dst: no existing destination volume found — will create fresh."
    fi
elif [[ "${CLEAN_DST}" == "true" && "${DRY_RUN}" == "true" ]]; then
    printf '[DRY-RUN] --clean-dst: would force-delete volume %s\n' "${DST_VOLUME}"
fi

# ---------- Create destination DataProtection volume --------------------------
create_if_missing "destination DataProtection volume ${DST_VOLUME} (${REPLICATION_SCHEDULE})" \
    az netappfiles volume show --resource-group "${DST_RG}" --account-name "${DST_ANF_ACCOUNT}" --pool-name "${DST_POOL}" --volume-name "${DST_VOLUME}" \
    --- \
    az netappfiles volume create \
        --resource-group              "${DST_RG}" \
        --account-name                "${DST_ANF_ACCOUNT}" \
        --pool-name                   "${DST_POOL}" \
        --volume-name                 "${DST_VOLUME}" \
        --location                    "${DST_REGION}" \
        --vnet                        "${DST_VNET}" \
        --subnet                      "${DST_ANF_SUBNET_NAME}" \
        --file-path                   "${DST_VOLUME}" \
        --usage-threshold             "${VOL_SIZE_GIB}" \
        --service-level               "${POOL_SERVICE_LEVEL}" \
        --network-features            Standard \
        --protocol-types              "${VOL_PROTOCOL}" \
        --allowed-clients             "0.0.0.0/0" \
        --throughput-mibps            "${VOL_THROUGHPUT_MIBPS}" \
        --volume-type                 DataProtection \
        --replication-schedule        "${REPLICATION_SCHEDULE}" \
        --remote-volume-resource-id   "${SRC_VOL_ID}" \
        --output                      none

# ---------- Authorize CRR replication on the source side ---------------------
# The approve call is idempotent: a 409 "already authorized" is treated as success.
if [[ "${DRY_RUN}" == "false" ]]; then
    DST_VOL_ID=$(az netappfiles volume show \
        --resource-group "${DST_RG}" \
        --account-name   "${DST_ANF_ACCOUNT}" \
        --pool-name      "${DST_POOL}" \
        --volume-name    "${DST_VOLUME}" \
        --query          id -o tsv 2>/dev/null || echo "")
    [[ -z "${DST_VOL_ID}" ]] && die "Could not retrieve destination volume resource ID"
else
    DST_VOL_ID="/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/${DST_RG}/providers/Microsoft.NetApp/netAppAccounts/${DST_ANF_ACCOUNT}/capacityPools/${DST_POOL}/volumes/${DST_VOLUME}"
fi

log "Authorizing CRR replication on source volume (safe to re-run)…"
if [[ "${DRY_RUN}" == "true" ]]; then
    printf '[DRY-RUN] az netappfiles volume replication approve ...\n'
else
    az netappfiles volume replication approve \
        --resource-group "${SRC_RG}" \
        --account-name   "${SRC_ANF_ACCOUNT}" \
        --pool-name      "${SRC_POOL}" \
        --volume-name    "${SRC_VOLUME}" \
        --remote-volume-resource-id "${DST_VOL_ID}" \
        --output         none 2>&1 | grep -v "already" || true
    log "Replication authorization complete (or was already authorized)."
fi

# ---------- Wait for baseline then suspend ------------------------------------
# The DataProtection volume begins an initial full baseline sync immediately
# after authorization.  We wait for mirrorState=Mirrored + relationshipStatus=Idle
# (fast when source is still empty), then suspend replication so the destination
# is frozen at a known state.  Data generation on the source can then proceed
# with replication paused.  When you resume, the first incremental transfer
# carries all the newly written data — that transfer window is what we measure.
if [[ "${DRY_RUN}" == "false" ]]; then
    log "Waiting for baseline replication to reach Mirrored/Idle…"
    log "(For a large source volume this may take several hours.)"
    log "(Timeout cap: ${BASELINE_TIMEOUT}s = $(( BASELINE_TIMEOUT / 3600 ))h. Override with --baseline-timeout <sec>.)"
    BASELINE_START=$(date +%s)
    WAIT_SECS=0
    while (( WAIT_SECS < BASELINE_TIMEOUT )); do
        MIRROR_STATE=$(az netappfiles volume replication status \
            --resource-group "${DST_RG}" \
            --account-name   "${DST_ANF_ACCOUNT}" \
            --pool-name      "${DST_POOL}" \
            --volume-name    "${DST_VOLUME}" \
            --query          mirrorState -o tsv 2>/dev/null || echo "Unknown")
        REL_STATUS=$(az netappfiles volume replication status \
            --resource-group "${DST_RG}" \
            --account-name   "${DST_ANF_ACCOUNT}" \
            --pool-name      "${DST_POOL}" \
            --volume-name    "${DST_VOLUME}" \
            --query          relationshipStatus -o tsv 2>/dev/null || echo "Unknown")
        ELAPSED_H=$(awk -v s="$WAIT_SECS" 'BEGIN { printf "%.1f", s/3600 }')
        log "  [${ELAPSED_H}h elapsed]  mirrorState=${MIRROR_STATE}  relationshipStatus=${REL_STATUS}"

        if [[ "${MIRROR_STATE}" == "Mirrored" && "${REL_STATUS}" == "Idle" ]]; then
            BASELINE_DURATION=$(( $(date +%s) - BASELINE_START ))
            log "Baseline complete in ${BASELINE_DURATION}s ($(awk -v s=${BASELINE_DURATION} 'BEGIN{printf "%.1f",s/3600}')h)."
            break
        fi

        if [[ "${MIRROR_STATE}" == "Broken" ]]; then
            # Broken = mirror was explicitly broken (destination made R/W) but
            # relationship still exists.  resume re-establishes the mirror and
            # starts an incremental sync — no delete/recreate needed.
            log "mirrorState=Broken detected. Resuming replication to re-establish mirror…"
            az netappfiles volume replication resume \
                --resource-group "${DST_RG}" \
                --account-name   "${DST_ANF_ACCOUNT}" \
                --pool-name      "${DST_POOL}" \
                --volume-name    "${DST_VOLUME}" \
                --output         none
            log "Resume issued. Waiting for mirror to re-establish…"
            sleep 5
            (( WAIT_SECS += 5 ))
            continue
        fi

        sleep 5
        (( WAIT_SECS += 5 ))
    done

    if (( WAIT_SECS >= BASELINE_TIMEOUT )); then
        warn "Timed out waiting for baseline after ${BASELINE_TIMEOUT}s. Suspend manually when ready:"
        warn "  az netappfiles volume replication suspend \\"
        warn "      --resource-group ${DST_RG} --account-name ${DST_ANF_ACCOUNT} \\"
        warn "      --pool-name ${DST_POOL} --volume-name ${DST_VOLUME}"
    else
        log "Baseline complete. Suspending replication…"
        az netappfiles volume replication suspend \
            --resource-group "${DST_RG}" \
            --account-name   "${DST_ANF_ACCOUNT}" \
            --pool-name      "${DST_POOL}" \
            --volume-name    "${DST_VOLUME}" \
            --output         none
        log "Replication suspended. Destination is frozen — safe to generate data on source."
    fi
else
    printf '[DRY-RUN] Wait for baseline + az netappfiles volume replication suspend\n'
fi

# ---------- Summary -----------------------------------------------------------
log "=========================================================="
log "  CRR replication pair ready (replication SUSPENDED)"
log "=========================================================="
cat <<EOF

  Source volume  : ${SRC_VOLUME}  (${SRC_REGION})
  Dest volume    : ${DST_VOLUME}  (${DST_REGION})  [DataProtection — SUSPENDED]
  Schedule       : ${REPLICATION_SCHEDULE}

  Replication is now SUSPENDED.

  ── Next steps ────────────────────────────────────────────────────────────────

  1. Generate test data on the source VM:
       bash 02_generate_data.sh --mount-point /mnt/anf --target-gb 1024

  2. When data generation finishes, run ALL THREE of the following at the same
     time (resume first, then immediately write the timing marker):

     [Terminal A — any machine with Azure CLI]  Resume replication:
       az netappfiles volume replication resume \\
           --resource-group ${DST_RG} \\
           --account-name   ${DST_ANF_ACCOUNT} \\
           --pool-name      ${DST_POOL} \\
           --volume-name    ${DST_VOLUME}

     [Terminal B — source VM]  Write timing marker immediately after resume:
       bash 05_replication_timing.sh source \\
           --mount-point /mnt/anf --batch-id run001

     [Terminal C — destination VM]  Poll for marker arrival:
       bash 05_replication_timing.sh destination \\
           --mount-point /mnt/anf-dest --batch-id run001 --timeout 7200

  ── How timing works ──────────────────────────────────────────────────────────
  resume  →  ANF transfers all data written since baseline  →  marker visible
  |_______________ this window is your replication lag ______________________|

  Re-suspend at any time to reset for another run:
    az netappfiles volume replication suspend \\
        --resource-group ${DST_RG} --account-name ${DST_ANF_ACCOUNT} \\
        --pool-name ${DST_POOL} --volume-name ${DST_VOLUME}

EOF
