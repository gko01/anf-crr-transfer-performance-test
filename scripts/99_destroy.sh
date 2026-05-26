#!/usr/bin/env bash
# =============================================================================
# 99_destroy.sh  –  Tear down ALL resources created by 00_provision_infra.sh
#                   and 06_setup_replication.sh
# =============================================================================
# IRREVERSIBLE: This script permanently deletes Azure resources.
#
# What this script does
# ---------------------
#   1. Breaks the CRR replication pair (suspend + force-delete destination
#      volume) so that the ANF resources can be cleanly removed.
#   2. Deletes the destination resource group (ANF account, pool, volume, VNet).
#   3. Deletes the source resource group (ANF account, pool, volume, VNet,
#      NSG, NIC, public IP, VM).
#
# Deleting the resource groups cascades to all child resources, but the CRR
# replication peer must be broken first — otherwise the volume delete is
# blocked by the active replication relationship.
#
# Usage
# -----
#   bash 99_destroy.sh [OPTIONS]
#
# OPTIONS
#   --prefix        <str>   Short resource-name prefix    (default: anfcrr)
#   --subscription  <id>    Azure subscription ID         (default: current)
#   --src-rg        <name>  Source resource group         (default: <prefix>-src-rg)
#   --dst-rg        <name>  Destination resource group    (default: <prefix>-dst-rg)
#   --yes                   Skip the confirmation prompt
#   --dry-run               Print az commands without executing
#   -h|--help               Show this help and exit
# =============================================================================

set -euo pipefail
IFS=$'\n\t'

# ---------- Helpers -----------------------------------------------------------
log()  { printf '[%s] %s\n'         "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
warn() { printf '[%s] WARN:  %s\n'  "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n'  "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; exit 1; }

run() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        printf '[DRY-RUN] %s\n' "$*"
    else
        "$@"
    fi
}

# ---------- Defaults ----------------------------------------------------------
PREFIX="anfcrr"
SUBSCRIPTION=""
SRC_RG=""
DST_RG=""
YES=false
DRY_RUN=false

# Fixed names (must match 00_provision_infra.sh / 06_setup_replication.sh)
SRC_ANF_ACCOUNT_SUFFIX="-src-anf"
SRC_POOL_SUFFIX="-src-pool"
SRC_VOL_SUFFIX="-src-vol"
DST_ANF_ACCOUNT_SUFFIX="-dst-anf"
DST_POOL_SUFFIX="-dst-pool"
DST_VOL_SUFFIX="-dst-vol"

# ---------- Argument parsing --------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix)        PREFIX="$2";        shift 2 ;;
        --subscription)  SUBSCRIPTION="$2";  shift 2 ;;
        --src-rg)        SRC_RG="$2";        shift 2 ;;
        --dst-rg)        DST_RG="$2";        shift 2 ;;
        --yes)           YES=true;           shift ;;
        --dry-run)       DRY_RUN=true;       shift ;;
        -h|--help)       sed -n '2,35p' "$0"; exit 0 ;;
        *) die "Unknown argument: $1  (try --help)" ;;
    esac
done

# ---------- Derived names -----------------------------------------------------
[[ -z "$SRC_RG" ]] && SRC_RG="${PREFIX}-src-rg"
[[ -z "$DST_RG" ]] && DST_RG="${PREFIX}-dst-rg"

SRC_ANF="${PREFIX}${SRC_ANF_ACCOUNT_SUFFIX}"
SRC_POOL="${PREFIX}${SRC_POOL_SUFFIX}"
SRC_VOL="${PREFIX}${SRC_VOL_SUFFIX}"
DST_ANF="${PREFIX}${DST_ANF_ACCOUNT_SUFFIX}"
DST_POOL="${PREFIX}${DST_POOL_SUFFIX}"
DST_VOL="${PREFIX}${DST_VOL_SUFFIX}"

# ---------- Print plan --------------------------------------------------------
printf '\n'
printf '[%s] ============================================================\n' "$(date '+%Y-%m-%d %H:%M:%S')"
printf '[%s]   ANF CRR Test Environment — DESTROY\n'                         "$(date '+%Y-%m-%d %H:%M:%S')"
printf '[%s] ============================================================\n' "$(date '+%Y-%m-%d %H:%M:%S')"
printf '[%s] Source RG      : %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$SRC_RG"
printf '[%s] Destination RG : %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$DST_RG"
printf '[%s] Dry-run        : %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$DRY_RUN"
printf '\n'

# ---------- Set subscription --------------------------------------------------
if [[ -n "$SUBSCRIPTION" ]]; then
    log "Setting subscription: $SUBSCRIPTION"
    run az account set --subscription "$SUBSCRIPTION"
fi

# ---------- Verify az CLI -----------------------------------------------------
command -v az >/dev/null 2>&1 || die "Azure CLI (az) not found in PATH."
AZ_VER=$(az version --query '"azure-cli"' -o tsv 2>/dev/null || echo "unknown")
log "Azure CLI version: $AZ_VER"

# ---------- Confirmation ------------------------------------------------------
if [[ "$YES" != "true" && "$DRY_RUN" != "true" ]]; then
    printf '\n'
    printf '  !! WARNING: This will PERMANENTLY DELETE the following resource groups:\n'
    printf '  !!   %s\n' "$SRC_RG"
    printf '  !!   %s\n' "$DST_RG"
    printf '  !! All ANF volumes, pools, accounts, VMs, VNets, NSGs, and NICs inside\n'
    printf '  !! these groups will be destroyed. This cannot be undone.\n'
    printf '\n'
    read -r -p "  Type 'yes' to confirm: " CONFIRM
    printf '\n'
    [[ "$CONFIRM" == "yes" ]] || { log "Aborted."; exit 0; }
fi

# =============================================================================
# Phase 1: Break the CRR replication pair
# =============================================================================
# We must break replication before deleting resources.  If the destination
# volume does not exist (e.g. 06_setup_replication.sh was never run), skip
# this phase gracefully.

log "--- Phase 1: Break CRR replication pair ---"

DST_VOL_ID=$(az netappfiles volume show \
    --resource-group "$DST_RG" \
    --account-name   "$DST_ANF" \
    --pool-name      "$DST_POOL" \
    --name           "$DST_VOL" \
    --query id -o tsv 2>/dev/null || true)

if [[ -n "$DST_VOL_ID" ]]; then
    log "Destination volume found: $DST_VOL"

    # 1a. Suspend replication (no-op if already suspended or broken)
    log "Suspending replication (safe no-op if already suspended)…"
    run az netappfiles volume replication suspend \
        --resource-group "$DST_RG" \
        --account-name   "$DST_ANF" \
        --pool-name      "$DST_POOL" \
        --name           "$DST_VOL" \
        --output none 2>/dev/null || warn "Suspend returned non-zero (may already be suspended — continuing)."

    # 1b. Force-delete destination volume (removes replication peer + volume)
    log "Force-deleting destination volume $DST_VOL (removes CRR peer)…"
    SUB_ID=$(az account show --query id -o tsv)
    FORCE_DELETE_URL="https://management.azure.com/subscriptions/${SUB_ID}/resourceGroups/${DST_RG}/providers/Microsoft.NetApp/netAppAccounts/${DST_ANF}/capacityPools/${DST_POOL}/volumes/${DST_VOL}?api-version=2023-05-01&forceDelete=true"
    run az rest --method delete --url "$FORCE_DELETE_URL" --output none

    # 1c. Wait for destination volume to disappear
    log "Waiting for destination volume deletion…"
    if [[ "$DRY_RUN" != "true" ]]; then
        TIMEOUT=300
        ELAPSED=0
        while az netappfiles volume show \
                --resource-group "$DST_RG" \
                --account-name   "$DST_ANF" \
                --pool-name      "$DST_POOL" \
                --name           "$DST_VOL" \
                --output none 2>/dev/null; do
            if (( ELAPSED >= TIMEOUT )); then
                warn "Destination volume still present after ${TIMEOUT}s — proceeding anyway."
                break
            fi
            sleep 5
            (( ELAPSED += 5 ))
        done
        log "Destination volume deleted (or no longer visible)."
    fi
else
    log "Destination volume $DST_VOL not found — skipping CRR teardown."
fi

# =============================================================================
# Phase 2: Delete destination resource group
# =============================================================================
log "--- Phase 2: Delete destination resource group ---"

if az group show --name "$DST_RG" --output none 2>/dev/null; then
    log "Deleting resource group $DST_RG (this may take several minutes)…"
    run az group delete --name "$DST_RG" --yes --no-wait
    log "Deletion initiated for $DST_RG (running in background)."
else
    log "Resource group $DST_RG not found — skipping."
fi

# =============================================================================
# Phase 3: Delete source resource group
# =============================================================================
log "--- Phase 3: Delete source resource group ---"

if az group show --name "$SRC_RG" --output none 2>/dev/null; then
    log "Deleting resource group $SRC_RG (this may take several minutes)…"
    run az group delete --name "$SRC_RG" --yes --no-wait
    log "Deletion initiated for $SRC_RG (running in background)."
else
    log "Resource group $SRC_RG not found — skipping."
fi

# =============================================================================
# Phase 4: Wait for both deletions to complete
# =============================================================================
log "--- Phase 4: Waiting for resource group deletions to complete ---"

if [[ "$DRY_RUN" != "true" ]]; then
    for RG in "$DST_RG" "$SRC_RG"; do
        if ! az group show --name "$RG" --output none 2>/dev/null; then
            log "Resource group $RG already gone."
            continue
        fi
        log "Waiting for $RG to be fully deleted…"
        TIMEOUT=1800   # 30 minutes
        ELAPSED=0
        while az group show --name "$RG" --output none 2>/dev/null; do
            if (( ELAPSED >= TIMEOUT )); then
                warn "$RG still present after ${TIMEOUT}s.  Check the Azure portal."
                break
            fi
            sleep 15
            (( ELAPSED += 15 ))
        done
        if ! az group show --name "$RG" --output none 2>/dev/null; then
            log "$RG deleted successfully."
        fi
    done
fi

# =============================================================================
# Summary
# =============================================================================
printf '\n'
printf '[%s] ==========================================================\n'  "$(date '+%Y-%m-%d %H:%M:%S')"
printf '[%s]   Destroy complete\n'                                            "$(date '+%Y-%m-%d %H:%M:%S')"
printf '[%s] ==========================================================\n'  "$(date '+%Y-%m-%d %H:%M:%S')"
printf '\n'
printf '  Deleted resource groups:\n'
printf '    %s  (Southeast Asia)\n' "$SRC_RG"
printf '    %s  (Malaysia West)\n'  "$DST_RG"
printf '\n'
printf '  All ANF volumes, pools, accounts, VMs, VNets, and NICs\n'
printf '  inside those groups have been removed.\n'
printf '\n'
